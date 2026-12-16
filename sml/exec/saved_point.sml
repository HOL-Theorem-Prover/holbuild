structure HolbuildSavedPoint : sig
  exception Unavailable of string
  val ready : HolbuildCallRequest.point -> bool
  val wait : (unit -> unit) -> HolbuildCallRequest.point -> unit
  type state = {chain : string list, parents : (string * string) list, source_name_key : string}
  val with_state : (unit -> unit) -> string option -> HolbuildCallRequest.point -> (state -> 'a) -> 'a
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

fun with_modules check expected_store chain modules launch =
  let
    fun unavailable () =
      (check (); raise Unavailable "the saved state's theory modules are missing or changed")
    val _ = check ()
    val loaded =
      Actions.chain_module_ids chain
      handle Fail _ => unavailable () | OS.SysErr _ => unavailable ()
    val stores =
      if null loaded then []
      else
        let
          val root = full_path unavailable (Base.module_stores ())
          fun store (_, path) =
            let val dir = Path.dir (full_path unavailable path)
            in
              if Path.dir dir = root andalso dir <> root andalso
                 (case expected_store of
                      NONE => true
                    | SOME expected => dir = expected andalso Actions.store_module_file dir path)
              then dir else unavailable ()
            end
        in Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare, map store loaded)) end
    fun module_set references =
      Redblackset.addList (Redblackset.empty String.compare,
        map (fn {id, digest, file} => id ^ " " ^ digest ^ " " ^ file) references)
    val recorded = module_set modules
    fun module_reference (id, path) =
      (let val digest = HolbuildFileUtil.checked_regular_sha256 check {source = path, copy_to = NONE}
       in
         if Actions.module_file_id path = SOME id
         then {id = Actions.module_id_hex id, digest = digest, file = Path.file path}
         else unavailable ()
       end)
      handle IO.Io _ => unavailable () | OS.SysErr _ => unavailable ()
    fun verify () = Redblackset.equal (recorded, module_set (map module_reference loaded))
    fun pin [] =
          let val valid = verify ()
          in check (); if valid then launch () else unavailable () end
      | pin (store :: rest) =
          (check ();
           case HolbuildFileLock.try_acquire_shared_removable {path = HolbuildCache.module_store_lease_path store} of
               SOME lock => finally (fn () => pin rest) (fn () => HolbuildFileLock.release lock)
             | NONE => (OS.Process.sleep poll; pin (store :: rest)))
  in pin stores end

fun store () = Storage.share_store (Base.checkpoint_cache_root ())

fun generation ({family, reference, saved, ...} : HolbuildCallRequest.point) =
  if saved then Actions.probe_generation_path (store ()) family reference
  else raise Unavailable "the point did not save a state"

val ready = Storage.file_exists o generation
fun wait check point = wait_for_save check (generation point)

fun with_state check expected_store ({family, reference, ...} : HolbuildCallRequest.point) launch =
  let
    val cache = store ()
  in
    with_family check cache family (fn () =>
      let val (state, modules) = read_state cache family reference
      in with_modules check expected_store (#chain state) modules (fn () => launch state) end)
  end

end
