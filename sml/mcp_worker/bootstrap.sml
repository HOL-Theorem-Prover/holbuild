(* What HOL runs first for a worker of holbuild mcp:
     holbuild run --from THEORY bootstrap.sml
   HOLMCP_SML_DIR names holbuild's sml directory, which holds the JSON helper
   and the worker module. The request descriptor is already open: its number
   is in HOLMCP_REQUEST_FD. The uses are at the top level of this script, as
   HOL's `use` defines nothing outside the scope it is called in. *)

val holbuild_worker_sml_dir =
  case OS.Process.getEnv "HOLMCP_SML_DIR" of
      SOME path => path
    | NONE => raise Fail "HOLMCP_SML_DIR is not set"

val _ = use (holbuild_worker_sml_dir ^ "/mcp_json.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp/output_limit.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp_worker/retrieval.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp_worker/worker.sml")
val _ = HolbuildWorker.main ()
