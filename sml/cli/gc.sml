structure HolbuildCliGc =
struct

local
  structure Options = HolbuildCliOptions
  structure Cache = HolbuildCache
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure Maintenance = HolbuildCacheMaintenance
  exception Error = Options.Error

  datatype scope = ProjectOnly | CacheOnly | ToolchainsOnly

  fun parse_args unknown extra initial args =
    let
      fun parse (days, state) (name, value, arg) =
        if isSome value then raise Error (unknown ^ arg)
        else if name = "--retention-days" orelse name = "--days" then
          Options.ReadValue (unknown ^ arg, fn text => (Cache.parse_days text, state))
        else extra (days, state) arg
    in
      #1 (Options.split_options parse (Cache.default_retention_days, initial) args)
    end

  fun parse_gc_option (days, (_, scope)) "--max-checkpoints-gb" =
        Options.ReadValue ("--max-checkpoints-gb requires GB", fn text =>
          case Int.fromString text of
              SOME gb => if gb >= 0 then (days, (SOME gb, scope))
                         else raise Error "--max-checkpoints-gb must be non-negative"
            | NONE => raise Error "--max-checkpoints-gb requires an integer")
    | parse_gc_option (days, (max_gb, scope)) flag =
        let
          val selected =
            case flag of
                "--clean-only" => ProjectOnly
              | "--cache-only" => CacheOnly
              | "--toolchains-only" => ToolchainsOnly
              | _ => raise Error ("unknown gc option: " ^ flag)
          val previous = Option.getOpt (Option.map (fn (_, name) => name) scope, flag)
        in
          if previous = flag then Options.Consume (days, (max_gb, SOME (selected, flag)))
          else raise Error (previous ^ " and " ^ flag ^ " are mutually exclusive")
        end
  fun parse_cap (limit, floor) (name, value, _) =
    let
      fun read set =
        Options.ReadValue (name ^ " requires GB", fn text =>
          if HolbuildVersion.all_digits text then
            set (valOf (IntInf.fromString text) * 1073741824)
          else raise Error (name ^ " requires a non-negative integer"))
    in
      case (name, value) of
          ("--cache-limit-gb", NONE) => read (fn bytes => (SOME bytes, floor))
        | ("--cache-min-free-gb", NONE) => read (fn bytes => (limit, SOME bytes))
        | _ => Options.Keep (limit, floor)
    end
in

fun run load_project args =
  let
    val ((limit, floor), args) = Options.split_options parse_cap (NONE, NONE) args
    val (days, (max_gb, scope)) = parse_args "unknown gc option: " parse_gc_option (NONE, NONE) args
    fun project_gc () =
      let
        val project = load_project ()
        val limit = Option.getOpt (max_gb, HolbuildBuildExecLocalBuild.project_checkpoint_limit_gb project)
      in
        Checkpoints.with_project_lock project "gc" (fn () => Checkpoints.clean_project project days limit)
      end
    fun cache_gc () = (Cache.gc_root (Cache.cache_root ()) days; Maintenance.gc_checkpoint_store days)
  in
    case (scope, limit, floor) of
        (SOME (CacheOnly, _), SOME limit_bytes, _) =>
          let val cache = Cache.cache_root ()
          in
            Maintenance.enforce_worker_cache_cap true
              {cache = cache, checkpoint_root = OS.Path.concat (cache, "checkpoints"),
               limit_bytes = limit_bytes, reserve_bytes = 0,
               min_free_bytes = Option.getOpt (floor, 0), refresh = false}
          end
      | (NONE, NONE, NONE) => (project_gc (); cache_gc ())
      | (SOME (ProjectOnly, _), NONE, NONE) => project_gc ()
      | (SOME (CacheOnly, _), NONE, NONE) => cache_gc ()
      | (SOME (CacheOnly, _), NONE, SOME _) => raise Error "--cache-min-free-gb requires --cache-limit-gb"
      | (SOME (ToolchainsOnly, _), NONE, NONE) => Cache.gc_toolchains_root (Cache.cache_root ()) days
      | _ => raise Error "--cache-limit-gb and --cache-min-free-gb require --cache-only"
  end

fun cache ("gc" :: args) =
      let
        val unknown = "unknown cache gc option: "
        val (days, ()) =
          parse_args unknown (fn _ => fn arg => raise Error (unknown ^ arg)) () args
          handle Error msg => raise Cache.Error msg
      in
        Cache.gc_root (Cache.cache_root ()) days
      end
  | cache [] = raise Cache.Error "cache command requires subcommand: gc"
  | cache (cmd :: _) =
      raise Cache.Error ("unknown cache command: " ^ cmd ^ HolbuildSuggest.did_you_mean cmd ["gc"])

(* After a command that built or imported, outside its project lock: the
   project's automatic GC (when FIND_PROJECT finds one), then the cache's. The
   command has already succeeded, so a project that no longer loads only
   skips automatic GC with a warning. *)
fun automatic find_project =
  let
    val project_option = find_project ()
    val {auto, cache_gb, project_builds} =
      case project_option of
          SOME project => HolbuildLocalConfig.gc (HolbuildProject.local_config project)
        | NONE => HolbuildLocalConfig.default_gc
  in
    if not auto orelse OS.Process.getEnv "HOLBUILD_AUTO_GC" = SOME "0" then ()
    else
      (Option.app (fn project => Maintenance.auto_project_gc project project_builds) project_option;
       Maintenance.auto_cache_gc (Position.fromInt cache_gb * 1073741824))
  end
  handle e => HolbuildBuildExecBase.warn
    ("automatic gc skipped: " ^ (case e of Error msg => msg | _ => General.exnMessage e))

end

end
