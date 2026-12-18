structure HolbuildCacheRequestStats : sig
  type t
  type attempt
  datatype phase = Walk | Install | Restore | Modules
  datatype kind = Manifest | Blob | Module
  datatype work = Decode | Hash | Place
  val create: unit -> t
  val phase: t option -> phase -> (unit -> 'a) -> 'a
  val phase_recording_manifest_reads: (string -> unit) option -> t option -> phase -> (unit -> 'a) -> 'a
  val manifest_read: string -> unit
  val modules: (unit -> 'a) -> 'a
  val inherit_scope: unit -> (unit -> unit) -> unit -> unit
  val request: (unit -> kind) -> (unit -> 'a) -> 'a
  val replica: (unit -> 'a) -> 'a
  val retry: (unit -> 'a) -> 'a
  val begin: unit -> attempt option
  val finish: attempt -> {status: int option, us: LargeInt.int, bytes: LargeInt.int} -> unit
  val local_hits: kind -> int -> unit
  val timed: work -> (unit -> 'a) -> 'a
  val fields: t -> (string * LargeInt.int) list
end =
struct
datatype phase = Walk | Install | Restore | Modules
datatype kind = Manifest | Blob | Module
datatype work = Decode | Hash | Place

val phases = [(Walk, "walk"), (Install, "install"), (Restore, "restore"), (Modules, "modules")]
val kinds = [(Manifest, "manifest"), (Blob, "blob"), (Module, "module")]
val outcomes = ["ok", "miss", "throttle", "server", "other", "failed", "replica", "retry"]
val work_fields = [(Decode, "decode"), (Hash, "hash"), (Place, "place")]

fun phase_index Walk = 0 | phase_index Install = 1 | phase_index Restore = 2 | phase_index Modules = 3
fun kind_index Manifest = 0 | kind_index Blob = 1 | kind_index Module = 2
fun work_index Decode = 0 | work_index Hash = 1 | work_index Place = 2

type totals = LargeInt.int * LargeInt.int * LargeInt.int
type counters =
  {lock: Mutex.mutex, requests: totals array, hits: LargeInt.int array,
   work: LargeInt.int array, active: int ref, peak: int ref, last: Time.time ref,
   busy: LargeInt.int ref, integral: LargeInt.int ref}
type t = counters option array
type scope =
  {action: t, phase: phase, counters: counters, kind: kind option, replica: bool, retry: bool,
   record_manifest_read: (string -> unit) option}
type attempt = {counters: counters, kind: kind, replica: bool, retry: bool}

val tag : scope option Universal.tag = Universal.tag ()
fun current () = Option.join (Thread.getLocal tag)
fun create () : t = Array.array (length phases, NONE)

fun with_scope scope f =
  let val saved = current ()
  in
    Thread.setLocal (tag, SOME scope);
    (f () handle e => (Thread.setLocal (tag, saved); raise e))
    before Thread.setLocal (tag, saved)
  end

fun phase_recording_manifest_reads _ NONE _ f = f ()
  | phase_recording_manifest_reads record_manifest_read (SOME action) phase f =
  let
    val i = phase_index phase
    val counters =
      case Array.sub (action, i) of
          SOME counters => counters
        | NONE =>
            let val counters =
              {lock = Mutex.mutex (), requests = Array.array (length kinds * length outcomes, (0, 0, 0)),
               hits = Array.array (length kinds, 0), work = Array.array (length work_fields, 0),
               active = ref 0, peak = ref 0, last = ref Time.zeroTime, busy = ref 0, integral = ref 0}
            in Array.update (action, i, SOME counters); counters end
  in
    with_scope {action = action, phase = phase, counters = counters, kind = NONE, replica = false,
                retry = false, record_manifest_read = record_manifest_read} f
  end

fun phase action phase f = phase_recording_manifest_reads NONE action phase f

fun manifest_read key =
  case current () of SOME {record_manifest_read = SOME record, ...} => record key | _ => ()

fun modules f =
  case current () of SOME {action, ...} => phase (SOME action) Modules f | NONE => f ()

fun inherit_scope () =
  case current () of SOME scope => (fn f => fn () => with_scope scope f) | NONE => (fn f => f)

fun request kind f =
  case current () of
      NONE => f ()
    | SOME {action, phase, counters, replica, retry, record_manifest_read, ...} =>
        let val kind = kind ()
        in
          with_scope {action = action, phase = phase, counters = counters,
                      kind = SOME (if phase = Modules andalso kind = Blob then Module else kind),
                      replica = replica, retry = retry, record_manifest_read = record_manifest_read} f
        end

fun replica f =
  case current () of
      NONE => f ()
    | SOME {action, phase, counters, kind, retry, record_manifest_read, ...} =>
        with_scope {action = action, phase = phase, counters = counters, kind = kind, replica = true, retry = retry,
                    record_manifest_read = record_manifest_read} f

fun retry f =
  case current () of
      NONE => f ()
    | SOME {action, phase, counters, kind, replica, record_manifest_read, ...} =>
        with_scope {action = action, phase = phase, counters = counters, kind = kind, replica = replica, retry = true,
                    record_manifest_read = record_manifest_read} f

fun locked ({lock, ...} : counters) f =
  (Mutex.lock lock;
   (f () handle e => (Mutex.unlock lock; raise e)) before Mutex.unlock lock)

fun elapsed now start = LargeInt.max (0, Time.toMicroseconds (Time.- (now, start)))

fun advance ({active, peak, last, busy, integral, ...} : counters) delta =
  let
    val now = Time.now ()
    val width = !active
    val us = elapsed now (!last)
  in
    if width = 0 then ()
    else (busy := !busy + us; integral := !integral + us * Int.toLarge width);
    active := width + delta;
    peak := Int.max (!peak, !active);
    last := now
  end

fun begin () =
  case current () of
      SOME {kind = SOME kind, counters, replica, retry, ...} =>
        (locked counters (fn () => advance counters 1);
         SOME {kind = kind, counters = counters, replica = replica, retry = retry})
    | _ => NONE

fun outcome NONE = 5
  | outcome (SOME 404) = 1
  | outcome (SOME 429) = 2
  | outcome (SOME code) =
      if 200 <= code andalso code < 300 then 0
      else if 500 <= code andalso code < 600 then 3
      else 4

fun finish ({counters, kind, replica, retry} : attempt) {status, us, bytes} =
  let
    val requests = #requests counters
    val base = kind_index kind * length outcomes
    fun add category =
      let
        val i = base + category
        val (n, old_us, old_bytes) = Array.sub (requests, i)
      in Array.update (requests, i, (n + 1, old_us + us, old_bytes + bytes)) end
  in
    locked counters (fn () =>
      (advance counters ~1;
       add (outcome status);
       if replica then add 6 else ();
       if retry then add 7 else ()))
  end

fun local_hits kind n =
  case current () of
      NONE => ()
    | SOME {counters, ...} =>
        let val i = kind_index kind and hits = #hits counters
        in locked counters (fn () => Array.update (hits, i, Array.sub (hits, i) + Int.toLarge n)) end

fun timed step f =
  case current () of
      NONE => f ()
    | SOME {counters, ...} =>
        let
          val start = Time.now ()
          val i = work_index step and work = #work counters
          fun record () =
            let val us = elapsed (Time.now ()) start
            in locked counters (fn () => Array.update (work, i, Array.sub (work, i) + us)) end
        in (f () handle e => (record (); raise e)) before record () end

fun fields action =
  let
    fun nonzero _ 0 = []
      | nonzero name value = [(name, value)]
    fun phase_fields (phase, label) =
      case Array.sub (action, phase_index phase) of
          NONE => []
        | SOME (counters as {requests, hits, work, active, peak, last, busy, integral, ...}) =>
            locked counters (fn () =>
              let
                val prefix = "cache" ^ label
                fun kind_fields (kind, label) =
                  let
                    val prefix = prefix ^ label
                    val k = kind_index kind
                    fun group (i, name) =
                      let val (n, us, bytes) = Array.sub (requests, k * length outcomes + i)
                      in nonzero (prefix ^ name ^ "n") n @ nonzero (prefix ^ name ^ "us") us @
                         nonzero (prefix ^ name ^ "bytes") bytes end
                  in nonzero (prefix ^ "localn") (Array.sub (hits, k)) @
                     List.concat (ListPair.mapEq group (List.tabulate (length outcomes, fn i => i), outcomes)) end
                val pending = if !active = 0 then 0 else elapsed (Time.now ()) (!last)
              in
                List.concat (map kind_fields kinds) @
                List.concat (map (fn (step, name) => nonzero (prefix ^ name ^ "us") (Array.sub (work, work_index step))) work_fields) @
                nonzero (prefix ^ "busyus") (!busy + pending) @
                nonzero (prefix ^ "inflightus") (!integral + pending * Int.toLarge (!active)) @
                nonzero (prefix ^ "peak") (Int.toLarge (!peak))
              end)
  in List.concat (map phase_fields phases) end
end
