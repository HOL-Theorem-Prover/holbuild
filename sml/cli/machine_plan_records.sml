structure HolbuildMachinePlanRecords : sig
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
    {git : string, rev : string, exact_key : string, theory_key : string, runtime : string, analysis_key : string}
  datatype change = Modified of string | Added of string | Deleted of string
  type ancestor = {key : string, input_key : string, edges : string list option}
  type guard = {path : string, reason : string}
  type slice =
    {minimum_version : string, request : string list, toolchain : toolchain, pipeline_switch : bool,
     slice_compatible : bool, config_environment : {names : string list, key : string}, changes : change list,
     guards : guard list, entry_sources : facts list, records : source list, nodes : theory list,
     boundary : ancestor list, libraries : (string * string) list}
  val version : int
  val source : (string -> string) -> source -> string
  val theory : (string -> string) -> theory -> string
  val facts : (string -> string) -> facts -> string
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
  fun strings encode name values = field name (arr (map encode values))
  val version = 2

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
    {git : string, rev : string, exact_key : string, theory_key : string, runtime : string, analysis_key : string}
  datatype change = Modified of string | Added of string | Deleted of string
  type ancestor = {key : string, input_key : string, edges : string list option}
  type guard = {path : string, reason : string}
  type slice =
    {minimum_version : string, request : string list, toolchain : toolchain, pipeline_switch : bool,
     slice_compatible : bool, config_environment : {names : string list, key : string}, changes : change list,
     guards : guard list, entry_sources : facts list, records : source list, nodes : theory list,
     boundary : ancestor list, libraries : (string * string) list}

  fun file encode ({path, sha256} : file) = Out.object [str encode "path" path, str encode "sha256" sha256]
  fun facts encode ({file = input, dependencies} : facts) =
    Out.object [field "file" (file encode input), field "dependencies" (arr (map (arr o map encode) dependencies))]

  fun template encode ({head, before_inputs, after_inputs, deps} : Plan.action_template) =
    let
      fun dep (Plan.ExternalAction name) = encode name
        | dep (Plan.ProjectAction {key, name}) = arr (map encode [key, name])
    in
      Out.object [strings encode "head" head, strings encode "before_inputs" before_inputs,
                  strings encode "after_inputs" after_inputs, field "deps" (arr (map dep deps))]
    end

  fun source encode ({key, kind, facts = extracted, extra_inputs, edges, template = action, input_lines,
               input_key, self_input_key} : source) =
    Out.object
      [str encode "key" key, str encode "kind" kind, field "facts" (Out.nullable (facts encode) extracted),
       field "extra_inputs" (arr (map (file encode) extra_inputs)), strings encode "edges" edges,
       field "action" (template encode action), strings encode "input_lines" input_lines,
       str encode "input_key" input_key, str encode "self_input_key" self_input_key]

  fun theory encode ({key, id, stem, input_key, self_key, deps_key, descriptor, preloads, libraries,
               run_contract, target, edges, pipeline, proof_timeout, extra_outputs, require_trace} : theory) =
    let fun json_real value = String.map (fn #"~" => #"-" | c => c) (Real.toString value)
    in
      Out.object
        [str encode "key" key, str encode "id" id, str encode "stem" stem, str encode "input_key" input_key,
         str encode "self_key" self_key, str encode "deps_key" deps_key,
         field "descriptor" (Out.nullable encode descriptor),
         strings encode "preload_order_lines" preloads, strings encode "libraries" libraries,
         str encode "run_contract" run_contract, bool "target" target,
         field "edges" (arr (map Int.toString edges)), bool "pipeline" pipeline,
         Status.json_object_field "reuse"
           [field "proof_timeout" (Out.nullable json_real proof_timeout),
            strings encode "extra_outputs" extra_outputs, bool "require_trace" require_trace]]
    end

  fun guard encode ({path, reason} : guard) = Out.object [str encode "path" path, str encode "reason" reason]

  fun self_key self [] = self
    | self_key self lines = HolbuildHash.string_sha256 (HolbuildKVCodec.render (self :: lines))

  fun library_line key = "lib " ^ key

  fun bad message = raise HolbuildCliOptions.Error ("invalid base slice: " ^ message)

  fun member (JSON.OBJECT pairs) key =
        (case List.find (fn (name, _) => name = key) pairs of
             SOME (_, item) => item
           | NONE => bad ("missing " ^ key))
    | member _ key = bad ("expected object with " ^ key)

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
    in
      case text (get "kind") of
          "modified" => Modified path
        | "added" => Added path
        | "deleted" => Deleted path
        | _ => bad "expected modified, added or deleted"
    end

  fun parse_ancestor item : ancestor =
    let val get = member item
        val edges =
          case item of JSON.OBJECT fields => Option.map (texts o #2)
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
      val env = member (get "config_environment")
    in
      {minimum_version = text (get "minimum_version"), request = texts (get "request"),
       toolchain = {git = text (tc "git"), rev = text (tc "rev"), exact_key = digest (tc "exact_key"),
                    theory_key = digest (tc "theory_key"), runtime = digest (tc "heap_runtime"),
                    analysis_key = digest (tc "analysis_key")},
       pipeline_switch = boolean (get "pipeline_switch"),
       slice_compatible = boolean (get "slice_compatible"),
       config_environment = {names = texts (env "names"), key = digest (env "key")},
       changes = map parse_change (array (get "changes")), guards = map parse_guard (array (get "guards")),
       entry_sources = map parse_facts (array (get "entry_sources")),
       records = map parse_source (array (get "records")), nodes = map parse_theory (array (get "nodes")),
       boundary = map parse_ancestor (array (get "boundary")), libraries = map parse_library (array (get "libraries"))}
    end
end
