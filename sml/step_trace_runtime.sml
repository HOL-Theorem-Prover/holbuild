structure HolbuildStepTraceRuntime :>
sig
  type attempt
  val enabled : bool
  val start : {theory : string, theorem : string, phase : string, position : string,
               path : string, label : string, retry : bool, budget : real option} -> attempt
  val sample : attempt option -> (unit -> 'a) -> 'a
  val report : attempt -> string -> unit
end =
struct

type site = {theory : string, theorem : string, phase : string, position : string,
             path : string, label : string, retry : bool, budget : real option}
type reading = {wall : LargeInt.int, cpu : LargeInt.int, words : IntInf.int, inferences : int}
type attempt = {site : site, wait : Timer.real_timer, reading : reading option ref}

val enabled = OS.Process.getEnv "HOLBUILD_STEP_ALLOCATION_TRACE" = SOME "1"

fun thread_clock () =
  let
    open Foreign
    val call = buildCall2 (getSymbol (loadExecutable ()) "clock_gettime",
                           (cInt, cStar (cStruct2 (cLong, cLong))), cInt)
    fun read () =
      let
        val time = ref (0, 0)
        val _ = if call (3, time) = 0 then ()
                else raise Fail "CLOCK_THREAD_CPUTIME_ID failed"
        val (seconds, nanos) = !time
      in
        LargeInt.fromInt seconds * 1000000000 + LargeInt.fromInt nanos
      end
    val _ = read ()
  in
    read
  end

val counters =
  if enabled then
    let
      val allocated : unit -> IntInf.int = RunCall.rtsCallFull0 "PolyThreadAllocatedWords"
      val cpu = thread_clock ()
      val _ = Count.counting_thms true
    in
      SOME (allocated, cpu)
    end
  else NONE

fun start site = {site = site, wait = Timer.startRealTimer (), reading = ref NONE} : attempt

fun sample NONE run = run ()
  | sample (SOME ({reading, ...} : attempt)) run =
    let
      val (allocated, thread_cpu) = valOf counters
      val wall_start = Timer.startRealTimer ()
      val cpu_start = thread_cpu ()
      val inference_start = #total (Count.thm_count ())
      val words_start = allocated ()
      val result = run ()
      val words = allocated () - words_start
      val inferences = #total (Count.thm_count ()) - inference_start
      val cpu = thread_cpu () - cpu_start
      val wall = Time.toNanoseconds (Timer.checkRealTimer wall_start)
      val _ = reading := SOME {wall = wall, cpu = cpu, words = words, inferences = inferences}
    in
      result
    end

fun escape text =
  String.translate (fn #"\\" => "\\\\" | #"\t" => "\\t" | #"\n" => "\\n"
                      | #"\r" => "\\r" | c => String.str c) text

fun report ({site = {theory, theorem, phase, position, path, label, retry, budget},
             wait, reading} : attempt) status =
  let
    val budget_ns = case budget of
        NONE => "-"
      | SOME seconds => LargeInt.toString (Time.toNanoseconds (Time.fromReal seconds))
    val fields =
      case !reading of
          SOME {wall, cpu, words, inferences} =>
            ["worker", LargeInt.toString wall, LargeInt.toString cpu,
             IntInf.toString words, Int.toString inferences]
        | NONE => ["waiter", LargeInt.toString (Time.toNanoseconds (Timer.checkRealTimer wait)),
                   "-", "-", "-"]
  in
    TextIO.output (TextIO.stdErr, String.concatWith "\t"
      (["holbuild step-allocation-v1", escape theory, escape theorem, phase,
        position, path, (if retry then "retry" else "first"), status, budget_ns] @
       fields @ [escape label]) ^ "\n")
  end

end
