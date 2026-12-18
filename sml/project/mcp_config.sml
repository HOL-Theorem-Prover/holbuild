structure HolbuildMcpConfig =
struct

(* The optional [mcp] table of the manifest and of .holconfig.toml: the
   configuration of the MCP server (holbuild mcp). It configures a tool, not a
   build: the table is not required, and it takes no part in any fingerprint
   (see HolbuildPlanRecord.fingerprint and text_without_mcp below). A request
   may ask for less than the worker ceilings, never for more. *)

type background =
  {enabled : bool, when_ : string, closers : string list,
   project_closers : string list, applicable_top : int, holyhammer : bool,
   provers : (string * string) list, attempt_ms : int, gap_ms : int,
   total_ms : int, max_workers : int}
type slow = {min_ms : int, optimise : bool}

type config =
  {max_workers : int, max_total_mb : int, max_heap_mb : int, max_rss_mb : int,
   max_wall_ms : int, max_cpu_ms : int, idle_minutes : int,
   cgroup_root : string option,
   enabled : bool, tools : string list, start_from : string list,
   prefix_cheat_failed : bool, max_output_chars : int,
   background : background, slow : slow,
   (* where each leaf key that was set came from: default when absent *)
   sources : (string * string) list}

val keys = ["max_workers", "max_total_mb", "max_heap_mb", "max_rss_mb", "max_wall_ms",
            "max_cpu_ms", "idle_minutes", "cgroup_root",
            "enabled", "tools", "start_from", "prefix_cheat_failed",
            "max_output_chars", "background", "slow"]
val background_keys = ["enabled", "when", "closers", "project_closers",
                       "applicable_top", "holyhammer", "provers",
                       "attempt_ms", "gap_ms", "total_ms", "max_workers"]
val slow_keys = ["min_ms", "optimise"]

val tool_group_names = ["file", "session", "search", "build", "background", "slow"]
val start_from_names = ["checkpoint", "prefix", "theory"]
val when_names = ["open", "build", "request", "watch"]

val default_background : background =
  {enabled = false, when_ = "request",
   closers = ["simp[]", "fs[]", "gvs[]", "rw[]", "metis_tac[]", "DECIDE_TAC", "decide_tac"],
   project_closers = [], applicable_top = 8, holyhammer = false, provers = [],
   attempt_ms = 5000, gap_ms = 30000, total_ms = 600000, max_workers = 1}

val default_slow : slow = {min_ms = 1000, optimise = false}

(* max_total_mb = 0: computed from the machine's memory, one quarter of it and
   at least 4096. *)
val defaults : config =
  {max_workers = 2, max_total_mb = 0, max_heap_mb = 4096, max_rss_mb = 5120,
   max_wall_ms = 300000, max_cpu_ms = 300000, idle_minutes = 10,
   cgroup_root = NONE,
   enabled = true, tools = ["file", "search", "build", "background", "slow"],
   start_from = ["checkpoint", "prefix", "theory"], prefix_cheat_failed = true,
   max_output_chars = 6000, background = default_background, slow = default_slow,
   sources = []}

fun fail file msg = raise HolbuildManifestUtil.Error (file ^ " [mcp]: " ^ msg)

fun unknown file context name =
  raise HolbuildManifestUtil.Error (file ^ ": unknown field in [" ^ context ^ "]: " ^ name)

fun member value values = List.exists (fn existing => existing = value) values

(* A whole number of at least MINIMUM; a value that does not fit an int is
   refused as one below it would be. *)
fun whole file key minimum value =
  let val least = Int.toString minimum
      fun bad () = fail file (key ^ " must be a whole number of at least " ^ least)
      val limit = IntInf.fromInt (valOf Int.maxInt)
  in case value of
         TOML.INTEGER n =>
           if n >= IntInf.fromInt minimum andalso n <= limit then IntInf.toInt n else bad ()
       | _ => bad ()
  end

fun boolean file key value =
  case value of
      TOML.BOOL b => b
    | _ => fail file (key ^ " must be true or false")

fun string file key value =
  case value of
      TOML.STRING s => s
    | _ => fail file (key ^ " must be a string")

fun string_list file key value =
  case value of
      TOML.ARRAY items =>
        let fun item (TOML.STRING s) = SOME s
              | item _ = NONE
            val parsed = List.mapPartial item items
        in
          if length parsed = length items then parsed
          else fail file (key ^ " must be a string array")
        end
    | _ => fail file (key ^ " must be a string array")

