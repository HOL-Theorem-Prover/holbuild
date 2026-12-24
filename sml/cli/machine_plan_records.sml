structure HolbuildMachinePlanRecords : sig
  exception Invalid of string
  type file = {path : string, sha256 : string}
  type facts = {file : file, dependencies : string list list}
  type source =
    {key : string, kind : string, facts : facts option, extra_inputs : file list,
     edges : string list, template : HolbuildBuildPlan.action_template, input_lines : string list,
     input_key : string, self_input_key : string}
  type theory =
    {key : string, id : string, stem : string, input_key : string, self_key : string, deps_key : string,
     descriptor : string option, preloads : string list, libraries : string list,
     run_contract : string, target : bool, edges : int list, pipeline : bool,
     proof_timeout : real option, extra_outputs : string list, require_trace : bool}
  type toolchain =
    {git : string, rev : string, exact_key : string, theory_key : string, runtime : string, analysis_key : string,
     install_key : string option}
  datatype change = Modified of {path : string, planned : bool} | Added of string | Deleted of string
  type ancestor = {key : string, input_key : string, edges : string list option}
  type guard = {path : string, reason : string}
  type slice =
    {minimum_version : string, request : string list, toolchain : toolchain, pipeline_switch : bool,
     slice_compatible : bool, config_environment : {names : string list, key : string}, changes : change list,
     guards : guard list, entry_sources : facts list, records : source list, nodes : theory list,
     boundary : ancestor list, libraries : (string * string) list,
     load_index_key : string option, plan_deps_key : string option,
     roots : string list option, split_libraries : string list, sources : string list,
     has_generators : bool option}
  val version : int
  type encoding = {text : string -> string, texts : string list -> string, descriptor : string -> string}
  val inline : (string -> string) -> encoding
  val compact : (string -> string) -> encoding * (unit -> string list)
  val source : encoding -> source -> string
  val theory : encoding -> theory -> string
  val facts : encoding -> facts -> string
  val guard : (string -> string) -> guard -> string
  val read_slice : string -> slice
  val self_key : string -> string list -> string
  val library_line : string -> string
