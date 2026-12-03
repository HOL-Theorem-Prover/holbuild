structure HolbuildCliOptions =
struct

exception Error of string

datatype 'a flag_action =
    Keep of 'a
  | Consume of 'a
  | ReadValue of string * (string -> 'a)

(* Keep the original argument for pass-through and diagnostics. Each scan
   decides which spellings it accepts and runs its handlers in argument order. *)
fun split_options parse initial args =
  let
    fun loop state kept [] = (state, rev kept)
      | loop state kept (arg :: rest) =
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
            case parse state (name, value, arg) of
                Keep next => loop next (arg :: kept) rest
              | Consume next => loop next kept rest
              | ReadValue (missing, read) =>
                  (case (value, rest) of
                       (SOME text, _) => loop (read text) kept rest
                     | (NONE, text :: tail) => loop (read text) kept tail
                     | (NONE, []) => raise Error missing)
          end
  in
    loop initial [] args
  end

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

fun verbosity_value "quiet" = HolbuildStatus.Quiet
  | verbosity_value "normal" = HolbuildStatus.Normal
  | verbosity_value "verbose" = HolbuildStatus.Verbose
  | verbosity_value _ = raise Error "--verbosity must be one of: quiet, normal, verbose"

fun parse_global_options args =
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
    val ((), rest) = split_options parse () args
  in
    ({holdir = !holdir, source_dir = !source_dir, cache_dir = !cache_dir,
      remote_cache = !remote_cache, jobs = !jobs, maxheap = !maxheap,
      prefetch_concurrency = !prefetch_concurrency, json = !json, verbosity = !verbosity}, rest)
  end

fun parse_cooperation_options args =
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
    split_options parse (NONE, NONE, NONE) args
  end

end
