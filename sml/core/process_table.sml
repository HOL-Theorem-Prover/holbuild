structure HolbuildProcessTable =
struct

(* The processes of this machine that matter to the owner of a worker: a
   process's group, its resident size, its CPU time, and a start key that
   tells a reused process id apart. Linux is read from /proc and macOS from
   ps, the one interface macOS offers for another user's process. Every
   figure is a sample: a process can grow between two of them. *)

exception Error of string

type row = {pid : int, pgid : int, rss_kb : int, cpu_ms : int, start : string}

val proc_root = "/proc"
(* CPU times in /proc are in clock ticks; 100 a second is Linux's default. *)
val ticks_per_second = 100
val ps_command = "/bin/ps"

fun has_proc () = OS.FileSys.access (proc_root ^ "/self/stat", [])

fun read_file path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input
  end handle IO.Io _ => raise Error ("cannot read " ^ path)

fun words text = String.tokens Char.isSpace text

fun int_of context text =
  case Int.fromString text of
      SOME n => n
    | NONE => raise Error (context ^ ": not a number: " ^ text)

(* /proc/PID/stat. The command name sits in parentheses and may hold spaces,
   so fields are counted from the state after the last ") ". *)
fun linux_row pid =
  let
    val text = read_file (proc_root ^ "/" ^ Int.toString pid ^ "/stat")
    (* The second part of what position returns begins with the ") " itself. *)
    val (_, after) = Substring.position ") " (Substring.full text)
    val fields = words (Substring.string (Substring.triml 2 after))
    fun field name n =
      List.nth (fields, n) handle Subscript =>
        raise Error ("short " ^ name ^ " of process " ^ Int.toString pid)
    (* The first field is the state, which is field 3 of the file. *)
    val pgid = int_of "pgrp" (field "pgrp" 2)
    val utime = int_of "utime" (field "utime" 11)
    val stime = int_of "stime" (field "stime" 12)
    val start = field "starttime" 19
    val rss_pages = int_of "rss" (field "rss" 21)
    val cpu_ms = (utime + stime) * 1000 div ticks_per_second
  in
    {pid = pid, pgid = pgid, rss_kb = rss_pages * 4096 div 1024, cpu_ms = cpu_ms, start = start}
  end

fun linux_rows () =
  let
    val dir = OS.FileSys.openDir proc_root
    fun entries acc =
      case OS.FileSys.readDir dir of
          NONE => rev acc
        | SOME name => entries (name :: acc)
    val names = entries [] handle e => (OS.FileSys.closeDir dir; raise e)
    val _ = OS.FileSys.closeDir dir
    fun digits text = size text > 0 andalso List.all Char.isDigit (String.explode text)
    (* A process can exit between the listing and the read; it is then gone. *)
    fun row_of (name, acc) =
      (linux_row (int_of "pid" name) :: acc) handle Error _ => acc | OS.SysErr _ => acc
  in
    List.foldl row_of [] (List.filter digits names)
  end

(* ps prints CPU time as [[dd-]hh:]mm:ss.cc; the days, when present, come
   before the first colon with a hyphen. *)
fun parse_cputime context text =
  let
    val parts = String.fields (fn c => c = #":") text
    val count = length parts
    fun whole s = case Int.fromString s of SOME n => n | NONE => 0
    fun fraction s = case Real.fromString s of SOME r => r | NONE => 0.0
    fun days_of s =
      (* "1-00" is a day and hours; the hours are not minutes. *)
      let fun hyphen i =
            if i >= size s then NONE
            else if String.sub (s, i) = #"-" then SOME i
            else hyphen (i + 1)
      in case hyphen 0 of
           SOME i => whole (String.substring (s, 0, i)) * 24 * 60
         | NONE => 0
      end
    fun minutes_of [] = 0
      | minutes_of [last] = days_of last
      | minutes_of (hours :: rest) = whole hours * 60 + minutes_of rest
    val minutes = minutes_of (List.take (parts, count - 1))
    val seconds = fraction (List.last parts)
  in
    if count < 2 then raise Error (context ^ ": not a CPU time: " ^ text)
    else minutes * 60000 + Real.round (seconds * 1000.0)
  end

(* The five words of lstart (Sat Dec 13 08:21:07 2026) are the start key. *)
fun macos_row line =
  case words line of
      [pid, pgid, rss, cputime, month, day, clock, zone, year] =>
        SOME {pid = int_of "pid" pid, pgid = int_of "pgid" pgid, rss_kb = int_of "rss" rss,
              cpu_ms = parse_cputime "cputime" cputime,
              start = String.concatWith " " [month, day, clock, zone, year]}
    | _ => NONE

fun macos_rows () =
  let
    val process = Unix.execute (ps_command, ["-axo", "pid=,pgid=,rss=,cputime=,lstart="])
    val input = Unix.textInstreamOf process
    val text = TextIO.inputAll input
    val _ = ignore (Unix.reap process) handle OS.SysErr _ => ()
  in
    List.mapPartial macos_row (String.fields (fn c => c = #"\n") text)
  end

(* Every process this account can see. Empty when neither source answers. *)
fun all () = (if has_proc () then linux_rows () else macos_rows ()) handle Error _ => []

fun find pid = List.find (fn {pid = p, ...} : row => p = pid) (all ())

fun group pgid = List.filter (fn {pgid = g, ...} : row => g = pgid) (all ())

(* The start key of a process, NONE when there is none; and whether the
   process that had START_KEY when it was recorded is still that process. *)
fun start_key pid = Option.map #start (find pid)

fun alive (pid, start_key) =
  case find pid of
      SOME {start, ...} => start = start_key
    | NONE => false

end
