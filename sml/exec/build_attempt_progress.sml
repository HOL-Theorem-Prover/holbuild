structure HolbuildBuildAttemptProgress :> sig
  type t
  datatype outcome = Published | Discarded of string | Failed of string | Abandoned of string
  val create: HolbuildStatus.t -> HolbuildStatus.node_identity -> int -> t
  val observe_child: t -> string -> HolbuildBuildExecTheoryCache.child_observation ref -> unit
  val armed: t -> bool
  val poll: t -> bool
  val parent_wait: t -> string -> bool -> unit
  val execution_finished: t -> unit
  val commit_ready: t -> unit
  val commit_started: t -> unit
  val publish: t -> (unit -> unit) -> unit
  val finish: t -> outcome -> unit
  val published: t -> bool
end =
struct
  structure Base = HolbuildBuildExecBase
  structure Cache = HolbuildBuildExecTheoryCache
  datatype outcome = Published | Discarded of string | Failed of string | Abandoned of string
  datatype mark = ScriptStart | ScriptEnd | ExportEnd
  type child =
    {observation: Cache.child_observation ref, path: string, size: Position.int ref, marks: int ref}
  type t =
    {emit: {phase: string, timestamp_ms: LargeInt.int, duration_ms: LargeInt.int option,
            detail: string option, active: bool option} -> unit,
     child: child option ref, mutex: Mutex.mutex, phase_start: LargeInt.int option ref,
     execution_end: LargeInt.int option ref, commit_ready_at: LargeInt.int option ref,
     installing: LargeInt.int option ref, outcome: outcome option ref,
     waits: (string * LargeInt.int) list ref, read_failed: bool ref}

  fun create status identity generation : t =
    {emit = fn {phase, timestamp_ms, duration_ms, detail, active} =>
       HolbuildStatus.build_attempt status identity
         {generation = generation, phase = phase, timestamp_ms = timestamp_ms, duration_ms = duration_ms,
          detail = detail, active = active},
     child = ref NONE, mutex = Mutex.mutex (), phase_start = ref NONE, execution_end = ref NONE,
     commit_ready_at = ref NONE, installing = ref NONE, outcome = ref NONE, waits = ref [],
     read_failed = ref false}

  fun now () = Time.toMilliseconds (Time.now ())
  fun report ({emit, ...} : t) phase stamp from detail active =
    emit {phase = phase, timestamp_ms = stamp, duration_ms = Option.map (fn t => LargeInt.max (0, stamp - t)) from,
          detail = detail, active = active}
    handle IO.Io _ => () | OS.SysErr _ => ()

  fun locked ({mutex, ...} : t) f =
    (Mutex.lock mutex; f () before Mutex.unlock mutex)
    handle e => (Mutex.unlock mutex; raise e)

  fun read_warning (state : t) =
    if !(#read_failed state) then ()
    else
      (#read_failed state := true;
       Base.warn "could not read local attempt phases" handle IO.Io _ => () | OS.SysErr _ => ())

  fun observe_child state stage observation =
    locked state (fn () =>
      let
        val path = OS.Path.concat (stage, Base.local_phase_log)
      in
        #child state := SOME {observation = observation, path = path, size = ref 0, marks = ref 0};
        TextIO.closeOut (TextIO.openOut path)
        handle IO.Io _ => read_warning state | OS.SysErr _ => read_warning state
      end)

  fun armed (state : t) = isSome (!(#child state))

  fun decode line =
    case HolbuildKVCodec.pair line of
        SOME (name, value) =>
          let val mark =
            if name = Base.script_start_mark then SOME ScriptStart
            else if name = Base.script_end_mark then SOME ScriptEnd
            else if name = Base.export_end_mark then SOME ExportEnd
            else NONE
          in
            case (mark, LargeInt.fromString value) of
                (SOME phase, SOME time) => SOME (phase, time)
              | _ => NONE
          end
      | NONE => NONE

  (* Read only the timestamp sidecar and drop its last, possibly incomplete line. *)
  fun read_marks path =
    let
      val input = TextIO.openIn path
      val text = (TextIO.inputN (input, 256) before TextIO.closeIn input)
                 handle e => (TextIO.closeIn input; raise e)
    in
      List.mapPartial decode (rev (tl (rev (String.fields (fn c => c = #"\n") text))))
    end

  fun read_child state ({path, size, marks, ...} : child) =
    if !(#read_failed state) orelse !marks = 3 then ()
    else
      let
        val length = OS.FileSys.fileSize path
        fun report_mark (mark, stamp) =
          let val phase =
            case mark of ScriptStart => "script_started" | ScriptEnd => "script_finished"
                       | ExportEnd => "export_finished"
          in
            report state phase stamp (!(#phase_start state)) NONE NONE;
            #phase_start state := SOME stamp;
            marks := !marks + 1
          end
      in
        if length = !size then ()
        else (size := length; List.app report_mark (List.drop (read_marks path, !marks)))
      end
      handle IO.Io _ => read_warning state | OS.SysErr _ => read_warning state | Subscript => read_warning state

  fun poll_child state =
    Option.app (fn child as {observation, ...} =>
      Option.app (fn stamp =>
        (if isSome (!(#phase_start state)) then ()
         else (report state "started" stamp NONE NONE (SOME true); #phase_start state := SOME stamp);
         read_child state child)) (#launched_at (!observation))) (!(#child state))

  fun poll state =
    locked state (fn () =>
      (poll_child state;
       case !(#child state) of
           SOME {marks, ...} => !marks < 3 andalso not (!(#read_failed state))
         | NONE => true))

  fun parent_wait state parent waiting =
    locked state (fn () =>
      let
        val _ = poll_child state
        val stamp = now ()
        val waits = #waits state
      in
        if waiting then
          (waits := (parent, stamp) :: !waits;
           report state "waiting_for_parent" stamp NONE (SOME parent) NONE)
        else
          case List.find (fn (name, _) => name = parent) (!waits) of
              SOME (_, start) =>
                (waits := List.filter (fn (name, _) => name <> parent) (!waits);
                 report state "parent_arrived" stamp (SOME start) (SOME parent) NONE)
            | NONE => ()
      end)

  fun execution_finished state =
    locked state (fn () =>
      let
        val ended = Option.mapPartial (fn {observation, ...} => Option.map #ended (#outcome (!observation))) (!(#child state))
        val stamp = getOpt (ended, now ())
      in
        Option.app (fn start =>
          (report state "execution_finished" stamp (SOME start) NONE (SOME false);
           #execution_end state := SOME stamp)) (!(#phase_start state))
      end)

  fun commit_ready (state : t) =
    let val stamp = now ()
    in
      report state "commit_ready" stamp (!(#execution_end state)) NONE NONE;
      #commit_ready_at state := SOME stamp
    end

  fun commit_started (state : t) =
    report state "commit_started" (now ()) (!(#commit_ready_at state)) NONE NONE

  fun finish (state : t) outcome =
    if isSome (!(#outcome state)) orelse not (isSome (!(#phase_start state))) then ()
    else
      let val (phase, detail) =
        case outcome of
            Published => ("published", NONE)
          | Discarded reason => ("discarded", SOME reason)
          | Failed reason => ("failed", SOME reason)
          | Abandoned reason => ("abandoned", SOME reason)
      in
        #outcome state := SOME outcome;
        report state phase (now ()) (!(#installing state)) detail
          (if isSome (!(#installing state)) then SOME false else NONE)
      end

  fun publish (state : t) install =
    let val start = now ()
    in
      #installing state := SOME start;
      report state "publishing" start NONE NONE (SOME true);
      install ();
      finish state Published
    end

  fun published (state : t) = !(#outcome state) = SOME Published
end
