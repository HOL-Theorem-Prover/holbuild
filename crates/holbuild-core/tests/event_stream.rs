use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use holbuild_core::http_types::Request;
use holbuild_core::{BatchEventReader, BatchStreamEvent, HttpClient, HttpTimeout};

#[test]
fn cancelling_a_quiet_stream_disconnects_the_socket() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!(
        "http://{}/v1/batches/test/events",
        listener.local_addr().unwrap()
    );
    let deadline = Duration::from_secs(3);
    let server = thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        socket.set_read_timeout(Some(deadline)).unwrap();
        assert!(request_line(&socket).starts_with("GET /v1/batches/test/events "));
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nContent-Length: 8192\r\n\r\n\n{\"type\":\"action\",\"input_key\":\"key\",\"theory\":\"T\",\"state\":\"running\"}\n\n").unwrap();
        assert_eq!(socket.read(&mut [0]).unwrap(), 0);
    });
    let client = HttpClient::new();
    let cancel = client.clone();
    let (observed, first_event) = mpsc::sync_channel(0);
    let (finished, read_result) = mpsc::channel();
    let reader = thread::spawn(move || {
        let request = Request::get(endpoint).body(()).unwrap();
        let timeout = HttpTimeout {
            connect: None,
            total: None,
            stall: Some(Duration::from_secs(30)),
        };
        let response = client.send(request, timeout).unwrap();
        let mut stream = BatchEventReader::new(BufReader::new(response.into_body().into_reader()));
        assert!(matches!(
            stream.read().unwrap(),
            Some(BatchStreamEvent::Action(_))
        ));
        observed.send(()).unwrap();
        finished.send(stream.read()).unwrap();
    });
    first_event.recv_timeout(deadline).unwrap();
    cancel.cancel();
    assert!(read_result.recv_timeout(deadline).unwrap().is_err());
    server.join().unwrap();
    reader.join().unwrap();
}

#[test]
fn cancel_request_completes_while_stream_connections_are_busy() {
    const STREAMS: usize = 64;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = format!("http://{}/v1/batches/test", listener.local_addr().unwrap());
    let bound = Duration::from_secs(15);
    let server = thread::spawn(move || {
        let mut streams = Vec::new();
        for _ in 0..STREAMS {
            let (mut socket, _) = listener.accept().unwrap();
            socket.set_read_timeout(Some(bound)).unwrap();
            assert!(request_line(&socket).starts_with("GET /v1/batches/test/events "));
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 8192\r\n\r\n")
                .unwrap();
            streams.push(socket);
        }
        let (mut cancel, _) = listener.accept().unwrap();
        cancel.set_read_timeout(Some(bound)).unwrap();
        assert!(request_line(&cancel).starts_with("POST /v1/batches/test/cancel "));
        cancel
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            .unwrap();
        for mut socket in streams {
            assert_eq!(socket.read(&mut [0]).unwrap(), 0);
        }
    });
    let events = HttpClient::new();
    let timeout = HttpTimeout {
        total: Some(bound),
        ..HttpTimeout::default()
    };
    thread::scope(|scope| {
        let (started, ready) = mpsc::channel();
        for _ in 0..STREAMS {
            let started = started.clone();
            let events = events.clone();
            let endpoint = format!("{address}/events");
            scope.spawn(move || {
                let request = Request::get(endpoint).body(()).unwrap();
                let response = events.send(request, timeout).unwrap();
                started.send(()).unwrap();
                assert!(response.into_body().into_reader().read(&mut [0]).is_err());
            });
        }
        for _ in 0..STREAMS {
            ready.recv_timeout(bound).unwrap();
        }
        let request = Request::post(format!("{address}/cancel")).body(()).unwrap();
        assert!(
            HttpClient::new()
                .send(request, timeout)
                .unwrap()
                .status()
                .is_success()
        );
        events.cancel();
    });
    server.join().unwrap();
}

fn request_line(socket: &std::net::TcpStream) -> String {
    let mut request = BufReader::new(socket);
    let mut first = String::new();
    assert_ne!(request.read_line(&mut first).unwrap(), 0);
    loop {
        let mut line = String::new();
        assert_ne!(request.read_line(&mut line).unwrap(), 0);
        if line == "\r\n" {
            return first;
        }
    }
}

#[test]
fn keepalives_prevent_the_stream_stall_timeout() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint = format!(
        "http://{}/v1/batches/test/events",
        listener.local_addr().unwrap()
    );
    let server = thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        let _request = request_line(&socket);
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nConnection: close\r\n\r\n").unwrap();
        for _ in 0..10 {
            thread::sleep(Duration::from_millis(100));
            socket.write_all(b"\n").unwrap();
        }
        socket
            .write_all(b"{\"type\":\"batch\",\"state\":\"done\"}\n")
            .unwrap();
    });
    let request = Request::get(endpoint).body(()).unwrap();
    let response = HttpClient::new()
        .send(
            request,
            HttpTimeout {
                connect: None,
                total: None,
                stall: Some(Duration::from_millis(600)),
            },
        )
        .unwrap();
    let mut stream = BatchEventReader::new(BufReader::new(response.into_body().into_reader()));
    assert!(matches!(
        stream.read().unwrap(),
        Some(BatchStreamEvent::Batch(_))
    ));
    assert!(stream.read().unwrap().is_none());
    server.join().unwrap();
}