fun one_of file key allowed value =
  let val s = string file key value
  in
    if member s allowed then s
    else fail file (key ^ " must be one of " ^ String.concatWith ", " allowed ^ ": " ^ s)
  end

fun entries_allowed file key allowed value =
  let val xs = string_list file key value
      fun check x =
        if member x allowed then ()
        else fail file (key ^ " has unknown entry: " ^ x)
      val _ = List.app check xs
  in xs end

fun directory file key value =
  case value of
      TOML.STRING path =>
        if OS.FileSys.access (path, []) andalso OS.FileSys.isDir path then SOME path
        else fail file (key ^ " must be a path to an existing directory")
    | _ => fail file (key ^ " must be a path to an existing directory")

fun provers file key value =
  case value of
      TOML.TABLE entries =>
        map (fn (name, v) =>
              if name = "" then fail file (key ^ " has an empty prover name")
              else case v of
                       TOML.STRING path => (name, path)
                     | _ => fail file (key ^ " prover " ^ name ^ " must be a string path"))
            entries
    | _ => fail file (key ^ " must be a table of prover names to paths")

fun merge_background file base_bg table =
  case TOML.lookupInTable table ["background"] of
      NONE => (base_bg, [])
    | SOME (TOML.TABLE bt) =>
        let
          val _ = List.app (fn name =>
                    if member name background_keys then ()
                    else unknown file "mcp.background" name) (map #1 bt)
          fun get k = TOML.lookupInTable bt [k]
          fun bool_field name default =
            case get name of
                NONE => default
              | SOME v => boolean file ("background." ^ name) v
          fun int_field name minimum default =
            case get name of
                NONE => default
              | SOME v => whole file ("background." ^ name) minimum v
          val enabled = bool_field "enabled" (#enabled base_bg)
          val when_ =
            case get "when" of
                NONE => #when_ base_bg
              | SOME v => one_of file "background.when" when_names v
          val closers =
            case get "closers" of
                NONE => #closers base_bg
              | SOME v => string_list file "background.closers" v
          val project_closers =
            case get "project_closers" of
                NONE => #project_closers base_bg
              | SOME v => string_list file "background.project_closers" v
          val applicable_top = int_field "applicable_top" 0 (#applicable_top base_bg)
          val holyhammer = bool_field "holyhammer" (#holyhammer base_bg)
          val provers' =
            case get "provers" of
                NONE => #provers base_bg
              | SOME v => provers file "background.provers" v
          val attempt_ms = int_field "attempt_ms" 1 (#attempt_ms base_bg)
          val gap_ms = int_field "gap_ms" 1 (#gap_ms base_bg)
          val total_ms = int_field "total_ms" 1 (#total_ms base_bg)
          val max_workers = int_field "max_workers" 1 (#max_workers base_bg)
          val sources =
            List.mapPartial (fn name =>
              case get name of
                  NONE => NONE
                | SOME _ => SOME ("background." ^ name, file)) background_keys
        in
          ({enabled = enabled, when_ = when_, closers = closers,
            project_closers = project_closers, applicable_top = applicable_top,
            holyhammer = holyhammer, provers = provers', attempt_ms = attempt_ms,
            gap_ms = gap_ms, total_ms = total_ms, max_workers = max_workers},
           sources)
        end
    | SOME _ => fail file "background must be a table"

fun merge_slow file base_slow table =
  case TOML.lookupInTable table ["slow"] of
      NONE => (base_slow, [])
    | SOME (TOML.TABLE st) =>
        let
          val _ = List.app (fn name =>
                    if member name slow_keys then ()
                    else unknown file "mcp.slow" name) (map #1 st)
          fun get k = TOML.lookupInTable st [k]
          val min_ms =
            case get "min_ms" of
                NONE => #min_ms base_slow
              | SOME v => whole file "slow.min_ms" 0 v
          val optimise =
            case get "optimise" of
                NONE => #optimise base_slow
              | SOME v => boolean file "slow.optimise" v
          val sources =
            List.mapPartial (fn name =>
              case get name of
                  NONE => NONE
                | SOME _ => SOME ("slow." ^ name, file)) slow_keys
        in ({min_ms = min_ms, optimise = optimise}, sources) end
    | SOME _ => fail file "slow must be a table"

fun merge_table base table file =
  let
    val _ = List.app (fn name =>
              if member name keys then ()
              else unknown file "mcp" name) (map #1 table)
    fun get k = TOML.lookupInTable table [k]
    fun int_field name minimum default =
      case get name of
          NONE => default
        | SOME v => whole file name minimum v
    fun bool_field name default =
      case get name of
          NONE => default
        | SOME v => boolean file name v
    val max_workers = int_field "max_workers" 1 (#max_workers base)
    val max_total_mb = int_field "max_total_mb" 0 (#max_total_mb base)
    val max_heap_mb = int_field "max_heap_mb" 256 (#max_heap_mb base)
    val max_rss_mb = int_field "max_rss_mb" 256 (#max_rss_mb base)
    val max_wall_ms = int_field "max_wall_ms" 1 (#max_wall_ms base)
    val max_cpu_ms = int_field "max_cpu_ms" 1 (#max_cpu_ms base)
    val idle_minutes = int_field "idle_minutes" 1 (#idle_minutes base)
    val cgroup_root =
      case get "cgroup_root" of
          NONE => #cgroup_root base
        | SOME v => directory file "cgroup_root" v
    val enabled = bool_field "enabled" (#enabled base)
    val tools =
      case get "tools" of
          NONE => #tools base
        | SOME v => entries_allowed file "tools" tool_group_names v
    val start_from =
      case get "start_from" of
          NONE => #start_from base
        | SOME v => entries_allowed file "start_from" start_from_names v
    val prefix_cheat_failed = bool_field "prefix_cheat_failed" (#prefix_cheat_failed base)
    val max_output_chars = int_field "max_output_chars" 1 (#max_output_chars base)
    val (background, background_sources) =
      merge_background file (#background base) table
    val (slow, slow_sources) = merge_slow file (#slow base) table
    val top_names =
      ["max_workers", "max_total_mb", "max_heap_mb", "max_rss_mb", "max_wall_ms",
       "max_cpu_ms", "idle_minutes", "cgroup_root", "enabled", "tools", "start_from",
       "prefix_cheat_failed", "max_output_chars"]
    val top_sources =
      List.mapPartial (fn name =>
        case get name of
            NONE => NONE
          | SOME _ => SOME (name, file)) top_names
    val new_sources = top_sources @ background_sources @ slow_sources
    val source_keys = map #1 new_sources
    val sources =
      new_sources @ List.filter (fn (k, _) => not (member k source_keys)) (#sources base)
  in
    {max_workers = max_workers, max_total_mb = max_total_mb,
     max_heap_mb = max_heap_mb, max_rss_mb = max_rss_mb,
     max_wall_ms = max_wall_ms, max_cpu_ms = max_cpu_ms,
     idle_minutes = idle_minutes, cgroup_root = cgroup_root,
     enabled = enabled, tools = tools, start_from = start_from,
     prefix_cheat_failed = prefix_cheat_failed,
     max_output_chars = max_output_chars, background = background, slow = slow,
     sources = sources}
  end

(* Overlay a [mcp] table from FILE on BASE. A key absent keeps BASE's value and
   source; a key present takes the table's value and records FILE as its
   source. *)
fun merge base value file =
  case value of
      TOML.TABLE table => merge_table base table file
    | _ => fail file "must be a table"

(* Split a flag list at commas outside brackets, parentheses, braces and
   quoted strings, so a tactic such as simp[a,b] stays one item. *)
fun split_comma s =
  if s = "" then []
  else
    let
      val n = size s
      fun emit start i acc = String.substring (s, start, i - start) :: acc
      fun go (i, start, parens, brackets, braces, quote, escaped, acc) =
        if i >= n then rev (emit start n acc)
        else
          let val c = String.sub (s, i)
          in
            case quote of
                SOME q =>
                  if escaped then
                    go (i + 1, start, parens, brackets, braces, SOME q, false, acc)
                  else if q = #"\"" andalso c = #"\\" then
                    go (i + 1, start, parens, brackets, braces, SOME q, true, acc)
                  else if c = q then
                    go (i + 1, start, parens, brackets, braces, NONE, false, acc)
                  else go (i + 1, start, parens, brackets, braces, SOME q, false, acc)
              | NONE =>
                  if c = #"\"" orelse c = #"'" then
                    go (i + 1, start, parens, brackets, braces, SOME c, false, acc)
                  else if c = #"(" then
                    go (i + 1, start, parens + 1, brackets, braces, NONE, false, acc)
                  else if c = #")" then
                    go (i + 1, start, Int.max (0, parens - 1), brackets, braces, NONE, false, acc)
                  else if c = #"[" then
                    go (i + 1, start, parens, brackets + 1, braces, NONE, false, acc)
                  else if c = #"]" then
                    go (i + 1, start, parens, Int.max (0, brackets - 1), braces, NONE, false, acc)
                  else if c = #"{" then
                    go (i + 1, start, parens, brackets, braces + 1, NONE, false, acc)
                  else if c = #"}" then
                    go (i + 1, start, parens, brackets, Int.max (0, braces - 1), NONE, false, acc)
                  else if c = #"," andalso parens = 0 andalso brackets = 0 andalso braces = 0 then
                    go (i + 1, i + 1, parens, brackets, braces, NONE, false, emit start i acc)
                  else go (i + 1, start, parens, brackets, braces, NONE, false, acc)
          end
    in go (0, 0, 0, 0, 0, NONE, false, []) end

fun parse_int_string s =
  let
    val n = size s
    val (negative, start) =
      if n > 0 andalso String.sub (s, 0) = #"-" then (true, 1)
      else if n > 0 andalso String.sub (s, 0) = #"+" then (false, 1)
      else (false, 0)
    val digits = String.extract (s, start, NONE)
  in
    if size digits > 0 andalso List.all Char.isDigit (String.explode digits) then
      IntInf.fromString ((if negative then "~" else "") ^ digits)
    else NONE
  end

fun split_first_eq s =
  let
    val n = size s
    fun find i =
      if i >= n then NONE
      else if String.sub (s, i) = #"=" then SOME i
      else find (i + 1)
  in
    case find 0 of
        NONE => NONE
      | SOME i => SOME (String.substring (s, 0, i), String.extract (s, i + 1, NONE))
  end

fun parse_bool_flag key s =
  case s of
      "true" => TOML.BOOL true
    | "false" => TOML.BOOL false
    | _ => fail "--set" (key ^ " must be true or false")

fun parse_int_flag key minimum s =
  case parse_int_string s of
      SOME n => TOML.INTEGER n
    | NONE =>
        fail "--set" (key ^ " must be a whole number of at least " ^ Int.toString minimum)

fun parse_provers_flag key s =
  let
    fun pair item =
      case split_first_eq item of
          SOME (name, path) =>
            if name = "" orelse path = "" then
              fail "--set" (key ^ " must be comma-separated name=path pairs")
            else (name, TOML.STRING path)
        | NONE => fail "--set" (key ^ " must be comma-separated name=path pairs")
  in
    TOML.TABLE (map pair (split_comma s))
  end

datatype flag_kind =
    FlagBool
  | FlagInt of int
  | FlagString
  | FlagList
  | FlagProvers

fun flag_kind key =
  case key of
      "enabled" => SOME FlagBool
    | "tools" => SOME FlagList
    | "start_from" => SOME FlagList
    | "prefix_cheat_failed" => SOME FlagBool
    | "max_output_chars" => SOME (FlagInt 1)
    | "max_workers" => SOME (FlagInt 1)
    | "max_total_mb" => SOME (FlagInt 0)
    | "max_heap_mb" => SOME (FlagInt 256)
    | "max_rss_mb" => SOME (FlagInt 256)
    | "max_wall_ms" => SOME (FlagInt 1)
    | "max_cpu_ms" => SOME (FlagInt 1)
    | "idle_minutes" => SOME (FlagInt 1)
    | "cgroup_root" => SOME FlagString
    | "background.enabled" => SOME FlagBool
    | "background.when" => SOME FlagString
    | "background.closers" => SOME FlagList
    | "background.project_closers" => SOME FlagList
    | "background.applicable_top" => SOME (FlagInt 0)
    | "background.holyhammer" => SOME FlagBool
    | "background.provers" => SOME FlagProvers
    | "background.attempt_ms" => SOME (FlagInt 1)
    | "background.gap_ms" => SOME (FlagInt 1)
    | "background.total_ms" => SOME (FlagInt 1)
    | "background.max_workers" => SOME (FlagInt 1)
    | "slow.min_ms" => SOME (FlagInt 0)
    | "slow.optimise" => SOME FlagBool
    | _ => NONE

fun flag_value key raw kind =
  case kind of
      FlagBool => parse_bool_flag key raw
    | FlagInt minimum => parse_int_flag key minimum raw
    | FlagString => TOML.STRING raw
    | FlagList => TOML.ARRAY (map TOML.STRING (split_comma raw))
    | FlagProvers => parse_provers_flag key raw

fun nest_table [] value = value
  | nest_table [name] value = TOML.TABLE [(name, value)]
  | nest_table (name :: rest) value = TOML.TABLE [(name, nest_table rest value)]

fun apply_flag c key raw =
  case flag_kind key of
      NONE => raise HolbuildManifestUtil.Error ("--set: unknown field in [mcp]: " ^ key)
    | SOME kind =>
        let val value = flag_value key raw kind
            val segments = String.tokens (fn c => c = #".") key
        in merge c (nest_table segments value) "--set" end

(* The effective configuration: defaults, manifest, .holconfig.toml, flags, in
   that order; later sources override earlier ones. Paths are as given; the
   file's base name is the source of its keys and appears in its errors. *)
fun effective ({manifest, local_config, flags} :
      {manifest : string option, local_config : string option,
       flags : (string * string) list}) : config =
  let
    fun merge_file c path =
      let
        val name = OS.Path.file path
        val root = TOML.fromString (HolbuildFileUtil.read_text path)
                   handle TOMLerror.ParseError e =>
                     raise HolbuildManifestUtil.Error (name ^ ": " ^ TOMLerror.toString e)
      in
        case TOML.lookupInTable root ["mcp"] of
            NONE => c
          | SOME value => merge c value name
      end
    val c1 =
      case manifest of
          NONE => defaults
        | SOME path => merge_file defaults path
    val c2 =
      case local_config of
          NONE => c1
        | SOME path => merge_file c1 path
  in
    List.foldl (fn ((key, raw), c) => apply_flag c key raw) c2 flags
  end

fun source_of ({sources, ...} : config) key =
  case List.find (fn (k, _) => k = key) sources of
      SOME (_, source) => source
    | NONE => "default"

fun tool_groups ({tools, ...} : config) = tools

fun config_of_manifest_text_named name text =
  let val root = TOML.fromString text
                   handle TOMLerror.ParseError e =>
                     raise HolbuildManifestUtil.Error (name ^ ": " ^ TOMLerror.toString e)
  in
    case TOML.lookupInTable root ["mcp"] of
        NONE => defaults
      | SOME value => merge defaults value name
  end

fun config_of_manifest_text text = config_of_manifest_text_named "holproject.toml" text

fun config_of_manifest manifest =
  case TOML.lookupInTable manifest ["mcp"] of
      NONE => defaults
    | SOME value => merge defaults value "holproject.toml"

(* The manifest or .holconfig.toml text without its [mcp] configuration.
   The plan fingerprint hashes this text (HolbuildPlanRecord.fingerprint):
   the limits of a tool are not build inputs. A table header whose first key
   component is mcp ([mcp], [ mcp ], [mcp.background], quoted or array table)
   and its contents go, as does a top-level mcp key in any spelling
   (mcp.enabled = false, mcp = {enabled = false}), including multiline values.
   A key whose name merely starts with mcp (mcpfoo, [mcpfoo]) is kept. Text
   without any mcp key is returned as it is, so every existing manifest keeps
   its fingerprint. Blank lines directly before a dropped table go with it,
   so a manifest the table was appended to hashes as the one it was appended
   to. *)
fun trim_ws s =
  let
    val n = size s
    fun space c = c = #" " orelse c = #"\t" orelse c = #"\r"
    fun left i = if i < n andalso space (String.sub (s, i)) then left (i + 1) else i
    fun right i = if i > 0 andalso space (String.sub (s, i - 1)) then right (i - 1) else i
    val a = left 0
    val b = right n
  in if b <= a then "" else String.substring (s, a, b - a) end

fun first_key_name s =
  let
    val n = size s
    fun skip_ws i =
      if i < n andalso (String.sub (s, i) = #" " orelse String.sub (s, i) = #"\t")
      then skip_ws (i + 1) else i
    fun single_quoted i acc =
      if i >= n then implode (rev acc)
      else if String.sub (s, i) = #"'" then implode (rev acc)
      else single_quoted (i + 1) (String.sub (s, i) :: acc)
    fun double_quoted i escaped acc =
      if i >= n then implode (rev acc)
      else
        let val c = String.sub (s, i)
        in
          if escaped then double_quoted (i + 1) false (c :: acc)
          else if c = #"\\" then double_quoted (i + 1) true acc
          else if c = #"\"" then implode (rev acc)
          else double_quoted (i + 1) false (c :: acc)
        end
    fun plain i acc =
      if i >= n then implode (rev acc)
      else
        let val c = String.sub (s, i)
        in
          if Char.isAlphaNum c orelse c = #"-" orelse c = #"_" then
            plain (i + 1) (c :: acc)
          else implode (rev acc)
        end
    val i = skip_ws 0
  in
    if i >= n then ""
    else case String.sub (s, i) of
        #"\"" => double_quoted (i + 1) false []
      | #"'" => single_quoted (i + 1) []
      | _ => plain i []
  end

fun line_is_header t = size t > 0 andalso String.sub (t, 0) = #"["
fun header_first_name t =
  let val start = if size t > 1 andalso String.sub (t, 1) = #"[" then 2 else 1
      val rest = if start <= size t then String.substring (t, start, size t - start) else ""
  in first_key_name rest end

fun find_keyval_eq s =
  let
    val n = size s
    fun go i quote escaped =
      if i >= n then NONE
      else
        let val c = String.sub (s, i)
        in
          case quote of
              NONE =>
                if c = #"#" then NONE
                else if c = #"\"" orelse c = #"'" then go (i + 1) (SOME c) false
                else if c = #"=" then SOME i
                else go (i + 1) NONE false
            | SOME q =>
                if escaped then go (i + 1) (SOME q) false
                else if q = #"\"" andalso c = #"\\" then go (i + 1) (SOME q) true
                else if c = q then go (i + 1) NONE false
                else go (i + 1) (SOME q) false
        end
  in go 0 NONE false end

fun line_is_mcp_keyval t =
  case find_keyval_eq t of
      NONE => false
    | SOME i => first_key_name (String.substring (t, 0, i)) = "mcp"

datatype mcp_value_state =
    McpValueState of {brackets : int, braces : int, parens : int, triple : char option}

val no_mcp_value_state = McpValueState {brackets = 0, braces = 0, parens = 0, triple = NONE}

fun mcp_value_open (McpValueState {brackets, braces, parens, triple}) =
  brackets > 0 orelse braces > 0 orelse parens > 0 orelse isSome triple

fun scan_mcp_value (McpValueState {brackets, braces, parens, triple}) line =
  let
    val n = size line
    fun starts_triple i q =
      i + 2 < n andalso String.sub (line, i) = q andalso
      String.sub (line, i + 1) = q andalso String.sub (line, i + 2) = q
    fun skip_quoted i q escaped =
      if i >= n then i
      else if escaped then skip_quoted (i + 1) q false
      else if q = #"\"" andalso String.sub (line, i) = #"\\" then skip_quoted (i + 1) q true
      else if String.sub (line, i) = q then i + 1
      else skip_quoted (i + 1) q false
    fun find_triple i q =
      if i >= n then (false, n)
      else if q = #"\"" andalso String.sub (line, i) = #"\\" then
        if i + 1 < n then find_triple (i + 2) q else (false, n)
      else if starts_triple i q then (true, i + 3)
      else find_triple (i + 1) q
    fun loop i bs br pa tr =
      if i >= n then McpValueState {brackets = bs, braces = br, parens = pa, triple = tr}
      else
        case tr of
            SOME q =>
              (case find_triple i q of
                   (true, j) => loop j bs br pa NONE
                 | (false, _) => McpValueState {brackets = bs, braces = br, parens = pa, triple = SOME q})
          | NONE =>
              let val c = String.sub (line, i)
              in
                if c = #"#" then McpValueState {brackets = bs, braces = br, parens = pa, triple = NONE}
                else if c = #"\"" orelse c = #"'" then
                  if starts_triple i c then loop (i + 3) bs br pa (SOME c)
                  else loop (skip_quoted (i + 1) c false) bs br pa NONE
                else if c = #"[" then loop (i + 1) (bs + 1) br pa NONE
                else if c = #"]" then loop (i + 1) (Int.max (0, bs - 1)) br pa NONE
                else if c = #"{" then loop (i + 1) bs (br + 1) pa NONE
                else if c = #"}" then loop (i + 1) bs (Int.max (0, br - 1)) pa NONE
                else if c = #"(" then loop (i + 1) bs br (pa + 1) NONE
                else if c = #")" then loop (i + 1) bs br (Int.max (0, pa - 1)) NONE
                else loop (i + 1) bs br pa NONE
              end
  in loop 0 brackets braces parens triple end

fun split_mcp_lines text =
  let
    val n = size text
    val ends_newline = n > 0 andalso String.sub (text, n - 1) = #"\n"
    val stop = if ends_newline then n - 1 else n
    fun loop i start acc =
      if i >= stop then List.rev (String.substring (text, start, stop - start) :: acc)
      else if String.sub (text, i) = #"\n" then
        loop (i + 1) (i + 1) (String.substring (text, start, i - start) :: acc)
      else loop (i + 1) start acc
  in (loop 0 0 [], ends_newline) end

fun text_without_mcp text =
  let
    val (initial_lines, ends_newline) = split_mcp_lines text
    fun join kept_rev =
      String.concatWith "\n" (rev kept_rev) ^ (if ends_newline then "\n" else "")
    fun go (lines, kept_rev, pending_rev, in_mcp, at_root, value_state, drop_value, changed) =
      case (lines, value_state) of
          ([], _) =>
            if changed then join (pending_rev @ kept_rev) else text
        | (line :: rest, SOME vs) =>
            let
              val vs' = scan_mcp_value vs line
              val (kept_rev', pending_rev') =
                if drop_value then (kept_rev, pending_rev)
                else (line :: (pending_rev @ kept_rev), [])
              val value_state' = if mcp_value_open vs' then SOME vs' else NONE
            in go (rest, kept_rev', pending_rev', in_mcp, at_root, value_state', drop_value, changed) end
        | (line :: rest, NONE) =>
            let val t = trim_ws line
            in
              if t = "" then
                if in_mcp then go (rest, kept_rev, [], in_mcp, at_root, NONE, false, true)
                else go (rest, kept_rev, line :: pending_rev, in_mcp, at_root, NONE, false, changed)
              else if line_is_header t then
                if header_first_name t = "mcp" then
                  go (rest, kept_rev, [], true, false, NONE, false, true)
                else
                  go (rest, line :: (pending_rev @ kept_rev), [], false, false, NONE, false, changed)
              else if String.sub (t, 0) = #"#" then
                if in_mcp then go (rest, kept_rev, [], in_mcp, at_root, NONE, false, changed)
                else
                  go (rest, line :: (pending_rev @ kept_rev), [], in_mcp, at_root, NONE, false, changed)
              else
                let
                  val drop = in_mcp orelse (at_root andalso line_is_mcp_keyval t)
                  val kept_rev' = if drop then kept_rev else line :: (pending_rev @ kept_rev)
                  val vs = scan_mcp_value no_mcp_value_state line
                  val value_state' = if mcp_value_open vs then SOME vs else NONE
                  val changed' = changed orelse drop
                in go (rest, kept_rev', [], in_mcp, at_root, value_state', drop, changed') end
            end
  in go (initial_lines, [], [], false, true, NONE, false, false) end

(* One line of key=value fields; holbuild context prints it after the ids. *)
fun limits_text ({max_workers, max_total_mb, max_heap_mb, max_rss_mb, max_wall_ms, max_cpu_ms,
                  idle_minutes, cgroup_root, ...} : config) =
  String.concatWith " "
    ["max_workers=" ^ Int.toString max_workers,
     "max_total_mb=" ^ (if max_total_mb = 0 then "auto" else Int.toString max_total_mb),
     "max_heap_mb=" ^ Int.toString max_heap_mb,
     "max_rss_mb=" ^ Int.toString max_rss_mb,
     "max_wall_ms=" ^ Int.toString max_wall_ms,
     "max_cpu_ms=" ^ Int.toString max_cpu_ms,
     "idle_minutes=" ^ Int.toString idle_minutes,
     "cgroup_root=" ^ Option.getOpt (cgroup_root, "-")]

end
