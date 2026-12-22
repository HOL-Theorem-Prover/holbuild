structure HolbuildLocalRun : sig
  val prepare : HolbuildToolchain.t -> HolbuildProject.t ->
    {options : HolbuildBuildExecProofSetup.build_options, plan : HolbuildBuildPlan.t, toolchain_key : string} option ->
    string option -> HolbuildBuildExecRemoteClient.run_request ->
    {runs : {run : HolbuildBuildExecRemoteClient.run,
             prepare : unit -> {spec : unit -> {text : string, files : string list},
                                theories : HolbuildBuildPlan.node list}} list,
     hash_file : string -> string}

  val run : (unit -> unit) -> bool ref option -> ((string list -> unit) -> unit) ->
    HolbuildToolchain.t -> HolbuildBuildExecRemoteClient.run_request ->
    {dir : string, held : string list, fetch_only : bool, write_fetched : bool,
     expect_hit : bool, report_log : bool} ->
    (string -> string) -> HolbuildBuildExecRemoteClient.run ->
    (unit -> {text : string, files : string list}) ->
    string * HolbuildBuildExecWorkerInputs.action_failure option
end =
struct

structure Base = HolbuildBuildExecBase
structure Client = HolbuildBuildExecRemoteClient
structure Runner = HolbuildBuildExecWorkerRun
structure Inputs = HolbuildBuildExecWorkerInputs
structure Cache = HolbuildCache
structure Path = OS.Path

fun prepare tc project planned probe request =
  let
    fun missing plan key nodes =
      case plan of
          NONE => []
        | SOME {options, plan, ...} =>
            List.filter (fn node =>
              not (HolbuildBuildExecLocalBuild.local_entry_satisfies options project plan node (key node))) nodes
    val {runs, hash_file, ...} = Client.prepare_runs tc project planned missing probe request
  in {runs = runs, hash_file = hash_file} end

fun run check token with_chain tc (request : Client.run_request)
    {dir, held, fetch_only, write_fetched, expect_hit, report_log} hash_file
    (run as {name, run_key, ...} : Client.run) specification =
  let
    val cache = Cache.cache_root ()
    val {outputs, streams, ...} = request
    val output_path = Client.run_output_dir dir name
    fun cached_entry () = Client.run_entry (Cache.get_action cache) run_key outputs
    fun complete files = List.all (Cache.verify_blob cache o #2) files
    fun with_outputs install = Client.with_run_outputs (fn _ => fn finish => (check (); finish ())) dir run install
    fun publish (spec : Runner.run_spec) files =
      let
        fun output (name, path) =
          let val hash = HolbuildHash.file_sha256 path
          in
            check ();
            case Cache.publish_blob cache {hash = hash, src = path} of
                HolbuildCacheBackend.Conflict msg => raise Inputs.action_failed Inputs.PublishFailure msg
              | _ => (name, hash)
          end
        val text = HolbuildTheoryCacheManifest.run_manifest_text
          {input_key = run_key, parent = Option.map #key (#context_theory spec), outputs = map output files}
      in
        check ();
        let
          val entry = {key = run_key, text = text}
          val dangling = case cached_entry () of
              SOME (resident, files) => resident <> text andalso not (complete files)
            | NONE => false
        in
          if dangling then Cache.write_action cache entry
          else
            case Cache.put_action cache HolbuildCacheBackend.PutIfAbsentOrSame entry of
                HolbuildCacheBackend.Conflict msg => raise Inputs.action_failed Inputs.PublishFailure msg
              | _ => ()
        end
      end
    fun execute output_dir =
      let
        val {text, files} = specification ()
        val spec = Runner.parse_run_spec text
        val _ = Runner.verify_run_spec spec
        val _ = Runner.require_exact_toolchain tc (#toolchain_exact spec)
        val sources = List.foldl (fn (src, index) => Binarymap.insert (index, hash_file src, src))
                                 (Binarymap.mkDict String.compare) files
        fun fetch {hash, dst} =
          (check ();
           case Binarymap.peek (sources, hash) of
               NONE => Inputs.fetch_spec_blob_from NONE {hash = hash, dst = dst}
             | SOME source =>
                 (Base.ensure_parent dst;
                  if HolbuildFileUtil.checked_regular_sha256 check {source = source, copy_to = SOME dst} = hash then ()
                  else raise Inputs.action_failed (Inputs.InputMissing ["blob " ^ hash]) ("run input changed: " ^ source)))
        val root = HolbuildTempPath.temporary "run-script"
        val _ = OS.FileSys.mkDir root
        fun cleanup () = Base.remove_tree root
        val log = Path.concat (root, "run.log")
        val wrote_streams = ref false
        fun on_streams status {stdout, stderr} =
          (Base.copy_binary_in_directory stdout (Path.concat (output_dir, "STDOUT"));
           Base.copy_binary_in_directory stderr (Path.concat (output_dir, "STDERR"));
           HolbuildFileUtil.write_text_atomic (Path.concat (output_dir, "STATUS")) (Client.stream_status_text status ^ "\n");
           wrote_streams := true)
        fun on_outputs files =
          (publish spec files;
           List.app (fn (name, path) => Base.link_or_copy_in_directory path (Path.concat (output_dir, name))) files)
        fun launch chain =
          Runner.execute_run (fn f => f ()) check (Inputs.hydrate_local_run fetch) NONE root tc spec log
            {fetch_input = fetch, output_dir = Base.in_root root ".holbuild/run-output", chain = chain, token = token,
             record_usage = fn _ => (), on_streams = on_streams, on_outputs = on_outputs}
        fun start () =
          (with_chain launch;
           SOME ("done", NONE))
          handle e as Inputs.ActionFailed (failure, _) =>
            let
              val has_log = report_log andalso HolbuildBuildExecCheckpointStorage.file_exists log
              val _ = if has_log andalso not (!wrote_streams) then
                        HolbuildStatus.message_stderr (Base.read_text log) else ()
            in
              if !wrote_streams then SOME ("failed", SOME failure)
              else if report_log andalso Inputs.failure_exit_code failure = 1 then
                (if has_log then Base.copy_binary_in_directory log (Path.concat (output_dir, "LOG")) else ();
                 SOME ("failed", SOME failure))
              else raise e
            end
      in
        (start () before cleanup ()) handle e => (cleanup (); raise e)
      end
    fun perform_run () =
      if List.exists (fn key => key = run_key) held then ("held", NONE)
      else
        let
          fun use_cache files =
            if fetch_only andalso not write_fetched then complete files
            else isSome (with_outputs (fn tmp =>
              if List.all (fn (file, hash) => Cache.fetch_blob_in_directory cache {hash = hash, dst = Path.concat (tmp, file)} =
                                             HolbuildCacheBackend.Hit) files
              then (check (); SOME ()) else NONE))
          fun perform () =
            if streams then (Base.remove_tree output_path; valOf (with_outputs execute))
            else
              if Option.getOpt (Option.map (use_cache o #2) (cached_entry ()), false) then ("cached", NONE)
              else if fetch_only then ("missing", NONE)
              else if expect_hit then
                raise Inputs.action_failed (Inputs.InputMissing ["run " ^ run_key])
                  "run_ready reported a hit without readable cached outputs"
              else valOf (with_outputs execute)
          fun locked () =
            if fetch_only then perform ()
            else HolbuildRunInputs.with_lock check run_key (fn () => (check (); perform ()))
        in
          if fetch_only andalso not write_fetched then perform ()
          (* A producer using this destination must hold its context before its run key. *)
          else Client.with_run_output_lock check output_path (fn () => (check (); locked ()))
        end
  in perform_run () end

end
