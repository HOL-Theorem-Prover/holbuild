structure HolbuildSavedPoint : sig
  exception Unavailable of string
  exception Stale
  val ready : HolbuildCallRequest.point -> bool
  val wait : (unit -> unit) -> HolbuildCallRequest.point -> unit
  type state = {chain : string list, parents : (string * string) list, source_name_key : string}
  (* Tells a state whose modules `with_modules` refuses from one that can't be read itself. *)
  val readable : string list -> bool
  val with_state : (unit -> unit) -> string option -> HolbuildCallRequest.point -> (state -> 'a) -> 'a
  val with_call_state : (unit -> unit) -> HolbuildCallRequest.point ->
    (state * HolbuildBuildExecTheoryActions.scan_provenance option * string list -> 'a) -> 'a
  val with_fleet_state : (unit -> unit) -> HolbuildRemoteCache.t -> string -> HolbuildCallRequest.point ->
    (state * HolbuildBuildExecTheoryActions.scan_provenance option * string list -> 'a) -> 'a
  val with_modules : (unit -> unit) -> string option -> string list ->
    HolbuildBuildExecTheoryActions.module_reference list -> (unit -> 'a) -> 'a
  val with_pinned_modules : (unit -> unit) -> string option -> string list ->
    HolbuildBuildExecTheoryActions.module_reference list -> (string list -> 'a) -> 'a
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Actions = HolbuildBuildExecTheoryActions
structure Path = OS.Path
exception Unavailable of string
exception Stale
type state = {chain : string list, parents : (string * string) list, source_name_key : string}

val poll = Time.fromMilliseconds 20
fun finally f cleanup =
  (f () handle e => (cleanup (); raise e)) before cleanup ()

fun with_family check store family use =
  (check ();
   if Storage.try_lease_store_family store family
   then finally use (fn () => Storage.release_store_family store family)
   else (OS.Process.sleep poll; with_family check store family use))

fun wait_for_save check gen =
  if Storage.file_exists gen then ()
  else
    (check ();
     if HolbuildFileLock.probe_locked {path = Actions.probe_pending_path gen}
     then (OS.Process.sleep poll; wait_for_save check gen)
     else if Storage.file_exists gen then ()
     else raise Unavailable "the saved generation is absent")

fun full_path unavailable path =
  OS.FileSys.fullPath path
  handle e as OS.SysErr (_, SOME error) =>
    if error = Posix.Error.noent orelse error = Posix.Error.notdir then unavailable () else raise e

fun read_state store ({family, reference, scan, file, deps, runtime, ...} : HolbuildCallRequest.point) =
  let
    val ({states, modules, parents, source_name_key, sources, ...}, record) =
      Actions.call_generation store family reference
      handle IO.Io _ => raise Unavailable "the saved generation is absent"
    val provenance =
      case (scan, record) of
          (NONE, NONE) => NONE
        | (SOME expected, SOME saved) =>
            if #attempt expected <> #attempt saved orelse #action expected <> #action saved orelse
               file <> #file saved orelse deps <> #deps saved orelse runtime <> #runtime saved orelse
               #started saved < getOpt (Actions.latest_scan_verdict family, 0)
            then raise Stale else SOME (#provenance saved)
        | _ => raise Unavailable "the generation has a different point kind"
    val chain = map (Actions.store_path store family) (rev states)
    fun unavailable () = raise Unavailable "the saved state's hierarchy is incomplete"
    fun regular path = Posix.FileSys.ST.isReg (Posix.FileSys.stat path) handle OS.SysErr _ => false
  in
    if not (null chain) andalso List.all regular chain
    then ({chain = map (full_path unavailable) chain, parents = parents, source_name_key = source_name_key}, modules, provenance, sources)
    else unavailable ()
  end
  handle HolbuildCallSource.Unavailable => raise Unavailable "invalid saved source reference"

fun chain_modules chain =
  SOME (Actions.chain_module_ids chain) handle Fail _ => NONE | OS.SysErr _ => NONE

val readable = isSome o chain_modules

fun with_modules_using check expected_store remote chain modules launch =
  let
    fun unavailable () =
      (check (); raise Unavailable "the saved state's theory modules are missing or changed")
    val _ = check ()
    val loaded =
      case chain_modules chain of
          SOME loaded => loaded
        | NONE => (check (); raise Unavailable "the saved state can't be read")
    val root = Base.module_stores ()
    fun per_module f = HolbuildBuildExecProofSetup.parallel_map 4 (fn () => f) loaded
    fun store (_, path) =
      let
        val dir = Path.dir path
        fun local_store () =
          let val resolved = Path.dir (full_path unavailable path)
          in
            if Path.dir resolved = root andalso
               (case expected_store of
                    NONE => true
                  | SOME expected => resolved = expected andalso Actions.store_module_file resolved path)
            then resolved else unavailable ()
          end
      in
        if isSome remote andalso not (Actions.heap_module_name (Path.file path)) then unavailable ()
        else if isSome remote andalso Path.dir dir = root then dir
        else local_store ()
      end
    val stores = Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare, per_module store))
    fun module_key id digest file = id ^ " " ^ digest ^ " " ^ file
    fun module_set keys = Redblackset.addList (Redblackset.empty String.compare, keys)
    val recorded = module_set (map (fn {id, digest, file} => module_key id digest file) modules)
    fun digest path = HolbuildFileUtil.checked_regular_sha256 check {source = path, copy_to = NONE}
    fun inspect store = HolbuildModuleVerification.inspect_with_stamp
      {store = store, read_id = HolbuildModuleVerification.read_id, read_sha256 = digest}
    val inspectors = map (fn store => (store, inspect store)) stores
    fun module_reference (id, path) =
      (let
         val _ = check ()
         val _ = if isSome remote andalso Path.dir (Path.dir (full_path unavailable path)) <> root
                 then unavailable () else ()
         val file = Path.file path
         val inspector = if Actions.heap_module_name file
                         then List.find (fn (store, _) => store = Path.dir path) inspectors else NONE
         val inspected = Option.mapPartial (fn (_, inspect) => inspect file) inspector
         val id_hex = Actions.module_id_hex id
         fun read_direct () =
           let val sha256 = digest path
           in if Actions.module_file_id path = SOME id
              then module_key id_hex sha256 file else unavailable () end
       in
         case inspected of
             SOME (_, {id = found, sha256}) =>
               let val key = module_key id_hex sha256 file
               in if found = SOME id andalso Redblackset.member (recorded, key)
                  then key else read_direct () end
           | NONE => read_direct ()
       end)
      handle IO.Io _ => unavailable () | OS.SysErr _ => unavailable ()
    fun verify () = Redblackset.equal (recorded, module_set (per_module module_reference))
    fun pin [] =
          let val valid = verify () handle Unavailable _ => false
          in check (); if valid then SOME (launch stores) else NONE end
      | pin (store :: rest) = HolbuildCache.with_module_store_pin store check (fn () => pin rest)
  in
    case pin stores of
        SOME result => result
      | NONE =>
          (case remote of
               SOME cache =>
                 if HolbuildRemoteCallState.restore_modules cache check loaded modules then
                   (case pin stores of SOME result => result | NONE => unavailable ())
                 else unavailable ()
             | NONE => unavailable ())
  end

fun with_pinned_modules check expected_store chain modules launch =
  with_modules_using check expected_store NONE chain modules launch

fun with_modules check expected_store chain modules launch =
  with_pinned_modules check expected_store chain modules (fn _ => launch ())

fun store () = Storage.share_store (Base.checkpoint_cache_root ())

fun generation ({family, reference, saved, ...} : HolbuildCallRequest.point) =
  if saved then Actions.probe_generation_path (store ()) family reference
  else raise Unavailable "the point did not save a state"

val ready = Storage.file_exists o generation
fun wait check point = wait_for_save check (generation point)

fun with_state_using check expected_store restore (point as {family, reference, scan, ...} : HolbuildCallRequest.point) launch =
  let
    val cache = store ()
    fun open_state () =
      let
        val _ =
          case if isSome scan then NONE else restore of
              SOME (remote, attempt) =>
                if ready point orelse HolbuildRemoteCallState.restore remote
                  {store = cache, family = family, reference = reference, attempt = attempt, stop = check}
                then () else raise Unavailable "the saved generation is absent"
            | NONE => ()
        val (state, modules, provenance, sources) = read_state cache point
        val remote = Option.map #1 restore
        fun fetch hash dst =
          HolbuildBuildExecWorkerInputs.fetch_spec_blob_from remote {hash = hash, dst = dst}
          handle HolbuildBuildExecWorkerInputs.ActionFailed _ => raise HolbuildCallSource.Unavailable
      in
        HolbuildCallSource.with_files check cache fetch sources (fn () =>
          with_modules_using check expected_store remote (#chain state) modules
            (fn stores => launch (state, provenance, stores)))
        handle HolbuildCallSource.Unavailable => raise Unavailable "the saved script source is unavailable"
      end
  in with_family check cache family open_state end

fun with_state check expected_store point launch =
  if isSome (#scan point) then raise Unavailable "scan states are only for solver calls"
  else with_state_using check expected_store NONE point (fn (state, _, _) => launch state)

fun with_call_state check point launch =
  with_state_using check NONE NONE point launch

fun with_fleet_state check remote attempt point launch =
  with_state_using check NONE (SOME (remote, attempt)) point launch

end
