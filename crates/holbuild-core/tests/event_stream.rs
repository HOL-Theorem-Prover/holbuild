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
        let mut request = BufReader::new(&socket);
        loop {
            let mut line = String::new();
            assert_ne!(request.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
        }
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
