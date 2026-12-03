val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
use (root ^ "/sml/bounded_output.sml");
use (root ^ "/sml/holbuild_runtime.sml");

val full_gcs = ref 0;
structure PolyML =
struct
  open PolyML
  fun fullGC () = (PolyML.fullGC (); full_gcs := !full_gcs + 1)
end;

structure HolbuildRuntime =
struct
  open HolbuildRuntime
  fun deps_save_shares modules = not modules
  fun write_text path text =
    let
      val marker = OS.Path.file (OS.Path.base path)
      val prefix = "waiting-"
    in
      HolbuildRuntime.write_text path text;
      if String.isPrefix prefix marker then
        HolbuildRuntime.write_text ("arrived-" ^ String.extract (marker, size prefix, NONE)) ""
      else ()
    end
end;

use (root ^ "/sml/ahead_load_runtime.sml");

fun wait parent expected =
  (HolbuildAheadLoad.enter parent;
   HolbuildAheadLoad.wait {parent = parent, ui = "parent.ui", uo = "parent.uo"};
   if !full_gcs = expected then ()
   else raise Fail (parent ^ ": expected " ^ Int.toString expected ^
                    " full GCs, got " ^ Int.toString (!full_gcs)));

val _ =
  (List.app (fn file => HolbuildRuntime.write_text file "")
     ["stand-ins", "ready", "parent.ui", "parent.sml", "arrived-A"];
   HolbuildRuntime.write_text "parent.uo" "parent.sml\n";
   HolbuildAheadLoad.start "." false false;
   wait "A" 0;
   wait "B" 1;
   wait "C" 1;
   HolbuildAheadLoad.finish ();
   HolbuildAheadLoad.start "." true true;
   wait "D" 2;
   HolbuildAheadLoad.finish ();
   if OS.FileSys.access ("shared", []) then raise Fail "unexpected heap-share marker" else ());
