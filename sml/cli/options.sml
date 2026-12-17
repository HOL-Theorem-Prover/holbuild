structure HolbuildCliOptions : sig
  datatype 'a flag_action = Consume of 'a | Keep of 'a | ReadValue of string * (string -> 'a)
  exception Error of string
  val configure_cooperation : string option -> int option -> int option -> int option -> unit
  val parse_cooperation_options :
     string list -> (string option * int option * int option) * string list * string list
  val parse_cooperation_options_report :
     (string -> 'a) ->
       string list -> (string option * int option * int option) * string list * string list
  type global_options =
    {cache_dir : string option, holdir : string option, jobs : int option, json : bool,
     maxheap : int option, prefetch_concurrency : int option, remote_cache : string option,
     source_dir : string option, verbosity : HolbuildStatus.verbosity}
  val parse_global_options : string list -> global_options * string list * string list
  val parse_global_options_report :
     (string -> 'a) -> string list -> global_options * string list * string list
  val positive_int : string -> string -> int
  val read_gb : string -> (IntInf.int -> 'a) -> 'a flag_action
  val read_operand : string -> (string -> 'a) -> 'a flag_action
  val reject_runtime_options : string list -> string list -> unit
  val runtime_options : string list -> string list
  val set_flag : bool ref -> unit flag_action
  val split_options :
     ('a -> string * string option * string -> 'a flag_action) ->
       'a -> string list -> 'a * string list
  val split_switches : (string * bool ref) list -> string list -> string list
  val split_value : string -> string -> (string -> 'a) -> 'a -> string list -> 'a * string list
  val theory_run_flags : string list
end =
struct

exception Error of string

datatype 'a flag_action =
    Keep of 'a
  | Consume of 'a
  | ReadValue of string * (string -> 'a)

(* Keep the original argument for pass-through and diagnostics. Each scan
   decides which spellings it accepts and runs its handlers in argument order. *)
fun split_options_with_taken_report report parse initial args =
  let
    fun loop state kept taken [] = (state, rev kept, rev taken)
      | loop state kept taken (arg :: rest) =
          let
            val (name, value) =
              if String.isPrefix "--" arg then
                let
                  val (name, suffix) = Substring.splitl (fn c => c <> #"=") (Substring.full arg)
                in
                  (Substring.string name,
                   if Substring.isEmpty suffix then NONE
                   else SOME (Substring.string (Substring.triml 1 suffix)))
                end
              else (arg, NONE)
          in
            case parse state (name, value, arg)
                   handle Error msg => (report msg; Consume state) of
                Keep next => loop next (arg :: kept) taken rest
              | Consume next => loop next kept ([arg] :: taken) rest
              | ReadValue (missing, read) =>
                  let fun read_value text = read text handle Error msg => (report msg; state)
                  in
                    case (value, rest) of
                        (SOME text, _) => loop (read_value text) kept ([arg] :: taken) rest
                      | (NONE, text :: tail) => loop (read_value text) kept ([arg, text] :: taken) tail
                      | (NONE, []) => (report missing; loop state kept ([arg] :: taken) [])
                  end
          end
  in
    loop initial [] [] args
  end

fun split_options_with_taken parse = split_options_with_taken_report (fn msg => raise Error msg) parse

fun split_options parse initial args =
  let val (state, kept, _) = split_options_with_taken parse initial args
  in (state, kept) end

fun split_value flag missing read =
  split_options (fn state => fn (name, _, _) =>
    if name = flag then ReadValue (missing, read) else Keep state)

fun read_operand missing read =
  ReadValue (missing, fn value =>
    if String.isPrefix "-" value then raise Error missing else read value)

fun set_flag flag = (flag := true; Consume ())

fun split_switches switches args =
  let
    fun parse () (name, value, _) =
      case if isSome value then NONE else List.find (fn (flag, _) => flag = name) switches of
          SOME (_, flag) => set_flag flag
        | NONE => Keep ()
  in
    #2 (split_options parse () args)
  end

fun positive_int label text =
  let val n = Option.getOpt (Int.fromString text, 0)
  in if n >= 1 then n else raise Error (label ^ " must be a positive integer") end

fun read_gb name set =
  ReadValue (name ^ " requires N", fn text =>
    let val n = Option.getOpt (Int.fromString text, ~1)
    in if n >= 0 then set (HolbuildBuildExecCheckpointStorage.gb_to_bytes n)
       else raise Error (name ^ " must be a non-negative integer") end)

fun verbosity_value "quiet" = HolbuildStatus.Quiet
  | verbosity_value "normal" = HolbuildStatus.Normal
  | verbosity_value "verbose" = HolbuildStatus.Verbose
  | verbosity_value _ = raise Error "--verbosity must be one of: quiet, normal, verbose"

type global_options =
  {cache_dir : string option, holdir : string option, jobs : int option, json : bool,
   maxheap : int option, prefetch_concurrency : int option, remote_cache : string option,
   source_dir : string option, verbosity : HolbuildStatus.verbosity}

fun parse_global_options_report report args =
  let
    val holdir = ref NONE
    val source_dir = ref NONE
    val cache_dir = ref NONE
    val remote_cache = ref NONE
    val jobs = ref NONE
    val maxheap = ref NONE
    val prefetch_concurrency = ref NONE
    val json = ref false
    val verbosity = ref HolbuildStatus.Normal
    fun read_path missing target = ReadValue (missing, fn text => target := SOME text)
    fun read_int missing target label =
      ReadValue (missing, fn text => target := SOME (positive_int label text))
    fun parse () (name, value, arg) =
      case (name, value) of
          ("--offline", NONE) => (HolbuildOffline.enable (); Consume ())
        | ("--json", NONE) => set_flag json
        | ("--quiet", NONE) => (verbosity := HolbuildStatus.Quiet; Consume ())
        | ("--verbose", NONE) => (verbosity := HolbuildStatus.Verbose; Consume ())
        | ("--verbosity", _) =>
            ReadValue ("--verbosity requires LEVEL", fn level => verbosity := verbosity_value level)
        | ("--holdir", _) => read_path "--holdir requires PATH" holdir
        | ("--source-dir", _) => read_path "--source-dir requires PATH" source_dir
        | ("--cache-dir", _) => read_path "--cache-dir requires PATH" cache_dir
        | ("--remote-cache", _) => read_path "--remote-cache requires URL" remote_cache
        | ("--jobs", _) => read_int "--jobs requires N" jobs name
        | ("-j", NONE) => read_int "-j requires N" jobs name
        | ("--max-heap", _) => read_int "--max-heap requires MB" maxheap name
        | ("--prefetch-concurrency", _) => read_int "--prefetch-concurrency requires N" prefetch_concurrency name
        | _ =>
            if String.isPrefix "-j" arg andalso size arg > 2 then
              (jobs := SOME (positive_int "-j" (String.extract (arg, 2, NONE))); Consume ())
            else Keep ()
    val ((), rest, taken) = split_options_with_taken_report report parse () args
  in
    ({holdir = !holdir, source_dir = !source_dir, cache_dir = !cache_dir,
      remote_cache = !remote_cache, jobs = !jobs, maxheap = !maxheap,
      prefetch_concurrency = !prefetch_concurrency, json = !json, verbosity = !verbosity},
     rest, List.concat (List.filter (fn group => group <> ["--json"]) taken))
  end

fun parse_global_options args = parse_global_options_report (fn msg => raise Error msg) args

fun parse_cooperation_options_report report args =
  let
    fun parse (dir, mem, charge) (name, _, _) =
      case name of
          "--cooperate-dir" =>
            ReadValue ("--cooperate-dir requires DIR", fn path =>
              if path = "" then raise Error "--cooperate-dir requires DIR" else (SOME path, mem, charge))
        | "--machine-max-mem" =>
            ReadValue ("--machine-max-mem requires MB", fn n => (dir, SOME (positive_int "--machine-max-mem" n), charge))
        | "--child-charge" =>
            ReadValue ("--child-charge requires MB", fn n => (dir, mem, SOME (positive_int "--child-charge" n)))
        | _ => Keep (dir, mem, charge)
  in
    let val (options, rest, taken) = split_options_with_taken_report report parse (NONE, NONE, NONE) args
    in (options, rest, List.concat taken) end
  end

fun parse_cooperation_options args = parse_cooperation_options_report (fn msg => raise Error msg) args

val theory_run_flags =
  ["--trknl", "--skip-proof-steps", "--check-only", "--skip-checkpoints", "--no-checkpoint-saves", "--probes-may-follow"]

fun configure_cooperation dir budget_mb charge_mb maxheap =
  let
    val dir =
      case dir of
          SOME _ => dir
        | NONE =>
            (case OS.Process.getEnv "HOLBUILD_COOPERATE_DIR" of
                 SOME "" => NONE
               | env => env)
  in
    case (dir, budget_mb, charge_mb) of
        (SOME dir, _, _) =>
          let
            val default = HolbuildMachineMemory.default_charge_mb
            (* Without MemAvailable, charge the full child limit and its overhead. *)
            fun default_charge () =
              if HolbuildMachineMemory.has_mem_available () then
                Int.min (Option.getOpt (maxheap, default), default)
              else
                case maxheap of
                    SOME mb => mb + 1024
                  | NONE => raise Error ("--cooperate-dir requires --max-heap MB or --child-charge MB " ^
                                         "where MemAvailable cannot be read")
          in
            HolbuildMachineMemory.configure
              {dir = dir, budget_mb = budget_mb,
               charge_mb = case charge_mb of SOME mb => mb | NONE => default_charge ()}
          end
      | (NONE, SOME _, _) => raise Error "--machine-max-mem requires --cooperate-dir DIR"
      | (NONE, NONE, SOME _) => raise Error "--child-charge requires --cooperate-dir DIR"
      | (NONE, NONE, NONE) => ()
  end

(* The process's own command line, without argv[0], or [] where /proc is
   unavailable. Each argument ends in a NUL, so the last field is empty. *)
fun process_arguments () =
  (case String.fields (fn c => c = #"\000")
          (HolbuildFileUtil.with_input "/proc/self/cmdline" TextIO.inputAll) of
       [] => []
     | _ :: args => (case rev args of "" :: rest => rev rest | _ => args))
  handle IO.Io _ => []

(* The Poly/ML runtime removes its own options (--maxheap, --gcthreads, -H,
   ...) and their values from the command line before CommandLine.arguments,
   so they set holbuild's own runtime and never reach HOL. The process's own
   arguments, readable where /proc exists, still hold them: those that
   CommandLine.arguments lacks and that start with "-", as every runtime
   option does, are such options. Others (an option's value; the program
   path, when a dynamic loader started holbuild) are skipped. *)
fun runtime_options args =
  let
    fun consumed [] _ = []
      | consumed (x :: xs) (y :: ys) = if x = y then consumed xs ys else missing x xs (y :: ys)
      | consumed (x :: xs) [] = missing x xs []
    and missing x xs ys = if String.isPrefix "-" x then x :: consumed xs ys else consumed xs ys
  in
    consumed (process_arguments ()) args
  end

(* --maxheap would cap holbuild's own heap, never HOL's, so it is always an
   error. Other runtime options may tune holbuild's own runtime on purpose,
   except with run and repl, whose extra arguments are meant for HOL. *)
fun reject_runtime_options options args =
  let
    val consumed = " is consumed by holbuild's Poly/ML runtime and does not reach child HOL processes"
  in
    case (List.find (String.isPrefix "--maxheap") options, options, args) of
        (SOME arg, _, _) => raise Error (arg ^ consumed ^ "; use --max-heap MB")
      | (NONE, arg :: _, command :: _) =>
          if command = "run" orelse command = "repl" then raise Error (arg ^ consumed) else ()
      | _ => ()
  end

end
