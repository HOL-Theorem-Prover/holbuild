(* What a marked build reported, kept with its checked states: a later one
   starts from a saved state only where it can still report all of it. *)
structure HolbuildReportedPoints :
sig
  (* The run executed the script up to byte COVERED. HOLES are its hole
     handle lines and FAILED names the states it saved at failed steps.
     CONTEXTS are the ids of the contexts marked builds saved: only they are
     resumed, since other writers of the index (edit checks, calls) may have
     saved theirs after a state made with inputs the keys omit. *)
  type t = {covered : int, holes : string list, failed : string list, contexts : string list}

  val of_run : {handles : string list, resumed_at : int, contexts : string list,
                declarations : HolbuildStatus.declaration_timing list} -> t
  val saved_context : t -> string -> bool
  val allows_context : t -> {boundary : int, id : string} -> bool
  val allows_failed_step : t -> {start : int, reference : string} -> bool
  (* The holes of the declarations before byte OFFSET, with FIELDS replaced
     (an empty one is dropped), and the states they name. *)
  val carry : t -> int -> (string * string) list -> {lines : string list, states : string list}
end =
struct

structure Actions = HolbuildBuildExecTheoryActions
structure KV = HolbuildKVCodec

type t = {covered : int, holes : string list, failed : string list, contexts : string list}

val fields = String.fields (fn c => c = #"\t")
fun field name line = KV.find name (fields line)
fun declaration_start line = valOf (Int.fromString (valOf (field "decl_start" line)))
fun hole line = field "kind" line = SOME "hole"
fun saved line = field "state" line = SOME "saved"
val reference = Actions.probe_generation_reference o fields

fun of_run {handles, resumed_at, contexts, declarations : HolbuildStatus.declaration_timing list} =
  let
    (* A scan goes on past the declaration that failed. *)
    val stops =
      List.mapPartial (fn {finished, start, ...} => if finished then NONE else SOME start) declarations @
      map declaration_start (List.filter (fn line => field "kind" line = SOME "failed") handles)
    val covered =
      case stops of
          [] => List.foldl (fn ({boundary, ...}, last) => Int.max (boundary, last)) resumed_at declarations
        | first :: rest => List.foldl Int.min first rest
  in
    {covered = covered, holes = List.filter hole handles,
     failed = map reference (List.filter (fn line => saved line andalso not (hole line)) handles),
     contexts = contexts}
  end

fun saved_context ({contexts, ...} : t) id = List.exists (fn saved => saved = id) contexts

fun allows_context (report as {covered, ...} : t) {boundary, id} =
  boundary <= covered andalso saved_context report id

(* A resumed proof does not run the steps before its failed one. *)
fun allows_failed_step ({holes, failed, ...} : t) {start, reference} =
  List.exists (fn name => name = reference) failed andalso
  not (List.exists (fn line => declaration_start line = start) holes)

fun carry ({holes, ...} : t) offset replaced =
  let
    fun key_of text = hd (String.fields (fn c => c = #"=") text)
    fun value (key, text) = if text = "" then NONE else SOME (key ^ "=" ^ text)
    fun rename line =
      let
        val old = fields line
        fun replacement key = List.find (fn (name, _) => name = key) replaced
        val kept = List.mapPartial (fn text =>
          case replacement (key_of text) of NONE => SOME text | SOME pair => value pair) old
        val added = List.mapPartial (fn pair as (key, _) =>
          if isSome (KV.find key old) then NONE else value pair) replaced
      in String.concatWith "\t" (kept @ added) end
    val skipped = List.filter (fn line => declaration_start line < offset) holes
  in
    {lines = map rename skipped, states = map reference (List.filter saved skipped)}
  end

end