end =
struct
  structure Plan = HolbuildBuildPlan
  structure Out = HolbuildMachineOutput
  structure Status = HolbuildStatus
  val bool = Status.json_bool_field
  val arr = Out.array
  val field = Out.field
  fun str encode name value = field name (encode value)
  val version = 3

  type encoding = {text : string -> string, texts : string list -> string, descriptor : string -> string}

  fun inline encode : encoding =
    let
      val escaped = ref (Binarymap.mkDict String.compare)
      fun text value =
        case Binarymap.peek (!escaped, value) of
            SOME json => json
          | NONE =>
              let val json = encode value
              in escaped := Binarymap.insert (!escaped, value, json); json end
    in {text = text, texts = arr o map text, descriptor = encode} end

  fun compact encode =
    let
      fun table render =
        let
          val indices = ref (Binarymap.mkDict String.compare)
          val rows = ref []
          val next = ref 0
          fun intern value =
            case Binarymap.peek (!indices, value) of
                SOME id => id
              | NONE =>
                  let val id = Int.toString (!next)
                  in
                    indices := Binarymap.insert (!indices, value, id);
                    rows := render value :: !rows;
                    next := !next + 1;
                    id
                  end
        in (intern, fn () => arr (rev (!rows))) end
      val (text, strings) = table encode
      val (list, lists) = table (fn row => row)
      fun texts values = list (arr (map text values))
      fun descriptor packed =
        let
          fun row [""] = NONE
            | row ("L" :: fields) =
                SOME (arr (text "L" :: map (texts o HolbuildPlanRecord.split_items) fields))
            | row fields = SOME (arr (map text fields))
        in arr (List.mapPartial row (HolbuildPlanRecord.lines_fields packed)) end
    in
      ({text = text, texts = texts, descriptor = descriptor},
       fn () => [field "strings" (strings ()), field "lists" (lists ())])
    end

  exception Invalid of string
  type file = {path : string, sha256 : string}
  type facts = {file : file, dependencies : string list list}
  type source =
    {key : string, kind : string, facts : facts option, extra_inputs : file list,
     edges : string list, template : Plan.action_template, input_lines : string list,
     input_key : string, self_input_key : string}
  type theory =
    {key : string, id : string, stem : string, input_key : string, self_key : string, deps_key : string,
     descriptor : string option, preloads : string list, libraries : string list,
     run_contract : string, target : bool, edges : int list, pipeline : bool,
     proof_timeout : real option, extra_outputs : string list, require_trace : bool}
  type toolchain =
    {git : string, rev : string, exact_key : string, theory_key : string, runtime : string, analysis_key : string,
     install_key : string option}
  datatype change = Modified of {path : string, planned : bool} | Added of string | Deleted of string
  type ancestor = {key : string, input_key : string, edges : string list option}
  type guard = {path : string, reason : string}
  type slice =
    {minimum_version : string, request : string list, toolchain : toolchain, pipeline_switch : bool,
     slice_compatible : bool, config_environment : {names : string list, key : string}, changes : change list,
     guards : guard list, entry_sources : facts list, records : source list, nodes : theory list,
     boundary : ancestor list, libraries : (string * string) list,
     load_index_key : string option, plan_deps_key : string option,
     roots : string list option, split_libraries : string list, sources : string list,
     has_generators : bool option}

  fun file encode ({path, sha256} : file) = Out.object [str encode "path" path, str encode "sha256" sha256]
  fun facts ({text, texts, ...} : encoding) ({file = input, dependencies} : facts) =
    Out.object [field "file" (file text input), field "dependencies" (arr (map texts dependencies))]

  fun template ({text, texts, ...} : encoding) ({head, before_inputs, after_inputs, deps} : Plan.action_template) =
    let
      fun dep (Plan.ExternalAction name) = text name
        | dep (Plan.ProjectAction {key, name}) = arr [text key, text name]
    in
      Out.object [field "head" (texts head), field "before_inputs" (texts before_inputs),
                  field "after_inputs" (texts after_inputs), field "deps" (arr (map dep deps))]
    end

  fun source (encoding as {text, texts, ...} : encoding) ({key, kind, facts = extracted, extra_inputs, edges, template = action, input_lines,
               input_key, self_input_key} : source) =
    Out.object
      [str text "key" key, str text "kind" kind, field "facts" (Out.nullable (facts encoding) extracted),
       field "extra_inputs" (arr (map (file text) extra_inputs)), field "edges" (texts edges),
       field "action" (template encoding action), field "input_lines" (texts input_lines),
       str text "input_key" input_key, str text "self_input_key" self_input_key]

  fun theory ({text, texts, descriptor = describe} : encoding)
              ({key, id, stem, input_key, self_key, deps_key, descriptor, preloads, libraries,
               run_contract, target, edges, pipeline, proof_timeout, extra_outputs, require_trace} : theory) =
    let fun json_real value = String.map (fn #"~" => #"-" | c => c) (Real.toString value)
    in
      Out.object
        [str text "key" key, str text "id" id, str text "stem" stem, str text "input_key" input_key,
         str text "self_key" self_key, str text "deps_key" deps_key,
         field "descriptor" (Out.nullable describe descriptor),
         field "preload_order_lines" (texts preloads), field "libraries" (texts libraries),
         str text "run_contract" run_contract, bool "target" target,
         field "edges" (arr (map Int.toString edges)), bool "pipeline" pipeline,
         Status.json_object_field "reuse"
           [field "proof_timeout" (Out.nullable json_real proof_timeout),
            field "extra_outputs" (texts extra_outputs), bool "require_trace" require_trace]]
    end

  fun guard encode ({path, reason} : guard) = Out.object [str encode "path" path, str encode "reason" reason]

  fun self_key self [] = self
    | self_key self lines = HolbuildHash.string_sha256 (HolbuildKVCodec.render (self :: lines))

  fun library_line key = "lib " ^ key

  fun bad message = raise Invalid message

  fun find (JSON.OBJECT pairs) key = Option.map #2 (List.find (fn (name, _) => name = key) pairs)
    | find _ key = bad ("expected object with " ^ key)

  fun member item key =
    case find item key of
        SOME value => value
      | NONE => bad ("missing " ^ key)

  fun text (JSON.STRING s) = s
    | text _ = bad "expected string"
  fun array (JSON.ARRAY xs) = xs
    | array _ = bad "expected array"
  fun integer (JSON.INT n) = (IntInf.toInt n handle Overflow => bad "integer out of range")
    | integer _ = bad "expected integer"
  fun boolean (JSON.BOOL value) = value
    | boolean _ = bad "expected boolean"
  fun real (JSON.FLOAT x) = x
    | real (JSON.INT n) = Real.fromLargeInt n
    | real _ = bad "expected number"
  fun optional decode JSON.NULL = NONE
    | optional decode x = SOME (decode x)
  val texts = map text o array

  fun digest obj =
    let val value = text obj
    in if HolbuildHash.valid_sha256 value then value else bad "expected SHA-256 digest" end

  fun parse_file item : file =
    let val get = member item
    in {path = text (get "path"), sha256 = digest (get "sha256")} end

  fun parse_facts item : facts =
    let val get = member item
    in {file = parse_file (get "file"), dependencies = map texts (array (get "dependencies"))} end

  fun parse_template item : Plan.action_template =
    let
      val get = member item
      fun dep (JSON.STRING name) = Plan.ExternalAction name
        | dep (JSON.ARRAY [JSON.STRING key, JSON.STRING name]) = Plan.ProjectAction {key = key, name = name}
        | dep _ = bad "expected an action dependency"
    in
      {head = texts (get "head"), before_inputs = texts (get "before_inputs"),
       after_inputs = texts (get "after_inputs"), deps = map dep (array (get "deps"))}
    end

  fun parse_source item : source =
    let val get = member item
    in
      {key = text (get "key"), kind = text (get "kind"), facts = optional parse_facts (get "facts"),
       extra_inputs = map parse_file (array (get "extra_inputs")), edges = texts (get "edges"),
       template = parse_template (get "action"), input_lines = texts (get "input_lines"),
       input_key = digest (get "input_key"), self_input_key = digest (get "self_input_key")}
    end

  fun parse_theory item : theory =
    let
      val get = member item
      val reuse = member (get "reuse")
    in
      {key = text (get "key"), id = text (get "id"), stem = text (get "stem"),
       input_key = digest (get "input_key"), self_key = digest (get "self_key"), deps_key = digest (get "deps_key"),
       descriptor = optional text (get "descriptor"), preloads = texts (get "preload_order_lines"),
       libraries = texts (get "libraries"), run_contract = digest (get "run_contract"),
       target = boolean (get "target"), edges = map integer (array (get "edges")),
       pipeline = boolean (get "pipeline"), proof_timeout = optional real (reuse "proof_timeout"),
       extra_outputs = texts (reuse "extra_outputs"), require_trace = boolean (reuse "require_trace")}
    end

  fun parse_change item =
    let val get = member item
        val path = text (get "path")
        fun planned () = getOpt (Option.map boolean (find item "planned"), true)
    in
      case text (get "kind") of
          "modified" => Modified {path = path, planned = planned ()}
        | "added" => Added path
        | "deleted" => Deleted path
        | _ => bad "expected modified, added or deleted"
    end

  fun parse_ancestor source_keys item : ancestor =
    let val get = member item
        fun edge value =
          Vector.sub (source_keys, integer value)
          handle Subscript => bad "boundary edge out of range"
        val edges =
          case item of JSON.OBJECT fields => Option.map ((map edge o array) o #2)
                 (List.find (fn (name, _) => name = "edges") fields)
                     | _ => NONE
    in {key = text (get "key"), input_key = digest (get "input_key"), edges = edges} end

  fun parse_guard item : guard =
    let val get = member item
    in {path = text (get "path"), reason = text (get "reason")} end

  fun parse_library item =
    let val get = member item
    in (text (get "key"), digest (get "self_input_key")) end

  fun read_slice path : slice =
    let
      fun with_source input read =
        (read input before JSONParser.close input)
        handle error => (JSONParser.close input; raise error)
      fun parse input =
        let
          val value = JSONParser.parse input
          val (tail, _) = valOf (!input)
          val _ = if CharVector.all (Char.contains " \t\r\n") (#1 (TextIO.StreamIO.inputAll tail)) then ()
                  else raise Fail "unexpected text after base slice"
        in value end
      (* The vendored reader rejects literal DEL, which JSON strings allow.
         Leave existing escape sequences for the reader to validate. *)
      fun escape_del raw =
        let
          val size = String.size raw
          fun scan start i pieces =
            if i = size then
              String.concat (rev (String.extract (raw, start, NONE) :: pieces))
            else
              case String.sub (raw, i) of
                  #"\\" => scan start (Int.min (i + 2, size)) pieces
                | #"\127" =>
                    scan (i + 1) (i + 1)
                      ("\\u007f" :: String.substring (raw, start, i - start) :: pieces)
                | _ => scan start (i + 1) pieces
        in scan 0 0 [] end
      fun read input =
        parse input
        handle error as Fail message =>
          if String.isSuffix ": non-printing ASCII character" message then
            let
              (* A failed parse leaves the source at the original position. *)
              val (start, _) = valOf (!input)
              val stream = TextIO.mkInstream start
              val _ = input := NONE
              val raw = HolbuildFileUtil.read_text_and_close stream
            in with_source (JSONParser.openString (escape_del raw)) parse end
          else raise error
      val json = with_source (JSONParser.openFile path) read
        handle Fail message => bad message | IO.Io _ => bad ("cannot read " ^ path)
      val get = member json
      val _ = if integer (get "api_version") = version then () else bad "unsupported api_version"
      val tc = member (get "toolchain")
      fun optional_key item name = Option.mapPartial (optional digest) (find item name)
      val optional_texts = Option.map texts o find json
      val env = member (get "config_environment")
      val records = map parse_source (array (get "records"))
      val boundary = array (get "boundary")
      val source_keys = Vector.fromList (map (fn row => text (member row "key")) boundary @ map #key records)
    in
      {minimum_version = text (get "minimum_version"), request = texts (get "request"),
       toolchain = {git = text (tc "git"), rev = text (tc "rev"), exact_key = digest (tc "exact_key"),
                    theory_key = digest (tc "theory_key"), runtime = digest (tc "heap_runtime"),
                    analysis_key = digest (tc "analysis_key"), install_key = optional_key (get "toolchain") "install_key"},
       pipeline_switch = boolean (get "pipeline_switch"),
       slice_compatible = boolean (get "slice_compatible"),
       config_environment = {names = texts (env "names"), key = digest (env "key")},
       changes = map parse_change (array (get "changes")), guards = map parse_guard (array (get "guards")),
       entry_sources = map parse_facts (array (get "entry_sources")),
       records = records, nodes = map parse_theory (array (get "nodes")),
       boundary = map (parse_ancestor source_keys) boundary, libraries = map parse_library (array (get "libraries")),
       load_index_key = optional_key json "load_index_key", plan_deps_key = optional_key json "plan_deps_key",
       roots = optional_texts "roots", split_libraries = getOpt (optional_texts "split_libraries", []),
       sources = getOpt (optional_texts "sources", []),
       has_generators = Option.map (not o null o array) (find json "generators")}
    end
end
