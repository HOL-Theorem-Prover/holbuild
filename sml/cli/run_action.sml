structure HolbuildCliRunAction =
struct

local
  structure Options = HolbuildCliOptions
  structure Client = HolbuildBuildExecRemoteClient
  exception Error = Options.Error
  val refused_runs = Error "run-action: some targets aren't built; see above"
  val run_action_usage =
    "usage: holbuild run-action --remote-exec URL [--remote-only] --outputs-dir D [--profile P]\n\
    \       --script S [--support F]... [--load L]... --output N... [--option timeout=SECONDS]\n\
    \       [--closure] TARGET...\n\
    \   or: holbuild run-action --fetch-only --outputs-dir D --script S ... TARGET...\n\
    \   or: holbuild run-action --export-only --script S ... TARGET..."

  fun split_build_flags args =
    let
      val parsed as ({dry_run, watch, trace_steps, repl_on_failure, use_cache, check_only,
                     tactic_timeout_set, heavy_tactic_timeout, proof_scope, new_ir, ...}, _) =
        HolbuildCliBuildOptions.split_flags args
    in
      if dry_run orelse watch orelse trace_steps orelse repl_on_failure orelse check_only then
        raise Error "run-action does not run builds: remove --dry-run, --watch, --trace-steps, --repl-on-failure and --check-only"
      else if not use_cache then
        raise Error "run-action: a run's context comes from the cache, so --no-cache can't apply"
      else if tactic_timeout_set orelse Option.isSome heavy_tactic_timeout orelse
              proof_scope = HolbuildTacticTimeoutPolicy.ProofAll orelse new_ir then
        raise Error "run-action does not check proof steps: remove --tactic-timeout, --heavy-tactic-timeout, --proof-scope=all and --new-ir"
      else parsed
    end

in

datatype mode =
    Export of Client.run_request
  | Remote of {request : Client.run_request, url : string option, fetch_only : bool,
               outputs_dir : string, profile : string option, held : string list}

