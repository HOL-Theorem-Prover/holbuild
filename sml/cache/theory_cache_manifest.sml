structure HolbuildTheoryCacheManifest : sig
  exception Error of string
  val cache_manifest_blobs_from_lines :
     string ->
       string list ->
         {dat_hash: string,
           extra_hashes: (string * string) list,
           mldeps: string list,
           parents: string list, sig_hash: string, sml_hash: string, trace_hash: string option}
  val cache_manifest_contract :
     string -> string -> {non_timeout_text: string, proof_timeout: real option, sml_hash: string}
  val cache_manifest_lines : string -> string list
  val cache_manifest_outputs_equal_but_dat : string -> string -> string -> bool
  val cache_manifest_proof_timeout : string list -> real option
  val cache_manifest_proof_timeout_text : string -> string -> real option
  val header : string
  val is_run_manifest : string -> bool
  val parse_nonnegative_finite_real_text : string -> real option
  val parse_timeout_text : string -> real option option
  val retired_theory_manifest : string -> string -> bool
  val run_manifest_outputs : string -> string -> (string * string) list
  val run_manifest_text :
     {input_key: string, outputs: (string * string) list, parent: string option} -> string
  val stronger_but_for_dat : string -> string -> string -> bool
  val timeout_at_least_as_strong : real option -> real option -> bool
  val timeout_satisfies : real option -> real option -> bool
  val transient_stage_mldep : string -> bool
  val valid_mldep_name : string -> bool
  val valid_sha1_text : string -> bool
end =
struct

exception Error of string

val header = "holbuild-cache-action-v4"

fun parse_positive_finite_real_text text =
  case Real.scan Substring.getc (Substring.full text) of
      SOME (value, rest) =>
        if Substring.isEmpty rest andalso Real.isFinite value andalso value > 0.0 then SOME value
        else NONE
    | NONE => NONE

(* The whole of TEXT as a finite number >= 0; Real.fromString would take a
   prefix ("2x" as 2.0) and infinities. *)
fun parse_nonnegative_finite_real_text text =
  case Real.scan Substring.getc (Substring.full text) of
      SOME (value, rest) =>
        if Substring.isEmpty rest andalso Real.isFinite value andalso value >= 0.0 then SOME value
        else NONE
    | NONE => NONE

fun parse_timeout_text text =
  if text = "none" then SOME NONE
  else Option.map SOME (parse_positive_finite_real_text text)

fun timeout_satisfies (requested : real option) built =
  case requested of
      NONE => true
    | SOME requested_seconds =>
        case built of
            SOME built_seconds => built_seconds <= requested_seconds
          | NONE => false

fun extra_path_from_blob_role role =
  if String.isPrefix "extra:" role then
    SOME (HolbuildAnalysisProtocol.unescape (String.extract(role, size "extra:", NONE)))
  else NONE

val cache_manifest_lines = HolbuildKVCodec.lines

fun retired_theory_manifest input_key text =
  let
    val lines = cache_manifest_lines text
    val retired =
      case lines of
          "holbuild-cache-action-v3" :: _ => true
        | header_line :: _ =>
            header_line = header andalso
            (not (Option.isSome (HolbuildKVCodec.find "proof-timeout" lines)) orelse
            List.exists (String.isPrefix "blob sml-template ") lines)
        | [] => false
  in
    retired andalso HolbuildKVCodec.find "kind" lines = SOME "theory" andalso
    HolbuildKVCodec.find "input_key" lines = SOME input_key
  end

