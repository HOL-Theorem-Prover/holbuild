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
   holbuild mcp run must end each of them under its limits. *)
structure Standin =
struct
  fun reply text = (print (text ^ "\n"); TextIO.flushOut TextIO.stdOut)
  fun busy_until until =
    let fun spin () = if Time.< (Time.now (), until) then spin () else () in spin () end
  fun loop () = loop ()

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
      | _ =>
          (reply "stand-in: modes are reply, spin3, loop, ignore, grow, spawn and exit2";
           OS.Process.exit OS.Process.failure)
val _ = main ()
end
