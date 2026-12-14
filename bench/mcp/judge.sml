(* The judge of the MCP benchmark: run in a built copy of the project,
     holbuild run judge.sml
   One line per theorem of the theory BENCH_THEORY (default Gaps): name, oracle tags, statement with its types.
   A theorem counts as proved when its statement is the reference's and its
   only tag is DISK_THM (report.py compares against expected.tsv). *)
val theory = case OS.Process.getEnv "BENCH_THEORY" of SOME t => t | NONE => "Gaps";
val _ = load (theory ^ "Theory");
val _ = Globals.linewidth := 100000;
fun typed th = HOLFlags.with_bflags [(HOLFlags.show_types, true)] Parse.term_to_string (Thm.concl th);
fun line (name, th) =
  print ("JUDGE\t" ^ name ^ "\t" ^ String.concatWith "," (#1 (Tag.dest_tag (Thm.tag th))) ^ "\t" ^
         String.translate (fn #"\n" => " " | c => str c) (typed th) ^ "\n");
val _ = app line (DB.theorems theory @ DB.definitions theory);