fun is_hex_digit c =
  (#"0" <= c andalso c <= #"9") orelse
  (#"a" <= c andalso c <= #"f") orelse
  (#"A" <= c andalso c <= #"F")

fun all_chars pred text =
  let
    fun loop i = i >= size text orelse (pred (String.sub(text, i)) andalso loop (i + 1))
  in
    loop 0
  end

fun valid_sha1_text text = size text = 40 andalso all_chars is_hex_digit text

fun require_sha256 role hash =
  if HolbuildHash.valid_sha256 hash then hash
  else raise Error ("cache manifest invalid " ^ role ^ " blob hash: " ^ hash)

fun known_blob_role role =
  role = "sig" orelse role = "sml" orelse
  role = "dat" orelse role = "trace" orelse Option.isSome (extra_path_from_blob_role role)

fun add_manifest_blob role hash blobs =
  if not (known_blob_role role) then
    raise Error ("cache manifest unknown blob role: " ^ role)
  else if List.exists (fn (role', _) => role' = role) blobs then
    raise Error ("cache manifest duplicate blob role: " ^ role)
  else
    (role, require_sha256 role hash) :: blobs

fun blob_from_manifest role blobs =
  case List.find (fn (role', _) => role' = role) blobs of
      SOME (_, hash) => hash
    | NONE => raise Error ("cache manifest missing blob role: " ^ role)

fun transient_stage_mldep dep = String.isSubstring "/.holbuild/stage/" dep

fun valid_mldep_name dep =
  dep <> "" andalso all_chars (fn c => not (Char.isSpace c)) dep

fun reject_transient_cache_mldeps mldeps =
  case List.find transient_stage_mldep mldeps of
      SOME dep => raise Error ("cache manifest contains transient stage mldep: " ^ dep)
    | NONE => ()

fun add_mldep dep deps =
  if not (valid_mldep_name dep) then
    raise Error ("cache manifest invalid mldep: " ^ dep)
  else if List.exists (fn existing => existing = dep) deps then deps
  else dep :: deps

fun add_parent parent parents = add_mldep parent parents

fun parse_cache_manifest_line input_key line (saw_header, saw_input, saw_kind, saw_metadata, blobs, parents, mldeps) =
  if line = header then
    if saw_header then raise Error "cache manifest duplicate header"
    else (true, saw_input, saw_kind, saw_metadata, blobs, parents, mldeps)
  else if line = "holbuild-cache-action-v2" then
    raise Error "cache manifest missing generated theory load metadata"
  else if line = "input_key=" ^ input_key then
    if saw_input then raise Error "cache manifest duplicate input key"
    else (saw_header, true, saw_kind, saw_metadata, blobs, parents, mldeps)
  else if String.isPrefix "input_key=" line then
    raise Error "cache manifest input key mismatch"
  else if line = "kind=theory" then
    if saw_kind then raise Error "cache manifest duplicate kind"
    else (saw_header, saw_input, true, saw_metadata, blobs, parents, mldeps)
  else if String.isPrefix "kind=" line then
    raise Error "cache manifest unsupported kind"
  else if line = "load-metadata-v1" then
    if saw_metadata then raise Error "cache manifest duplicate load metadata marker"
    else (saw_header, saw_input, saw_kind, true, blobs, parents, mldeps)
  else if line = "mldeps" then
    raise Error "cache manifest missing generated theory load metadata"
  else if String.isPrefix "proof-timeout=" line then
    (saw_header, saw_input, saw_kind, saw_metadata, blobs, parents, mldeps)
  else
    case String.tokens Char.isSpace line of
        ["parent", parent] => (saw_header, saw_input, saw_kind, saw_metadata, blobs, add_parent parent parents, mldeps)
      | ["mldep", dep] => (saw_header, saw_input, saw_kind, saw_metadata, blobs, parents, add_mldep dep mldeps)
      | ["blob", role, hash] => (saw_header, saw_input, saw_kind, saw_metadata, add_manifest_blob role hash blobs, parents, mldeps)
      | _ => raise Error ("cache manifest unknown line: " ^ line)

fun cache_manifest_blobs_from_lines input_key lines =
  let
    val (saw_header, saw_input, saw_kind, saw_metadata, blobs, parents, mldeps) =
      List.foldl (fn (line, state) => parse_cache_manifest_line input_key line state)
                 (false, false, false, false, [], [], []) lines
    val _ = if saw_header then () else raise Error "cache manifest missing header"
    val _ = if saw_input then () else raise Error "cache manifest missing input key"
    val _ = if saw_kind then () else raise Error "cache manifest missing kind"
    val _ = if saw_metadata then () else raise Error "cache manifest missing generated theory load metadata"
  in
    let val stable_mldeps = rev mldeps
        val stable_parents = rev parents
        val _ = reject_transient_cache_mldeps stable_mldeps
    in
      {sig_hash = blob_from_manifest "sig" blobs,
       sml_hash = blob_from_manifest "sml" blobs,
       dat_hash = blob_from_manifest "dat" blobs,
       trace_hash = Option.map #2 (List.find (fn (role, _) => role = "trace") blobs),
       extra_hashes =
         List.mapPartial
           (fn (role, hash) => Option.map (fn path => (path, hash))
                                          (extra_path_from_blob_role role))
           (rev blobs),
       parents = stable_parents,
       mldeps = stable_mldeps}
    end
  end

(* Theory cache lookups reject run entries. *)
fun is_run_manifest text = List.exists (fn line => line = "kind=run") (cache_manifest_lines text)

fun run_manifest_text {input_key, parent, outputs} =
  HolbuildKVCodec.render
    ([header, "input_key=" ^ input_key, "kind=run"] @
     (case parent of SOME key => ["parent " ^ key] | NONE => []) @
     map (fn (name, hash) => "blob output:" ^ name ^ " " ^ hash) outputs)

fun run_manifest_outputs input_key text =
  let
    fun line (text, (saw_header, saw_input, saw_kind, parents, outputs)) =
      if text = header then
        if saw_header then raise Error "cache manifest duplicate header"
        else (true, saw_input, saw_kind, parents, outputs)
      else if text = "input_key=" ^ input_key then
        if saw_input then raise Error "cache manifest duplicate input key"
        else (saw_header, true, saw_kind, parents, outputs)
      else if String.isPrefix "input_key=" text then raise Error "cache manifest input key mismatch"
      else if text = "kind=run" then
        if saw_kind then raise Error "cache manifest duplicate kind"
        else (saw_header, saw_input, true, parents, outputs)
      else if String.isPrefix "kind=" text then raise Error "cache manifest is not a run's"
      else
        case String.tokens Char.isSpace text of
            ["parent", key] =>
              if parents = 0 then (saw_header, saw_input, saw_kind, 1, outputs)
              else raise Error "cache manifest has more than one parent"
          | ["blob", role, hash] =>
              if String.isPrefix "output:" role andalso size role > size "output:" then
                let val name = String.extract (role, size "output:", NONE)
                in
                  if List.exists (fn (n, _) => n = name) outputs then
                    raise Error ("cache manifest duplicate blob role: " ^ role)
                  else (saw_header, saw_input, saw_kind, parents, (name, require_sha256 role hash) :: outputs)
                end
              else raise Error ("cache manifest unknown blob role: " ^ role)
          | _ => raise Error ("cache manifest unknown line: " ^ text)
    val (saw_header, saw_input, saw_kind, _, outputs) =
      List.foldl line (false, false, false, 0, []) (cache_manifest_lines text)
  in
    if not saw_header then raise Error "cache manifest missing header"
    else if not saw_input then raise Error "cache manifest missing input key"
    else if not saw_kind then raise Error "cache manifest missing kind"
    else if null outputs then raise Error "cache manifest has no outputs"
    else rev outputs
  end

fun explicit_cache_manifest_proof_timeouts lines =
  map (fn text =>
         case parse_timeout_text text of
             SOME timeout => timeout
           | NONE => raise Error "cache manifest invalid proof-timeout")
      (HolbuildKVCodec.values "proof-timeout" lines)

fun cache_manifest_proof_timeout lines =
  case explicit_cache_manifest_proof_timeouts lines of
      [] => raise Error "cache manifest missing proof-timeout"
    | [timeout] => timeout
    | _ => raise Error "cache manifest duplicate proof-timeout"

fun cache_manifest_proof_timeout_text input_key text =
  let
    val lines = cache_manifest_lines text
    val _ = cache_manifest_blobs_from_lines input_key lines
  in
    cache_manifest_proof_timeout lines
  end

fun cache_manifest_contract input_key text =
  let
    val lines = cache_manifest_lines text
    val {sml_hash, ...} = cache_manifest_blobs_from_lines input_key lines
    val proof_timeout = cache_manifest_proof_timeout lines
    val fields = String.fields (fn c => c = #"\n") text
    val non_timeout_fields =
      List.filter (fn line => not (String.isPrefix "proof-timeout=" line)) fields
  in
    {proof_timeout = proof_timeout, sml_hash = sml_hash,
     non_timeout_text = String.concatWith "\n" non_timeout_fields}
  end

fun timeout_at_least_as_strong candidate reference =
  timeout_satisfies reference candidate

(* Whether two theory entries have the same outputs but for the .dat, which
   then differs only in what the digest in the .sml leaves out, such as the
   dependency records of two builds whose proofs took different paths. *)
fun cache_manifest_outputs_equal_but_dat input_key left right =
  not (is_run_manifest left orelse is_run_manifest right) andalso
  let
    val l = cache_manifest_blobs_from_lines input_key (cache_manifest_lines left)
    val r = cache_manifest_blobs_from_lines input_key (cache_manifest_lines right)
  in
    #sig_hash l = #sig_hash r andalso
    #sml_hash l = #sml_hash r andalso
    #trace_hash l = #trace_hash r andalso
    #extra_hashes l = #extra_hashes r andalso
    #parents l = #parents r andalso
    #mldeps l = #mldeps r
  end

(* Whether INCOMING may replace RESIDENT, another entry for the same key:
   it differs only in its .dat and has a strictly stronger timeout contract.
   Either entry then serves the key's dependents, and the stronger one serves
   more builds. *)
fun stronger_but_for_dat input_key incoming resident =
  cache_manifest_outputs_equal_but_dat input_key incoming resident andalso
  not (timeout_at_least_as_strong (cache_manifest_proof_timeout_text input_key resident)
                                  (cache_manifest_proof_timeout_text input_key incoming))
  handle Error _ => false

end
