structure HolbuildEditCheckRequest : sig
  type request =
    {theory : string, previous_action : string, file : string, source : string, previous_source : string,
     record : string, prepare : bool, goal_differences : bool, scan_failures : real option, attempt : string}
  type observer = {request : request, admit_ms : LargeInt.int, emit : string -> string -> unit,
                   result : (int ref -> string) -> unit, complete : unit -> unit}
  datatype decline = StaleSeed | IneligibleSeed | SourceUnavailable | AnalysisFailed |
                     DependenciesChanged | ConeMissing | ConeChanged | ParentChanged | BuildInFlight
  exception Decline of decline * string
  val header : string
  val parse : {text : string, previous_source : string, attempt : string} -> request
  val eligible : HolbuildBuildExecWorkerInputs.action_spec -> bool
  val first_change : string -> string -> int
  val reason : decline -> string
end =
struct
  structure Inputs = HolbuildBuildExecWorkerInputs
  structure KV = HolbuildKVCodec

  type request =
    {theory : string, previous_action : string, file : string, source : string, previous_source : string,
     record : string, prepare : bool, goal_differences : bool, scan_failures : real option, attempt : string}
  type observer = {request : request, admit_ms : LargeInt.int, emit : string -> string -> unit,
                   result : (int ref -> string) -> unit, complete : unit -> unit}

  datatype decline = StaleSeed | IneligibleSeed | SourceUnavailable | AnalysisFailed |
                     DependenciesChanged | ConeMissing | ConeChanged | ParentChanged | BuildInFlight
  exception Decline of decline * string

  val header = "holbuild-edit-check-v1\n"

  fun parse {text, previous_source, attempt} =
    let
      val fields = tl (KV.lines text)
      fun field key =
        case KV.find key fields of
            SOME value => value
          | NONE => raise Inputs.ActionFailed (Inputs.SpecRejected, "edit request is missing " ^ key)
      val scan_failures =
        Option.map (fn text =>
          case HolbuildTheoryCacheManifest.parse_nonnegative_finite_real_text text of
              SOME value => value
            | NONE => raise Inputs.ActionFailed (Inputs.SpecRejected, "scan_failures must be a non-negative number"))
          (KV.find "scan_failures" fields)
      val file = field "file"
      val source =
        case HolbuildFileUtil.hex_to_bytes (field "source") of
            SOME value => value
          | NONE => raise Inputs.ActionFailed (Inputs.SpecRejected, "invalid edit source bytes")
      val _ =
        if HolbuildHash.string_sha256 source = file then ()
        else raise Inputs.ActionFailed (Inputs.SpecRejected, "edit source does not match its hash")
    in
      {theory = field "theory", previous_action = field "action", file = file, source = source,
       previous_source = previous_source,
       record = field "record", prepare = Inputs.spec_bool "prepare" (field "prepare"),
       goal_differences = Option.getOpt (Option.map (Inputs.spec_bool "goal_differences")
                                         (KV.find "goal_differences" fields), false),
       scan_failures = scan_failures, attempt = attempt}
    end

  fun eligible (spec : Inputs.action_spec) =
    #probe_points spec andalso #proof_steps spec andalso #kernel (#toolchain spec) = "stdknl" andalso
    not (#check_only spec orelse #force spec orelse #trace_steps spec)

  fun first_change before_text after_text =
    let
      val limit = Int.min (size before_text, size after_text)
      fun scan i =
        if i = limit orelse String.sub (before_text, i) <> String.sub (after_text, i) then i
        else scan (i + 1)
    in scan 0 end

  fun reason StaleSeed = "stale_seed"
    | reason IneligibleSeed = "ineligible_seed"
    | reason SourceUnavailable = "source_unavailable"
    | reason AnalysisFailed = "analysis_failed"
    | reason DependenciesChanged = "dependencies_changed"
    | reason ConeMissing = "cone_missing"
    | reason ConeChanged = "cone_changed"
    | reason ParentChanged = "parent_changed"
    | reason BuildInFlight = "build_in_flight"
end
