(* A stand-in for the HOL worker of holbuild mcp, run with poly:
     STANDIN_MODE=reply poly --script standin.sml
   What it does follows STANDIN_MODE (poly's --script keeps every argument):
     reply  print "ok" and exit 0
     spin3  compute for about three seconds, then reply
     loop   compute without allocating and without end
     ignore as loop, and it catches every exception, SIGINT's included
     grow   allocate without bound, catching every exception
     spawn  start "sleep 61.7" and then loop
     exit2  exit with status 2 at once
     serve  read request lines from the descriptor in HOLMCP_REQUEST_FD and
            answer each with "ok <line>"; a line "loop" makes it spin for
            ever, "exit" ends it with status 3
   holbuild mcp run must end each of them under its limits. *)
structure Standin =
struct
  fun reply text = (print (text ^ "\n"); TextIO.flushOut TextIO.stdOut)
  fun busy_until until =
    let fun spin () = if Time.< (Time.now (), until) then spin () else () in spin () end
  fun loop () = loop ()

  (* Requests arrive on an inherited descriptor the launcher named. *)
  fun requests_instream () =
    let
      val number =
        case OS.Process.getEnv "HOLMCP_REQUEST_FD" of
            SOME text => valOf (Int.fromString text)
          | NONE => raise Fail "HOLMCP_REQUEST_FD is not set"
      val fd = Posix.FileSys.wordToFD (SysWord.fromInt number)
      val reader = Posix.IO.mkTextReader {fd = fd, name = "request", initBlkMode = true}
    in
      TextIO.mkInstream (TextIO.StreamIO.mkInstream (reader, ""))
    end

  (* Replies go to the descriptor the launcher named, not to standard output. *)
  fun replies_outstream () =
    let
      val number =
        case OS.Process.getEnv "HOLMCP_REPLY_FD" of
            SOME text => valOf (Int.fromString text)
          | NONE => raise Fail "HOLMCP_REPLY_FD is not set"
      val writer = Posix.IO.mkTextWriter
                     {fd = Posix.FileSys.wordToFD (SysWord.fromInt number),
                      name = "reply", appendMode = false, chunkSize = 0,
                      initBlkMode = true}
    in
      TextIO.mkOutstream (TextIO.StreamIO.mkOutstream (writer, IO.BLOCK_BUF))
    end

  fun serve () =
    let
      val stream = requests_instream ()
      val out = replies_outstream ()
      fun answer text = (TextIO.output (out, text ^ "\n"); TextIO.flushOut out)
      fun loop () =
        case TextIO.inputLine stream of
            NONE => answer "end"
          | SOME line =>
              let val text = String.substring (line, 0, size line - 1) in
                case text of
                    "loop" => loop ()
                  | "exit" => Posix.Process.exit (Word8.fromInt 3)
                  | _ => (answer ("ok " ^ text); loop ())
              end
    in loop () end

  fun main () =
    case OS.Process.getEnv "STANDIN_MODE" of
        SOME "reply" => reply "ok"
      | SOME "spin3" => (busy_until (Time.+ (Time.now (), Time.fromReal 3.0)); reply "ok")
      | SOME "loop" => loop ()
      | SOME "ignore" =>
          (* ends neither on the signal nor on the interrupt it raises *)
          (ignore (Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE (fn _ => ())));
           let fun stubborn () = loop () handle _ => stubborn () in stubborn () end)
      | SOME "grow" =>
          let fun grow acc = (grow (acc @ acc) handle _ => grow [1]) in grow [1] end
      | SOME "spawn" => (ignore (OS.Process.system "sleep 61.7 >/dev/null 2>&1 &"); loop ())
      | SOME "exit2" => OS.Process.exit OS.Process.failure
      | SOME "serve" => serve ()
      | _ =>
          (reply "stand-in: modes are reply, spin3, loop, ignore, grow, spawn, exit2 and serve";
           OS.Process.exit OS.Process.failure)
val _ = main ()
end
