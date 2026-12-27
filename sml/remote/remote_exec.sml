structure HolbuildRemoteExec =
struct

(* Client of a remote-execution coordinator: submits an action batch, as
   `action-spec --upload` prints it, and follows the batch's events until it
   finishes.  A curl config file named by HOLBUILD_REMOTE_EXEC_CURL_CONFIG
   supplies the coordinator's credentials (an `Authorization: Bearer`
   header), so they never appear on a command line.  A batch is submitted,
   followed and cancelled through the remote cache's libcurl client when it
   is loaded and the config holds only headers. Other requests use the curl
   command, as does cancellation while the libcurl pool is full.
   See docs/remote-builds.md. *)

(* A step that yields text (a batch, a batch id) or says why it couldn't,
   with the coordinator's HTTP status when it answered one. *)
datatype attempt = Ok of string | Refused of {reason : string, http_status : int option}

(* A final action failure and its worker log, when one was uploaded.  THEORY
   is the action's `package:theory`, as the coordinator names it. *)
type scan_log = {primary_end : int, trailer_start : int}

type action_failure = {input_key : string, theory : string, kind : string, log_sha256 : string option,
                       scan_log : scan_log option}
val cache_evicted = "cache-evicted"

fun lease_expired kind = kind = "lease expired" orelse String.isPrefix "lease expired " kind

fun keeps_execution_log NONE = true
  | keeps_execution_log (SOME kind) =
      kind = "deadline" orelse kind = cache_evicted orelse lease_expired kind

datatype outcome = Done
                 | Failed of string * action_failure list
                 | Cancelled of action_failure list * action_failure list
                   (* someone cancelled the batch: its stopped actions with a
                      worker log, and the actions that had failed before *)
                 | Unfollowable of string * action_failure list (* the coordinator won't stream it; it may still run *)
                 | Unreachable of string * action_failure list  (* the coordinator couldn't be asked *)

(* How many of a batch's actions are done, of how many, as its events last
   said. *)
type progress = {built : int, total : int}

val command_action = ref (fn (_ : string * string) => ())
val command_follow = ref (fn (_ : string * Time.time * Time.time) => ())
val command_batch = ref (fn (_ : string) => ())

(* The shared heap key each action's latest result named, by input key. *)
val heap_keys = ref (Binarymap.mkDict String.compare : (string, string) Binarymap.dict)
val heap_keys_mutex = Mutex.mutex ()
fun with_heap_keys f =
  (Mutex.lock heap_keys_mutex; (f () before Mutex.unlock heap_keys_mutex)
   handle e => (Mutex.unlock heap_keys_mutex; raise e))
fun heap_key input_key = with_heap_keys (fn () => Binarymap.peek (!heap_keys, input_key))

val connect_timeout_seconds = 10
val request_max_time_seconds = 60
(* Waits before each retry of a request the coordinator couldn't answer (a
   submission answered 5xx or 429, an event stream that broke without
   delivering a state change): doubling up to 8 seconds, almost six minutes
   in all, long enough to ride out a coordinator restart such as an image
   upgrade (which pulls the new image first), or the move to a replacement
   instance.  Tests shorten them
   with HOLBUILD_TEST_RETRY_DELAYS, comma-separated seconds. *)
fun retry_delays_seconds () =
  case OS.Process.getEnv "HOLBUILD_TEST_RETRY_DELAYS" of
      SOME text => List.mapPartial Int.fromString (String.tokens (fn c => c = #",") text)
    | NONE => [1, 2, 4] @ List.tabulate (43, fn _ => 8)

fun retry_after delay = OS.Process.sleep (Time.fromSeconds (Int.toLarge delay))

fun curl_config_args () =
  case OS.Process.getEnv "HOLBUILD_REMOTE_EXEC_CURL_CONFIG" of
      SOME path => ["-K", path]
    | NONE => []

fun curl_args url options =
  ["-q", "-sS", "--connect-timeout", Int.toString connect_timeout_seconds] @
  curl_config_args () @ options @ [url]

(* The coordinator's headers from HOLBUILD_REMOTE_EXEC_CURL_CONFIG, when
   libcurl can send its requests: SOME [] without a config.  NONE leaves them
   to the curl command: the remote cache doesn't use libcurl, or the config
   isn't a regular file (a pipe can be read only once), can't be read, or
   holds what only the curl command knows, an option other than `header` or a
   header file (`@path`). *)
fun headers_from_file path =
  let
    val options = HolbuildRemoteCacheConfig.parse_curl_config (HolbuildFileUtil.read_regular_text path)
    fun header (name, value) =
      name = "header" andalso not (String.isPrefix "@" value) andalso
      not (CharVector.exists (fn c => c = #"\r" orelse c = #"\n" orelse c = #"\000") value)
  in
    if List.all header options then SOME (map #2 options) else NONE
  end
  handle HolbuildRemoteCacheConfig.Error _ => NONE | IO.Io _ => NONE | OS.SysErr _ => NONE

fun curl_config_path () = OS.Process.getEnv "HOLBUILD_REMOTE_EXEC_CURL_CONFIG"

fun libcurl_headers () =
  if not (HolbuildRemoteCacheConfig.uses_libcurl ()) then NONE
  else case curl_config_path () of NONE => SOME [] | SOME path => headers_from_file path

(* Sends a request through libcurl with HEADERS, passing each line of the
   response to on_line as HolbuildSpawn.run_lines passes the curl command's
   output, a transport error, as the curl command prints it, ending the last.
   BODY, if any, is POSTed.  Returns the HTTP status, 0 when no answer
   came. *)
fun libcurl_lines admission headers {url, body, max_time} on_line =
  let
    val partial = ref ""
    fun on_data text =
      let
        fun lines [last] = partial := last
          | lines (line :: rest) = (on_line (line ^ "\n"); lines rest)
          | lines [] = ()
      in
        lines (String.fields (fn c => c = #"\n") (!partial ^ text))
      end
    val {status, failure} =
      HolbuildHttp.stream NONE admission
        {url = url, headers = headers, body = body, connect_timeout = connect_timeout_seconds,
         max_time = max_time, on_data = on_data}
      handle HolbuildHttp.Error message => {status = 0, failure = SOME message}
    val last = !partial ^ Option.getOpt (failure, "")
  in
    if last = "" then () else on_line last;
    status
  end

fun libcurl_response admission headers request =
  let
    val lines = ref []
    val status = libcurl_lines admission headers request (fn line => lines := line :: !lines)
  in
    (String.tokens (fn c => c = #"\n") (String.concat (rev (!lines))), status)
  end

fun endpoint base path =
  (if String.isSuffix "/" base then String.substring (base, 0, size base - 1) else base) ^ path

fun call_coordinator_url url =
  let
    val scheme = String.map Char.toLower (Substring.string (Substring.takel (fn c => c <> #":") (Substring.full url)))
    val prefix = scheme ^ "://"
    val rest =
      if (scheme = "https" orelse scheme = "http") andalso
         String.isPrefix "://" (String.extract (url, size scheme, NONE))
      then String.extract (url, size prefix, NONE)
      else ""
    val authority = Substring.takel (fn c => c <> #"/") (Substring.full rest)
    fun invalid c = Char.isSpace c orelse Char.isCntrl c orelse
                    c = #"\\" orelse c = #"?" orelse c = #"#"
  in
    if Substring.isEmpty authority orelse Substring.isSubstring "@" authority orelse
       CharVector.exists invalid url
    then NONE else SOME (endpoint (prefix ^ rest) "")
  end

fun call_fleet_fields url =
  case call_coordinator_url url of
      NONE => []
    | SOME coordinator =>
        let
          fun absolute path =
            if OS.Path.isAbsolute path then path else OS.FileSys.getDir () ^ "/" ^ path
        in
          HolbuildStatus.json_string_field "call_coordinator" coordinator ::
          HolbuildStatus.json_optional_string_field "call_curl_config" (Option.map absolute (curl_config_path ()))
        end

(* The string value of a field in one JSON object, as the coordinator writes
   it: NONE when the field is missing or not a string.  Only the escapes a
   theory name, state or failure message can carry are decoded. *)
fun json_string_field name text =
  let
    val key = "\"" ^ name ^ "\""
    (* A value can be an inline log of 128 KiB: unescaped runs are taken whole. *)
    fun unescape value acc =
      case Substring.getc value of
          SOME (#"\\", rest) =>
            (case Substring.getc rest of
                 SOME (c, rest) => unescape rest (str (case c of #"n" => #"\n" | #"t" => #"\t" | c => c) :: acc)
               | NONE => NONE)
        | SOME (#"\"", _) => SOME (String.concat (rev acc))
        | SOME _ =>
            let val (run, rest) = Substring.splitl (fn c => c <> #"\\" andalso c <> #"\"") value
            in unescape rest (Substring.string run :: acc) end
        | NONE => NONE
    val skip_space = Substring.dropl Char.isSpace
  in
    case HolbuildStatus.find_substring key text of
        NONE => NONE
      | SOME start =>
          let val after_key = skip_space (Substring.extract (text, start + size key, NONE))
          in
            case Substring.getc after_key of
                SOME (#":", value) =>
                  (case Substring.getc (skip_space value) of
                       SOME (#"\"", rest) => unescape rest []
                     | _ => NONE)
              | _ => NONE
          end
  end

fun decode_base64 error text =
  let
    fun digit c =
      if c >= #"A" andalso c <= #"Z" then ord c - ord #"A"
      else if c >= #"a" andalso c <= #"z" then ord c - ord #"a" + 26
      else if Char.isDigit c then ord c - ord #"0" + 52
      else case c of #"+" => 62 | #"/" => 63 | _ => raise error "invalid Base64 in a call frame"
    val n = size text
    val padding = if String.isSuffix "==" text then 2 else if String.isSuffix "=" text then 1 else 0
    fun at i = digit (String.sub (text, i))
    fun octet i =
      let val start = 4 * (i div 3) + i mod 3
          val scale = case i mod 3 of 0 => 4 | 1 => 16 | _ => 64
      in chr ((at start * scale + at (start + 1) div (64 div scale)) mod 256) end
  in
    if n mod 4 <> 0 then raise error "invalid Base64 length in a call frame"
    else CharVector.tabulate (3 * (n div 4) - padding, octet)
  end


(* The value of an integer field in one JSON object, as the coordinator
   writes it: NONE when the field is missing or not a number. *)
fun json_int_field name text =
  let val key = "\"" ^ name ^ "\""
  in
    case HolbuildStatus.find_substring key text of
        NONE => NONE
      | SOME start =>
          case Substring.getc (Substring.dropl Char.isSpace (Substring.extract (text, start + size key, NONE))) of
              SOME (#":", value) => LargeInt.fromString (Substring.string value)
            | _ => NONE
  end

(* curl's output split into lines, and the HTTP status `-w` appends as the
   last line (0 when no response came). *)
fun split_status output =
  let val lines = String.tokens (fn c => c = #"\n") output
  in
    case rev lines of
        [] => ([], 0)
      | last :: earlier => (rev earlier, Option.getOpt (Int.fromString last, 0))
  end

(* A random batch id in UUID form, for the coordinator to store a batch under. *)
fun new_batch_id () =
  let
    val hex = String.map Char.toLower (HolbuildTempPath.new_token () ^ HolbuildTempPath.new_token ())
    fun part (start, length) = String.substring (hex, start, length)
  in
    String.concatWith "-" [part (0, 8), part (8, 4), part (12, 4), part (16, 4), part (20, 12)]
  end

(* The Holbuild-Checkout id of the project at ROOT on this machine: the same
   path on two machines (CI runners, say) names two checkouts. *)
fun checkout_id root =
  let val host = #2 (valOf (List.find (fn (field, _) => field = "nodename") (Posix.ProcEnv.uname ())))
  in HolbuildHash.string_sha256 ("host=" ^ host ^ "\nroot=" ^ root ^ "\n") end

(* Submits a batch, with QUERY ("" or "?...") after the path; Ok carries
   its id.  A 5xx answer (a proxy's 502-504 while the coordinator restarts,
   or the coordinator's own 500 while it's overloaded) or a 429 is retried after each of retry_delays_seconds, since
   it passes like a restart; other 4xx errors aren't.  An unreachable
   coordinator is retried the same way when WAIT_UNREACHABLE (the caller has
   nothing to fall back to, as under --remote-only), and refused at once
   otherwise, so that a build that can go on locally does.  Every attempt
   names the same batch id, chosen here, so an attempt the coordinator stored
   but never answered (it was slower than request_max_time_seconds, or was
   stopped between storing and answering) leaves no second copy: the
   coordinator answers a repeat with the batch it stored.  CHECKOUT, if
   given, is an opaque id of the client checkout the batch comes from
   (Holbuild-Checkout), which the coordinator keeps its theories' locality
   per, so that one checkout's checks follow its own last host. *)
fun submit_with_query wait_unreachable url params maxheap checkout probe batch_text : attempt =
  let
    val _ = HolbuildOffline.require_online "submit a remote batch"
    val params = params @
                 (case maxheap of SOME n => ["max_heap_mb=" ^ Int.toString n] | NONE => []) @
                 (case probe of SOME mark => ["probe=" ^ Bool.toString mark] | NONE => [])
    val query = if null params then "" else "?" ^ String.concatWith "&" params
    val id = new_batch_id ()
    val target = endpoint url ("/v1/batches" ^ query)
    val request_headers =
      ["Content-Type: text/plain", "Holbuild-Batch-Id: " ^ id] @
      (case checkout of SOME c => ["Holbuild-Checkout: " ^ c] | NONE => [])
    val body = HolbuildTempPath.temporary "remote-exec-batch"
    val _ = HolbuildFileUtil.write_text body batch_text
    (* Read curl configuration again on every attempt. *)
    fun send () =
      case libcurl_headers () of
          SOME headers =>
            libcurl_response HolbuildHttp.WaitForSlot (headers @ request_headers)
              {url = target, body = SOME batch_text, max_time = SOME request_max_time_seconds}
        | NONE =>
            split_status (#output (HolbuildSpawn.run
              {program = "curl",
               args = curl_args target
                        (["--max-time", Int.toString request_max_time_seconds, "-X", "POST"] @
                         List.concat (map (fn header => ["-H", header]) request_headers) @
                         ["--data-binary", "@" ^ body, "-w", "\n%{http_code}"]),
               stderr = HolbuildSpawn.Merge}))
    fun post delays =
      let
        val (lines, status) = send ()
        val text = String.concatWith "\n" lines
        val refusal =
          if status = 0 then
            "could not reach the coordinator at " ^ HolbuildRemoteCache.redact_userinfo url ^
            (if text = "" then "" else ": " ^ text)
          else "coordinator refused the batch (HTTP " ^ Int.toString status ^ "): " ^ text
        val refused = Refused {reason = refusal, http_status = if status = 0 then NONE else SOME status}
      in
        if status = 201 then
          case json_string_field "batch_id" text of
              SOME id => (!command_batch id; Ok id)
            | NONE => Refused {reason = "coordinator answered without a batch_id: " ^ text, http_status = SOME status}
        else if (status = 0 andalso wait_unreachable) orelse status = 429 orelse status >= 500 then
          case delays of
              [] => refused
            | delay :: rest =>
                (HolbuildStatus.message_stderr ("holbuild: " ^ refusal ^ "; retrying\n");
                 retry_after delay;
                 post rest)
        else refused
      end
    val outcome = post (retry_delays_seconds ())
                  handle e => (HolbuildFileUtil.remove_file body; raise e)
  in
    HolbuildFileUtil.remove_file body;
    outcome
  end

val warm_max_time_seconds = 2

(* This POST-only route rejects GET immediately, leaving libcurl a connection
   it can reuse for submission without another TLS handshake. *)
fun warm url =
  if HolbuildOffline.enabled () then ()
  else
    case libcurl_headers () of
        SOME headers =>
          (ignore (libcurl_response HolbuildHttp.NoWait headers
                     {url = endpoint url "/v1/batches", body = NONE, max_time = SOME warm_max_time_seconds})
           handle HolbuildHttp.PoolBusy => ())
      | NONE => ()

fun submit wait_unreachable url maxheap batch_text =
  submit_with_query wait_unreachable url [] maxheap NONE NONE batch_text

(* The input keys of the theories a failed batch's workers could not use,
   when the coordinator failed it for resubmission naming each as
   "theory <input_key>". *)
fun resubmit_theory_keys reason =
  case HolbuildStatus.find_substring "resubmit: " reason of
      NONE => []
    | SOME start =>
        let
          fun scan text =
            case HolbuildStatus.find_substring "theory " text of
                NONE => []
              | SOME i =>
                  let
                    val rest = String.extract (text, i + size "theory ", NONE)
                    val key = Substring.string (Substring.takel Char.isHexDigit (Substring.full rest))
                    val keys = scan rest
                  in
                    if HolbuildHash.valid_hex 64 key then key :: List.filter (fn k => k <> key) keys else keys
                  end
        in
          scan (String.extract (reason, start, NONE))
        end

(* Whether the coordinator failed the batch for resubmission naming a blob a
   worker found missing ("blob <sha256>"), first or among the others. *)
fun resubmit_missing_blob reason =
  case HolbuildStatus.find_substring "resubmit: " reason of
      NONE => false
    | SOME start =>
        let
          fun scan text =
            case HolbuildStatus.find_substring "blob " text of
                NONE => false
              | SOME i =>
                  let val rest = String.extract (text, i + size "blob ", NONE)
                  in
                    HolbuildHash.valid_hex 64 (Substring.string (Substring.takel Char.isHexDigit (Substring.full rest)))
                    orelse scan rest
                  end
        in
          scan (String.extract (reason, start, NONE))
        end

fun report_action line (theory, raw_state, failure, detail, attempts, log) =
  let
    val state = if raw_state = SOME "cancelled" andalso
                   String.isPrefix "skipped because of " (Option.getOpt (failure, ""))
                then "skipped" else Option.getOpt (raw_state, "?")
    (* An action back to waiting, ready or running after a failure is
       being retried: the attempts it has used, its tier, and the log a
       failed attempt left tell a retry loop from a slow proof. *)
    val retried = Option.isSome failure andalso (state = "waiting" orelse state = "ready" orelse state = "running")
    val max_attempts =
      if retried andalso failure = SOME "memory" then json_int_field "max_attempts" line else NONE
    val detail =
      case max_attempts of
          NONE => detail
        | SOME _ =>
            let
              val cause = case json_string_field "cause" line of
                              SOME "poly-out-of-store" => "Poly out of heap"
                            | SOME code => code
                            | NONE => "unknown cause"
              val cap = case json_int_field "max_heap_mb" line of
                            SOME n => " at " ^ LargeInt.toString n ^ " MiB"
                          | NONE => ", heap cap unknown"
            in
              SOME (cause ^ cap ^ (case detail of SOME text => ": " ^ text | NONE => ""))
            end
    val failure_text =
      case (failure, detail) of
          (SOME f, SOME detail) => " (" ^ f ^ ": " ^ detail ^ ")"
        | (SOME f, NONE) => " (" ^ f ^ ")"
        | (NONE, SOME detail) => " (" ^ detail ^ ")"
        | (NONE, NONE) => ""
    val attempt =
      if not retried then ""
      else
        (case attempts of
             SOME n => ", attempts " ^ LargeInt.toString n ^
                       (case max_attempts of SOME total => " of " ^ LargeInt.toString total | NONE => "")
           | NONE => "") ^
        (case json_string_field "tier" line of SOME tier => ", tier " ^ tier | NONE => "")
    (* A cancelled action's log is the one its worker uploaded as it
       stopped it, as at the batch deadline. *)
    val log_text = case log of
                       SOME sha => if state = "failed" orelse state = "cancelled" orelse retried
                                   then ", log /cas/" ^ sha else ""
                     | NONE => ""
  in
    HolbuildStatus.message_stderr ("holbuild: remote " ^ Option.getOpt (theory, "?") ^ ": " ^ state ^ failure_text ^ attempt ^ log_text ^ "\n")
  end

(* Puts a failure's log its event carried into the local blob store, where
   log fetches look first; publish_blob refuses bytes that don't hash to SHA. *)
fun keep_inline_log sha hex =
  case HolbuildFileUtil.hex_to_bytes hex of
      NONE => ()
    | SOME bytes =>
        (let val tmp = HolbuildTempPath.temporary "inline-log"
         in
           ((HolbuildFileUtil.write_text tmp bytes;
             ignore (HolbuildCache.publish_blob (HolbuildCache.cache_root ()) {hash = sha, src = tmp}))
            handle IO.Io _ => () | OS.SysErr _ => ())
           before HolbuildFileUtil.remove_file tmp
         end
         handle OS.SysErr _ => ())

type action_change =
  {key : string, theory : string, state : string, failure : string option, log : string option,
   detail : string option, rebuilt : LargeInt.int option, previous_execution_log : string option option,
   cache_journal : string option, scan_log : scan_log option,
   warn_missing_log : unit -> unit}

fun cancelled_log failure log =
  if String.isPrefix "skipped because of " (Option.getOpt (failure, "")) then NONE else log

fun action_log_metadata read_rebuilt line =
  let
    val input = JSONParser.openString line
    val event = (JSONParser.parse input handle Fail _ => JSON.NULL) before JSONParser.close input
    fun field key (JSON.OBJECT fields) =
          (case List.find (fn (name, _) => name = key) fields of
               SOME (_, value) => value
             | NONE => JSON.NULL)
      | field _ _ = JSON.NULL
    val rebuilt =
      if read_rebuilt then
        (case field "rebuilt" (field "timings" event) of JSON.INT value => SOME value | _ => NONE)
      else NONE
    val previous =
      case field "previous_execution_log_sha256" event of
          JSON.STRING sha => SOME (SOME sha)
        | _ => (case field "previous_execution_log_missing" event of JSON.BOOL true => SOME NONE | _ => NONE)
  in (rebuilt, previous) end

(* Follows a batch's event stream until the batch finishes, printing state
   changes and new memory retries, and passing changed actions to on_change.
   A failed action's log its event carries (log_inline) goes into the local
   blob store first, so a report of the failure needn't fetch it.  A stream
   that breaks (the connection drops,
   or the coordinator answers 5xx while it restarts) is reattached: after a
   second when it delivered a state change, and after each of
   retry_delays_seconds in a row when it delivered none.  Every stream
   starts with the states of all the batch's actions, so a state seen
   before is no change, and a stream that only repeats them before it
   breaks counts against the retries.  The coordinator writes a blank line
   on a quiet stream, so a proxy doesn't close a healthy one for being
   idle.  The coordinator ends a batch at its deadline, so this ends too.  A failed
   batch comes with the action whose proof failed, when one did. *)
fun follow report_events scan_sources accept_completion url batch_id (on_change : action_change -> unit)
    : outcome * progress =
  let
    val followed_at = Time.now ()
    val _ = HolbuildOffline.require_online "follow a remote batch"
    val states = ref (Binarymap.mkDict String.compare)
    val sequence = ref 0
    val scan_cursor = ref (0 : LargeInt.int)
    val names = ref (Binarymap.mkDict String.compare)
    val retried = ref (Binaryset.empty String.compare)
    val memory_retries = ref (Binarymap.mkDict String.compare)
    val warned_missing_logs = ref (Binaryset.empty String.compare)
    val ran = ref (Binaryset.empty String.compare)
    val holds = ref (Binarymap.mkDict String.compare)
    (* Each action's last state and deps_heap: a stopped action's dependency
       heap line prints again when a revoked completion names its heap later. *)
    val heap_lines = ref (Binarymap.mkDict String.compare)
    fun name key = Option.getOpt (Binarymap.peek (!names, key), key)
    fun report key suffix = HolbuildStatus.message_stderr ("holbuild: remote " ^ name key ^ ": " ^ suffix ^ "\n")
    fun warn_missing_log key =
      if Binaryset.member (!warned_missing_logs, key) then ()
      else
        (warned_missing_logs := Binaryset.add (!warned_missing_logs, key);
         HolbuildStatus.message_stderr
           ("holbuild: warning: could not fetch the remote build log for " ^ name key ^
            " (the worker reported no log hash)\n"))
    fun ordered_actions select =
      let
        fun add (key, (position, status, _), results) =
          case select (key, status) of
              NONE => results
            | SOME value => Binarymap.insert (results, position, value)
      in
        map #2 (Binarymap.listItems (Binarymap.foldl add (Binarymap.mkDict Int.compare) (!states)))
      end
    (* An action the deadline stopped failed with its batch. *)
    fun failed_actions include_deadline =
      ordered_actions (fn (key, (state, kind, log, scan_log)) =>
        if state = "failed" orelse (include_deadline andalso state = "cancelled" andalso kind = SOME "deadline") then
          SOME {input_key = key, theory = name key, kind = Option.getOpt (kind, cache_evicted),
                log_sha256 = log, scan_log = scan_log}
        else NONE)
    (* An action stopped by a cancel, or by the batch deadline before a cancel
       ended the batch, with the log its worker uploaded as it stopped it:
       what it printed up to then.  After an earlier attempt failed, the log
       may be that attempt's, if the stopped one uploaded none. *)
    fun stopped_action (key, ("cancelled", failure, log, scan_log)) =
          let fun action kind = Option.map (fn sha =>
                {input_key = key, theory = name key, kind = kind, log_sha256 = SOME sha, scan_log = scan_log})
                  (cancelled_log failure log)
          in
            case failure of
                NONE => action "cancelled"
              | SOME "deadline" =>
                  action (if Binaryset.member (!retried, key)
                          then "stopped at the batch deadline after an earlier attempt failed; the log below may be that attempt's"
                          else "stopped at the batch deadline")
              | SOME earlier => action ("cancelled after an attempt that failed (" ^ earlier ^ "); the log below may be that attempt's")
          end
      | stopped_action _ = NONE
    fun stopped_actions () = ordered_actions stopped_action
    (* A line cut off by a dropped connection, perhaps with curl's error
       after it, is no event. *)
    fun complete line = Substring.isSuffix "}" (Substring.dropr Char.isSpace (Substring.full line))
    fun scan_frame line =
      let
        fun required name =
          case json_string_field name line of
              SOME value => value
            | NONE => raise Fail ("missing " ^ name ^ " in scan frame")
        val cursor = valOf (json_int_field "cursor" line)
        val key = required "input_key"
        fun emit source =
          if not (HolbuildStatus.json_mode ()) then ()
          else
            let
              val kind = required "kind"
              val attempt = required "attempt_token"
              val body = decode_base64 Fail (required "content")
              val json = Substring.string (Substring.dropr Char.isSpace (Substring.full body))
              val fields = String.substring (json, 1, size json - 2)
              fun source_fields () =
                let
                  val worker = valOf (json_string_field "source_file" json)
                  val prefix = HolbuildStatus.json_string_field "source_file" worker ^ ","
                  val rest = if String.isPrefix prefix fields then String.extract (fields, size prefix, NONE)
                             else raise Fail "invalid failure scan source"
                in HolbuildStatus.json_string_field "source_file" source ^ "," ^ rest end
              val (event, fields) =
                if kind = "edit-point-ready" then ("point_ready", fields :: call_fleet_fields url)
                else if kind = "edit-failure" then ("proof_failure", [source_fields ()])
                else raise Fail ("unknown build scan frame " ^ kind)
            in
              HolbuildStatus.emit_json event
                (HolbuildStatus.json_string_field "batch_id" batch_id ::
                 HolbuildStatus.json_string_field "input_key" key ::
                 HolbuildStatus.json_string_field "attempt_token" attempt :: fields)
            end
      in
        if cursor <= !scan_cursor then false
        else
          (Option.app emit (Option.mapPartial (fn sources => sources key) scan_sources);
           scan_cursor := cursor;
           true)
      end
    fun on_line outcome changed others line =
      case (if complete line then json_string_field "type" line else NONE) of
          SOME "action" =>
            let
              val _ = !command_action (batch_id, line)
              val key = Option.getOpt (json_string_field "input_key" line, "")
              val _ = Option.app (fn heap => with_heap_keys (fn () => heap_keys := Binarymap.insert (!heap_keys, key, heap)))
                        (json_string_field "heap_key" line)
              val raw_state = json_string_field "state" line
              val done = raw_state = SOME "done"
              val failure = json_string_field "last_failure" line
              val evicted = raw_state = SOME "failed" andalso not (Option.isSome failure)
              val (rebuilt, receipt) =
                if done orelse evicted orelse Option.isSome (HolbuildStatus.find_substring "\"previous_execution_log_sha256\"" line)
                        orelse Option.isSome (HolbuildStatus.find_substring "\"previous_execution_log_missing\"" line)
                then action_log_metadata (done orelse evicted) line else (NONE, NONE)
              val reported_state = if done andalso rebuilt = SOME 0 then SOME "cached" else raw_state
              val state = Option.getOpt (reported_state, "")
              val previous = Binarymap.peek (!states, key)
              val raw_log = json_string_field "log_sha256" line
              val cache_journal =
                if state = "cached" then raw_log
                else Option.mapPartial (fn (_, _, {cache_journal, ...}) => cache_journal) previous
              val log = if (evicted andalso rebuilt = SOME 0) orelse
                           ((state = "cancelled" orelse state = "failed") andalso raw_log = cache_journal)
                        then NONE else raw_log
              val previous_execution_log =
                if evicted andalso rebuilt = SOME 1 andalso log = NONE andalso receipt = NONE then SOME NONE
                else receipt
              val state_changed = Option.map (fn (_, (s, _, _, _), _) => s) previous <> SOME state
              val scan_log =
                if state <> "failed" andalso state <> "cancelled" then NONE
                else case (json_int_field "primary_end" line, json_int_field "trailer_start" line) of
                    (SOME primary, SOME trailer) =>
                      if primary >= 0 andalso primary <= trailer then
                        (SOME {primary_end = LargeInt.toInt primary, trailer_start = LargeInt.toInt trailer}
                         handle Overflow => NONE)
                      else NONE
                  | _ => NONE
              val status = (state, failure, log, scan_log)
              val detail = json_string_field "failure_detail" line
              val metadata = {detail = detail, rebuilt = rebuilt, previous_execution_log = previous_execution_log,
                              cache_journal = cache_journal}
              val action_changed =
                Option.map (fn (_, status, metadata) => (status, metadata)) previous <> SOME (status, metadata)
              val attempts = json_int_field "attempts" line
              val _ = if state = "running" orelse Option.getOpt (attempts, 0) > 0
                      then ran := Binaryset.add (!ran, key) else ()
              val _ = if Option.getOpt (attempts, 0) > 1
                      then retried := Binaryset.add (!retried, key) else ()
              val theory = json_string_field "theory" line
              val action_name = Option.getOpt (theory, key)
              val memory_attempt =
                if report_events andalso failure = SOME "memory" then json_int_field "attempt" line else NONE
              val new_memory_retry =
                case memory_attempt of
                    NONE => false
                  | SOME attempt =>
                      if Binarymap.peek (!memory_retries, key) = SOME attempt then false
                      else (memory_retries := Binarymap.insert (!memory_retries, key, attempt); true)
              fun observe () =
                ((if Binarymap.peek (!names, key) = SOME action_name then ()
               else names := Binarymap.insert (!names, key, action_name));
              if state_changed then changed := true else ();
              if report_events andalso done andalso rebuilt = SOME 1 andalso log = NONE then warn_missing_log key else ();
              if report_events andalso (state_changed orelse new_memory_retry) then
                report_action line (theory, reported_state, failure, detail,
                  (case memory_attempt of NONE => attempts | SOME _ => memory_attempt), log)
              else ();
              if not action_changed then ()
              else
                (sequence := !sequence + 1;
                 states := Binarymap.insert (!states, key, (!sequence, status, metadata));
                 (case (state, log, json_string_field "log_inline" line) of
                      ("failed", SOME sha, SOME hex) => keep_inline_log sha hex
                    | _ => ());
                 on_change {key = key, theory = action_name, state = state, failure = failure, log = log,
                            detail = detail, rebuilt = rebuilt, previous_execution_log = previous_execution_log,
                            cache_journal = cache_journal, scan_log = scan_log,
                            warn_missing_log = fn () => if report_events then warn_missing_log key else ()});
              let
                val heap_line = (state, Option.getOpt (json_string_field "deps_heap" line, "unknown"))
                val last = Binarymap.peek (!heap_lines, key)
              in
                heap_lines := Binarymap.insert (!heap_lines, key, heap_line);
                if report_events andalso (state = "failed" orelse state = "cancelled") andalso
                   Binaryset.member (!ran, key) andalso last <> SOME heap_line
                then report key ("dependency heap " ^ #2 heap_line)
                else ()
              end;
              (* A hold starts or its holder claims again without a state
                 change, so it isn't one for the stream retries. *)
              case (state, json_string_field "held_by" line) of
                  ("ready", SOME holder) =>
                    let val hold = (holder, json_string_field "held_since" line)
                    in
                      if Binarymap.peek (!holds, key) = SOME hold then ()
                      else
                        (holds := Binarymap.insert (!holds, key, hold);
                         report key ("held by batch " ^ holder ^
                           (case #2 hold of SOME since => " since " ^ since | NONE => "")))
                    end
                | _ => ())
            in
              if action_changed andalso state = "done" andalso not (accept_completion (key, action_name, log))
              then () else observe ()
            end
        | SOME "scan-frame" =>
            if scan_frame line then changed := true else ()
        | SOME "batch" =>
            outcome :=
              SOME (case json_string_field "state" line of
                        SOME "done" => Done
                      | SOME "cancelled" => Cancelled (stopped_actions (), failed_actions false)
                      | SOME state =>
                          Failed (state ^ (case json_string_field "failure" line of
                                               SOME failure => ": " ^ failure
                                             | NONE => ""),
                                  failed_actions true)
                      | NONE => Failed ("finished in an unknown state", failed_actions true))
        | _ => others := line :: !others
    fun attach delays =
      let
        val outcome : outcome option ref = ref NONE
        val changed = ref false
        val others : string list ref = ref []
        val events = endpoint url ("/v1/batches/" ^ batch_id ^
          (if isSome scan_sources then "/follow?cursor=" ^ LargeInt.toString (!scan_cursor) else "/events"))
        val (lines, status) =
          case libcurl_headers () of
              SOME headers =>
                let val status = libcurl_lines HolbuildHttp.WaitForSlot headers {url = events, body = NONE, max_time = NONE}
                                   (on_line outcome changed others)
                in (String.tokens (fn c => c = #"\n") (String.concat (rev (!others))), status) end
            | NONE =>
                (ignore (HolbuildSpawn.run_lines
                   {program = "curl", args = curl_args events ["-N", "-w", "\n%{http_code}"],
                    stderr = HolbuildSpawn.Merge}
                   (on_line outcome changed others));
                 split_status (String.concat (rev (!others))))
        val text = String.concatWith "\n" lines
        val broken = status = 0 orelse (status >= 200 andalso status < 300) orelse status >= 500
        val reason =
          (if status >= 500 then "the coordinator answered HTTP " ^ Int.toString status ^ " to"
           else "lost") ^ " the event stream for batch " ^ batch_id ^
          (if text = "" then "" else ": " ^ text)
        fun again delay delays =
          (HolbuildStatus.message_stderr ("holbuild: " ^ reason ^ "; reattaching\n");
           retry_after delay;
           attach delays)
      in
        case !outcome of
            SOME outcome => outcome
          | NONE =>
              if not broken then Unfollowable ("can't be followed (HTTP " ^ Int.toString status ^ "): " ^ text, stopped_actions ())
              else if !changed then again 1 (retry_delays_seconds ())
              else
                case delays of
                    [] => Unreachable (reason, stopped_actions ())
                  | delay :: rest => again delay rest
      end
    val outcome = attach (retry_delays_seconds ())
      handle HolbuildSpawn.StreamLaunchFailed reason =>
               Unreachable ("could not open the event stream for batch " ^ batch_id ^ ": " ^ reason, stopped_actions ())
           | e => (!command_follow (batch_id, followed_at, Time.now ()); raise e)
    val _ = !command_follow (batch_id, followed_at, Time.now ())
    val skipped = ordered_actions (fn (key, (state, reason, _, _)) =>
      if state = "cancelled" andalso String.isPrefix "skipped because of " (Option.getOpt (reason, ""))
      then SOME (key, reason) else NONE)
    (* A cancel doesn't wait for a stopped worker's log, which a later
       follow of the batch fetches. *)
    val _ =
      case outcome of
          Cancelled _ =>
            List.app (fn key =>
              report key ("stopped with no worker log yet; if its worker uploads one, holbuild build --attach " ^
                batch_id ^ " shows it"))
              (ordered_actions (fn (key, (state, kind, log, _)) =>
                 if state = "cancelled" andalso log = NONE andalso Binaryset.member (!ran, key) andalso
                 (* A skipped action's lease is gone, so no log can follow. *)
                 not (String.isPrefix "skipped because of " (Option.getOpt (kind, "")))
                 then SOME key else NONE))
        | _ => ()
    val failures = failed_actions true
    val _ =
      if not report_events orelse (null failures andalso null skipped) then ()
      else
        (HolbuildStatus.message_stderr ("holbuild: remote failure summary: " ^
           Int.toString (length failures) ^ " failed, " ^ Int.toString (length skipped) ^ " skipped\n");
         List.app (fn {input_key, kind, log_sha256, ...} : action_failure =>
           report input_key ("failed (" ^ kind ^ ")" ^
             (case log_sha256 of SOME sha => ", log /cas/" ^ sha | NONE => ", no worker log"))) failures;
         List.app (fn (key, reason) => report key (Option.getOpt (reason, "skipped"))) skipped)
  in
    (outcome,
     {built = Binarymap.foldl (fn (_, (_, (state, _, _, _), _), count) =>
                 if state = "done" orelse state = "cached" then count + 1 else count) 0 (!states),
      total = Binarymap.numItems (!states)})
  end

val interrupt_cancel_seconds = 5

local
datatype cancel_policy = BuildCancel | StandaloneCancel

fun request_cancel policy max_time_seconds url batch_id =
  let
    val _ = HolbuildOffline.require_online "cancel a remote batch"
    val target = endpoint url ("/v1/batches/" ^ batch_id ^ "/cancel")
    fun curl_cancel () =
      let
        (* Keep curl alive if the process group is interrupted during cancellation. *)
        val options =
          case policy of
              BuildCancel => []
            | StandaloneCancel => ["--retry", "0", "--no-location", "--globoff"]
        val {output, status = exit_status} =
          HolbuildSpawn.run_with_blocked_signals [Posix.Signal.int, Posix.Signal.term]
            {program = "curl",
             args = curl_args target
               (["--max-time", Int.toString max_time_seconds] @ options @ ["-X", "POST", "-w", "\n%{http_code}"]),
             stderr = HolbuildSpawn.Merge}
        val (lines, status) = split_status output
      in
        if policy = StandaloneCancel andalso exit_status <> Posix.Process.W_EXITED andalso status < 300
        then (lines, 0)
        else (lines, status)
      end
  in
    case libcurl_headers () of
        SOME headers =>
          (libcurl_response HolbuildHttp.NoWait headers
             {url = target, body = SOME "", max_time = SOME max_time_seconds}
           handle HolbuildHttp.PoolBusy => curl_cancel ())
      | NONE => curl_cancel ()
  end

fun http_ok status = status >= 200 andalso status < 300

fun cancel_error batch_id (lines, status) =
  "could not cancel remote batch " ^ batch_id ^
  (if status = 0 then "" else " (HTTP " ^ Int.toString status ^ ")") ^
  (case lines of [] => "" | _ => ": " ^ String.concatWith " " lines)

fun cancel_field name lines =
  let
    val input = JSONParser.openString (String.concatWith "\n" lines)
    val value = JSONParser.parse input handle Fail _ => JSON.NULL
    val (tail, _) = valOf (!input)
    val complete = CharVector.all Char.isSpace (#1 (TextIO.StreamIO.inputAll tail))
    val _ = JSONParser.close input
  in
    case value of
        JSON.OBJECT [(key, JSON.STRING text)] =>
          if complete andalso name = key then SOME text else NONE
      | _ => NONE
  end
in

fun cancel_within max_time_seconds url batch_id =
  let val response as (lines, status) = request_cancel BuildCancel max_time_seconds url batch_id
  in
    if http_ok status then
      json_string_field "state" (String.concatWith "\n" lines) = SOME "cancelled"
    else
      (HolbuildStatus.message_stderr ("holbuild: warning: " ^ cancel_error batch_id response ^ "\n");
       false)
  end

datatype batch_cancel = BatchCancelled | BatchEnded of string | UnknownBatch | CancelFailed of string

fun cancel_batch url batch_id =
  case call_coordinator_url url of
      NONE => CancelFailed "--remote-exec requires an HTTP or HTTPS coordinator URL"
    | SOME base =>
        let val response as (lines, status) = request_cancel StandaloneCancel interrupt_cancel_seconds base batch_id
        in
          if http_ok status then
            (case cancel_field "state" lines of
                 SOME "cancelled" => BatchCancelled
               | SOME "done" => BatchEnded "done"
               | SOME "failed" => BatchEnded "failed"
               | _ => CancelFailed (cancel_error batch_id (["unexpected cancellation response"], status)))
          else if status = 404 andalso
                  Option.map (String.map Char.toLower) (cancel_field "detail" lines) =
                    SOME ("no batch " ^ String.map Char.toLower batch_id)
          then UnknownBatch
          else CancelFailed (cancel_error batch_id response)
        end
        handle HolbuildOffline.Error msg => CancelFailed msg
             | OS.SysErr (msg, _) => CancelFailed (cancel_error batch_id ([msg], 0))
             | IO.Io {cause, ...} => CancelFailed (cancel_error batch_id ([General.exnMessage cause], 0))

end

val cancel = cancel_within request_max_time_seconds

(* The action lines of an ended batch's event stream, which replays each
   action's last state.  A failed or slow read only warns, as callers use
   them for diagnostics. *)
fun replayed_actions {max_time_seconds, what} url batch_id =
  let
    val (completed, (lines, status)) =
      (let
         val result =
           HolbuildSpawn.run
             {program = "curl",
              args = curl_args (endpoint url ("/v1/batches/" ^ batch_id ^ "/events"))
                       ["--max-time", Int.toString max_time_seconds, "-w", "\n%{http_code}"],
              stderr = HolbuildSpawn.Merge}
       in (HolbuildSpawn.succeeded result, split_status (#output result)) end)
      handle OS.SysErr (reason, _) => (false, ([reason], 0))
           | e as IO.Io _ => (false, ([General.exnMessage e], 0))
  in
    (* curl gives up a stream cut off at max_time with the status it began with. *)
    if completed andalso status >= 200 andalso status < 300 then
      List.filter (fn line => json_string_field "type" line = SOME "action") lines
    else
      (HolbuildStatus.message_stderr
         ("holbuild: warning: could not read the " ^ what ^ " of remote batch " ^ batch_id ^
          (if status = 0 then "" else " (HTTP " ^ Int.toString status ^ ")") ^
          (case lines of [] => "" | _ => ": " ^ String.concatWith " " lines) ^ "\n");
       [])
  end

(* The logs of an ended batch's cancelled actions.  A worker can finish one
   after the batch failed: the coordinator leaves it cancelled, with any
   earlier attempt's failure, and stores its log as its result comes, after
   the batch's event stream ended. *)
fun late_logs url batch_id =
  let
    fun late line =
      if json_string_field "state" line = SOME "cancelled" then
        case (json_string_field "input_key" line,
              cancelled_log (json_string_field "last_failure" line) (json_string_field "log_sha256" line)) of
            (SOME key, SOME sha) => SOME (key, sha)
          | _ => NONE
      else NONE
  in
    List.mapPartial late
      (replayed_actions {max_time_seconds = request_max_time_seconds, what = "logs"} url batch_id)
  end

(* The batch a build is following and would cancel if it stopped following
   it, so that an interrupted build cancels it too (cancel_followed) rather
   than leave it running for nobody until its deadline. *)
val followed : (string * string) option ref = ref NONE

(* Runs f, which follows the batch, with the batch registered as followed. *)
fun while_followed url batch_id f =
  (followed := SOME (url, batch_id);
   f () before followed := NONE)
  handle e => (followed := NONE; raise e)

(* Registers a batch sent before the build can follow it, as followed until
   a follow of it ends (while_followed) or unregister. *)
fun register url batch_id = followed := SOME (url, batch_id)
fun unregister () = followed := NONE

(* Whoever interrupts a build may kill it soon after, so this waits briefly. *)
val interrupt_status_seconds = 2

(* With HOLBUILD_KEEP_BATCH_ON_INTERRUPT=1 an interrupt leaves the batch
   running, so a caller that stops the build at a time limit keeps what the
   workers finish in the remote cache for its next build. *)
fun keep_batch_on_interrupt () =
  OS.Process.getEnv "HOLBUILD_KEEP_BATCH_ON_INTERRUPT" = SOME "1"

fun cancel_followed () =
  case !followed of
      NONE => ()
    | SOME (url, batch_id) =>
        (followed := NONE;
         if keep_batch_on_interrupt () then
           HolbuildStatus.message_stderr
             ("holbuild: left remote batch " ^ batch_id ^ " running; reattach with --attach " ^
              batch_id ^ "\n")
         else if cancel_within interrupt_cancel_seconds url batch_id then
           (HolbuildStatus.message_stderr ("holbuild: cancelled remote batch " ^ batch_id ^ "\n");
            (* The followed stream may not have delivered where the stopped runs started yet. *)
            app (fn line => !command_action (batch_id, line))
              (replayed_actions {max_time_seconds = interrupt_status_seconds, what = "dependency heaps"} url batch_id))
         else ())

end
