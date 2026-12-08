(* The re-submit record: what a remote check of one named theory needs to
   send that theory's action again after an edit of its script alone,
   without planning.  The last check whose batch held only that theory
   writes it in .holbuild/resubmit/<fingerprint>, the plan record's
   fingerprint: the stats and hashes of the files and directories the plan
   record watched, the script's dependency facts, and the parts of the
   action and its spec that the script's text doesn't decide.

   The fast path checks those stats as the plan record does (size, mtime,
   ctime, inode and device all equal; a racy entry checked in full), hashes
   the script, runs the dependency analyser on it, and rebuilds the action
   and its spec from the parts with the full path's own serializers.  It
   declines, for the full path, on anything else: a changed toolchain,
   action toolchain key, runtime identity or command line, a changed file
   or directory, changed dependency facts, a batch that came back for
   missing inputs, or an edit that landed while the check ran.

   It also declines when the theory's outputs are current here, or the
   local or remote cache already holds the action, as the full path then
   sends nothing.

   The fast path decides: its action is sent before the full path plans,
   and the plan is made while the batch runs, for the full path's tail to
   follow it, restore the outputs and report a failure.  A plan whose
   input key for the theory isn't the fast path's has the batch cancelled
   and the full path send its own.  A sampled share of the checks also
   runs the full path's export and compares it, and the verdict and exit
   status, with the fast path's; the command summary's resubmit_shadow
   field says how each check went.  With one batch for both, the fast
   path's outcome is the batch's answer for its action, so the outcomes
   differ only where the full path's tail changes the answer. *)
structure HolbuildResubmit =
struct

structure PR = HolbuildPlanRecord
structure Base = HolbuildBuildExecBase
structure RemoteClient = HolbuildBuildExecRemoteClient
structure TheoryActions = HolbuildBuildExecTheoryActions
structure TheoryCache = HolbuildBuildExecTheoryCache
structure BP = HolbuildBuildPlan
structure SI = HolbuildSourceIndex
structure J = HolbuildStatus

val format = "holbuild-resubmit-record-v3"

fun record_dir project =
  OS.Path.concat (OS.Path.concat (HolbuildProject.artifact_root project, ".holbuild"), "resubmit")

type record =
  {fingerprint : string,
   identity : string list,
   toolchain : {hol : PR.stamp, state : PR.stamp, racy : bool},
   members : (string * string) list,
   dirs : PR.dir list,
   files : PR.file list,
   input_dirs : PR.stamped_dir list,
   script : {path : string, cache_path : string, deps : HolbuildDependencies.t},
   (* The theory as its batch line names it: package:logical name. *)
   name : string,
   (* The theory's output metadata. *)
   metadata : string,
   action : {head : string list, tail : string list},
   spec : RemoteClient.spec_parts,
   scratch : string list,
   blobs : (string * string) list,
   (* How many sources the plan selected, of how many: for the command
      summary of a check that doesn't plan. *)
   plan_size : {selected : int, universe : int}}

(* What, besides the plan record's inputs, decides the action and its spec:
   holbuild itself, the execution options (the command line, source-load
   timing, which the plan record's fingerprint leaves out, and the scratch
   inputs), the runtime the worker loads and the toolchain the action keys
   on. *)
fun identity argv {runtime, action_toolchain_key} =
  ["version=" ^ HolbuildVersion.version,
   (* A digest: the command line may name credentials, as in a remote
      cache URL's userinfo. *)
   "argv=" ^ HolbuildHash.string_sha256 (String.concatWith "\000" argv),
   "source-load-timing=" ^ Bool.toString (Base.timing_source_loads ()),
   (* As resolved this run: one argument may name another file each time. *)
   "scratch-inputs=" ^ String.concatWith "\003" (!TheoryCache.scratch_input_files),
   "runtime=" ^ runtime,
   "action-toolchain=" ^ action_toolchain_key]

(* A record is named for its inputs and its identity, so that checks of the
   same inputs under other options (a timing level, -j) keep a record each. *)
fun record_name fingerprint identity =
  fingerprint ^ "-" ^ HolbuildHash.string_sha256 (String.concatWith "\n" identity)

(* ---- Encoding, as the plan record's ---- *)

fun encode ({fingerprint, identity, toolchain = {hol, state, racy}, members, dirs, files, input_dirs,
             script = {path, cache_path, deps}, name, metadata, action = {head, tail},
             spec = {runtime, toolchain_line, deps_key, target, body, options, timing, files = spec_files},
             scratch, blobs, plan_size = {selected, universe}} : record) =
  String.concat
    ([format ^ "\n",
      PR.line "F" [fingerprint],
      PR.line "I" [PR.items identity],
      PR.line "T" [PR.stamp_text hol, PR.stamp_text state, PR.bool_text racy],
      PR.line "S" ([PR.check_text path, PR.check_text cache_path] @ PR.deps_fields deps),
      PR.line "n" [PR.check_text name, PR.check_text metadata],
      PR.line "a" [PR.items head, PR.items tail],
      PR.line "p" [PR.check_text runtime, PR.check_text toolchain_line, PR.check_text deps_key,
                   PR.items target, PR.items body, PR.items options, PR.items timing, PR.items spec_files],
      PR.line "x" [PR.items scratch],
      PR.line "z" [Int.toString selected, Int.toString universe]] @
     map (fn (path, kind) => PR.line "M" [PR.check_text path, kind]) members @
     map (fn {path, stamp, racy, entries} =>
            PR.line "D" [PR.check_text path, PR.stamp_text stamp, PR.bool_text racy, PR.items entries]) dirs @
     map (fn {path, stamp, racy, hash} =>
            PR.line "f" [PR.check_text path, PR.stamp_text stamp, PR.bool_text racy, hash]) files @
     map (fn {path, stamp, racy} =>
            PR.line "d" [PR.check_text path, PR.stamp_text stamp, PR.bool_text racy]) input_dirs @
     map (fn (path, hash) => PR.line "b" [PR.check_text path, hash]) blobs @
     [PR.line "E" [""]])

fun decode text : record =
  let
    val fingerprint = ref NONE val identity = ref NONE val toolchain = ref NONE val script = ref NONE
    val action = ref NONE val spec = ref NONE val scratch = ref NONE val name = ref NONE val metadata = ref NONE
    val plan_size = ref NONE
    val complete = ref false
    val members = ref [] val dirs = ref [] val files = ref [] val input_dirs = ref [] val blobs = ref []
    val split = PR.split_items
    fun deps [loads, uses, extra_deps, extra_outputs, holdep_mentions] =
          {loads = split loads, uses = split uses, extra_deps = split extra_deps,
           extra_outputs = split extra_outputs, holdep_mentions = split holdep_mentions}
      | deps _ = PR.bad "dependency facts"
    fun entry [""] = ()
      | entry [] = ()
      | entry (first :: rest) =
          if !complete then PR.bad "text after the end marker"
          else
            case (String.sub (first, 0), String.extract (first, 1, NONE) :: rest) of
                (#"F", [value]) => fingerprint := SOME value
              | (#"I", [values]) => identity := SOME (split values)
              | (#"T", [hol, state, racy]) =>
                  toolchain := SOME {hol = PR.parse_stamp hol, state = PR.parse_stamp state, racy = PR.parse_bool racy}
              | (#"S", path :: cache_path :: facts) =>
                  script := SOME {path = path, cache_path = cache_path, deps = deps facts}
              | (#"n", [value, path]) => (name := SOME value; metadata := SOME path)
              | (#"a", [head, tail]) => action := SOME {head = split head, tail = split tail}
              | (#"p", [runtime, toolchain_line, deps_key, target, body, options, timing, spec_files]) =>
                  spec := SOME {runtime = runtime, toolchain_line = toolchain_line, deps_key = deps_key,
                                target = split target, body = split body, options = split options,
                                timing = split timing, files = split spec_files}
              | (#"x", [values]) => scratch := SOME (split values)
              | (#"z", [selected, universe]) =>
                  plan_size := SOME {selected = PR.parse_int selected, universe = PR.parse_int universe}
              | (#"M", [path, kind]) => members := (path, kind) :: !members
              | (#"D", [path, st, racy, entries]) =>
                  dirs := {path = path, stamp = PR.parse_stamp st, racy = PR.parse_bool racy,
                           entries = split entries} :: !dirs
              | (#"f", [path, st, racy, hash]) =>
                  files := {path = path, stamp = PR.parse_stamp st, racy = PR.parse_bool racy, hash = hash} :: !files
              | (#"d", [path, st, racy]) =>
                  input_dirs := {path = path, stamp = PR.parse_stamp st, racy = PR.parse_bool racy} :: !input_dirs
              | (#"b", [path, hash]) => blobs := (path, hash) :: !blobs
              | (#"E", [""]) => complete := true
              | (tag, _) => PR.bad ("line " ^ str tag)
    val _ = case PR.lines_fields text of
                [first] :: rest => if first = format then List.app entry rest else PR.bad ("format " ^ first)
              | _ => PR.bad "format"
    fun get (SOME value) = value
      | get NONE = PR.bad "a line is missing"
  in
    if not (!complete) then PR.bad "the record ends early"
    else
      {fingerprint = get (!fingerprint), identity = get (!identity), toolchain = get (!toolchain),
       members = rev (!members), dirs = rev (!dirs), files = rev (!files), input_dirs = rev (!input_dirs),
       script = get (!script), name = get (!name), metadata = get (!metadata), action = get (!action), spec = get (!spec), scratch = get (!scratch),
       blobs = rev (!blobs), plan_size = get (!plan_size)}
  end

(* ---- Writing ---- *)

(* The record of a check whose batch held only the action EXPORTED, of the
   plan whose plan record is PLAN_RECORD and that selected PLAN_SIZE's
   sources. *)
fun write project argv (plan_record : PR.t) plan_size {runtime, action_toolchain_key}
          ({node, blobs, action_parts, spec_parts, ...} : RemoteClient.exported_spec) =
  let
    val source = BP.source_of node
    val path = #source_path source
    val sources = Vector.fromList (#sources plan_record)
    val deps =
      case List.find (fn (entry : PR.node_entry) =>
                        #source_path (Vector.sub (sources, #source entry)) = path) (#selected plan_record) of
          SOME entry => #deps entry
        | NONE => raise PR.Unrecordable ("no plan record entry for " ^ path)
    (* The fast path hashes the script afresh rather than checking it as a
       generator's file, so a generated or generating script has no record. *)
    val _ = if List.exists (fn file => file = path) (#generator_files plan_record)
            then raise PR.Unrecordable ("the script is a generator's file: " ^ path)
            else ()
    val {hol, state, racy, ...} = #toolchain plan_record
    val scratch = !TheoryCache.scratch_input_files
    (* The source and the scratch inputs are hashed afresh. *)
    val kept = List.filter (fn (file, _) => file <> path andalso not (List.exists (fn s => s = file) scratch)) blobs
    val identity = identity argv {runtime = runtime, action_toolchain_key = action_toolchain_key}
    val record =
      {fingerprint = #fingerprint plan_record,
       identity = identity,
       toolchain = {hol = hol, state = state, racy = racy},
       members = #members plan_record, dirs = #dirs plan_record, files = #files plan_record,
       input_dirs = #input_dirs plan_record,
       script = {path = path, cache_path = BP.dependency_cache_path source, deps = deps},
       name = BP.package node ^ ":" ^ BP.logical_name node, metadata = TheoryCache.metadata_path project node,
       action = action_parts, spec = spec_parts, scratch = scratch, blobs = kept, plan_size = plan_size}
  in
    PR.write_record (OS.Path.concat (record_dir project, record_name (#fingerprint plan_record) identity))
      (encode record);
    PR.prune_records (record_dir project)
  end

(* ---- The fast path ---- *)

type ready =
  {input_key : string, spec_sha256 : string, text : string, blobs : (string * string) list,
   script : string, hash : string, name : string, scratch : (string * string) list,
   plan_size : {selected : int, universe : int}, stamps_held : bool}

datatype attempt = Ready of ready | Declined of string

exception Decline of string
fun decline reason = raise Decline reason

fun same_stamp (a, b) = HolbuildStatCache.same_ident (a, b)

(* Under fine timing, each stage of the fast path as a phase: MARK_AT AT
   NAME times what ran since AT's last mark.  A thread marks its own AT. *)
fun mark_at at name =
  if HolbuildToolchain.timing_detail_at 1 then
    let val now = Time.now ()
    in
      HolbuildToolchain.append_timing
        (HolbuildToolchain.phase_line {name = "resubmit.fast." ^ name, status = "ok", start = !at, finish = now});
      at := now
    end
  else ()

val marked = ref (Time.now ())
fun mark name = mark_at marked name

(* The action the record says a check of FINGERPRINT would send now, or why
   it can't say. *)
fun attempt {project, graph, tc : HolbuildToolchain.t, fingerprint, argv} =
  let
    val _ = mark "inputs"
    val action_toolchain_key =
      HolbuildToolchain.action_toolchain_key tc (fn _ => decline "a tracing kernel keys on the exact toolchain")
    val runtime = HolbuildBuildExecProofSetup.runtime_identity ()
    val current = identity argv {runtime = runtime, action_toolchain_key = action_toolchain_key}
    val dir = record_dir project
    (* Without a record for this identity, the newest for these inputs says
       which part of the identity changed. *)
    val text =
      case PR.read_optional (OS.Path.concat (dir, record_name fingerprint current)) of
          SOME text => text
        | NONE =>
            case Option.mapPartial PR.read_optional
                   (List.find (fn path => String.isPrefix (fingerprint ^ "-") (OS.Path.file path))
                      (PR.records_newest_first dir)) of
                SOME text => text
              | NONE => decline "no re-submit record"
    val record = decode text handle PR.Error msg => decline msg
    val _ = if #fingerprint record = fingerprint then () else decline "the record names other inputs"
    val _ = mark "read"
    val {hol, state, racy} = #toolchain record
    val _ =
      case (PR.stamp (HolbuildToolchain.hol tc), PR.stamp (HolbuildToolchain.base_state tc)) of
          (SOME h, SOME s) =>
            if not racy andalso same_stamp (h, hol) andalso same_stamp (s, state) then ()
            else decline "the toolchain changed"
        | _ => decline "the toolchain is missing"
    val _ =
      ListPair.appEq
        (fn (now, recorded) =>
           if now = recorded then ()
           else if String.isPrefix "action-toolchain=" now then decline "the action toolchain key changed"
           else if String.isPrefix "runtime=" now then decline "the runtime identity changed"
           else if List.exists (fn prefix => String.isPrefix prefix now)
                               ["argv=", "source-load-timing=", "scratch-inputs="]
           then decline "the execution options changed"
           else decline "holbuild changed")
        (current, #identity record)
      handle ListPair.UnequalLengths => decline "malformed re-submit record: identity"
    val _ = if PR.member_kinds graph = #members record then ()
            else decline "a package member appeared or vanished"
    val _ = mark "identity"
    val {path = script, cache_path, deps} = #script record
    val recorded_hash = Option.map #hash (List.find (fn {path, ...} => path = script) (#files record))
    (* The action the script makes now, worked out while the cone's stats
       are checked: nothing is sent unless both pass. *)
    fun action () =
      let
        val at = ref (Time.now ())
        val size = case PR.stamp script of SOME {size, ...} => size | NONE => decline ("cannot stat " ^ script)
        val hash = HolbuildHash.file_sha256 script handle _ => decline ("cannot read " ^ script)
        val _ =
          if SOME hash = recorded_hash then ()
          else
            (HolbuildDependencies.configure_analyser_for_holdir (#holdir tc);
             case HolbuildDependencies.prefetch_cached_with_hash
                    [{cache_path = cache_path, source_path = script, source_hash = hash}] of
                 [SOME now] => if now = deps then () else decline "the script's dependency facts changed"
               | _ => decline ("cannot analyse " ^ script))
        val _ = mark_at at "script"
        val action_text = BP.action_text_of (#action record) hash
        val input_key = HolbuildToolchain.hash_text action_text
        val scratch = map (fn path => (path, HolbuildHash.file_sha256 path handle _ => decline ("cannot read " ^ path)))
                        (#scratch record)
        val text =
          RemoteClient.action_spec_assemble (#spec record)
            {input_key = input_key, action_text = action_text, source_hash = hash,
             source_size = Position.fromInt size, scratch_hashes = map #2 scratch}
        val _ = mark_at at "assemble"
        (* The full path sends no action whose outputs are current here, nor
           one a cache holds: it restores it.  `send` asks the remote cache. *)
        val _ =
          if (case HolbuildBuildExecCheckpointStorage.current_metadata (#metadata record) of
                  SOME text => TheoryActions.metadata_input_key_matches input_key text
                | NONE => false)
          then decline "the theory's outputs are current"
          else if Option.isSome (HolbuildCache.get_action (HolbuildCache.cache_root ()) input_key)
          then decline "a cache holds the action"
          else ()
        val _ = mark_at at "caches"
      in
        {input_key = input_key, hash = hash, scratch = scratch, text = text}
      end
    val action = TheoryActions.start_in_background action
    (* The directories whose stat held, whose entries' modes are checked
       as the plan record's are. *)
    fun cone () =
      let
        val held =
          List.mapPartial
            (fn {path, stamp = recorded, racy, entries} =>
               case PR.stamp path of
                   NONE => decline ("directory vanished: " ^ path)
                 | SOME st =>
                     if not racy andalso same_stamp (st, recorded) then SOME (path, entries)
                     else if (SI.observed_entries path handle SI.Error _ => decline ("cannot list " ^ path)) = entries
                     then NONE
                     else decline ("files added, removed or renamed in " ^ path))
            (#dirs record)
        val kept = Binaryset.addList (Binaryset.empty String.compare, map #path (#files record))
      in
        List.app
          (fn dir =>
             case PR.mode_change (fn path => Binaryset.member (kept, path)) dir of
                 SOME reason => decline reason
               | NONE => ())
          held;
        List.app
          (fn {path, stamp = recorded, racy} =>
             case PR.stamp path of
                 SOME st => if not racy andalso same_stamp (st, recorded) then ()
                            else decline ("extra-input directory changed: " ^ path)
               | NONE => decline ("extra-input directory vanished: " ^ path))
          (#input_dirs record);
        List.foldl
          (fn ({path, stamp = recorded, racy, hash}, held) =>
             if path = script then held
             else
               case PR.stamp path of
                   NONE => decline ("file vanished: " ^ path)
                 | SOME st =>
                     if not racy andalso same_stamp (st, recorded) then held
                     else if (HolbuildHash.file_sha256 path handle _ => decline ("cannot read " ^ path)) = hash then false
                     else decline ("file changed: " ^ path))
          true (#files record)
        before mark "cone"
      end
    (* A change in the cone is the reason given, as without the overlap. *)
    val stamps_held = cone () handle e => (#stop action (); raise e)
    val ({input_key, hash, scratch, text}, _) = #wait action ()
  in
    Ready {input_key = input_key, spec_sha256 = HolbuildHash.string_sha256 text, text = text,
           blobs = (script, hash) :: #blobs record @ scratch,
           script = script, hash = hash, name = #name record, scratch = scratch, plan_size = #plan_size record,
           stamps_held = stamps_held}
  end
  handle Decline reason => Declined reason


(* ---- Deciding, and the sampled comparison ---- *)

datatype fast = Off | Fast of {attempt : attempt, ms : LargeInt.int}

val fast = ref Off
(* The first decline after the fast path was ready: the full path takes
   over then. *)
val late_decline = ref (NONE : string option)
(* The batch the fast path sent, and whether this check also runs the full
   path's comparison. *)
val submitted = ref (NONE : string option)
val sampled = ref false
(* Each compared field, whether it matched, and what differed. *)
val compared = ref ([] : (string * bool) list)
val detail = ref ([] : string list)
val exported_once = ref false
val followed_once = ref false
(* Whether the script changed while the batch ran. *)
val edited = ref false
(* The batch's answer for the fast path's action: "done" or "failed". *)
val fast_state = ref (NONE : string option)

(* One check in sample_every runs the full path's comparison too; a test
   sets HOLBUILD_TEST_RESUBMIT_SAMPLE to 1 for every check, 0 for none. *)
val sample_every = 10

fun sample () =
  case OS.Process.getEnv "HOLBUILD_TEST_RESUBMIT_SAMPLE" of
      SOME "1" => true
    | SOME "0" => false
    | _ => Time.toMicroseconds (Time.now ()) mod LargeInt.fromInt sample_every = 0

fun ready () =
  case !fast of
      Fast {attempt = Ready ready, ...} => if Option.isSome (!late_decline) then NONE else SOME ready
    | _ => NONE

fun note_decline reason =
  case (!fast, !late_decline) of
      (Fast {attempt = Ready _, ...}, NONE) => late_decline := SOME reason
    | _ => ()

fun compare field matched what =
  (compared := (field, matched) :: !compared;
   if matched then () else detail := (field ^ ": " ^ what) :: !detail)

(* A sampled check's full-path export that failed: counted once, and the
   fast path's batch still decides. *)
fun export_failed what =
  (exported_once := true; compare "action_bytes" false ("the full path's export failed: " ^ what))

(* Whether the full path's comparison runs: on a sampled check whose batch
   the fast path sent. *)
fun comparing () = !sampled andalso Option.isSome (!submitted) andalso Option.isSome (ready ())

(* Runs the fast path, timed, for a check that may take it, before the full
   path plans. *)
fun start inputs =
  let
    val began = Time.now ()
    val _ = marked := began
    val attempt = attempt (inputs ())
                  handle Thread.Interrupt => raise Thread.Interrupt
                       | e => Declined ("internal error: " ^ General.exnMessage e)
    val finished = Time.now ()
  in
    HolbuildToolchain.append_timing
      (HolbuildToolchain.phase_line
         {name = "resubmit.fast", status = case attempt of Ready _ => "ok" | Declined _ => "declined",
          start = began, finish = finished});
    fast := Fast {attempt = attempt, ms = Time.toMilliseconds (Time.- (finished, began))}
  end

fun stop () = fast := Off

fun active () = case !fast of Off => false | Fast _ => true

(* Besides uploading them, the batch carries up to inline_files of the
   files its action needs, of at most HolbuildFileUtil.inline_max_bytes
   each, for its worker to take from the coordinator. *)
val inline_files = 4

fun small_file path =
  HolbuildFileUtil.with_input path (fn input =>
    let val bytes = TextIO.inputN (input, HolbuildFileUtil.inline_max_bytes + 1)
    in if size bytes > HolbuildFileUtil.inline_max_bytes then NONE else SOME bytes end)

(* NONE lets the full planning path take over.  A coordinator that refuses
   the batch with inline files as a request it won't take (a 4xx other than
   429), as an older one does, gets it again without them. *)
fun send {spec_dir, jobs} submit =
  case ready () of
      NONE => NONE
    | SOME {input_key, spec_sha256, text, script, hash, name, scratch, ...} =>
        (let
           val remote =
             case HolbuildRemoteCacheConfig.url () of
                 SOME url => HolbuildRemoteCache.remote url
               | NONE => decline "no remote cache"
           val spec = OS.Path.concat (spec_dir, spec_sha256)
           val files = (script, hash) :: scratch
           val hashes = (spec, spec_sha256) :: files
           fun hash_of path =
             case List.find (fn (file, _) => file = path) hashes of
                 SOME (_, hash) => hash
               | NONE => raise Fail ("no hash for " ^ path)
           fun remove () = HolbuildFileUtil.remove_file spec
           val _ = (Base.ensure_dir spec_dir; Base.write_text spec text)
           (* The lookup overlaps the upload, which a hit stops: blobs uploaded for a cached action are harmless. *)
           val hit = ref false
           val cached = TheoryActions.start_in_background (fn () =>
             Option.isSome (HolbuildRemoteCache.get_action remote input_key) andalso (hit := true; true))
           val _ = RemoteClient.upload_spec_files hash_of remote jobs {known = fn _ => false, learn = fn _ => (), stopped = fn () => !hit}
                     (map #1 hashes)
                   handle e => (remove (); #stop cached (); raise e)
           val _ = remove ()
           val _ =
             if #1 (HolbuildToolchain.time_phase "remote_exec.lookup" (#wait cached))
                handle Thread.Interrupt => raise Thread.Interrupt
                     | e => decline ("cannot look the action up in the caches: " ^ General.exnMessage e)
             then decline "a cache holds the action"
             else ()
           (* The bytes uploaded: a file edited since then declines. *)
           val inline =
             List.foldl
               (fn ((path, hash), inline) =>
                  if length inline = inline_files orelse List.exists (fn (h, _) => h = hash) inline then inline
                  else
                    case small_file path of
                        NONE => inline
                      | SOME bytes =>
                          if HolbuildHash.string_sha256 bytes = hash then inline @ [(hash, bytes)]
                          else decline "an edit landed while the check was sent")
               (if size text <= HolbuildFileUtil.inline_max_bytes then [(spec_sha256, text)] else [])
               files
           fun batch inline =
             String.concatWith "\n"
               (RemoteClient.action_batch_header ::
                String.concatWith " " ["action", input_key, HolbuildRemoteCache.remote_action_key input_key, spec_sha256, name] ::
                map RemoteClient.inline_batch_line inline) ^ "\n"
           fun answered (HolbuildRemoteExec.Ok batch_id) = (submitted := SOME batch_id; sampled := sample (); SOME batch_id)
             | answered (HolbuildRemoteExec.Refused {reason, ...}) =
                 decline ("the coordinator refused the fast path's batch: " ^ reason)
           val response = submit (batch inline)
         in
           case (response, inline) of
               (HolbuildRemoteExec.Refused {http_status = SOME status, ...}, _ :: _) =>
                 answered (if status >= 400 andalso status < 500 andalso status <> 429 then submit (batch []) else response)
             | _ => answered response
         end
         handle Decline reason => (note_decline reason; NONE)
              | Thread.Interrupt => raise Thread.Interrupt
              | e => (note_decline ("the fast path's batch was not sent: " ^ General.exnMessage e); NONE))

(* Whether the plan, made while the fast path's batch runs, sends the same
   action: its input key for the theory is ROOT_KEY.  If not, the batch is
   the full path's to replace: the script changed after the fast path read
   it, or the fast path's action differs, which is counted. *)
fun confirm_plan root_key =
  case (ready (), !submitted) of
      (SOME {input_key, script, hash, ...}, SOME _) =>
        if root_key = input_key then (compare "input_key" true ""; true)
        else if (HolbuildHash.file_sha256 script handle _ => "") <> hash then
          (note_decline "an edit landed while the check ran"; false)
        else
          (compare "input_key" false ("plan " ^ root_key ^ ", fast " ^ input_key);
           note_decline "the plan's input key differs"; false)
    | _ => false

(* Whether ROOT's outputs are current here for INPUT_KEY, or a cache holds
   its action: the fast path's own declines once it decides. *)
fun nothing_to_send project root input_key =
  (case HolbuildBuildExecCheckpointStorage.current_metadata (TheoryCache.metadata_path project root) of
       SOME text => TheoryActions.metadata_input_key_matches input_key text
     | NONE => false) orelse
  Option.isSome (HolbuildCache.get_action (HolbuildCache.cache_root ()) input_key) orelse
  (case HolbuildRemoteCacheConfig.url () of
       SOME url => Option.isSome (HolbuildRemoteCache.get_action (HolbuildRemoteCache.remote url) input_key)
     | NONE => false)
  handle Thread.Interrupt => raise Thread.Interrupt | _ => false

(* Compares the full path's first export with the fast path's action, and
   says whether its batch held only ROOT, of which a record can be written.
   Any other batch differs from the fast path's, but for none at all where
   the full path's key for ROOT, ROOT_KEY, is the fast path's and its
   outputs are current or a cache holds its action, which the fast path
   declines as well. *)
fun compare_export project root root_key ({count, lone} : {count : int, lone : RemoteClient.exported_spec option}) =
  if not (active ()) orelse !exported_once then false
  else
    let
      val _ = exported_once := true
      fun differ what = if comparing () then compare "action_bytes" false what else ()
    in
      case (count, lone) of
          (0, _) =>
            ((case ready () of
                  SOME {input_key, ...} =>
                    if root_key <> input_key
                    then differ ("the full path sent 0 actions; input key: plan " ^ root_key ^ ", fast " ^ input_key)
                    else if nothing_to_send project root input_key
                    then note_decline "the theory's outputs are current or a cache holds the action"
                    else differ "the full path sent 0 actions"
                | NONE => ());
             false)
        | (1, SOME (spec as {node, ...})) =>
            if BP.key node <> BP.key root then
              (differ ("the full path sent " ^ BP.logical_name node ^ "'s action"); false)
            else
              ((case (comparing (), ready ()) of
                    (true, SOME {input_key, spec_sha256, text, blobs, ...}) =>
                      let
                        fun sorted pairs = BP.sort_pairs (fn ((a, _), (b, _)) => String.compare (a, b)) pairs
                        val what =
                          List.mapPartial (fn (differs, field) => if differs then SOME field else NONE)
                            [(input_key <> #input_key spec, "input key"),
                             (spec_sha256 <> #spec_sha256 spec orelse text <> #text spec, "spec"),
                             (sorted blobs <> sorted (#blobs spec), "blobs")]
                      in
                        compare "action_bytes" (null what) (String.concatWith ", " what ^ " differ")
                      end
                  | _ => ());
               true)
        | _ => (differ ("the full path sent " ^ Int.toString count ^ " actions"); false)
    end

(* The batch's state for an action; the fast path's own is kept. *)
fun observe_action (key, state) =
  case ready () of
      SOME {input_key, ...} => if key = input_key andalso (state = "done" orelse state = "failed")
                               then fast_state := SOME state else ()
    | NONE => ()

(* After the first batch is followed, on a sampled check, whether the
   script is still the one the fast path read: one that changed has the
   tail report on bytes no longer there, so the outcomes aren't compared.
   The batch still decided the check. *)
fun check_followed () =
  if !followed_once orelse not (comparing ()) then ()
  else
    (followed_once := true;
     case ready () of
         SOME {script, hash, ...} =>
           (HolbuildHolSharedCache.wait_test_gate "HOLBUILD_TEST_RESUBMIT_FOLLOWED_GATE";
            if (HolbuildHash.file_sha256 script handle _ => "") = hash then ()
            else (edited := true; detail := "outcomes: not compared, an edit landed while the check ran" :: !detail))
       | NONE => ())

(* The outcomes of a sampled check, compared at exit: the fast path's is
   the batch's answer for its action; the full path's is what the command
   reported.  A test names in HOLBUILD_TEST_RESUBMIT_SHADOW_PERTURB the
   fields whose fast value it spoils, to see each mismatch counted. *)
fun compare_outcomes () =
  if not (comparing ()) then ()
  else if !edited then ()
  (* A build that stopped before the full path's export, as when it was
     interrupted or failed to plan, made no choice to compare; one that
     passed without exporting sent nothing the fast path would have. *)
  else if not (!exported_once) then
    if !HolbuildCommandSummary.exit_code = 0
    then compare "action_bytes" false "the full path exported no action"
    else detail := "outcomes: not compared, the build stopped before the full path's export" :: !detail
  else if not (List.exists (fn (field, matched) => field = "action_bytes" andalso matched) (!compared)) then ()
  (* A batch that never finished the action, as when the build was
     interrupted, or the batch cancelled or abandoned for a local build,
     gave no answer for it: the build's outcome then comes of the caller or
     of what the tail both paths share did instead. *)
  else if not (Option.isSome (!fast_state)) then
    detail := "outcomes: not compared, the batch didn't finish the action" :: !detail
  else
    let
      val perturbed =
        String.tokens (fn c => c = #",") (getOpt (OS.Process.getEnv "HOLBUILD_TEST_RESUBMIT_SHADOW_PERTURB", ""))
      fun fast field value = if List.exists (fn f => f = field) perturbed then value ^ "~" else value
      val exit = !HolbuildCommandSummary.exit_code
      val full_verdict = case exit of 0 => "pass" | 1 => "fail" | _ => "none"
      (* The tail both paths share makes the batch's answer the build's,
         except where it asks for a local build (exit 75): a failure it
         can't report here, such as a worker out of memory, whose log it
         can't fetch.  That comes of the batch, not of the action, so the
         fast path would report it too. *)
      val local_build = exit = 75
      val fast_verdict =
        if local_build then "none"
        else case !fast_state of SOME "done" => "pass" | SOME "failed" => "fail" | _ => "none"
      val fast_exit =
        if local_build then "75" else case fast_verdict of "pass" => "0" | "fail" => "1" | _ => "none"
      fun field name full fast_value =
        let val fast_value = fast name fast_value
        in compare name (full = fast_value) ("full " ^ full ^ ", fast " ^ fast_value) end
    in
      field "verdict" full_verdict fast_verdict;
      field "exit_status" (Int.toString exit) fast_exit
    end

(* The command summary's resubmit_shadow: "submitted" when the fast path's
   batch decided the check, with whether it was sampled, else "declined"
   with the reason the full path decided it. *)
fun summary_fields () =
  case !fast of
      Off => []
    | Fast {attempt, ms} =>
        let
          val _ = compare_outcomes ()
          val fields = rev (!compared)
          val matches = length (List.filter #2 fields)
          val reason =
            case (attempt, !late_decline) of
                (Declined reason, _) => SOME reason
              | (_, SOME reason) => SOME reason
              | _ => NONE
        in
          [J.json_object_field "resubmit_shadow"
             ([J.json_string_field "state" (if Option.isSome reason then "declined" else "submitted")] @
              J.json_optional_string_field "reason" reason @
              [J.json_bool_field "sampled" (!sampled),
               J.json_int_field "fast_ms" (LargeInt.toInt ms),
               J.json_int_field "matches" matches,
               J.json_int_field "mismatches" (length fields - matches),
               J.json_object_field "fields"
                 (map (fn (name, matched) => J.json_string_field name (if matched then "match" else "mismatch")) fields)] @
              (case !detail of [] => [] | details => [J.json_string_field "detail" (String.concatWith "; " (rev details))]))]
        end

val _ = HolbuildCommandSummary.extra_fields := summary_fields

end
