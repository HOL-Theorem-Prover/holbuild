(* What HOL runs first for a worker of holbuild mcp:
     holbuild run --from THEORY bootstrap.sml
   HOLMCP_SML_DIR names holbuild's sml directory, which holds the JSON helper
   and the worker module. The request descriptor is already open: its number
   is in HOLMCP_REQUEST_FD. The uses are at the top level of this script, as
   HOL's `use` defines nothing outside the scope it is called in. *)

(* A saved probe point is a hierarchy of Poly/ML state files, oldest first.
   HOLMCP_POINT_CHAIN names their paths: newline-separated (colons also
   accepted), absolute, in loadHierarchy order.  Loading it before the worker
   files puts the point's theories, open lines and earlier declarations in
   scope.  It replaces the top-level namespace, so the worker directory is
   bound again afterwards. *)
val _ =
  case OS.Process.getEnv "HOLMCP_POINT_CHAIN" of
      SOME text =>
        let
          fun trim s =
            let
              fun left i = if i < size s andalso Char.isSpace (String.sub (s, i)) then left (i + 1) else i
              fun right i = if i > 0 andalso Char.isSpace (String.sub (s, i - 1)) then right (i - 1) else i
              val a = left 0
              val b = right (size s)
            in
              if b <= a then "" else String.substring (s, a, b - a)
            end
          val paths =
            List.filter (fn p => p <> "")
              (List.map trim (String.fields (fn c => c = #"\n" orelse c = #":") text))
        in
          if null paths then () else PolyML.SaveState.loadHierarchy paths
        end
    | NONE => ()

val holbuild_worker_sml_dir =
  case OS.Process.getEnv "HOLMCP_SML_DIR" of
      SOME path => path
    | NONE => raise Fail "HOLMCP_SML_DIR is not set"

val _ = use (holbuild_worker_sml_dir ^ "/mcp_json.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp/output_limit.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp_script.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp_worker/retrieval.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp_worker/worker.sml")
val _ = use (holbuild_worker_sml_dir ^ "/mcp_worker/hammer.sml")
val _ = HolbuildWorker.main ()
