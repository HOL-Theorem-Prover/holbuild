use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use holbuild_core::http_types::Request;
use holbuild_core::{CacheNode, CacheRing, CurlConfig, HttpClient, HttpTimeout, read_http_text};

struct Server {
    url: String,
    listener: TcpListener,
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        Self { url, listener }
    }

    fn listen(&self) -> TcpStream {
        let deadline = Instant::now() + Duration::from_secs(8);
        let mut socket = loop {
            match self.listener.accept() {
                Ok((socket, _)) => break socket,
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    assert!(
                        Instant::now() < deadline,
                        "no connection to the HTTP fixture"
                    );
                    thread::sleep(Duration::from_millis(5));
                }
                Err(error) => panic!("could not accept HTTP connection: {error}"),
            }
        };
        socket
            .set_read_timeout(Some(Duration::from_secs(8)))
            .unwrap();
        assert!(read_request(&mut socket));
        socket
    }

    fn get(&self, http: &HttpClient) -> holbuild_core::HttpBody {
        let request = Request::get(&self.url).body(()).unwrap();
        http.send(
            request,
            HttpTimeout {
                connect: None,
                total: Some(Duration::from_secs(5)),
                stall: None,
            },
        )
        .unwrap()
        .into_body()
    }
}

fn read_request(socket: &mut TcpStream) -> bool {
    let mut reader = BufReader::new(socket);
    let mut line = String::new();
    loop {
        line.clear();
        if reader.read_line(&mut line).unwrap() == 0 {
            return false;
        }
        if line == "\r\n" {
            return true;
        }
    }
}

#[test]
fn cancellation_shuts_down_a_live_stream_and_drops_the_connection() {
    let server = Server::new();
    let client = HttpClient::new();
    let cancellation = client.clone();
    let (ready, reading) = mpsc::channel();
    thread::scope(|scope| {
        let server = &server;
        let peer = scope.spawn(|| {
            let mut socket = server.listen();
            socket
                .set_read_timeout(Some(Duration::from_secs(8)))
                .unwrap();
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\na")
                .unwrap();
            let mut data = [0];
            assert_eq!(socket.read(&mut data).unwrap(), 0);
        });
        let reader = scope.spawn(move || {
            let mut response = server.get(&client).into_reader();
            let mut byte = [0];
            response.read_exact(&mut byte).unwrap();
            assert_eq!(byte, [b'a']);
            ready.send(()).unwrap();
            assert!(response.read_exact(&mut byte).is_err());
        });
        reading.recv_timeout(Duration::from_secs(6)).unwrap();
        cancellation.cancel();
        reader.join().unwrap();
        peer.join().unwrap();
    });
}

#[test]
fn head_accepts_negative_content_length_and_closes_its_connection() {
    let server = Server::new();
    thread::scope(|scope| {
        scope.spawn(|| {
            let mut socket = server.listen();
            socket
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: ")
                .unwrap();
            socket.write_all(b"-1\r\n\r\n").unwrap();
            assert_eq!(socket.read(&mut [0]).unwrap(), 0);
            let mut get = server.listen();
            get.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                .unwrap();
        });
        let client = HttpClient::new();
        let request = Request::head(&server.url).body(()).unwrap();
        let response = client.send(request, HttpTimeout::default()).unwrap();
        assert_eq!(response.status(), 200);
        assert_eq!(
            read_http_text(response.into_body().into_reader(), 1).unwrap(),
            ""
        );
        assert_eq!(
            read_http_text(server.get(&client).into_reader(), 2).unwrap(),
            "ok"
        );
    });
}

