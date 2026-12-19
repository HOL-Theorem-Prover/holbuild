structure HolbuildCommandSummary =
struct

structure BP = HolbuildBuildPlan
structure PR = HolbuildPlanRecord
structure J = HolbuildStatus

val started = ref Time.zeroTime
val exit_code = ref 1
val destination = ref (NONE : string option)
(* What the command is, when it is no build. *)
val command_kind = ref (NONE : string option)
val call_id = ref (NONE : string option)
val call_cursor = ref (NONE : LargeInt.int option)
val call_fleet = ref (NONE : {coordinator : string, curl_config : string option} option)

fun record_call_fleet url =
  let
    fun absolute path =
      if OS.Path.isAbsolute path then path else OS.FileSys.getDir () ^ "/" ^ path
  in
    Option.app (fn coordinator =>
      call_fleet := SOME
        {coordinator = coordinator, curl_config = Option.map absolute (HolbuildRemoteExec.curl_config_path ())})
      (HolbuildRemoteExec.call_coordinator_url url)
  end

val plans = ref ([] : string list)
val follows = ref ([] : string list)
(* Each batch the coordinator accepted, and when. *)
val submissions = ref ([] : string list)
val client_phases = ref ([] : string list)
val batches = ref (Binaryset.empty String.compare)
val local_actions = ref ([] : string list)
val actions = ref (Binarymap.mkDict String.compare : (string, string) Binarymap.dict)
val counts = Array.array (4, 0)
(* The failed theories, in the order they failed, at most max_failures:
   each one's label, whether its diagnostic was seen, and its record. *)
val failures = ref ([] : (string * bool * string) list)
val max_failures = 20
val first_failure = ref (NONE : Time.time option)
(* Fields a later part of holbuild adds to the summary, made at exit. *)
val extra_fields = ref (fn () => [] : string list)
val mutex = Mutex.mutex ()

(* Polling cannot certify that no execution occurred between snapshots. *)
fun fleet_history_complete () = Binaryset.isEmpty (!batches) andalso Binarymap.numItems (!actions) = 0

fun object fields = "{" ^ String.concatWith "," fields ^ "}"
fun array values = "[" ^ String.concatWith "," values ^ "]"
fun number name n = "\"" ^ name ^ "\":" ^ LargeInt.toString n
fun timestamp name t = number name (Time.toMilliseconds t)

fun call_fields () =
  J.json_optional_string_field "call_id" (!call_id) @
  J.json_optional_field number "call_cursor" (!call_cursor) @
  (case !call_fleet of
       NONE => []
     | SOME {coordinator, curl_config} =>
         J.json_string_field "call_coordinator" coordinator ::
         J.json_optional_string_field "call_curl_config" curl_config)
fun pid () = LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())))

fun locked f =
  (Mutex.lock mutex; (f () before Mutex.unlock mutex)
   handle e => (Mutex.unlock mutex; raise e))

fun best_effort f =
  f () handle IO.Io _ => () | OS.SysErr _ => () | PR.Unencodable _ => ()

fun outcome result = locked (fn () =>
  let val i = case result of J.Built => 0 | J.Restored => 1
              | J.RestoredRemote => 2 | J.UpToDate => 3
  in Array.update (counts, i, Array.sub (counts, i) + 1) end)

(* These are diagnostic snapshots of the sources actually planned, not
   transitive action keys. Keep observations across changes of target. *)
fun read_sources path =
  case PR.read_optional path of
      NONE => NONE
    | SOME text =>
        let fun add ([key, hash], map) = Binarymap.insert (map, key, hash)
              | add (_, map) = map
        in SOME (List.foldl add (Binarymap.mkDict String.compare) (PR.lines_fields text)) end

fun kind node =
  case #kind (BP.source_of node) of
      HolbuildSourceIndex.TheoryScript => "theory"
    | HolbuildSourceIndex.Sml => "sml"
    | HolbuildSourceIndex.Sig => "sig"

