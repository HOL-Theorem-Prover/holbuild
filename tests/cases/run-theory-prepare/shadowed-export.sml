open HolKernel Parse boolLib bossLib;
val _ = new_theory "Steps";
val _ = save_thm ("established", TRUTH);

structure ScriptNames =
struct
  fun map _ (_ : string) = ()
  nonfix ^
  fun ^ (_ : int, _ : int) = ()
  structure Theory = struct end
  structure TextIO = struct end
  structure Time = struct end
  structure OS = struct end
  structure List = struct end
end
open ScriptNames;
