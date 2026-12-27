structure ScriptNames =
struct
  fun map _ (_ : string) = ()
  nonfix ^
  fun ^ (_ : int, _ : int) = ()
  structure Theory =
  struct
    open Theory
    val delta_hook = ()
    fun parents (_ : string) = raise Fail "script's Theory.parents"
    fun hash (_ : string) = raise Fail "script's Theory.hash"
  end
  structure TextIO = struct end
  structure Time = struct end
  structure OS = struct end
  structure List = struct end
end
open ScriptNames;
