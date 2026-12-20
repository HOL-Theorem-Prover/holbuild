#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
ring_server_pids=()
cleanup() {
  cleanup_pids TERM "${server_pid:-}" "${tls_server_pid:-}" ${ring_server_pids[@]+"${ring_server_pids[@]}"}
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

read_server_port() {
  local port_file=$1 description=$2
  for _ in {1..100}; do
    [[ -s "$port_file" ]] && break
    sleep 0.01
  done
  [[ -s "$port_file" ]] || {
    echo "$description did not start" >&2
    return 1
  }
  cat "$port_file"
}

# HTTP/1.1 keeps connections open for reuse. The slow, trickle and gated routes exercise stalled and active transfers.
cat > "$tmpdir/server.py" <<'PY'
import base64
import http.server
import pathlib
import sys
import threading
import time

credentials = "Basic " + base64.b64encode(b"name:secret").decode()
stored = {}
connections = 0
connections_lock = threading.Lock()
test_dir = pathlib.Path(sys.argv[2])

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        global connections
        with connections_lock:
            connections += 1
        super().setup()

    def reply(self, status, body):
        try:
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client gave up, as the timeout test does

    def do_GET(self):
        if self.headers.get("Authorization") != credentials:
            self.reply(401, b"")
        elif self.path == "/slow":
            time.sleep(3)
            self.reply(200, b"ok\n")
        elif self.path == "/trickle":
            chunk = b"x" * 4096
            chunks = 32
            try:
                self.send_response(200)
                self.send_header("Content-Length", str(len(chunk) * chunks))
                self.end_headers()
                for _ in range(chunks):
                    time.sleep(0.1)
                    self.wfile.write(chunk)
            except (BrokenPipeError, ConnectionResetError):
                pass
        elif self.path == "/gated" or self.path.startswith("/gated/"):
            deadline = time.monotonic() + 15
            release = test_dir / "gate-release"
            request = self.path.removeprefix("/gated").replace("/", "-")
            (test_dir / f"gate-event{request}").write_text("arrived\n")
            while not release.exists():
                if time.monotonic() >= deadline:
                    self.reply(504, b"GC did not release the transfer\n")
                    return
                time.sleep(0.01)
            self.reply(200, b"ok\n")
        elif self.path == "/missing":
            self.reply(404, b"not found\n")
        elif self.path == "/error":
            self.reply(500, b"server error\n")
        elif self.path == "/connections":
            with connections_lock:
                count = connections
            self.reply(200, str(count).encode())
        elif self.path.startswith("/store/"):
            if self.path in stored:
                self.reply(200, stored[self.path])
            else:
                self.reply(404, b"")
        else:
            self.reply(200, b"ok\n")

    def do_HEAD(self):
        self.send_response(200)
        # What bazel-remote answers for a blob only in its S3 backend.
        self.send_header("Content-Length", "-1")
        self.end_headers()

    def do_PUT(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.headers.get("Authorization") != credentials:
            self.reply(401, b"")
        elif self.headers.get("X-Test") != "yes":
            self.reply(400, b"")
        else:
            stored[self.path] = body
            self.reply(201, b"")

    def log_message(self, *args):
        pass

class Server(http.server.ThreadingHTTPServer):
    request_queue_size = 1024

server = Server(("127.0.0.1", 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_address[1]))
server.serve_forever()
PY
# The number of TCP sockets a process holds.
cat > "$tmpdir/tcp-sockets.py" <<'PY'
import os
import sys

inodes = set()
for table in ("/proc/net/tcp", "/proc/net/tcp6"):
    if os.path.exists(table):
        with open(table) as lines:
            next(lines)
            inodes.update(line.split()[9] for line in lines)
fd_dir = f"/proc/{sys.argv[1]}/fd"
links = []
for fd in os.listdir(fd_dir):
    try:
        links.append(os.readlink(os.path.join(fd_dir, fd)))
    except FileNotFoundError:
        pass  # closed since listed: the idle pump closes connections at any time
print(sum(link.startswith("socket:[") and link[8:-1] in inodes for link in links))
PY
python3 "$tmpdir/server.py" "$tmpdir/port" "$tmpdir" &
server_pid=$!
port=$(read_server_port "$tmpdir/port" "test HTTP server")
HTTP_TEST_URL="http://127.0.0.1:$port"
export HTTP_TEST_URL HTTP_TEST_DIR=$tmpdir

# Eight more servers, as the nodes of a cache ring.
HTTP_TEST_RING_URLS=
for node in {1..8}; do
  python3 "$tmpdir/server.py" "$tmpdir/ring-port-$node" "$tmpdir" &
  ring_server_pids+=($!)
done
for node in {1..8}; do
  port=$(read_server_port "$tmpdir/ring-port-$node" "ring test HTTP server $node")
  HTTP_TEST_RING_URLS+=" http://127.0.0.1:$port"
done
export HTTP_TEST_RING_URLS

# An HTTPS server with a self-signed certificate, which writes how many
# connections it has accepted to tls-accepted.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 \
  -addext subjectAltName=IP:127.0.0.1 -keyout "$tmpdir/key.pem" -out "$tmpdir/cert.pem" 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=unrelated-ca \
  -keyout "$tmpdir/unrelated-key.pem" -out "$tmpdir/unrelated-cert.pem" 2>/dev/null
mkdir "$tmpdir/certs" "$tmpdir/empty-certs"
cert_hash=$(openssl x509 -in "$tmpdir/cert.pem" -noout -subject_hash)
ln -s ../cert.pem "$tmpdir/certs/$cert_hash.0"
cat > "$tmpdir/tls-server.py" <<'PY'
import http.server
import pathlib
import ssl
import sys

directory = pathlib.Path(sys.argv[2])
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(directory / "cert.pem", directory / "key.pem")
accepted = 0

class Server(http.server.ThreadingHTTPServer):
    def get_request(self):
        global accepted
        sock, address = super().get_request()
        accepted += 1
        (directory / "tls-accepted").write_text(str(accepted))
        # The handshake runs in the request's thread, so a failed one blocks nothing.
        return context.wrap_socket(sock, server_side=True, do_handshake_on_connect=False), address

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "3")
        self.end_headers()
        self.wfile.write(b"ok\n")

    def log_message(self, *args):
        pass

    def handle_one_request(self):
        try:
            super().handle_one_request()
        except (ssl.SSLError, OSError):
            self.close_connection = True

server = Server(("127.0.0.1", 0), Handler)
(directory / "tls-port").write_text(str(server.server_address[1]))
server.serve_forever()
PY
python3 "$tmpdir/tls-server.py" "$tmpdir/tls-port" "$tmpdir" &
tls_server_pid=$!
port=$(read_server_port "$tmpdir/tls-port" "test HTTPS server")
HTTPS_TEST_URL="https://127.0.0.1:$port"
export HTTPS_TEST_URL

cat > "$tmpdir/http-test.sml" <<'SML'
open Thread;
use "sml/spawn.sml";
use "sml/core/offline.sml";
use "sml/core/cache_request_stats.sml";
use "sml/core/http.sml";

fun fail message = (TextIO.output (TextIO.stdErr, message ^ "\n");
                    OS.Process.exit OS.Process.failure)
fun assert message condition = if condition then () else fail message

val url = valOf (OS.Process.getEnv "HTTP_TEST_URL")
val dir = valOf (OS.Process.getEnv "HTTP_TEST_DIR")
val () = HolbuildHttp.setup {user = SOME "name:secret"}

fun read_file path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input end

fun wait_for what condition deadline =
  if condition () then ()
  else if Time.> (Time.now (), deadline) then fail ("timed out waiting for " ^ what)
  else (OS.Process.sleep (Time.fromMilliseconds 10); wait_for what condition deadline)
fun in_10s () = Time.+ (Time.now (), Time.fromSeconds 10)

fun get {url, dst, timeout} =
  HolbuildHttp.get_with_headers NONE {url = url, dst = dst, timeout = timeout, headers = []}
val fast = get {url = url ^ "/fast", dst = dir ^ "/fast.out", timeout = 30}
val _ = assert "GET sends the credentials and returns the HTTP status" (fast = HolbuildHttp.Response 200)
val () = if OS.Process.getEnv "HOLBUILD_TEST_HTTP_EXIT_CHECK" = SOME "1"
         then OS.Process.exit OS.Process.success else ();
val _ = assert "GET writes the response body" (read_file (dir ^ "/fast.out") = "ok\n")

(* One thread, so the PUT and the GET reuse the kept-alive handle. *)
val body = dir ^ "/body"
val _ = let val output = TextIO.openOut body in TextIO.output (output, "uploaded\n"); TextIO.closeOut output end
val put = HolbuildHttp.put NONE {url = url ^ "/store/single", src = body, headers = ["X-Test: yes"], timeout = 30}
val _ = assert "PUT sends the body and headers" (put = HolbuildHttp.Response 201)
val stored = get {url = url ^ "/store/single", dst = dir ^ "/stored.out", timeout = 30}
val _ = assert "a GET after a PUT on the same handle" (stored = HolbuildHttp.Response 200)
val _ = assert "the GET returns the uploaded body" (read_file (dir ^ "/stored.out") = "uploaded\n")

val refused = get {url = "http://127.0.0.1:1/", dst = dir ^ "/refused.out", timeout = 30}
val _ = assert "a refused connection is a transport failure with libcurl's message"
               (case refused of
                    HolbuildHttp.Failed message => String.isSubstring "127.0.0.1 port 1" message
                  | _ => false)

(* An error status is a response, not a transport failure; the remote cache
   reads a 404 as a miss whatever body it wrote. *)
val _ = assert "a 404 is a response"
               (get {url = url ^ "/missing", dst = dir ^ "/missing.out", timeout = 30}
                = HolbuildHttp.Response 404)
val _ = assert "a 500 is a response"
               (get {url = url ^ "/error", dst = dir ^ "/error.out", timeout = 30}
                = HolbuildHttp.Response 500)

(* A timeout fails the transfer when it fires, and the handle still works. *)
val start = Time.now ()
val timed_out = get {url = url ^ "/slow", dst = dir ^ "/timeout.out", timeout = 1}
val elapsed = Time.- (Time.now (), start)
val _ = assert "a timeout is a transport failure"
               (case timed_out of HolbuildHttp.Failed _ => true | _ => false)
val _ = assert ("the 1 s timeout took " ^ Time.toString elapsed ^ " s")
               (Time.< (elapsed, Time.fromMilliseconds 2000))
val _ = assert "the handle works after a timeout"
               (get {url = url ^ "/fast", dst = dir ^ "/after-timeout.out", timeout = 30}
                = HolbuildHttp.Response 200)

(* The timeout bounds a stall, not the transfer: a body that keeps arriving
   for longer than it completes. *)
val _ = assert "a transfer that keeps moving outlasts the timeout"
               (get {url = url ^ "/trickle", dst = dir ^ "/trickle.out", timeout = 2}
                = HolbuildHttp.Response 200)

(* Concurrent requests share the pool without mixing up transfers: each of
   16 threads uploads 25 bodies and reads each back, reusing pooled
   connections, so the server accepts at most one connection per thread. *)
fun write_file path text =
  let val output = TextIO.openOut path in TextIO.output (output, text); TextIO.closeOut output end
val results_mutex = Mutex.mutex ()
val failures = ref [] : string list ref
val finished = ref 0
fun record f = (Mutex.lock results_mutex; f (); Mutex.unlock results_mutex)
fun describe_result (HolbuildHttp.Response status) = "HTTP " ^ Int.toString status
  | describe_result (HolbuildHttp.Failed message) = message
fun client thread =
  let
    fun request i =
      let
        val name = Int.toString thread ^ "-" ^ Int.toString i
        val src = dir ^ "/put-" ^ name
        val dst = dir ^ "/get-" ^ name
        val _ = write_file src ("body " ^ name ^ "\n")
        val put = HolbuildHttp.put NONE {url = url ^ "/store/" ^ name, src = src,
                                    headers = ["X-Test: yes"], timeout = 30}
        val get = get {url = url ^ "/store/" ^ name, dst = dst, timeout = 30}
      in
        if put = HolbuildHttp.Response 201 andalso get = HolbuildHttp.Response 200
           andalso read_file dst = "body " ^ name ^ "\n"
        then ()
        else record (fn () =>
          failures := (name ^ " PUT " ^ describe_result put ^ ", GET " ^ describe_result get) :: !failures)
      end
  in
    List.app request (List.tabulate (25, fn i => i))
    handle e => record (fn () => failures := (Int.toString thread ^ ": " ^ General.exnMessage e) :: !failures);
    record (fn () => finished := !finished + 1)
  end
fun burst () =
  (finished := 0;
   List.app (fn thread => ignore (Thread.fork (fn () => client thread, []))) (List.tabulate (16, fn i => i));
   wait_for "the concurrent requests" (fn () => !finished = 16) (Time.+ (Time.now (), Time.fromSeconds 60));
   assert ("concurrent requests failed: " ^ String.concatWith ", " (!failures)) (null (!failures)))
fun accepted_at server =
  (assert "GET /connections"
          (get {url = server ^ "/connections", dst = dir ^ "/connections.out", timeout = 30}
           = HolbuildHttp.Response 200);
   valOf (Int.fromString (read_file (dir ^ "/connections.out"))))
fun accepted () = accepted_at url

val accepted_before = accepted ()
val _ = assert "a HEAD answered with Content-Length -1 returns its status"
               (HolbuildHttp.head {url = url ^ "/negative-length", headers = [], timeout = 30} = HolbuildHttp.Response 200)
val _ = assert "a GET after it on the same handle reads its body by its length"
               (get {url = url ^ "/fast", dst = dir ^ "/after-head.out", timeout = 30}
                = HolbuildHttp.Response 200
                andalso read_file (dir ^ "/after-head.out") = "ok\n")
val _ = assert "the HEAD and the GET kept the connection" (accepted () = accepted_before)

(* Requests from one thread, one pooled handle, to each of 8 servers in
   turn, 3 times over, as a walk over a cache ring: the handle keeps a
   connection to every server, more than libcurl's default of 4. *)
val ring = String.tokens Char.isSpace (valOf (OS.Process.getEnv "HTTP_TEST_RING_URLS"))
fun ring_accepted () = List.foldl (fn (server, total) => total + accepted_at server) 0 ring
val ring_accepted_before = ring_accepted ()
val _ =
  List.app (fn _ =>
    List.app (fn server =>
      assert "a GET to a ring server"
             (get {url = server ^ "/fast", dst = dir ^ "/ring.out", timeout = 30}
              = HolbuildHttp.Response 200))
      ring)
    [1, 2, 3]
val ring_opened = ring_accepted () - ring_accepted_before
val _ = assert ("24 requests over 8 servers opened " ^ Int.toString ring_opened ^ " connections, not 0")
               (ring_opened = 0)

val accepted_before = accepted ()
val _ = burst ()
val opened = accepted () - accepted_before
val _ = assert ("the burst opened " ^ Int.toString opened ^ " connections for 16 threads")
               (opened <= 16)

(* The pooled connections stay open for the next requests, and a child
   must not inherit them. *)
fun socket_count request =
  let val result = HolbuildSpawn.run request
  in
    case (HolbuildSpawn.succeeded result, Int.fromString (#output result)) of
        (true, SOME count) => count
      | _ => fail ("tcp-sockets.py failed: " ^ #output result)
  end
val self = Int.toString (SysWord.toInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())))
val has_proc = OS.FileSys.access ("/proc/self/fd", [])
fun sockets () =
  socket_count {program = "python3", args = [dir ^ "/tcp-sockets.py", self],
                stderr = HolbuildSpawn.Inherit}

(* HOLBUILD_TEST_HTTP_IDLE_MS, set for this script, closes a connection
   unused for 3 s.  A request soon after the last reuses its connection;
   the pool empties without another request, and one after the timeout
   opens a new connection. *)
val accepted_after_burst = accepted ()
val _ = assert "a request soon after the last reuses its connection"
               (accepted () = accepted_after_burst)
val _ =
  if has_proc then
    (assert "the burst's connections are pooled" (sockets () > 0);
     assert "a spawned child inherits no connection"
            (socket_count {program = "sh", args = ["-c", "python3 \"$0\" $$", dir ^ "/tcp-sockets.py"],
                           stderr = HolbuildSpawn.Inherit} = 0);
     wait_for "the idle connections to be closed" (fn () => sockets () = 0) (in_10s ()))
  else OS.Process.sleep (Time.fromSeconds 5)
val _ = assert "a request after the idle timeout opens a new connection"
               (accepted () = accepted_after_burst + 1)
val _ =
  if has_proc then
    (assert "its connection is pooled" (sockets () = 1);
     wait_for "that connection to be closed" (fn () => sockets () = 0) (in_10s ()))
  else ()

(* 200 threads at once, each walking the ring twice, as a wide cache check:
   the process's descriptors stay well below 1024, past which Poly/ML's
   select() aborts the process.  Before the pool was bounded, each of the
   200 handles kept a socket to every server and its wakeup pipe. *)
fun open_fds () =
  let
    val fds = OS.FileSys.openDir "/proc/self/fd"
    fun count n = case OS.FileSys.readDir fds of NONE => n | SOME _ => count (n + 1)
  in
    count 0 before OS.FileSys.closeDir fds
  end
fun walker () =
  (List.app (fn _ =>
     List.app (fn server =>
       if HolbuildHttp.head {url = server ^ "/fast", headers = [], timeout = 30} = HolbuildHttp.Response 200 then ()
       else record (fn () => failures := server :: !failures))
       ring)
     [1, 2]
   handle e => record (fn () => failures := General.exnMessage e :: !failures);
   record (fn () => finished := !finished + 1))
val _ =
  if has_proc then
    let
      val _ = (finished := 0; failures := [])
      val _ = List.app (fn _ => ignore (Thread.fork (walker, []))) (List.tabulate (200, fn i => i))
      val deadline = Time.+ (Time.now (), Time.fromSeconds 60)
      fun sample peak =
        if !finished = 200 then Int.max (peak, open_fds ())
        else if Time.> (Time.now (), deadline) then fail "the ring walkers did not finish"
        else (OS.Process.sleep (Time.fromMilliseconds 10); sample (Int.max (peak, open_fds ())))
      val peak = sample 0
    in
      print ("200 ring walkers held at most " ^ Int.toString peak ^ " descriptors\n");
      assert ("ring walks failed: " ^ String.concatWith ", " (!failures)) (null (!failures));
      assert ("200 threads walking the ring held " ^ Int.toString peak ^ " descriptors") (peak < 512);
      wait_for "the ring connections to be closed" (fn () => sockets () = 0) (in_10s ())
    end
  else ()

(* The server can reply successfully only after GC releases the transfer. *)
val gated_result = ref NONE : HolbuildHttp.result option ref
val _ = Thread.fork (fn () =>
          gated_result := SOME
            (get {url = url ^ "/gated", dst = dir ^ "/gated.out", timeout = 30}
             handle e => HolbuildHttp.Failed (General.exnMessage e)), [])
val _ = wait_for "the gated request" (fn () => OS.FileSys.access (dir ^ "/gate-event", [])) (in_10s ())
val _ = PolyML.fullGC ()
val _ = assert "the gated transfer is still running during the GC" (not (isSome (!gated_result)))
val _ = write_file (dir ^ "/gate-release") ""
val _ = wait_for "the gated transfer" (fn () => isSome (!gated_result)) (in_10s ())
val reply = valOf (!gated_result)
val _ = assert ("the transfer failed while waiting for GC: " ^ describe_result reply)
               (reply = HolbuildHttp.Response 200 andalso read_file (dir ^ "/gated.out") = "ok\n")

val _ = OS.FileSys.remove (dir ^ "/gate-release")
val slots = List.tabulate (64, fn i => (Int.toString i, ref NONE))
fun start_blocked (id, result) =
  ignore (Thread.fork (fn () =>
    result := SOME (get {url = url ^ "/gated/" ^ id, dst = dir ^ "/slot-" ^ id, timeout = 30}
                    handle e => HolbuildHttp.Failed (General.exnMessage e)), []))
val _ = List.app start_blocked slots
val _ = wait_for "all HTTP slots to hold requests"
  (fn () => List.all (fn (id, _) => OS.FileSys.access (dir ^ "/gate-event-" ^ id, [])) slots)
  (in_10s ())
val admission_expired = ref NONE : bool option ref
val _ = Thread.fork (fn () =>
  let val deadline = Time.+ (Time.now (), Time.fromMilliseconds 50)
  in
    admission_expired := SOME
      ((HolbuildHttp.with_deadline (SOME deadline) (fn () =>
          ignore (HolbuildHttp.put NONE {url = url ^ "/store/deadline", src = body,
                                    headers = ["X-Test: yes"], timeout = 30})); false)
       handle HolbuildHttp.Error message => String.isSubstring "deadline elapsed" message)
  end, [])
val _ = wait_for "a deadline-bounded PUT to return while all slots are held"
          (fn () => isSome (!admission_expired)) (in_10s ())
val _ = assert "pool admission reports the deadline" (valOf (!admission_expired))
val _ = assert "a deadline leaves the other requests in their slots"
  ((ignore (HolbuildHttp.stream NONE HolbuildHttp.NoWait
     {url = url ^ "/fast", headers = [], body = NONE, connect_timeout = 1,
      max_time = SOME 1, on_data = fn _ => ()}); false)
   handle HolbuildHttp.PoolBusy => true)
exception PutCancelled
val cancelled = ref false
val put_cancelled = ref NONE : bool option ref
fun check_cancelled () = if !cancelled then raise PutCancelled else ()
val _ = Thread.fork (fn () =>
  put_cancelled := SOME
    ((ignore (HolbuildHttp.put (SOME check_cancelled)
        {url = url ^ "/store/cancelled", src = body, headers = ["X-Test: yes"], timeout = 30}); false)
     handle PutCancelled => true), [])
val _ = cancelled := true
val _ = write_file (dir ^ "/gate-release") ""
val _ = wait_for "the cancelled PUT to leave the pool" (fn () => isSome (!put_cancelled)) (in_10s ())
val _ = assert "a cancelled PUT stopped at admission" (valOf (!put_cancelled))
val _ = assert "the cancelled PUT never reached the cache"
  (get {url = url ^ "/store/cancelled", dst = dir ^ "/cancelled.out", timeout = 30} = HolbuildHttp.Response 404)
val _ = wait_for "the HTTP slots to drain"
  (fn () => List.all (fn (_, result) => isSome (!result)) slots) (in_10s ())
val _ = assert "all held requests complete after release"
  (List.all (fn (_, result) => !result = SOME (HolbuildHttp.Response 200)) slots)

val tls_url = valOf (OS.Process.getEnv "HTTPS_TEST_URL")
fun tls_accepted () = valOf (Int.fromString (read_file (dir ^ "/tls-accepted")))
fun tls_get () = get {url = tls_url ^ "/", dst = dir ^ "/tls.out", timeout = 30}
fun wait_for_empty_pool () =
  if has_proc then wait_for "the pooled connections to be closed" (fn () => sockets () = 0) (in_10s ())
  else OS.Process.sleep (Time.fromSeconds 5)
val libc = Foreign.getSymbol (Foreign.loadExecutable ())
val setenv =
  Foreign.buildCall3 (libc "setenv", (Foreign.cString, Foreign.cString, Foreign.cInt), Foreign.cInt)
val unsetenv = Foreign.buildCall1 (libc "unsetenv", Foreign.cString, Foreign.cInt)
val _ = wait_for_empty_pool ()
val _ = setenv ("HOLBUILD_TEST_HTTP_IDLE_MS", "0", 1)
val _ = setenv ("SSL_CERT_DIR", dir ^ "/missing-ca-dir", 1)
val _ = setenv ("SSL_CERT_FILE", dir ^ "/missing-ca-file", 1)
val _ = setenv ("CURL_CA_BUNDLE", dir ^ "/cert.pem", 1)
val _ = assert "CURL_CA_BUNDLE takes precedence for a trusted server" (tls_get () = HolbuildHttp.Response 200)
val _ = wait_for_empty_pool ()
val _ = unsetenv "CURL_CA_BUNDLE"
val _ = unsetenv "SSL_CERT_DIR"
val _ = unsetenv "SSL_CERT_FILE"
val _ = if has_proc then
          let
            fun verify_fresh message =
              let val before_connect = tls_accepted ()
              in
                assert message (tls_get () = HolbuildHttp.Response 200 andalso tls_accepted () = before_connect + 1);
                wait_for_empty_pool ()
              end
          in
            ignore (setenv ("SSL_CERT_DIR", dir ^ "/certs", 1));
            verify_fresh "SSL_CERT_DIR alone trusts the server on a fresh handle";
            ignore (setenv ("SSL_CERT_FILE", dir ^ "/unrelated-cert.pem", 1));
            verify_fresh "SSL_CERT_DIR can supply trust when SSL_CERT_FILE is also set";
            ignore (setenv ("SSL_CERT_DIR", dir ^ "/empty-certs", 1));
            ignore (setenv ("SSL_CERT_FILE", dir ^ "/cert.pem", 1));
            verify_fresh "SSL_CERT_FILE can supply trust when SSL_CERT_DIR is also set";
            ignore (unsetenv "SSL_CERT_DIR");
            ignore (unsetenv "SSL_CERT_FILE")
          end
        else ()

val curl_name = Option.getOpt (OS.Process.getEnv "HOLBUILD_TEST_LIBCURL",
  if List.exists (fn pair => pair = ("sysname", "Darwin")) (Posix.ProcEnv.uname ())
  then "/usr/lib/libcurl.4.dylib" else "libcurl.so.4")
val version_info = Foreign.buildCall1
  (Foreign.getSymbol (Foreign.loadLibrary curl_name) "curl_version_info", Foreign.cInt, Foreign.cPointer)
val clears_ca_directory = Foreign.Memory.get32 (version_info 0, 0w4) >= 0wx075700

(* Keep a connection made before the fallback alive across the untrusted requests. *)
val _ = setenv ("HOLBUILD_TEST_HTTP_IDLE_MS", "60000", 1)
val _ = setenv ("SSL_CERT_FILE", dir ^ "/cert.pem", 1)
val _ = assert "SSL_CERT_FILE trusts the server when CURL_CA_BUNDLE is absent"
  (tls_get () = HolbuildHttp.Response 200)
val trusted_accepted = tls_accepted ()
val _ = assert "the verified connection is reusable before the fallback"
  (tls_get () = HolbuildHttp.Response 200 andalso tls_accepted () = trusted_accepted)
val _ = unsetenv "SSL_CERT_FILE"

fun expect_untrusted () =
  assert "an untrusted certificate fails verification"
    (case tls_get () of HolbuildHttp.Failed _ => true | _ => false)
val _ = expect_untrusted ()
val accepted_after = tls_accepted ()
val _ = assert "the first untrusted request retries when the default CA directory was cleared"
  (accepted_after - trusted_accepted = (if clears_ca_directory then 2 else 1))
val _ = expect_untrusted ()
val _ = assert "a later untrusted request connects once" (tls_accepted () = accepted_after + 1)
val _ = if has_proc then assert "the verified connection is still pooled" (sockets () = 1) else ()
val _ = setenv ("SSL_CERT_FILE", dir ^ "/cert.pem", 1)
val _ = assert "a verified request after the fallback succeeds"
  (tls_get () = HolbuildHttp.Response 200)
val _ = assert "a changed CA-directory policy requires a new connection"
  (tls_accepted () = accepted_after + (if clears_ca_directory then 2 else 1))

val () = if has_proc then
  let
    val before_connect = tls_accepted ()
    val _ = unsetenv "SSL_CERT_FILE"
    val _ = setenv ("CURL_CA_BUNDLE", dir ^ "/unrelated-cert.pem", 1)
    val _ = setenv ("SSL_CERT_DIR", dir ^ "/certs", 1)
  in
    assert "CURL_CA_BUNDLE excludes trust from SSL_CERT_DIR on a fresh connection"
      (case tls_get () of
           HolbuildHttp.Failed message =>
             String.isSubstring "certificate" message andalso tls_accepted () = before_connect + 1
         | _ => false)
  end else ()

SML

printf 'user = "name:secret"\n' > "$tmpdir/user.curl"
run_unit() {
  local script=$1 log=$2
  shift 2
  (cd "$HOLBUILD_ROOT" && "$@" "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$script") > "$log" 2>&1 || {
    cat "$log" >&2
    return 1
  }
}
run_unit "$SCRIPT_DIR/curl-config.sml" "$tmpdir/curl-config.log"
run_unit "$SCRIPT_DIR/cache-client.sml" "$tmpdir/cache-client.log" \
  env HOLBUILD_REMOTE_CACHE_CURL_CONFIG="$tmpdir/user.curl" CURL_CA_BUNDLE="$tmpdir/unrelated-cert.pem"
run_unit "$tmpdir/http-test.sml" "$tmpdir/http-test.log" env HOLBUILD_TEST_HTTP_IDLE_MS=3000
# An idle connection must let the client process exit promptly.
run_unit "$tmpdir/http-test.sml" "$tmpdir/http-exit.log" \
  timeout 60 env HOLBUILD_TEST_HTTP_IDLE_MS=120000 HOLBUILD_TEST_HTTP_EXIT_CHECK=1
kill "$server_pid" "${ring_server_pids[@]}"
wait "$server_pid" "${ring_server_pids[@]}" 2>/dev/null || true
server_pid=
ring_server_pids=()

project=$tmpdir/project
write_simple_project "$project" remote-cache-libcurl-test
write_action_theorem "$project" A bool a_thm 'simp[]'
printf 'connect-timeout = 10\n' > "$tmpdir/connect-timeout.curl"

build_with_curl_command() {
  local name=$1
  local expected=$2
  shift 2
  local log
  start_remote_cache_server "$tmpdir/remote-$name" "$tmpdir/server-$name"
  for run in publish restore; do
    log=$tmpdir/$name-$run.log
    link_hol_toolchain_cache "$tmpdir/cache-$name-$run"
    rm -rf "$project/.holbuild"
    (cd "$project" && env -u HOLBUILD_REMOTE_CACHE_CURL_CONFIG "$@" HOLBUILD_CACHE="$tmpdir/cache-$name-$run" HOLBUILD_CACHE_TRACE=1 \
       "$HOLBUILD_BIN" --remote-cache "$remote_url" build ATheory) > "$log" 2>&1 || {
      cat "$log" >&2
      exit 1
    }
    require_grep "remote cache: using the curl command, since $expected" "$log"
    if [[ $(grep -c "using the curl command" "$log") -ne 1 ]]; then
      echo "expected one curl command note in $log" >&2
      cat "$log" >&2
      exit 1
    fi
  done
  require_grep "remote cache published:" "$tmpdir/$name-publish.log"
  require_grep "remote cache \(hydrated\|prefetched\):" "$tmpdir/$name-restore.log"
  kill "$server_pid"
  wait "$server_pid" 2>/dev/null || true
  server_pid=
}

build_with_curl_command unloadable "libcurl could not be loaded" \
  HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so
build_with_curl_command no-asynchdns "libcurl .* has no asynchronous DNS resolver" \
  HOLBUILD_TEST_LIBCURL_NO_ASYNCHDNS=1
build_with_curl_command other-config-option "curl config .*: unsupported option connect-timeout" \
  HOLBUILD_REMOTE_CACHE_CURL_CONFIG="$tmpdir/connect-timeout.curl"

# The cache requires the credentials named in .holconfig.toml.
mkdir -p "$tmpdir/no-curl"
cat > "$tmpdir/no-curl/curl" <<'SH'
#!/usr/bin/env bash
echo "unexpected curl command" >&2
exit 99
SH
chmod +x "$tmpdir/no-curl/curl"
start_remote_cache_server "$tmpdir/remote-auth" "$tmpdir/server-auth" "$tmpdir/control-auth"
printf 'Basic %s\n' "$(printf 'name:secret' | base64)" > "$tmpdir/control-auth/authorization"
cat > "$project/.holconfig.toml" <<TOML
[remote_cache]
url = "$remote_url"
curl_config = "$tmpdir/user.curl"
TOML
for run in publish restore; do
  log=$tmpdir/holconfig-$run.log
  link_hol_toolchain_cache "$tmpdir/cache-holconfig-$run"
  rm -rf "$project/.holbuild"
  (cd "$project" && env -u HOLBUILD_REMOTE_CACHE_URL -u HOLBUILD_REMOTE_CACHE_CURL_CONFIG \
     PATH="$tmpdir/no-curl:$PATH" HOLBUILD_CACHE="$tmpdir/cache-holconfig-$run" HOLBUILD_CACHE_TRACE=1 \
     "$HOLBUILD_BIN" build ATheory) > "$log" 2>&1 || {
    cat "$log" >&2
    exit 1
  }
  if grep -q 'using the curl command\|unexpected curl command' "$log"; then
    echo "expected libcurl requests in $log" >&2
    cat "$log" >&2
    exit 1
  fi
done
require_grep "remote cache published:" "$tmpdir/holconfig-publish.log"
require_grep "remote cache \(hydrated\|prefetched\):" "$tmpdir/holconfig-restore.log"