#[test]
fn curl_config_keeps_basic_and_header_credentials_and_names_unsupported_options() {
    for input in [
        "user = name:secret\n",
        "user: name:secret",
        "  user name:secret  \n",
        "user : = \"name:secret\"",
        "--user name:secret",
        "# ignored\n\nuser = name:secret",
    ] {
        let config: CurlConfig = input.parse().unwrap();
        let mut headers = holbuild_core::http_types::HeaderMap::new();
        config.apply(&mut headers, None).unwrap();
        assert_eq!(headers["authorization"], "Basic bmFtZTpzZWNyZXQ=");
    }
    for (input, message) in [
        ("--user = name:secret", "unsupported separator after --user"),
        (r#"proxy ""#, "unsupported option proxy"),
        (
            "user = name:secret\nproxy = http://proxy\n",
            "unsupported option proxy",
        ),
    ] {
        assert!(
            matches!(input.parse::<CurlConfig>(), Err(error) if error.to_string().contains(message))
        );
    }
    let bearer: CurlConfig = "header = \"Authorization: Bearer fixture-token\""
        .parse()
        .unwrap();
    let mut headers = holbuild_core::http_types::HeaderMap::new();
    bearer.apply(&mut headers, Some("ignored:ignored")).unwrap();
    assert_eq!(headers["authorization"], "Bearer fixture-token");
}

#[test]
fn discovery_rejects_unconfigured_credentials_and_missing_permanent_members() {
    let defaults =
        CacheNode::parse_list("https://ci:password@a.example https://ci:password@b.example")
            .unwrap();
    let extra = CacheNode::parse_list("https://localhost:4403,https://localhost:4404,https://localhost:4405,https://localhost:4406,https://g.invalid").unwrap();
    let ring = CacheRing::new(defaults, Vec::new());
    let prefix = "holbuild-cache-members-v1\nhttps://a.example\nhttps://b.example\n";
    let good = format!(
        "{prefix}https://localhost:4403\nhttps://localhost:4404\nhttps://localhost:4405\nhttps://localhost:4406\nhttps://g.invalid\n"
    );
    assert_eq!(ring.discover(&extra, true, &good).unwrap().len(), 6);
    for text in [
        format!("{good}https://attacker.example\n"),
        format!("{good}https://new:credentials@a.example\n"),
        "holbuild-cache-members-v1\nhttps://a.example\n".to_owned(),
    ] {
        assert!(ring.discover(&extra, true, &text).is_err());
    }
    let unsafe_extra = CacheNode::parse_list("http://localhost:4403").unwrap();
    assert!(ring.discover(&unsafe_extra, true, prefix).is_err());
}

#[test]
fn restores_multiframe_and_unsized_zstd_blobs() {
    use holbuild_core::{CacheClient, sha256_hex};

    let server = Server::new();
    let destination = tempfile::tempdir().unwrap();
    let ring = CacheRing::new(CacheNode::parse_list(&server.url).unwrap(), Vec::new());
    let cache = CacheClient::new(ring, None, None);
    let sized = zstd::bulk::compress(b"two ", 1).unwrap();
    let streamed = zstd::stream::encode_all(b"frames".as_slice(), 1).unwrap();
    let body = [sized, streamed].concat();
    let hash = sha256_hex("two frames");
    thread::scope(|scope| {
        scope.spawn(|| {
            let mut socket = server.listen();
            write!(
                socket,
                "HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nContent-Length: {}\r\n\r\n",
                body.len()
            )
            .unwrap();
            socket.write_all(&body).unwrap();
        });
        let path = destination.path().join("blob");
        assert!(cache.fetch_blob(&hash, None, &path).unwrap());
        assert_eq!(std::fs::read(path).unwrap(), b"two frames");
    });
}

#[test]
fn a_progressing_response_outlives_the_stall_window() {
    let server = Server::new();
    thread::scope(|scope| {
        scope.spawn(|| {
            let mut socket = server.listen();
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n")
                .unwrap();
            for byte in b"data" {
                thread::sleep(Duration::from_millis(100));
                socket.write_all(&[*byte]).unwrap();
            }
        });
        let request = Request::get(&server.url).body(()).unwrap();
        let reply = HttpClient::new()
            .send(
                request,
                HttpTimeout {
                    connect: None,
                    stall: Some(Duration::from_millis(300)),
                    total: Some(Duration::from_secs(5)),
                },
            )
            .unwrap();
        assert_eq!(
            read_http_text(reply.into_body().into_reader(), 4).unwrap(),
            "data"
        );
    });
}

#[test]
fn the_connection_is_reused_before_expiry_and_closed_at_client_exit() {
    let server = Server::new();
    let client = HttpClient::new();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let mut first = server.listen();
            respond(&mut first);
            assert!(read_request(&mut first));
            respond(&mut first);
            let mut second = server.listen();
            assert_eq!(first.read(&mut [0]).unwrap(), 0);
            respond(&mut second);
            assert_eq!(second.read(&mut [0]).unwrap(), 0);
        });
        expect_response(server.get(&client));
        expect_response(server.get(&client));
        thread::sleep(Duration::from_millis(3600));
        expect_response(server.get(&client));
        drop(client);
        peer.join().unwrap();
    });
}

#[test]
fn the_pool_holds_at_most_sixty_four_idle_connections() {
    let servers: Vec<_> = (0..66).map(|_| Server::new()).collect();
    let client = HttpClient::new();
    thread::scope(|scope| {
        let (send, receive) = mpsc::channel();
        for server in &servers {
            let send = send.clone();
            scope.spawn(move || {
                let mut socket = server.listen();
                respond(&mut socket);
                send.send(socket).unwrap();
            });
            expect_response(server.get(&client));
        }
        let mut sockets: Vec<_> = receive.try_iter().collect();
        while sockets.len() < servers.len() {
            sockets.push(receive.recv_timeout(Duration::from_secs(8)).unwrap());
        }
        let mut open = 0;
        for socket in &sockets {
            socket.set_nonblocking(true).unwrap();
            match socket.peek(&mut [0]) {
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => open += 1,
                Ok(0) => (),
                other => panic!("unexpected idle connection result: {other:?}"),
            }
        }
        assert!((1..=64).contains(&open), "idle connections: {open}");
        drop(client);
        for mut socket in sockets {
            socket.set_nonblocking(false).unwrap();
            assert_eq!(socket.read(&mut [0]).unwrap(), 0);
        }
    });
}

fn respond(socket: &mut TcpStream) {
    socket
        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nok\n")
        .unwrap();
}

fn expect_response(body: holbuild_core::HttpBody) {
    assert_eq!(read_http_text(body.into_reader(), 3).unwrap(), "ok\n");
}
