(* What a parallel build does next. Theories may be built ahead of their
   parents' proofs: a parent publishes an outline (its exports with the proofs
   deferred), and children make attempts on outlines that commit only once the
   parents' real exports match. Nodes are numbers and callers hold one lock
   around every operation. *)
structure HolbuildBuildSchedule :> sig
  type 'result t
  (* The outlines to read instead of the nodes' outputs, by their directory. *)
  type view = (int * string) list
  (* An attempt may start before a parent has anything to load. The producer is
     the parent's attempt, or NONE for its plain build. *)
  type late_parent = {parent: int, producer: int option}
  (* A run is a node with the run-wide generation of its outline or attempt. *)
  type run = {id: int, gen: int}
  datatype 'result work =
      Build of int
    | Commit of run * 'result
    | Outline of run * view
    | Attempt of run * view * late_parent list
  datatype 'result step = Work of 'result work | Wait | Finished
  datatype 'result effect =
      Discard of {run: run, result: 'result, reason: string}
    | CommitReady of run * 'result
    | Skip of {id: int, cause: string}
    | NeverPipeline of int
    | Trace of string
  datatype 'result outcome =
      Succeeded of {result: 'result, withheld_outline: string option}
    | NotCold
    | Failed of string
    | Abandoned of string
  datatype arrival = Built | Outlined of string | Pending | Gone of string

  val create:
    {deps: int list vector, name: int -> string, jobs: int,
     (* Unranked nodes run in list order, without counting descendants. *)
     ranked: bool, fail_fast: bool, pipelining: bool, allow_ahead: bool,
     is_theory: int -> bool, has_failed_prefix: int -> bool, may_pipeline: int -> bool,
     (* final: every parent has its committed outputs. *)
     cuts_off: {final: bool} -> int -> bool,
     emit: 'result effect -> unit} -> 'result t
  (* The function stops what the calling worker runs. *)
  val next: 'result t -> (unit -> unit) -> 'result step
  val stopped: 'result t -> bool
  (* Hands out no more work. *)
  val abort: 'result t -> unit
  val building: 'result t -> int list
  val built: 'result t -> int -> unit
  val failed: 'result t -> {id: int, known: bool} -> unit

  val known_cold: 'result t -> int -> bool option
  val note_cold: 'result t -> int -> bool -> unit
  val outline_finished: 'result t -> run -> {base: string, error: string option} -> unit
  (* False if the attempt was already superseded or stopped. *)
  val attempt_finished: 'result t -> run -> 'result outcome -> bool
  (* What a running attempt loaded, while its outline is still wanted. *)
  val attempt_view: 'result t -> run -> view option
  val outline_published: 'result t -> run -> {base: string, unchanged: bool} -> unit
  val outline_not_published: 'result t -> run -> string -> unit
  val late_parent_arrived: 'result t -> run -> late_parent -> arrival
  (* The outline that a built node's exports must match before it commits. *)
  val open_gate: 'result t -> int -> string option
  val gate_checked: 'result t -> int -> {mismatch: string option} -> unit
  (* Discards the attempts nothing committed and gives the summary line. *)
  val close: 'result t -> string
end =
struct

type view = (int * string) list
type late_parent = {parent: int, producer: int option}
type run = {id: int, gen: int}
datatype 'result work =
    Build of int
  | Commit of run * 'result
  | Outline of run * view
  | Attempt of run * view * late_parent list
datatype 'result step = Work of 'result work | Wait | Finished
datatype 'result effect =
    Discard of {run: run, result: 'result, reason: string}
  | CommitReady of run * 'result
  | Skip of {id: int, cause: string}
  | NeverPipeline of int
  | Trace of string
datatype 'result outcome =
    Succeeded of {result: 'result, withheld_outline: string option}
  | NotCold
  | Failed of string
  | Abandoned of string
datatype arrival = Built | Outlined of string | Pending | Gone of string

type ids = int Binaryset.set
val no_ids : ids = Binaryset.empty Int.compare

(* The dependency graph and its ranking. *)
type graph =
  {deps: int list vector, dependents: int list vector, depth: int -> int,
   best_matching: (int -> bool) -> int list -> (int * int list) option}

fun dependents_of deps =
  let val dependents = Array.array (Vector.length deps, [] : int list)
  in
    Vector.appi (fn (id, parents) =>
        List.app (fn parent => Array.update (dependents, parent, id :: Array.sub (dependents, parent))) parents) deps;
    Array.vector dependents
  end

fun depths dependents =
  let
    val known = Array.array (Vector.length dependents, ~1)
    fun depth id =
      if Array.sub (known, id) >= 0 then Array.sub (known, id)
      else
        let val d = List.foldl (fn (child, d) => Int.max (d, 1 + depth child)) 0 (Vector.sub (dependents, id))
        in Array.update (known, id, d); d end
  in depth end

(* One bit per descendant: O(N * E / 8). *)
fun descendant_counts dependents =
  let
    val count = Vector.length dependents
    val sets = Array.array (count, NONE : Word8Array.array option)
    fun mark set id =
      Word8Array.update (set, id div 8, Word8.orb (Word8Array.sub (set, id div 8), Word8.<< (0w1, Word.fromInt (id mod 8))))
    fun descendants id =
      case Array.sub (sets, id) of
          SOME set => set
        | NONE =>
            let
              val set = Word8Array.array ((count + 7) div 8, 0w0)
              fun add child =
                let val below = descendants child
                in Word8Array.modifyi (fn (i, w) => Word8.orb (w, Word8Array.sub (below, i))) set; mark set child end
            in
              List.app add (Vector.sub (dependents, id));
              Array.update (sets, id, SOME set);
              set
            end
    fun bits w = if w = 0w0 then 0 else Word8.toInt (Word8.andb (w, 0w1)) + bits (Word8.>> (w, 0w1))
  in
    Vector.tabulate (count, fn id => Word8Array.foldl (fn (w, n) => n + bits w) 0 (descendants id))
  end

fun make_graph ranked deps : graph =
  let
    val dependents = dependents_of deps
    val depth = depths dependents
    val descendants = if ranked then descendant_counts dependents else Vector.fromList []
    fun outranks (a, b) =
      depth a > depth b orelse
      (depth a = depth b andalso Vector.sub (descendants, a) > Vector.sub (descendants, b))
    fun first_matching _ _ [] = NONE
      | first_matching matches skipped (id :: rest) =
          if matches id then SOME (id, List.revAppend (skipped, rest))
          else first_matching matches (id :: skipped) rest
    fun best_matching matches ids =
      if not ranked then first_matching matches [] ids
      else
        case List.filter matches ids of
            [] => NONE
          | first :: rest =>
              let val best = List.foldl (fn (id, best) => if outranks (id, best) then id else best) first rest
              in SOME (best, List.filter (fn id => id <> best) ids) end
  in
    {deps = deps, dependents = dependents, depth = depth, best_matching = best_matching}
  end

(* Nodes whose parents are built. The nodes that stopped at a failure last time,
   with everything they need, go before anything else. *)
structure ReadyQueue :> sig
  type t
  val create: graph -> (int -> bool) -> t
  val ids: t -> int list
  val add: t -> int -> unit
  val pop: t -> int option
  (* Whether a popped node belongs to that first group. *)
  val urgent: t -> int -> bool
  val retries: t -> int -> bool
  val dispatched: t -> int -> unit
  val finished: t -> int -> unit
  (* Finished or skipped. *)
  val settled: t -> int -> unit
end =
struct
  type t =
    {ids: int list ref, best_matching: (int -> bool) -> int list -> (int * int list) option,
     retry: bool vector, focus: bool vector, focus_left: int ref, focusing: bool ref,
     retries_ready: int ref, retries_running: int ref}

  fun create ({deps, best_matching, ...} : graph) has_failed_prefix : t =
    let
      val retry = Vector.tabulate (Vector.length deps, has_failed_prefix)
      val focus = Array.array (Vector.length deps, false)
      val focus_left = ref 0
      fun mark id =
        if Array.sub (focus, id) then ()
        else (Array.update (focus, id, true); focus_left := !focus_left + 1; List.app mark (Vector.sub (deps, id)))
    in
      Vector.appi (fn (id, retry) => if retry then mark id else ()) retry;
      {ids = ref [], best_matching = best_matching, retry = retry, focus = Array.vector focus,
       focus_left = focus_left, focusing = ref (!focus_left > 0), retries_ready = ref 0, retries_running = ref 0}
    end

  fun ids (queue : t) = !(#ids queue)
  fun retries (queue : t) id = Vector.sub (#retry queue, id)
  fun adjust counter change = counter := !counter + change

  fun add (queue : t) id =
    (if retries queue id then adjust (#retries_ready queue) 1 else ();
     #ids queue := id :: ids queue)

  fun focused ({focusing, focus_left, ...} : t) = !focusing andalso !focus_left > 0
  fun urgent queue id = retries queue id orelse focused queue

  fun pop (queue as {best_matching, focus, focusing, retries_ready, retries_running, ...} : t) =
    let
      fun take matches =
        case best_matching matches (ids queue) of
            NONE => NONE
          | SOME (id, rest) =>
              (#ids queue := rest; if retries queue id then adjust retries_ready ~1 else (); SOME id)
    in
      if null (ids queue) then NONE
      else if focused queue then take (fn id => Vector.sub (focus, id))
      else
        (focusing := false;
         if !retries_ready > 0 then take (retries queue)
         else if !retries_running > 0 then NONE
         else take (fn _ => true))
    end

  fun dispatched (queue : t) id = if retries queue id then adjust (#retries_running queue) 1 else ()
  fun settled ({focus, focus_left, ...} : t) id = if Vector.sub (focus, id) then adjust focus_left ~1 else ()
  fun finished queue id =
    (settled queue id; if retries queue id then adjust (#retries_running queue) ~1 else ())
end

datatype state =
    Waiting
  | Ready
  | CommitQueued
  | Building
  | Committed
  | Broken
  | Skipped

type cancel = (unit -> unit) option

(* `consumed` holds the outlines a run is built on, transitively. *)
datatype outline =
    NoOutline
  | OutlineOff
  (* Only a node with an outline run of its own has a canceller: not one still
     queued, nor a theory, whose attempt makes the outline. *)
  | OutlineRunning of {gen: int, consumed: ids, cancel: cancel}
  (* unchanged: it agrees with the outputs on disk. *)
  | OutlineReady of {gen: int, base: string, consumed: ids, unchanged: bool}

datatype 'result attempt =
    NoAttempt
  | AttemptOff
  | AttemptQueued of {gen: int, consumed: ids}
  | AttemptRunning of {gen: int, consumed: ids, ahead: bool, cancel: cancel}
  | AttemptDone of {gen: int, consumed: ids, ahead: bool, result: 'result}

type 'result node =
  {state: state ref, uncommitted_parents: int ref, outline: outline ref, attempt: 'result attempt ref,
   cold: bool option ref,
   (* Starting ahead of late parents: whether that is ruled out, whether it is
      listed as a candidate, and whether it would cut off, until a parent changes. *)
   no_ahead: bool ref, ahead_listed: bool ref, ahead_cuts_off: bool option ref}

type counts =
  {outlines: int ref, outline_failures: int ref, gate_failures: int ref, attempt_failures: int ref, withheld: int ref}

type 'result t =
  {graph: graph, nodes: 'result node vector, ready: ReadyQueue.t, jobs: int, ahead_cap: int,
   fail_fast: bool, pipelining: bool, allow_ahead: bool,
   name: int -> string, is_theory: int -> bool, may_pipeline: int -> bool, cuts_off: {final: bool} -> int -> bool,
   emit: 'result effect -> unit,
   running: int ref, settled: int ref, stopped: bool ref, last_gen: int ref,
   outline_queue: run list ref, attempt_queue: run list ref, commit_queue: (run * 'result) list ref,
   ahead_candidates: int list ref,
   (* The number of late parents each such attempt still waits for. A dropped
      attempt stays until its worker is free. *)
   waiting_ahead: (int * int) list ref, counts: counts}

fun adjust counter change = counter := !counter + change
fun trace (s : 'result t) text = #emit s (Trace text)
fun node (s : 'result t) id = Vector.sub (#nodes s, id)
fun state s id = !(#state (node s id))
fun outline s id = !(#outline (node s id))
fun attempt s id = !(#attempt (node s id))
fun set_state s id value = #state (node s id) := value
fun set_outline s id value = #outline (node s id) := value
fun set_attempt s id value = #attempt (node s id) := value
fun deps (s : 'result t) id = Vector.sub (#deps (#graph s), id)
fun dependents (s : 'result t) id = Vector.sub (#dependents (#graph s), id)
fun depth (s : 'result t) = #depth (#graph s)
fun best_matching (s : 'result t) = #best_matching (#graph s)
fun parents_committed s id = !(#uncommitted_parents (node s id)) = 0
fun stopped (s : 'result t) = !(#stopped s)
fun abort (s : 'result t) = #stopped s := true
fun new_gen (s : 'result t) = (adjust (#last_gen s) 1; !(#last_gen s))

fun known_cold s id = !(#cold (node s id))
fun note_cold s id cold = #cold (node s id) := SOME cold

fun cuts_off (s : 'result t) id = #cuts_off s {final = parents_committed s id} id

fun speculable (s : 'result t) id =
  known_cold s id <> SOME false andalso not (ReadyQueue.retries (#ready s) id) andalso #may_pipeline s id

fun outlinable (s : 'result t) id =
  not (null (dependents s id)) andalso (not (#is_theory s id) orelse speculable s id)

(* Whether children can load it, from its outputs or its outline. *)
fun available s id =
  state s id = Committed orelse (case outline s id of OutlineReady _ => true | _ => false)

fun consumed_by s ids =
  List.foldl
    (fn (id, consumed) =>
        if state s id = Committed then consumed
        else case outline s id of
                 OutlineReady {consumed = below, ...} => Binaryset.add (Binaryset.union (consumed, below), id)
               | _ => consumed)
    no_ids ids

fun view_of s consumed =
  map (fn id =>
          case outline s id of
              OutlineReady {base, ...} => (id, base)
            | _ => raise Fail ("internal error: the outline of " ^ #name s id ^ " is gone"))
      (Binaryset.listItems consumed)

fun producer s id =
  case attempt s id of
      AttemptRunning {gen, ...} => SOME gen
    | AttemptDone {gen, ...} => SOME gen
    | _ => NONE

fun producing s id =
  state s id = Building orelse Option.isSome (producer s id) orelse
  (case outline s id of OutlineRunning {cancel, ...} => Option.isSome cancel | _ => false)

(* A parent worth waiting for only waits for outputs itself, not for parents. *)
fun late_parent (s : 'result t) id =
  not (available s id) andalso #is_theory s id andalso producing s id andalso
  not (case producer s id of
           SOME gen => List.exists (fn (waiting, _) => waiting = gen) (!(#waiting_ahead s))
         | NONE => false) andalso
  List.all (available s) (deps s id)

(* The late parents that a new attempt on the node would start ahead of. *)
fun ahead_of s id =
  let
    val {no_ahead, ahead_cuts_off, ...} = node s id
    fun expected_cutoff () =
      case !ahead_cuts_off of
          SOME known => known
        | NONE => let val known = cuts_off s id in ahead_cuts_off := SOME known; known end
  in
    if !no_ahead orelse not (List.all (fn parent => available s parent orelse late_parent s parent) (deps s id)) then NONE
    else
      case List.filter (not o available s) (deps s id) of
          [] => NONE
        | late => if speculable s id andalso not (expected_cutoff ()) then SOME late else NONE
  end

fun note_ahead_candidate (s : 'result t) id =
  let val listed = #ahead_listed (node s id)
  in if !listed then () else (listed := true; #ahead_candidates s := id :: !(#ahead_candidates s)) end

fun best_ahead (s : 'result t) =
  if not (#pipelining s andalso #allow_ahead s) orelse length (!(#waiting_ahead s)) >= #ahead_cap s orelse
     #jobs s - !(#running s) <= 1 then NONE
  else
    let
      fun waits id =
        state s id = Waiting andalso not (parents_committed s id) andalso
        (case attempt s id of NoAttempt => true | _ => false)
      val (kept, gone) = List.partition waits (!(#ahead_candidates s))
    in
      List.app (fn id => #ahead_listed (node s id) := false) gone;
      #ahead_candidates s := kept;
      Option.map #1 (best_matching s (Option.isSome o ahead_of s) kept)
    end

fun dispatched s id = List.app (note_ahead_candidate s) (dependents s id)

fun start_attempt s cancel id {gen, consumed, late} =
  (set_attempt s id (AttemptRunning {gen = gen, consumed = consumed, ahead = not (null late), cancel = SOME cancel});
   if outlinable s id then set_outline s id (OutlineRunning {gen = gen, consumed = consumed, cancel = NONE}) else ();
   dispatched s id;
   Attempt ({id = id, gen = gen}, view_of s consumed, late))

fun start_ahead s cancel (id, late) =
  let
    val gen = new_gen s
    fun consumed_by_attempt parent = case attempt s parent of AttemptRunning {consumed, ...} => consumed | _ => no_ids
    val consumed =
      List.foldl (fn (parent, consumed) => Binaryset.union (consumed, consumed_by_attempt parent))
        (consumed_by s (deps s id)) late
  in
    #waiting_ahead s := (gen, length late) :: !(#waiting_ahead s);
    trace s ("dispatch ahead: " ^ #name s id ^ " (late " ^ String.concatWith ", " (map (#name s) late) ^ ")");
    start_attempt s cancel id
      {gen = gen, consumed = consumed, late = map (fn parent => {parent = parent, producer = producer s parent}) late}
  end

fun start_build (s : 'result t) id = (set_state s id Building; dispatched s id)

fun pop_commit (s : 'result t) =
  case !(#commit_queue s) of
      [] => NONE
    | (run as {id, ...}, result) :: rest =>
        (#commit_queue s := rest; start_build s id; SOME (Commit (run, result)))

fun pop_outline (s : 'result t) cancel =
  case !(#outline_queue s) of
      [] => NONE
    | (run as {id, gen}) :: rest =>
        (#outline_queue s := rest;
         case (state s id, outline s id) of
             (Skipped, _) => pop_outline s cancel
           | (_, OutlineRunning {gen = current, consumed, ...}) =>
               if current <> gen then pop_outline s cancel
               else (set_outline s id (OutlineRunning {gen = gen, consumed = consumed, cancel = SOME cancel});
                     SOME (Outline (run, view_of s consumed)))
           | _ => pop_outline s cancel)

fun queued_attempt s {id, gen} =
  case (state s id, attempt s id) of
      (Skipped, _) => NONE
    | (_, AttemptQueued (queued as {gen = current, ...})) => if current = gen then SOME queued else NONE
    | _ => NONE

fun best_attempt (s : 'result t) =
  (#attempt_queue s := List.filter (Option.isSome o queued_attempt s) (!(#attempt_queue s));
   Option.map #1 (best_matching s (fn _ => true) (map #id (!(#attempt_queue s)))))

fun take_attempt (s : 'result t) cancel id =
  let val (taken, rest) = List.partition (fn queued => #id queued = id) (!(#attempt_queue s))
      val {gen, consumed} = valOf (queued_attempt s (hd taken))
  in
    #attempt_queue s := rest;
    start_attempt s cancel id {gen = gen, consumed = consumed, late = []}
  end

(* A ready theory's own proofs are deferred only if a child can start on its
   outline, with a worker left after every ready node of the same depth. *)
fun dispatch_ready (s : 'result t) cancel id =
  let
    val free = #jobs s - !(#running s)
    fun has_eligible_child () =
      List.exists (List.all (fn parent => parent = id orelse available s parent orelse producing s parent) o deps s)
        (dependents s id)
    fun pipelined () =
      let
        val ranked_ahead = length (List.filter (fn other => depth s other >= depth s id) (ReadyQueue.ids (#ready s)))
        val pipelined = outlinable s id andalso has_eligible_child () andalso 1 + ranked_ahead < free
      in
        trace s ("dispatch " ^ (if pipelined then "pipelined" else "plain") ^ ": " ^ #name s id ^ " (ranked ahead " ^
                 Int.toString ranked_ahead ^ ", free " ^ Int.toString free ^ ")");
        pipelined
      end
  in
    if #pipelining s andalso speculable s id andalso pipelined () then
      (set_state s id Waiting;
       start_attempt s cancel id {gen = new_gen s, consumed = no_ids, late = []})
    else (start_build s id; ReadyQueue.dispatched (#ready s) id; Build id)
  end

(* After commits and outlines the deepest node goes first. On a tie a ready
   build beats an attempt, which beats starting ahead. *)
fun pop_work (s : 'result t) cancel =
  case pop_commit s of
      SOME work => SOME work
    | NONE =>
        case pop_outline s cancel of
            SOME work => SOME work
          | NONE =>
              let
                val ready = ReadyQueue.pop (#ready s)
                val urgent = case ready of SOME id => ReadyQueue.urgent (#ready s) id | NONE => false
                val attempt = if urgent then NONE else best_attempt s
                val ahead = if urgent then NONE else best_ahead s
                fun beats (SOME a) (SOME b) = depth s a > depth s b
                  | beats (SOME _) NONE = true
                  | beats NONE _ = false
                fun put_back () = Option.app (ReadyQueue.add (#ready s)) ready
              in
                if beats ahead ready andalso beats ahead attempt then
                  let val id = valOf ahead
                  in put_back (); SOME (start_ahead s cancel (id, valOf (ahead_of s id))) end
                else if beats attempt ready then (put_back (); SOME (take_attempt s cancel (valOf attempt)))
                else Option.map (dispatch_ready s cancel) ready
              end

fun next (s : 'result t) cancel =
  if stopped s then Finished
  else
    case pop_work s cancel of
        SOME work => (adjust (#running s) 1; Work work)
      | NONE => if !(#settled s) = Vector.length (#nodes s) andalso !(#running s) = 0 then Finished else Wait

(* A cutoff is expected only while the outlines the node would load agree with
   the outputs on disk. *)
fun queue_attempt (s : 'result t) id =
  let
    val consumed = consumed_by s (deps s id)
    fun unchanged parent =
      not (#is_theory s parent) orelse (case outline s parent of OutlineReady {unchanged, ...} => unchanged | _ => false)
  in
    if List.all unchanged (Binaryset.listItems consumed) andalso cuts_off s id then
      (set_attempt s id AttemptOff; trace s ("cutoff expected: " ^ #name s id))
    else
      let val gen = new_gen s
      in
        set_attempt s id (AttemptQueued {gen = gen, consumed = consumed});
        #attempt_queue s := !(#attempt_queue s) @ [{id = id, gen = gen}]
      end
  end

fun queue_outline (s : 'result t) id =
  let val gen = new_gen s
  in
    set_outline s id (OutlineRunning {gen = gen, consumed = consumed_by s (deps s id), cancel = NONE});
    #outline_queue s := !(#outline_queue s) @ [{id = id, gen = gen}]
  end

fun make_ready (s : 'result t) id =
  (if speculable s id andalso cuts_off s id then note_cold s id false else ();
   set_state s id Ready;
   ReadyQueue.add (#ready s) id)

(* Every parent has its committed outputs. *)
fun release s id =
  case attempt s id of
      AttemptDone {gen, result, ...} =>
        let val run = {id = id, gen = gen}
        in
          set_state s id CommitQueued;
          #commit_queue s := !(#commit_queue s) @ [(run, result)];
          #emit s (CommitReady (run, result))
        end
    | AttemptRunning _ => ()
    | AttemptQueued {gen, ...} =>
        (* Children can still start on its outline, so it stays an attempt. *)
        if outlinable s id andalso not (cuts_off s id) then
          set_attempt s id (AttemptQueued {gen = gen, consumed = no_ids})
        else (set_attempt s id NoAttempt; make_ready s id)
    | _ => make_ready s id

(* Looks at a node again after it or a parent changed. *)
fun consider (s : 'result t) id =
  if state s id = Committed orelse state s id = Skipped then ()
  else
    let
      val _ = #ahead_cuts_off (node s id) := NONE
      val on_outlines = #pipelining s andalso List.all (available s) (deps s id)
    in
      (case outline s id of
           NoOutline =>
             if on_outlines andalso not (#is_theory s id) andalso outlinable s id then queue_outline s id else ()
         | _ => ());
      if parents_committed s id then (if state s id = Waiting then release s id else ())
      else
        case attempt s id of
            NoAttempt =>
              if on_outlines andalso speculable s id then queue_attempt s id
              else if #pipelining s then note_ahead_candidate s id
              else ()
          | _ => ()
    end

fun stop cancel = Option.app (fn cancel => cancel ()) cancel

(* Drops everything that loaded the node's outline, directly or not. *)
fun drop_consumers (s : 'result t) outlined =
  let
    fun uses consumed = Binaryset.member (consumed, outlined)
    fun drop_outline id =
      let
        val dropped =
          case outline s id of
              OutlineRunning {consumed, cancel, ...} => uses consumed andalso (stop cancel; true)
            | OutlineReady {consumed, ...} => uses consumed
            | _ => false
      in
        if dropped then set_outline s id NoOutline else ();
        dropped
      end
    fun drop_attempt id =
      let
        val (dropped, was_ahead) =
          case attempt s id of
              AttemptQueued {consumed, ...} => (uses consumed, false)
            | AttemptRunning {consumed, cancel, ahead, ...} => (uses consumed andalso (stop cancel; true), ahead)
            | AttemptDone {gen, consumed, result, ahead} =>
                (uses consumed andalso
                 (#emit s (Discard {run = {id = id, gen = gen}, result = result,
                                    reason = "outline changed for " ^ #name s outlined}); true), ahead)
            | _ => (false, false)
      in
        if dropped then set_attempt s id NoAttempt else ();
        if dropped andalso was_ahead then #no_ahead (node s id) := true else ();
        dropped
      end
    fun drop id =
      let val dropped = [(drop_outline id, "outline"), (drop_attempt id, "attempt")]
      in
        List.app (fn (true, what) => trace s ("dropped " ^ what ^ ": " ^ #name s id) | _ => ()) dropped;
        List.exists #1 dropped
      end
  in
    List.app (consider s) (List.filter drop (List.tabulate (Vector.length (#nodes s), fn id => id)))
  end

fun building (s : 'result t) =
  Vector.foldri (fn (id, {state, ...}, ids) => if !state = Building then id :: ids else ids) [] (#nodes s)

fun finish_build (s : 'result t) id state =
  (adjust (#running s) ~1;
   adjust (#settled s) 1;
   set_state s id state;
   ReadyQueue.finished (#ready s) id)

fun built s id =
  let
    fun release_child child = (adjust (#uncommitted_parents (node s child)) ~1; consider s child)
  in
    finish_build s id Committed;
    List.app release_child (dependents s id)
  end

fun skip_descendants (s : 'result t) cause id =
  if state s id = Skipped then ()
  else
    (set_state s id Skipped;
     adjust (#settled s) 1;
     ReadyQueue.settled (#ready s) id;
     (case attempt s id of
          AttemptRunning {gen, consumed, ahead, cancel} =>
            (stop cancel; set_attempt s id (AttemptRunning {gen = gen, consumed = consumed, ahead = ahead, cancel = NONE}))
        | AttemptDone {gen, result, ...} =>
            (set_attempt s id NoAttempt;
             #emit s (Discard {run = {id = id, gen = gen}, result = result, reason = "dependency failed: " ^ cause}))
        | _ => ());
     (case outline s id of
          OutlineRunning {gen, consumed, cancel} =>
            (stop cancel; set_outline s id (OutlineRunning {gen = gen, consumed = consumed, cancel = NONE}))
        | _ => ());
     #emit s (Skip {id = id, cause = cause});
     List.app (skip_descendants s cause) (dependents s id))

(* A failure that was known before the build doesn't stop it. *)
fun failed (s : 'result t) {id, known} =
  (finish_build s id Broken;
   if not (#fail_fast s) then List.app (skip_descendants s (#name s id)) (dependents s id)
   else if known then ()
   else abort s)

(* Results of a run that was dropped, or that nobody needs any more, are ignored. *)
fun wanted s id = not (stopped s) andalso state s id <> Skipped

fun outline_ready (s : 'result t) id ready =
  (set_outline s id (OutlineReady ready);
   adjust (#outlines (#counts s)) 1;
   trace s ("outline ready: " ^ #name s id);
   List.app (consider s) (dependents s id))

fun outline_failed (s : 'result t) id error =
  (adjust (#outline_failures (#counts s)) 1;
   trace s ("outline failed: " ^ #name s id ^ "\n" ^ error))

fun outline_finished (s : 'result t) {id, gen} {base, error} =
  (adjust (#running s) ~1;
   case outline s id of
       OutlineRunning {gen = current, consumed, ...} =>
         if current <> gen orelse not (wanted s id) then ()
         else
           (case error of
                NONE => outline_ready s id {gen = gen, base = base, consumed = consumed, unchanged = false}
              | SOME error => (set_outline s id OutlineOff; outline_failed s id error))
     | _ => ())

(* What the attempt's outline is built on, unless it was dropped. *)
fun publishing s {id, gen} =
  case outline s id of
      OutlineRunning {gen = current, consumed, ...} => if current = gen andalso not (stopped s) then SOME consumed else NONE
    | _ => NONE

fun attempt_view s run = Option.map (view_of s) (publishing s run)

fun outline_published s (run as {id, gen}) {base, unchanged} =
  Option.app
    (fn consumed => outline_ready s id {gen = gen, base = base, consumed = consumed, unchanged = unchanged})
    (publishing s run)

fun outline_not_published s (run as {id, ...}) error =
  (if Option.isSome (publishing s run) then set_outline s id OutlineOff else ();
   outline_failed s id error)

fun attempt_finished (s : 'result t) (run as {id, gen}) outcome =
  let
    fun settle consumed ahead =
      case outcome of
          Succeeded {result, withheld_outline} =>
            (set_attempt s id (AttemptDone {gen = gen, consumed = consumed, ahead = ahead, result = result});
             Option.app (fn reason =>
                 (adjust (#withheld (#counts s)) 1;
                  trace s ("outline withheld: " ^ #name s id ^ " (" ^ reason ^ ")"))) withheld_outline;
             trace s ("attempt done: " ^ #name s id))
        | NotCold => (note_cold s id false; set_attempt s id AttemptOff)
        | Failed error =>
            (* It builds again without deferring its proofs, now and in later
               builds of the same input. *)
            (set_attempt s id AttemptOff;
             adjust (#attempt_failures (#counts s)) 1;
             #emit s (NeverPipeline id);
             trace s ("attempt failed: " ^ #name s id ^ "\n" ^ error))
        | Abandoned reason =>
            (set_attempt s id NoAttempt;
             #no_ahead (node s id) := true;
             trace s ("ahead abandoned: " ^ #name s id ^ " (" ^ reason ^ ")"))
    (* An outline it never published won't come, unless the theory starts over. *)
    fun give_up_outline () =
      case outline s id of
          OutlineRunning {gen = current, ...} =>
            if current <> gen then ()
            else set_outline s id (case outcome of Abandoned _ => NoOutline | _ => OutlineOff)
        | _ => ()
    fun discard () =
      ((case outcome of
            Succeeded {result, ...} =>
              #emit s (Discard {run = run, result = result, reason = "attempt no longer needed"})
          | _ => ());
       false)
  in
    adjust (#running s) ~1;
    #waiting_ahead s := List.filter (fn (waiting, _) => waiting <> gen) (!(#waiting_ahead s));
    case attempt s id of
        AttemptRunning {gen = current, consumed, ahead, ...} =>
          if current <> gen orelse not (wanted s id) then discard ()
          else (give_up_outline (); settle consumed ahead; consider s id; true)
      | _ => discard ()
  end

(* The attempt must load what it was started for: if the parent's producer
   changed before the parent arrived, the attempt can't go on. *)
fun late_parent_arrived (s : 'result t) {id, gen} {parent, producer = expected} =
  let
    fun one_fewer (waiting, left) =
      if waiting <> gen then SOME (waiting, left) else if left > 1 then SOME (waiting, left - 1) else NONE
    fun loads consumed ahead cancel =
      (set_attempt s id (AttemptRunning {gen = gen, consumed = consumed, ahead = ahead, cancel = cancel});
       (case outline s id of
            OutlineRunning {gen = current, cancel, ...} =>
              if current = gen then set_outline s id (OutlineRunning {gen = gen, consumed = consumed, cancel = cancel}) else ()
          | _ => ());
       #waiting_ahead s := List.mapPartial one_fewer (!(#waiting_ahead s));
       trace s ("ahead arrived: " ^ #name s parent ^ " for " ^ #name s id))
    fun same_build () =
      producer s parent = expected andalso (Option.isSome expected orelse state s parent = Building)
    fun without_outline consumed ahead cancel =
      if state s parent = Committed then (loads consumed ahead cancel; Built)
      else if same_build () then Pending
      else Gone ("the build of " ^ #name s parent ^ " it started ahead of stopped")
    fun arrive {consumed, ahead, cancel} =
      case outline s parent of
          OutlineReady {gen = published, base, consumed = below, ...} =>
            if expected = SOME published then
              (loads (Binaryset.add (Binaryset.union (consumed, below), parent)) ahead cancel; Outlined base)
            else without_outline consumed ahead cancel
        | _ => without_outline consumed ahead cancel
  in
    case attempt s id of
        AttemptRunning {gen = current, consumed, ahead, cancel} =>
          if current <> gen orelse not (wanted s id) then Gone "the attempt was dropped"
          else arrive {consumed = consumed, ahead = ahead, cancel = cancel}
      | _ => Gone "the attempt was dropped"
  end

fun open_gate s id =
  case outline s id of
      OutlineReady {base, ...} => SOME base
    | OutlineRunning {cancel, ...} => (stop cancel; set_outline s id OutlineOff; NONE)
    | _ => (set_outline s id OutlineOff; NONE)

fun gate_checked (s : 'result t) id {mismatch} =
  case mismatch of
      NONE => trace s ("gate passed: " ^ #name s id)
    | SOME reason =>
        (trace s ("gate failed: " ^ #name s id ^ " (" ^ reason ^ ")");
         #emit s (NeverPipeline id);
         adjust (#gate_failures (#counts s)) 1;
         set_outline s id OutlineOff;
         drop_consumers s id)

fun close (s : 'result t) =
  let
    val {outlines, outline_failures, gate_failures, attempt_failures, withheld} = #counts s
    fun count (label, n) = label ^ "=" ^ Int.toString (!n)
  in
    Vector.appi (fn (id, {attempt = ref (AttemptDone {gen, result, ...}), ...}) =>
                    #emit s (Discard {run = {id = id, gen = gen}, result = result, reason = "build ended"})
                  | _ => ()) (#nodes s);
    "summary: " ^
    String.concatWith " "
      (map count [("outlines", outlines), ("outline_failures", outline_failures), ("gate_failures", gate_failures),
                  ("attempt_failures", attempt_failures), ("withheld", withheld)])
  end

fun 'result create {deps, name, jobs, ranked, fail_fast, pipelining, allow_ahead, is_theory, has_failed_prefix, may_pipeline,
            cuts_off, emit} =
  let
    val graph = make_graph ranked deps
    fun new_node parents : 'result node =
      {state = ref Waiting, uncommitted_parents = ref (length parents), outline = ref NoOutline, attempt = ref NoAttempt,
       cold = ref NONE, no_ahead = ref false, ahead_listed = ref false, ahead_cuts_off = ref NONE}
    val s : 'result t =
      {graph = graph, nodes = Vector.map new_node deps, ready = ReadyQueue.create graph has_failed_prefix,
       jobs = jobs, ahead_cap = Int.min (6, jobs div 3),
       fail_fast = fail_fast, pipelining = pipelining, allow_ahead = allow_ahead,
       name = name, is_theory = is_theory, may_pipeline = may_pipeline, cuts_off = cuts_off, emit = emit,
       running = ref 0, settled = ref 0, stopped = ref false, last_gen = ref 0,
       outline_queue = ref [], attempt_queue = ref [], commit_queue = ref [], ahead_candidates = ref [],
       waiting_ahead = ref [],
       counts = {outlines = ref 0, outline_failures = ref 0, gate_failures = ref 0, attempt_failures = ref 0,
                 withheld = ref 0}}
  in
    List.app (consider s) (List.tabulate (Vector.length deps, fn id => id));
    s
  end
end
