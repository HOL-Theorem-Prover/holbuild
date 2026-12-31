structure HolbuildCliExecCall : sig
  val run : int option -> string list -> unit
end =
struct

structure Channel = HolbuildCallChannel
structure Inputs = HolbuildBuildExecWorkerInputs
structure Edit = HolbuildEditCheckRequest
exception Error = HolbuildCliOptions.Error

fun drive maxheap (limit, floor, preparation) spec_digest attempt =
  let
    val cwd = OS.FileSys.getDir ()
    val body = HolbuildFileUtil.read_regular_text "request"
    val is_edit = String.isPrefix Edit.header body
    fun setup () =
      let
        val _ =
          if is_edit orelse isSome preparation then
            let
              open Foreign
              val setenv = buildCall3 (getSymbol (loadExecutable ()) "setenv", (cString, cString, cInt), cInt)
            in
              if setenv ("TMPDIR", cwd, 1) = 0 then ()
              else raise Error "could not set the edit driver's temporary directory"
            end
          else ()
        val _ = HolbuildActionSandbox.enable (cwd, cwd)
        val _ = HolbuildRemoteCacheConfig.setup_client ()
        val _ = HolbuildRemoteCache.fail_closed := true
        val remote =
          case HolbuildRemoteCacheConfig.url () of
              SOME url => HolbuildRemoteCache.remote url
            | NONE => raise Error "exec-call requires a remote cache"
        val spec = HolbuildFileUtil.read_regular_text "spec"
        val checkout = if OS.FileSys.access ("checkout", []) then SOME (HolbuildFileUtil.read_regular_text "checkout") else NONE
        val _ = if HolbuildHash.string_sha256 spec = spec_digest then ()
                else raise Error "the source build's spec does not match its digest"
      in (remote, spec, checkout) end
    val (remote, spec, checkout) =
      if is_edit andalso not (isSome preparation) andalso isSome (OS.Process.getEnv "HOLBUILD_REMOTE_PREPARATION_TRACE")
      then HolbuildStatus.edit_check_timed "exec_call_setup" setup
      else setup ()
    fun toolchain check : HolbuildToolchain.t = HolbuildToolchain.time_phase "call-toolchain" (fn () =>
      let
        val _ = check ()
        val (lines, _) = Inputs.spec_lines "action-text" HolbuildBuildExecRemoteClient.action_spec_header "an ActionSpec" spec
        val options = List.mapPartial (HolbuildKVCodec.strip_prefix "toolchain ") lines
        val {git, rev, kernel} =
          case options of
              [line] => Inputs.spec_toolchain (String.tokens Char.isSpace line)
            | _ => raise Error "the source build needs a toolchain"
        val _ = if kernel = "stdknl" then () else raise Error "exec-call needs the standard kernel"
        val _ = HolbuildActionSandbox.require_trusted_repository {git = git, rev = rev}
        val kernel_variant = HolbuildHolToolchainConfig.StandardKernel
        val dependency = {git = git, rev = rev, kernel_variant = kernel_variant}
        val _ = HolbuildHolSharedCache.adopt_published_archive := true
        val holdir =
          HolbuildHolSharedCache.require_call_runtime check dependency
          handle e as HolbuildHolSharedCache.Error _ =>
            if isSome preparation then raise e
            else (check (); HolbuildHolSharedCache.ensure_built_with_kernel (SOME 1) dependency)
      in {holdir = holdir, maxheap = maxheap, kernel_variant = kernel_variant} end)
    fun check channel () =
      if Channel.disconnected channel then raise Error "the call worker disconnected" else ()
    fun edit_check channel =
      let
        val request = Edit.parse
          {text = body, previous_source = HolbuildFileUtil.read_regular_text "previous-source",
           attempt = HolbuildFileUtil.read_regular_text "call-attempt"}
        val limit_bytes = case limit of SOME bytes => bytes | NONE => raise Error "edit checks need a worker cache limit"
        val answered = ref false
        val completed = ref false
        fun complete () = (completed := true; ignore (Channel.send_frame channel "status" "completed"))
        val _ = HolbuildCommandSummary.command_kind := SOME "edit-check"
        fun emit kind text =
          if not (Channel.send_frame channel kind text) then
            if kind = "edit-build" then
              raise Edit.Decline (Edit.BuildInFlight, "the ordinary build already holds the publication lease")
            else raise Error ("the call worker stopped accepting " ^ kind)
          else if kind = "edit-publication" then
            let val prior = !HolbuildCommandSummary.extra_fields
            in HolbuildCommandSummary.extra_fields := (fn room => prior room @ ["\"edit_publication\":" ^ text]) end
          else ()
        fun result render =
          (emit "edit-result" (HolbuildStatus.with_note_limit render);
           HolbuildCommandSummary.extra_fields := (fn room => ["\"edit_check\":" ^ render room]);
           answered := true)
        val began = Time.now ()
        val admitted = Channel.send_frame channel "admit" ""
        val admit_ms = Time.toMilliseconds (Time.- (Time.now (), began))
        val _ = if not admitted then () else ignore (HolbuildBuildExecWorkerAction.exec_action
          {spec_sha256 = spec_digest, spec_file = SOME "spec", blob_files = [], result_file = NONE,
           inline_log = false, scan_frames = false, cache_cap = {limit_bytes = limit_bytes, reserve_bytes = limit_bytes div 10, min_free_bytes = floor},
           share_heaps = true, deps_heap_only = false, toolchain = fn _ => toolchain (check channel),
           ahead_parents = [], pipeline = false, last_host = false, checkout = checkout,
           answer_before_upload = false, cone_records = true,
           edit = SOME {request = request, admit_ms = admit_ms, emit = emit, result = result, complete = complete}})
        val status = if not admitted then "memory-refused" else if !answered then "completed" else "failed"
      in if !completed then () else ignore (Channel.send_frame channel "status" status) end
    fun proof_call channel =
      let
        val request = HolbuildCallRequest.parse body handle HolbuildCallRequest.Error msg => raise Error msg
        fun send tag text = Channel.send_frame channel tag text
        fun admit {scratch, module_stores} =
          (Option.app (fn limit_bytes =>
             HolbuildBuildExecWorkerCache.enforce_call_cache_cap module_stores
               {cache = HolbuildCache.cache_root (), private_root = scratch,
                limit_bytes = limit_bytes, reserve_bytes = limit_bytes div 10,
                min_free_bytes = floor, refresh = false}) limit;
           send "admit" "")
        fun deliver "invocation" _ = ()
          | deliver tag text =
              if send tag text then () else raise Error "the call worker stopped accepting frames"
        val family = HolbuildCallRequest.family (#target request)
        fun emit "saved" text = (deliver "family" family; deliver "saved" text)
          | emit tag text = deliver tag text
        fun deadline_text NONE = "-"
          | deadline_text (SOME until) = LargeInt.toString (Time.toMicroseconds until)
        val before_bridge : HolbuildCallWorker.before_bridge option =
          if OS.Process.getEnv "HOLBUILD_CALL_BEFORE_SAVES" = SOME "1" then
            SOME {terminal = SOME (fn until => fn status => send "terminal-before" (deadline_text until ^ "\n" ^ status)),
                  saved = fn until => fn line => Channel.send_final_frame channel until "optional-before"
                    (deadline_text until ^ "\n" ^ family ^ "\n" ^ line)}
          else NONE
      in
        ignore (HolbuildCallWorker.run_fleet toolchain spec request
          {remote = remote, attempt = attempt, checkout = checkout, lost = fn () => Channel.disconnected channel,
           admit = admit, emit = emit, before_bridge = before_bridge})
      end
    fun prepare next_charge_mb =
      let
        fun report line =
          let val output = TextIO.openAppend "preparation-results"
          in (TextIO.output (output, line ^ "\n") before TextIO.closeOut output)
             handle e => (TextIO.closeOut output; raise e) end
        val _ = if HolbuildHash.valid_sha256 body then () else raise Error "invalid preparation source digest"
        val status = HolbuildCallReplay.prepare remote (fn () => toolchain (fn () => ()))
          {spec = spec, attempt = attempt, checkout = checkout, file = body, next_charge_mb = next_charge_mb} cwd report
      in report status end
  in
    case preparation of
        SOME charge => prepare charge
      | NONE => Channel.with_sender "bridge" (if is_edit then edit_check else proof_call)
  end

fun run maxheap args =
  let
    open HolbuildCliOptions
    fun parse (state as (limit, floor, preparation)) (name, _, _) =
      case name of
          "--cache-limit-gb" => read_gb name (fn n => (SOME n, floor, preparation))
        | "--cache-min-free-gb" => read_gb name (fn n => (limit, n, preparation))
        | "--prepare-edit" => read_operand "--prepare-edit requires a charge" (fn text => (limit, floor, SOME (positive_int name text)))
        | _ => Keep state
    val (cache_cap, operands) = split_options parse (NONE, 0, NONE) args
  in
    case operands of
        [spec_digest, attempt] =>
          let
            val cache = HolbuildCache.default_backend ()
            fun discard () = HolbuildFSCacheBackend.discard_growth cache
          in
            (drive maxheap cache_cap spec_digest attempt before discard ())
            handle e => (discard (); raise e)
          end
      | _ => raise Error ("usage: holbuild exec-call SOURCE-SPEC-SHA256 SOURCE-ATTEMPT" ^
                           " [--cache-limit-gb N] [--cache-min-free-gb N]")
  end

end