fun parse (tc : HolbuildToolchain.t) args =
  let
    val export_only = ref false
    val fetch_only = ref false
    val closure = ref false
    val remote_only = ref false
    val url = ref NONE
    val outputs_dir = ref NONE
    val profile = ref NONE
    val script = ref NONE
    val supports = ref []
    val loads = ref []
    val outputs = ref []
    val timeout = ref NONE
    val held = ref NONE
    fun push r x = r := !r @ [x]
    fun once flag r value =
      if isSome (!r) then raise Error ("run-action takes one " ^ flag) else r := SOME value
    fun timeout_option text =
      let
        val value = if String.isPrefix "timeout=" text then String.extract (text, size "timeout=", NONE) else ""
        val seconds = Option.getOpt (Int.fromString value, 0)
      in
        if seconds > 0 andalso Int.toString seconds = value then seconds
        else raise Error ("run-action: expected --option timeout=SECONDS, a positive integer, got " ^ text)
      end
    (* A profile goes into the batch's URL as it is. *)
    fun profile_name text =
      if text <> "" andalso
         CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") text
      then text
      else raise Error ("run-action: --profile takes letters, digits, '.', '_' and '-', got " ^
                        HolbuildHash.quote text)
    fun parse () (flag, value, _) =
      let fun read action = Options.read_operand ("run-action: " ^ flag ^ " requires a value") action
      in
        case (flag, value) of
            ("--export-only", NONE) => Options.set_flag export_only
          | ("--fetch-only", NONE) => Options.set_flag fetch_only
          | ("--closure", NONE) => Options.set_flag closure
          | ("--remote-only", NONE) => Options.set_flag remote_only
          | ("--script", NONE) => read (once flag script)
          | ("--support", NONE) => read (push supports)
          | ("--load", NONE) => read (push loads)
          | ("--output", NONE) => read (push outputs)
          | ("--option", NONE) => read (fn value => timeout := SOME (timeout_option value))
          | ("--remote-exec", NONE) => read (once flag url)
          | ("--outputs-dir", NONE) => read (once flag outputs_dir)
          | ("--held", NONE) => read (once flag held)
          | ("--profile", NONE) => read (fn value => once flag profile (profile_name value))
          | _ => Options.Keep ()
      end
    val ((), rest) = Options.split_options parse () args

    val (flags, targets) = split_build_flags ("--skip-proof-steps" :: rest)
    fun usage message = raise Error (message ^ "\n" ^ run_action_usage)
    val _ =
      if !export_only andalso
              (!fetch_only orelse !remote_only orelse Option.isSome (!url) orelse
               Option.isSome (!outputs_dir) orelse Option.isSome (!profile) orelse Option.isSome (!held)) then
        raise Error "run-action --export-only takes none of --fetch-only, --remote-exec, --remote-only, --outputs-dir, --profile and --held"
      else if not (!export_only orelse !fetch_only orelse Option.isSome (!url)) then
        if !remote_only then
          (HolbuildHolSharedCache.local_build_needed := true;
           raise Error "run-action --remote-only: no coordinator to run on; pass --remote-exec URL")
        else
          usage "run-action runs scripts only on remote workers: pass --remote-exec URL"
      else if not (!export_only) andalso not (Option.isSome (!outputs_dir)) then
        usage "run-action needs --outputs-dir"
      else ()
    val script =
      case !script of
          SOME path => path
        | NONE => usage "run-action needs --script"
    val request =
      Client.run_request (#holdir tc)
        {targets = targets, script = script, supports = !supports, loads = !loads,
         outputs = !outputs, timeout = !timeout, closure = !closure}
    val mode =
      if !export_only then Export request
      else
        Remote {request = request, url = !url, fetch_only = !fetch_only,
                   outputs_dir = OS.Path.mkAbsolute {path = valOf (!outputs_dir), relativeTo = OS.FileSys.getDir ()},
                   profile = !profile,
                   held = case !held of
                              NONE => []
                            | SOME path =>
                                String.tokens Char.isSpace (HolbuildFileUtil.read_text path)
                                handle IO.Io _ => raise Error ("run-action: could not read --held " ^ path)}
  in
    (mode, (flags, Client.run_planning_targets request))
  end

fun export tc project jobs planned_runs request () =
  let
    val {lines, refused} =
      HolbuildToolchain.time_phase "run_action.export"
        (fn () => Client.export_run_specs tc project (planned_runs ()) jobs request)
  in
    List.app (fn line => print (line ^ "\n")) lines;
    if refused then raise refused_runs else ()
  end

fun remote (tc : HolbuildToolchain.t) project jobs planned_runs with_project_lock
    {request, url, fetch_only, outputs_dir, profile, held} =
  let
    val outputs = #outputs request
    fun run_keys runs = Binaryset.addList (Binaryset.empty String.compare,
                                           map (fn ({run_key, ...} : Client.run) => run_key) runs)
    fun has keys ({run_key, ...} : Client.run) = Binaryset.member (keys, run_key)
    val held_keys = Binaryset.addList (Binaryset.empty String.compare, held)
    val stopped : (string * bool) option ref = ref NONE
    fun with_coordinator [] empty _ = empty
      | with_coordinator pending _ run =
          case url of
              SOME url => run url pending
            | NONE => raise Error "internal error: run-action has runs to submit but no coordinator"
    val (remote, runs, uncached, {exported, refused}) =
      with_project_lock
        (fn () =>
          let
            val {remote, runs, export} =
              HolbuildToolchain.time_phase "run_action.plan"
                (fn () => Client.plan_runs tc project (planned_runs ()) jobs {keep_specs = false} request)
            val uncached =
              if fetch_only then []
              else
                Client.failing_on_pool remote jobs "checking remote cache" "runs"
                  (fn remote => fn ({run_key, ...} : Client.run) =>
                      Client.run_already_done remote run_key outputs)
                  (List.filter (not o has held_keys) runs)
            val empty = {exported = [], refused = []}
            val exported =
              with_coordinator uncached empty (fn _ => fn pending =>
                HolbuildToolchain.time_phase "run_action.export" (fn () => export pending)
                handle HolbuildBuildExecBase.Error reason =>
                  (stopped := SOME (reason, true); empty))
          in (remote, runs, uncached, exported) end)
    val uncached_keys = run_keys uncached
    val refused_keys = run_keys refused
    val states = ref (Redblackmap.mkDict String.compare)
    fun submit_and_follow url exported =
      let
        val batch =
          String.concatWith "\n"
            (Client.action_batch_header ::
             map (fn ({name, run_key, ...} : Client.run, spec_sha256) =>
                     String.concatWith " "
                       ["action", run_key, HolbuildRemoteCache.remote_action_key run_key, spec_sha256, name])
                 exported) ^ "\n"
        val query = "class=run" :: (case profile of SOME p => ["profile=" ^ p] | NONE => [])
        fun on_change (key, state, failure, log, _) = states := Redblackmap.insert (!states, key, (state, failure, log))
      in
        (* A run never runs here, so an unreachable coordinator is waited for. *)
        case HolbuildRemoteExec.submit_with_query true url query (#maxheap tc) NONE NONE batch of
            HolbuildRemoteExec.Refused {reason, ...} => stopped := SOME (reason, true)
          | HolbuildRemoteExec.Ok batch_id =>
              HolbuildRemoteExec.while_followed url batch_id (fn () =>
              let
                val _ = HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n")
                val batch = "batch " ^ batch_id
                val (outcome, _) = HolbuildRemoteExec.follow url batch_id on_change
              in
                case outcome of
                    HolbuildRemoteExec.Done => ()
                  | HolbuildRemoteExec.Failed (reason, _) => stopped := SOME (batch ^ " " ^ reason, true)
                  | HolbuildRemoteExec.Cancelled _ => stopped := SOME (batch ^ " cancelled", false)
                  | HolbuildRemoteExec.Unfollowable reason =>
                      stopped := SOME (batch ^ " " ^ reason ^
                                       (if HolbuildRemoteExec.cancel url batch_id then ", cancelled the batch"
                                        else ""),
                                       true)
                  | HolbuildRemoteExec.Unreachable reason =>
                      stopped := SOME (reason ^ "; " ^ batch ^ " is left running", true)
              end)
      end
    val _ = with_coordinator exported () submit_and_follow
    fun ended_as ({run_key, ...} : Client.run) =
      case Redblackmap.peek (!states, run_key) of
          SOME ("done", _, _) => "done"
        | SOME ("failed", failure, _) => "failed " ^ Option.getOpt (failure, "unknown")
        | _ => "missing"
    fun status run =
      if has held_keys run then "held"
      else if fetch_only orelse not (has uncached_keys run) then "cached"
      else if has refused_keys run then "missing"
      else ended_as run
    val ended = map (fn run => (run, status run)) runs
    (* Raise fetch errors after the status lines. *)
    val fetches = List.mapPartial (fn (run, status) =>
      if status = "missing" orelse status = "held" then NONE else SOME (run, ref NONE)) ended
    val not_fetched =
      map #1 (Client.failing_on_pool remote jobs "fetching from remote cache" "runs"
                (fn remote => fn (run, error) =>
                    (case Redblackmap.peek (!states, #run_key run) of
                         SOME ("failed", _, log) =>
                           (Client.fetch_failed_run remote outputs_dir run log; true)
                       | SOME ("done", _, _) =>
                           (* A worker just put it, maybe on its own node only. *)
                           HolbuildRemoteCache.required (fn () =>
                             Client.fetch_run remote outputs_dir outputs run)
                       | _ => Client.fetch_run remote outputs_dir outputs run)
                    handle e => (error := SOME e; false))
                fetches)
    val not_fetched_keys = run_keys not_fetched
    val fetch_error = List.find Option.isSome (map (! o #2) fetches)
    (* Without --fetch-only every run listed ended, so one that didn't
       fetch was lost on the way, which a later try may not lose. *)
    val _ =
      if null not_fetched orelse fetch_only orelse Option.isSome (!stopped) then ()
      else stopped := SOME ("could not fetch the outputs of " ^ Int.toString (length not_fetched) ^
                            " runs from the remote cache", true)
  in
    List.app (fn (run as {name, run_key, ...} : Client.run, status) =>
                 print (String.concatWith " "
                          [name, run_key, if has not_fetched_keys run then "missing" else status] ^ "\n"))
             ended;
    (case fetch_error of SOME (SOME e) => raise e | _ => ());
    case !stopped of
        NONE => if null refused then () else raise refused_runs
      | SOME (reason, retryable) =>
          (if retryable then HolbuildHolSharedCache.local_build_needed := true else ();
           raise Error ("remote execution: " ^ reason))
  end

end
end
