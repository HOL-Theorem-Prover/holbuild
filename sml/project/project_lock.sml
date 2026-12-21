structure HolbuildProjectLock : sig
  exception Error of string

  val try_with_lock:
     HolbuildProject.t -> string -> (unit -> 'a) -> 'a option
  val with_lock: HolbuildProject.t -> string -> (unit -> 'a) -> 'a
  val with_machine_plan:
     HolbuildProject.t -> (unit -> 'a) -> ('a -> 'b) -> 'b
  val with_exclusive_machine_run_at: string -> (unit -> unit) -> (unit -> 'a) -> 'a
  val with_machine_run_at: string -> (unit -> unit) -> (unit -> 'a) -> 'a
end =
struct

structure Path = OS.Path
structure FS = OS.FileSys
structure Lock = HolbuildFileLock

exception Error of string

datatype project_lock = ProjectLock of HolbuildFileLock.t

val remove_file = HolbuildFileUtil.remove_file
val current_pid_text = HolbuildFileLock.current_pid_text
val current_host = HolbuildFileLock.current_host
val current_pid_namespace = HolbuildFileLock.current_pid_namespace
val current_boot_id = HolbuildFileLock.current_boot_id
val proc_starttime = HolbuildFileLock.proc_starttime
val owner_summary = HolbuildFileLock.owner_summary
fun project_lock_path_at root = Path.concat(Path.concat(root, ".holbuild/locks"), "project.lock")
val project_lock_path = project_lock_path_at o HolbuildProject.artifact_root

fun project_lock_owner_path lock = lock ^ ".owner"

fun project_lock_owner command =
  HolbuildKVCodec.render
    ["holbuild-project-lock-v2",
     "command=" ^ command,
     "pid=" ^ current_pid_text (),
     "pid_ns=" ^ current_pid_namespace (),
     "starttime=" ^ proc_starttime "self",
     "boot_id=" ^ current_boot_id (),
     "cwd=" ^ FS.getDir (),
     "host=" ^ current_host (),
     "started=" ^ Time.toString (Time.now ())]

fun current_lock_owner lock =
  SOME (HolbuildFileUtil.read_text (project_lock_owner_path lock)) handle _ => NONE

fun project_lock_error lock owner =
  Error ("project is already being modified by another holbuild process\n" ^
         "lock: " ^ lock ^ "\n" ^
         "owner: " ^ owner_summary owner)

fun unavailable_owner () =
  HolbuildKVCodec.render
    ["holbuild-project-lock-v2",
     "command=unknown",
     "pid=unknown",
     "cwd=unknown"]

fun try_acquire project command =
  let
    val lock_path = project_lock_path project
  in
    case HolbuildFileLock.try_acquire_path {path = lock_path, obsolete_kind = SOME "project"} of
        SOME lock =>
          ((HolbuildFileUtil.write_text (project_lock_owner_path lock_path) (project_lock_owner command);
            SOME (ProjectLock lock))
           handle e => (HolbuildFileLock.release lock; raise e))
      | NONE => NONE
  end
  handle HolbuildFileLock.Error msg =>
    raise Error ("could not acquire project lock for " ^ command ^ ": " ^ msg)

fun acquire project command =
  case try_acquire project command of
      SOME lock => lock
    | NONE =>
        let
          val lock_path = project_lock_path project
          val owner = Option.getOpt(current_lock_owner lock_path, unavailable_owner ())
        in raise project_lock_error lock_path owner end

fun release (ProjectLock lock) =
  (remove_file (project_lock_owner_path (HolbuildFileLock.path lock));
   HolbuildFileLock.release lock)

fun with_held_lock lock f =
  (f () before release lock)
  handle e =>
    (HolbuildToolchain.cleanup_active_children ();
     release lock;
     raise e)

fun with_lock project command f = with_held_lock (acquire project command) f

fun with_machine_run_at root check run =
  let
    val path = project_lock_path_at root
    val _ = Lock.remove_obsolete_lock_dir "project" path
    val lock = Lock.acquire_shared_path_wait_checked check {path = path}
  in (run () before Lock.release lock) handle e => (Lock.release lock; raise e) end

fun with_exclusive_machine_run_at root check run =
  let val path = project_lock_path_at root
      val _ = Lock.remove_obsolete_lock_dir "project" path
  in Lock.with_exclusive_path_wait_checked check {path = path} run end

fun with_machine_plan project prepare run =
  let
    val path = project_lock_path project
    val (lock, plan) = Lock.with_exclusive_path_wait {path = path ^ ".plan"} (fn () =>
      let
        val _ = Lock.remove_obsolete_lock_dir "project" path
        val lock = Lock.acquire_shared_path_wait {path = path}
      in
        (lock, prepare ()) handle e => (HolbuildToolchain.cleanup_active_children (); Lock.release lock; raise e)
      end)
  in
    (run plan before Lock.release lock) handle e => (Lock.release lock; raise e)
  end

(* NONE, without running f, while another process holds the lock. *)
fun try_with_lock project command f =
  Option.map (fn lock => with_held_lock lock f) (try_acquire project command)

end
