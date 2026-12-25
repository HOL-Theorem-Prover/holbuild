structure HolbuildPackagePrepare : sig
  exception Error of string
  exception ErrorWithDebugArtifacts of
     string * HolbuildStatus.debug_artifacts

  type t

  val ensure_output: t -> string -> string -> unit
  val ensure_outputs: t -> string -> (string -> bool) -> unit
  val graph: t -> HolbuildProjectGraph.t
  val generator_runs: t -> int
  val prepare: (int -> unit) -> HolbuildProjectGraph.t -> t
  val requires_live_preparation: t -> bool
end =
struct

exception Error of string
exception ErrorWithDebugArtifacts of string * HolbuildStatus.debug_artifacts

type t =
  {graph : HolbuildProjectGraph.t,
   record_generator_runs : int -> unit,
   generator_runs : int ref,
   settled : (string * string) list ref,
   prepared_packages : string list,
   generator_packages : string list,
   expected_outputs : (string * string) list,
   requires_live_preparation : bool}

fun prepare_package (package, (prepared, generator_packages, outputs)) =
  let
    val id = HolbuildProject.package_identity package
    val generators = HolbuildProject.package_generators package
    val _ =
      HolbuildGenerators.validate_package package
      handle HolbuildGenerators.Error msg => raise HolbuildProject.Error msg
           | HolbuildGenerators.ErrorWithDebugArtifacts (msg, artifacts) =>
               raise ErrorWithDebugArtifacts (msg, artifacts)
    val package_outputs =
      List.concat
        (map (fn generator =>
          map (fn output => (id, output))
            (HolbuildProject.generator_outputs generator)) generators)
  in
    (id :: prepared,
     if null generators then generator_packages else id :: generator_packages,
     rev package_outputs @ outputs)
  end

fun prepare record_generator_runs graph : t =
  let
    val (prepared, generator_packages, outputs) =
      List.foldl prepare_package ([], [], [])
        (HolbuildProjectGraph.packages graph)
  in
    {graph = graph,
     record_generator_runs = record_generator_runs,
     generator_runs = ref 0,
     settled = ref [],
     prepared_packages = rev prepared,
     generator_packages = rev generator_packages,
     expected_outputs = rev outputs,
     requires_live_preparation = not (null generator_packages)}
  end

fun graph ({graph, ...} : t) = graph
fun generator_runs ({generator_runs, ...} : t) = !generator_runs
fun prepared_packages ({prepared_packages, ...} : t) = prepared_packages
fun generator_packages ({generator_packages, ...} : t) = generator_packages
fun expected_outputs ({expected_outputs, ...} : t) = expected_outputs
fun requires_live_preparation ({requires_live_preparation, ...} : t) =
  requires_live_preparation

fun package_named graph name =
  List.find (fn package => HolbuildProject.package_name package = name)
    (HolbuildProjectGraph.packages graph)

(* Run generators owning any output selected by the caller. When none may run, one
   that was current stays so: this build can't refresh it if an input changes. *)
fun ensure_outputs ({graph, record_generator_runs, generator_runs, settled, ...} : t) package_name matches =
  case package_named graph package_name of
      NONE => ()
    | SOME package =>
        let
          fun due generator =
            List.exists matches (HolbuildProject.generator_outputs generator) andalso
            not (List.exists
              (fn known => known = (package_name, HolbuildProject.generator_name generator)) (!settled))
          val selected =
            map HolbuildProject.generator_name
              (List.filter due (HolbuildProject.package_generators package))
          val runs =
            HolbuildGenerators.run_selected package selected
            handle HolbuildGenerators.Error msg => raise Error msg
                 | HolbuildGenerators.ErrorWithDebugArtifacts (msg, artifacts) =>
                     raise ErrorWithDebugArtifacts (msg, artifacts)
          val _ =
            if null selected orelse HolbuildGenerators.may_run () then ()
            else settled := map (fn name => (package_name, name)) selected @ !settled
        in
          if runs > 0 then (generator_runs := !generator_runs + runs; record_generator_runs runs) else ()
        end

fun ensure_output preparation package_name relative_path =
  ensure_outputs preparation package_name (fn output => output = relative_path)

end
