structure HolbuildCliExecAction =
struct

fun run error_message maxheap jobs args =
  let
    open HolbuildCliOptions
    fun read_gb name set =
      ReadValue (name ^ " requires N", fn text =>
        let val n = Option.getOpt (Int.fromString text, ~1)
        in if n >= 0 then set (HolbuildBuildExecCheckpointStorage.gb_to_bytes n)
           else raise Error (name ^ " must be a non-negative integer") end)
    val sweep_only = ref false
    val pipeline = ref false
    val last_host = ref false
    val answer_before_upload = ref false
    val cone_records = ref false
    val deps_heap_only = ref false
    val inline_log = ref false
    val args = split_switches
      [("--sweep-only", sweep_only), ("--pipeline", pipeline), ("--last-host", last_host),
       ("--answer-before-upload", answer_before_upload), ("--share-deps-heap", deps_heap_only),
       ("--cone-records", cone_records), ("--inline-log", inline_log)] args
    val ahead_parents = ref []
    val checkout = ref (NONE : string option)
    fun add_ahead_parent text =
      let fun invalid () = raise Error ("--ahead-parent takes INPUT_KEY:SPEC-SHA256, not " ^ text)
      in
        case String.fields (fn c => c = #":") text of
            [input_key, spec_sha256] =>
              if input_key = "" orelse spec_sha256 = "" then invalid ()
              else if List.exists (fn parent => #input_key parent = input_key) (!ahead_parents)
              then raise Error ("--ahead-parent names " ^ input_key ^ " twice")
              else ahead_parents := {input_key = input_key, spec_sha256 = spec_sha256} :: !ahead_parents
          | _ => invalid ()
      end
    fun take_ahead () (name, value, _) =
      case (name, value) of
          ("--ahead-parent", NONE) => ReadValue ("--ahead-parent requires INPUT_KEY:SPEC-SHA256", add_ahead_parent)
        | ("--ahead-wait-seconds", NONE) =>
            ReadValue ("--ahead-wait-seconds requires N", fn n =>
              HolbuildBuildExecWorkerModules.ahead_wait_limit :=
                Time.fromSeconds (IntInf.fromInt (positive_int "--ahead-wait-seconds" n)))
        | ("--checkout", NONE) => ReadValue ("--checkout requires ID", fn id => checkout := SOME id)
        | _ => Keep ()
    val (_, remaining) = split_options take_ahead () args

    val spec = ref NONE
    val result = ref NONE
    val spec_file = ref NONE
    val blob_files = ref []
    val limit = ref NONE
    val reserve = ref NONE
    val floor = ref 0
    val share = ref (!deps_heap_only)
    fun parse () (name, value, arg) =
      case (name, value) of
          ("--result", NONE) => ReadValue ("--result requires FILE", fn file => result := SOME file)
        | ("--spec-file", NONE) => ReadValue ("--spec-file requires FILE", fn file => spec_file := SOME file)
        | ("--blob-file", NONE) => ReadValue ("--blob-file requires FILE", fn file => blob_files := file :: !blob_files)
        | ("--cache-limit-gb", NONE) => read_gb name (fn n => limit := SOME n)
        | ("--cache-reserve-gb", NONE) => read_gb name (fn n => reserve := SOME n)
        | ("--cache-min-free-gb", NONE) => read_gb name (fn n => floor := n)
        | ("--share-heaps", NONE) => set_flag share
        | _ =>
            if String.isPrefix "-" arg then raise Error ("unknown exec-action option: " ^ arg)
            else if Option.isSome (!spec) then raise Error "exec-action takes one SPEC-SHA256"
            else (spec := SOME arg; Consume ())
    val _ = split_options parse () remaining

    val _ =
      if !deps_heap_only andalso List.exists (fn arg => arg = "--share-heaps") args then
        raise Error "exec-action takes --share-heaps or --share-deps-heap, not both"
      else ()
    val limit = case !limit of SOME n => n | NONE => raise Error "exec-action requires --cache-limit-gb N"
    val cache_cap = {limit_bytes = limit, reserve_bytes = Option.getOpt (!reserve, limit div 10), min_free_bytes = !floor}
    val _ =
      if not (!sweep_only) then ()
      else if Option.isSome (!spec) then raise Error "exec-action --sweep-only takes no SPEC-SHA256"
      else
        (HolbuildBuildExecWorkerCache.sweep_worker_cache cache_cap;
         TextIO.flushOut TextIO.stdErr;
         Posix.Process.exit 0w0)
    val spec = case !spec of SOME s => s | NONE => raise Error "exec-action requires SPEC-SHA256"
    fun toolchain {git, rev, kernel = _} =
      let
        val _ = HolbuildActionSandbox.require_trusted_repository {git = git, rev = rev}
                handle HolbuildActionSandbox.Rejected msg =>
                  raise HolbuildBuildExecWorkerInputs.ActionFailed (HolbuildBuildExecWorkerInputs.SpecRejected, msg)
        (* Every worker must run the published archive's bytes, so a build
           whose own publish lost is replaced by the stored archive. *)
        val _ = HolbuildHolSharedCache.adopt_published_archive := true
        val kernel_variant = HolbuildHolToolchainConfig.StandardKernel
        val holdir = HolbuildHolSharedCache.ensure_built_with_kernel jobs
                       {git = git, rev = rev, kernel_variant = kernel_variant}
      in
        HolbuildDependencies.configure_analyser_for_holdir holdir;
        {holdir = holdir, maxheap = maxheap, kernel_variant = kernel_variant}
      end
    (* Errors outside the action must remain retryable. *)
    val code =
      (HolbuildRemoteCacheConfig.setup_client ();
       HolbuildBuildExecWorkerAction.exec_action
         {spec_sha256 = spec, spec_file = !spec_file, blob_files = !blob_files, result_file = !result,
          inline_log = !inline_log, cache_cap = cache_cap, share_heaps = !share,
          deps_heap_only = !deps_heap_only,
          toolchain = toolchain, ahead_parents = rev (!ahead_parents), pipeline = !pipeline,
          last_host = !last_host, checkout = !checkout, answer_before_upload = !answer_before_upload,
          cone_records = !cone_records})
      handle e =>
        (HolbuildStatus.message_stderr
           ("holbuild: exec-action failed: " ^
            Option.getOpt (error_message e, General.exnMessage e) ^ "\n");
         3)
  in
    TextIO.flushOut TextIO.stdOut;
    TextIO.flushOut TextIO.stdErr;
    Posix.Process.exit (Word8.fromInt code)
  end

end
