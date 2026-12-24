(* Every row of a load index is found by name, and no other name is. *)
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
structure Descriptor = HolbuildTheoryDescriptor
val [key, path] = String.tokens Char.isSpace (valOf (OS.Process.getEnv "LOAD_INDEX"));
val {modules, owners, ...} = Descriptor.read_load_index key path;
val table = Descriptor.read_load_table key path;
fun check what ok = if ok then () else raise Fail what;
fun fields row = String.fields (fn c => c = #"\001") (String.substring (row, 0, size row - 1));
fun module (name, row) =
  case Descriptor.module_load table name of
      SOME (stem, {tier, package, dir, file}) =>
        check name (fields row = ["L", stem, Int.toString tier, package, dir, file])
    | NONE => raise Fail name;
fun owner (name, row) =
  case Descriptor.owner_paths table name of
      SOME {script, dir} => check name (fields row = ["O", script, dir])
    | NONE => raise Fail name;
fun absent name =
  check ("found " ^ name)
    (not (isSome (Descriptor.module_load table name)) andalso not (isSome (Descriptor.owner_paths table name)));
val _ = check "rows" (length modules > 100 andalso length owners > 5);
val _ = List.app module modules;
val _ = List.app owner owners;
val _ = List.app (fn (name, _) => (absent (name ^ "\t"); absent (name ^ "~"))) (modules @ owners);
val _ = List.app absent ["", "\t", "~~~"];
