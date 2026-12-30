val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

(* The line of a place is found whatever the size of the lines before it. *)
val directory = List.last (CommandLine.arguments ());
val points = OS.Path.concat (directory, "points");
val _ = (OS.FileSys.mkDir directory; OS.FileSys.mkDir points);
fun line size = "holbuild probe-point\tgoal=" ^ CharVector.tabulate (size, fn _ => #"x");
fun check (earlier, last) =
  let val out = TextIO.openOut (OS.Path.concat (points, "handles"))
  in
    app (fn text => TextIO.output (out, text ^ "\n")) (earlier @ [last]);
    TextIO.closeOut out;
    if HolbuildReplay.last_point directory = last then () else raise Fail "read another line"
  end;
val _ = app check
  [([], line 1), ([line 1], line 200000), ([line 1], line (65536 - size (line 0) - 1)),
   (List.tabulate (48, fn _ => line (1024 * 1024)), line 1)];
print "last-point-read\n";
