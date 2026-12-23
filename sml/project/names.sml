(* The names a user can give holbuild: commands, build targets, groups,
   theories and heaps.  Error suggestions and shell completion both take
   their candidates from here. *)
structure HolbuildNames : sig
  val command_names: string list
  val group_tokens: HolbuildProject.package -> string list
  val heap_kind_name: HolbuildPackageDefinition.heap_kind -> string
  val heap_names:
     string -> HolbuildPackageDefinition.heap list -> string list
  val is_theory_source: HolbuildSourceIndex.source -> bool
  val target_names: HolbuildSourceIndex.source list -> string list
  val theory_names: HolbuildSourceIndex.source list -> string list
end =
struct

val command_names =
  ["build", "plan", "run-theory", "run-script", "write-modules", "context", "repl", "run", "execution-plan", "check", "call", "buildhol", "heap", "executable",
   "clean", "export", "import", "gc", "cache", "action-spec", "exec-action", "run-action", "cancel-batch"]

fun target_names (sources : HolbuildSourceIndex.source list) =
  map #logical_name sources

fun is_theory_source (source : HolbuildSourceIndex.source) =
  #kind source = HolbuildSourceIndex.TheoryScript

fun theory_names sources = map #logical_name (List.filter is_theory_source sources)

(* The @NAME tokens that select a group of package's sources. *)
fun group_tokens package =
  map (fn group => "@" ^ HolbuildProject.group_name group)
    (HolbuildProject.package_groups package)

fun heap_kind_name HolbuildProject.HeapImage = "heap"
  | heap_kind_name (HolbuildProject.ExecutableImage _) = "executable"

(* The names of the heaps the heap or executable command builds. *)
fun heap_names command heaps =
  List.mapPartial
    (fn HolbuildProject.Heap {name, kind, ...} =>
        if heap_kind_name kind = command then SOME name else NONE)
    heaps

end