(* Records a plan's ENTRY in the summary of a command in ROOT. *)
fun add_plan root entry =
  (plans := entry :: !plans;
   if Option.isSome (!destination) then () else
     destination := SOME (OS.Path.concat (root, ".holbuild/commands/" ^
       LargeInt.toString (Time.toMicroseconds (!started)) ^ "-" ^ pid () ^ ".json")))

local

fun source_json {package, path, name, kind, hash, affected} = object
  [J.json_string_field "package" package,
   J.json_string_field "path" path,
   J.json_string_field "name" name,
   J.json_string_field "kind" kind,
   J.json_string_field "sha256" hash,
   (case affected of
        NONE => "\"affected_theories_in_plan\":null"
      | SOME count => J.json_int_field "affected_theories_in_plan" count)]

fun plan_json {root, cold, selected, complete, universe, changed, newly_observed} = object
  [J.json_string_field "project" root,
   J.json_bool_field "cold_worktree" cold,
   J.json_int_field "selected_sources" selected,
   J.json_bool_field "source_hashes_complete" complete,
   J.json_int_field "universe_sources" universe,
   J.json_string_field "cone_scope" "requested_plan_including_self",
   "\"changed_sources\":" ^ array changed,
   "\"newly_observed_sources\":" ^ array newly_observed]

in

fun observe_plan project plan = best_effort (fn () =>
  let
    val root = HolbuildProject.artifact_root project
    val state = OS.Path.concat (root, ".holbuild/command-sources")
    val old = read_sources state
    val previous = getOpt (old, Binarymap.mkDict String.compare)
    val selected = BP.selected_nodes plan
    (* Observe the planner's hashes without preparing outputs or invoking generators. *)
    val hashes = !(#hashes (BP.analysis_state plan))
    fun observed node =
      Option.map (fn hash => (node, hash))
        (Binarymap.peek (hashes, HolbuildComponentProvider.analysis_key (BP.source_of node)))
    val current = List.mapPartial observed selected
    val known = previous
    val updated = List.foldl (fn ((node, hash), map) => Binarymap.insert (map, BP.key node, hash)) known current
    val nodes = List.foldl (fn (node, map) => Binarymap.insert (map, BP.key node, node))
                          (Binarymap.mkDict String.compare) selected
    fun cone node =
      let
        fun visit ([], seen) = seen
          | visit (key :: rest, seen) =
              if Binaryset.member (seen, key) then visit (rest, seen)
              else
                let val next = case Binarymap.peek (nodes, key) of NONE => []
                      | SOME current => map #from_node (BP.reverse_dependency_edges plan current)
                in visit (next @ rest, Binaryset.add (seen, key)) end
        val reached = visit ([BP.key node], Binaryset.empty String.compare)
      in length (List.filter (fn n => kind n = "theory" andalso Binaryset.member (reached, BP.key n)) selected) end
    fun classify (item as (node, hash), (changed, unseen)) =
      case Binarymap.peek (previous, BP.key node) of
          NONE => (changed, item :: unseen)
        | SOME old_hash =>
            if old_hash = hash then (changed, unseen) else (item :: changed, unseen)
    val (changed, unseen) = List.foldr classify ([], []) current
    fun source affected (node, hash) =
      source_json {package = BP.package node, path = BP.relative_path node,
                   name = BP.logical_name node, kind = kind node, hash = hash,
                   affected = affected node}
    val selected_count = length selected
    val entry = plan_json
      {root = root, cold = not (Option.isSome old), selected = selected_count,
       complete = length current = selected_count, universe = length (BP.universe_nodes plan),
       changed = map (source (SOME o cone)) changed,
       newly_observed = map (source (fn _ => NONE)) unseen}
    val text = String.concat (map (fn (key, hash) => PR.line "" [PR.check_text key, hash]) (Binarymap.listItems updated))
    val _ = PR.write_record state text
  in
    add_plan root entry
  end)

(* For a check that reports its one theory's failure without planning: the
   theory ROOT_KEY (PACKAGE, PATH, NAME) of a plan that selected SELECTED of
   UNIVERSE sources, its script now HASH, as observe_plan would record it.
   Every other source of that plan is taken as an earlier plan observed
   it (the caller makes sure none moved since its re-submit record was
   written), so this needs the theory in .holbuild/command-sources; false,
   recording nothing, without it. *)
fun observe_resubmit_plan project {root_key, package, path, name, hash, selected, universe} = locked (fn () =>
  let
    val root = HolbuildProject.artifact_root project
    val state = OS.Path.concat (root, ".holbuild/command-sources")
  in
    case Option.mapPartial (fn known => Binarymap.peek (known, root_key)) (read_sources state) of
        NONE => false
      | SOME old_hash =>
          let
            val changed =
              if old_hash = hash then []
              else [source_json {package = package, path = path, name = name,
                                 kind = "theory", hash = hash, affected = SOME 1}]
            val entry = plan_json
              {root = root, cold = false, selected = selected, complete = true,
               universe = universe, changed = changed, newly_observed = []}
            (* A later line overrides an earlier one (read_sources), so a
               changed hash is one line more rather than the file rewritten. *)
            fun append () =
              let val out = TextIO.openAppend state
              in
                TextIO.output (out, PR.line "" [PR.check_text root_key, hash])
                handle e => (TextIO.closeOut out; raise e);
                TextIO.closeOut out
              end
          in
            if null changed then () else append ();
            add_plan root entry;
            true
          end
  end
  handle IO.Io _ => false | OS.SysErr _ => false | PR.Unencodable _ => false)

end

(* Records theory LABEL's failure as soon as it is seen, so that a build
   stopped after it still records it.  DETAIL holds the record's fields; a
   record from the diagnostic (DIAGNOSED) replaces one from the fleet's
   failure kind alone.  If the diagnostic is unknown, its kind is retained. *)
fun record_failure label diagnosed detail = locked (fn () =>
  let
    val record = object (J.json_string_field "theory" label :: detail)
    fun replace (entry as (name, seen, _)) =
      if name = label andalso diagnosed andalso not seen then
        let
          val current_kind =
            getOpt (HolbuildRemoteExec.json_string_field "kind" record, "unknown")
          val previous_kind =
            getOpt (HolbuildRemoteExec.json_string_field "kind" (#3 entry), "unknown")
          val replacement =
            if current_kind <> "unknown" orelse previous_kind = "unknown" then record
            else object
              (J.json_string_field "theory" label ::
               map (fn field =>
                 if field = J.json_string_field "kind" "unknown" then
                   J.json_string_field "kind" previous_kind
                 else field) detail)
        in
          (name, true, replacement)
        end
      else entry
  in
    if Option.isSome (!first_failure) then () else first_failure := SOME (Time.now ());
    if List.exists (fn (name, _, _) => name = label) (!failures) then failures := map replace (!failures)
    else if length (!failures) < max_failures then failures := !failures @ [(label, diagnosed, record)]
    else ()
  end)

fun observe_failure (label, message) =
  let val lines = String.fields (fn c => c = #"\n") message
  in
    record_failure label true
      (J.json_string_field "kind" (J.failure_kind message) ::
       J.json_optional_string_field "theorem" (J.theorem_from_lines lines) @
       J.json_optional_int_field "line" (Option.map #line (J.source_location_from_lines lines)) @
       [J.json_string_field "error" (J.failure_error message)])
  end

(* LINE with its inline log, up to 128 KiB of hex, made null. *)
fun without_inline_log line =
  let val key = "\"log_inline\""
  in
    case HolbuildStatus.find_substring key line of
        NONE => line
      | SOME start =>
          let val value = Substring.dropl (fn c => Char.isSpace c orelse c = #":") (Substring.extract (line, start + size key, NONE))
          in
            case Substring.getc value of
                SOME (#"\"", hex) =>
                  String.substring (line, 0, start) ^ key ^ ":null" ^
                  Substring.string (Substring.triml 1 (Substring.dropl (fn c => c <> #"\"") hex))
              | _ => line
          end
  end

fun observe_local_action {action, attempt, theory, file, deps} = locked (fn () =>
  local_actions := object
    ["\"action\":" ^ object
      [J.json_string_field "input_key" action,
       J.json_string_field "proof_lease" attempt,
       J.json_string_field "theory" theory,
       "\"proof_source\":" ^ object [J.json_string_field "file" file, J.json_string_field "deps" deps]]]
    :: !local_actions)

fun observe_action (batch, line) =
  let
    val field = fn name => HolbuildRemoteExec.json_string_field name line
    val key = getOpt (field "input_key", "")
    val attempt = getOpt (HolbuildRemoteExec.json_int_field "attempts" line, 0)
    val began = HolbuildRemoteExec.json_int_field "started" line
    val identity = batch ^ "\000" ^ key
    (* A refunded attempt's count comes back with its next lease, a new run: its claim time tells them apart. *)
    val attempt_id = "attempt\000" ^ LargeInt.toString attempt ^ "\000" ^ getOpt (field "last_claimed_at", "")
    val reported = Option.isSome (field "deps_heap")
    (* A running action's deps_heap is where its current attempt last started a HOL run, so a later report replaces an
       earlier one; any other observation is kept as first seen. *)
    fun retain {replace} suffix observation action =
      let val id = identity ^ "\000" ^ suffix
      in if not replace andalso Option.isSome (Binarymap.peek (!actions, id)) then () else
           actions := Binarymap.insert (!actions, id, object
             [J.json_string_field "batch_id" batch,
              J.json_string_field "observation" observation,
              J.json_string_field "deps_heap" (getOpt (field "deps_heap", "unknown")),
              "\"action\":" ^ action])
      end
    val raw = without_inline_log (Substring.string (Substring.dropr Char.isSpace (Substring.full line)))
    val marker = object [J.json_string_field "input_key" key,
      J.json_string_field "state" "running", number "attempts" attempt]
    val failure_fields = List.mapPartial (fn name =>
      case field name of SOME text => if text = "" then NONE else SOME (J.json_string_field name text)
                       | NONE => NONE) ["last_failure", "failure_detail", "log_sha256"]
    val theory = getOpt (field "theory", key)
  in
    (* The coordinator names a theory <package>:<theory>; local failures by
       its logical name. *)
    if field "state" = SOME "failed" orelse
       (field "state" = SOME "cancelled" andalso field "last_failure" = SOME "deadline") then
      record_failure (Substring.string (#2 (Substring.splitr (fn c => c <> #":") (Substring.full theory)))) false
        [J.json_string_field "kind" (getOpt (field "last_failure", "internal"))]
    else ();
    (* A retry snapshot may be the only observation of the preceding result.
       Retain that payload independently, without assigning it to an attempt. *)
    (case began of
         SOME ms => retain {replace = false} ("result\000" ^ LargeInt.toString ms) "result" raw
       | NONE =>
           if not (null failure_fields) then
             retain {replace = false} ("untimed-failure\000" ^ HolbuildSha256.string_hex (object failure_fields)) "untimed" raw
           else if field "state" = SOME "running" then () else
             retain {replace = false} ("untimed\000" ^ HolbuildSha256.string_hex raw) "untimed" raw);
    case field "state" of
        SOME "running" => retain {replace = reported} attempt_id "attempt" marker
      (* A cancel stopped the attempt; its line still says where the attempt's last run started. *)
      | SOME "cancelled" =>
          if reported andalso Option.isSome (Binarymap.peek (!actions, identity ^ "\000" ^ attempt_id)) then
            retain {replace = true} attempt_id "attempt" marker
          else ()
      | _ => ()
  end

fun observe_follow (batch, start, finish) =
  (batches := Binaryset.add (!batches, batch);
   follows := object [J.json_string_field "batch_id" batch,
     timestamp "started_at_ms" start, timestamp "ended_at_ms" finish] :: !follows)

fun observe_submission batch =
  (batches := Binaryset.add (!batches, batch);
   submissions := object [J.json_string_field "batch_id" batch, timestamp "submitted_at_ms" (Time.now ())] :: !submissions)

fun observe_phase (name, start, finish) = locked (fn () =>
  client_phases := object [J.json_string_field "name" name,
    timestamp "started_at_ms" start, timestamp "ended_at_ms" finish] :: !client_phases)

fun write_call_record path text =
  let
    fun publish (paths as {old, new}) =
      ((Posix.FileSys.link paths; HolbuildFileUtil.remove_file old)
       handle e as OS.SysErr (_, SOME code) =>
         if code = Posix.Error.exist then
           let
             fun open_file () = Posix.FileSys.openf (new, Posix.FileSys.O_WRONLY, Posix.FileSys.O.nonblock)
           in
             ignore (HolbuildFileLock.with_regular_exclusive {path = new, open_file = open_file}
               (fn _ => OS.FileSys.rename paths));
             HolbuildFileUtil.remove_file old
           end
         else raise e)
  in
    HolbuildFileUtil.ensure_parent path;
    HolbuildFileUtil.write_text_atomic_using publish path text
  end

local

(* Diagnostic output can contain arbitrary bytes. Keep valid UTF-8 runs intact. *)
fun replace_invalid_utf8 text =
  let
    val n = size text
    fun byte i = Char.ord (String.sub (text, i))
    fun in_range i lo hi =
      i < n andalso (let val b = byte i in lo <= b andalso b <= hi end)
    fun continuation i = in_range i 0x80 0xBF
    fun width i =
      let val lead = byte i
      in
        if lead < 0x80 then 1
        else if lead < 0xC2 then 0
        else if lead < 0xE0 then
          if continuation (i + 1) then 2 else 0
        else if lead < 0xF0 then
          if in_range (i + 1) (if lead = 0xE0 then 0xA0 else 0x80)
                               (if lead = 0xED then 0x9F else 0xBF)
             andalso continuation (i + 2) then 3 else 0
        else if lead <= 0xF4 then
          if in_range (i + 1) (if lead = 0xF0 then 0x90 else 0x80)
                               (if lead = 0xF4 then 0x8F else 0xBF)
             andalso continuation (i + 2) andalso continuation (i + 3) then 4 else 0
        else 0
      end
    fun scan start i parts =
      if i = n then
        if start = 0 then text
        else String.concat (rev (String.extract (text, start, NONE) :: parts))
      else
        case width i of
            0 => scan (i + 1) (i + 1) ("\239\191\189" :: String.substring (text, start, i - start) :: parts)
          | len => scan start (i + len) parts
  in
    scan 0 0 []
  end

in

fun finish () = best_effort (fn () =>
  case !destination of
      NONE => ()
    | SOME path =>
        let
          val (ended, phases) = locked (fn () => (Time.now (), rev (!client_phases)))
          val write = if !command_kind = SOME "call" then write_call_record else PR.write_record
          val summary = object
          ([J.json_string_field "schema" "holbuild-command-v1",
           J.json_string_field "version" HolbuildVersion.version] @
           (case !command_kind of SOME kind => [J.json_string_field "kind" kind] | NONE => []) @
          [timestamp "started_at_ms" (!started), timestamp "ended_at_ms" ended,
           J.json_int_field "exit_code" (!exit_code),
           J.json_int_field "local_hol_starts" (HolbuildHolSharedCache.local_hol_starts ()),
           "\"plans\":" ^ array (rev (!plans)),
           "\"fleet_submissions\":" ^ array (rev (!submissions)),
           "\"client_phases\":" ^ array phases,
           "\"fleet_follows\":" ^ array (rev (!follows)),
           "\"fleet_batches\":" ^ array (map (fn id => "\"" ^ J.json_escape id ^ "\"") (Binaryset.listItems (!batches))),
           J.json_bool_field "fleet_history_complete" (fleet_history_complete ()),
           "\"fleet_actions\":" ^ array (map #2 (Binarymap.listItems (!actions))),
           "\"local_actions\":" ^ array (rev (!local_actions)),
           "\"failures\":" ^ array (map #3 (!failures))] @
          (case !first_failure of SOME t => [timestamp "first_failure_at_ms" t] | NONE => []) @
          [J.json_object_field "local_outcomes"
             (ListPair.mapEq (fn (name, i) => J.json_int_field name (Array.sub (counts, i)))
               (["built", "restored_local", "restored_remote", "up_to_date"], [0, 1, 2, 3]))] @
          call_fields () @ !extra_fields ()) ^ "\n"
        in
          write path (replace_invalid_utf8 summary)
        end)

end

fun initialize () =
  (started := Time.now ();
   destination := (case (OS.Process.getEnv "HOLBUILD_COMMAND_RECORD", OS.Process.getEnv "HOLBUILD_COMMAND_RECORD_PID") of
       (SOME path, SOME expected) => if expected = pid () then SOME path else NONE
     | _ => NONE);
   HolbuildToolchain.set_phase_observer observe_phase;
   J.command_outcome := outcome;
   J.command_failure := observe_failure;
   HolbuildRemoteExec.command_action := observe_action;
   HolbuildRemoteExec.command_follow := observe_follow;
   HolbuildRemoteExec.command_batch := observe_submission;
   OS.Process.atExit finish)

end
