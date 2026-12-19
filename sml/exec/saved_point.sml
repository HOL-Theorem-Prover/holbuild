structure HolbuildSavedPoint : sig
  exception Unavailable of string
  val ready : HolbuildCallRequest.point -> bool
  val wait : (unit -> unit) -> HolbuildCallRequest.point -> unit
  type state = {chain : string list, parents : (string * string) list, source_name_key : string}
  val with_state : (unit -> unit) -> string option -> HolbuildCallRequest.point -> (state -> 'a) -> 'a
  val with_fleet_state : (unit -> unit) -> HolbuildRemoteCache.t -> string -> HolbuildCallRequest.point ->
    (state * string list -> 'a) -> 'a
  val with_modules : (unit -> unit) -> string option -> string list ->
    HolbuildBuildExecTheoryActions.module_reference list -> (unit -> 'a) -> 'a
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Actions = HolbuildBuildExecTheoryActions
structure Path = OS.Path
exception Unavailable of string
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

fun read_state store family reference =
  let
    val {states, modules, parents, source_name_key, ...} =
      Actions.probe_generation store family reference
      handle IO.Io _ => raise Unavailable "the saved generation is absent"
    val chain = map (Actions.store_path store family) (rev states)
    fun unavailable () = raise Unavailable "the saved state's hierarchy is incomplete"
    fun regular path = Posix.FileSys.ST.isReg (Posix.FileSys.stat path) handle OS.SysErr _ => false
  in
    if not (null chain) andalso List.all regular chain
    then ({chain = map (full_path unavailable) chain, parents = parents, source_name_key = source_name_key}, modules)
    else unavailable ()
  end

fun with_modules_using check expected_store remote chain modules launch =
  let
    fun unavailable () =
      (check (); raise Unavailable "the saved state's theory modules are missing or changed")
    val _ = check ()
    val loaded =
      Actions.chain_module_ids chain
      handle Fail _ => unavailable () | OS.SysErr _ => unavailable ()
    val root = Base.module_stores ()
    fun store (_, path) =
      let
        val dir = Path.dir path
        fun local_store () =
          let val resolved = Path.dir (full_path unavailable path)
          in
            if Path.dir resolved = full_path unavailable root andalso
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
    val located = map (fn entry => (entry, store entry)) loaded
    val stores = Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare, map #2 located))
    fun read_sha256 source = HolbuildFileUtil.checked_regular_sha256 check {source = source, copy_to = NONE}
    fun module_set references =
      Redblackset.addList (Redblackset.empty String.compare,
        map (fn {id, digest, file} => id ^ " " ^ digest ^ " " ^ file) references)
    val recorded = module_set modules
    fun module_reference inspectors ((id, path), store) =
      (let
         val _ = if isSome remote andalso Path.dir (Path.dir (full_path unavailable path)) <> full_path unavailable root
                 then unavailable () else ()
         val file = Path.file path
         val inspect = #2 (valOf (List.find (fn (name, _) => name = store) inspectors))
       in
         case inspect file of
             SOME (_, {id = SOME actual, sha256}) =>
               if actual = id then {id = Actions.module_id_hex id, digest = sha256, file = file}
               else unavailable ()
           | _ => unavailable ()
       end)
      handle IO.Io _ => unavailable () | OS.SysErr _ => unavailable ()
    fun verify () =
      let
        val inspectors = map (fn store => (store, HolbuildModuleVerification.inspect_with_stamp
          {store = store, read_id = HolbuildModuleVerification.read_id, read_sha256 = read_sha256})) stores
      in Redblackset.equal (recorded, module_set (map (module_reference inspectors) located)) end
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

fun with_modules check expected_store chain modules launch =
  with_modules_using check expected_store NONE chain modules (fn _ => launch ())

fun store () = Storage.share_store (Base.checkpoint_cache_root ())

fun generation ({family, reference, saved, ...} : HolbuildCallRequest.point) =
  if saved then Actions.probe_generation_path (store ()) family reference
  else raise Unavailable "the point did not save a state"

val ready = Storage.file_exists o generation
fun wait check point = wait_for_save check (generation point)

fun with_state_using check expected_store restore (point as {family, reference, ...} : HolbuildCallRequest.point) launch =
  let
    val cache = store ()
    fun open_state () =
      let
        val _ =
          case restore of
              SOME (remote, attempt) =>
                if ready point orelse HolbuildRemoteCallState.restore remote
                  {store = cache, family = family, reference = reference, attempt = attempt, stop = check}
                then () else raise Unavailable "the saved generation is absent"
            | NONE => ()
        val (state, modules) = read_state cache family reference
      in
        with_modules_using check expected_store (Option.map #1 restore) (#chain state) modules
          (fn stores => launch (state, stores))
      end
  in with_family check cache family open_state end

fun with_state check expected_store point launch =
  with_state_using check expected_store NONE point (fn (state, _) => launch state)

fun with_fleet_state check remote attempt point launch =
  with_state_using check NONE (SOME (remote, attempt)) point launch

end
