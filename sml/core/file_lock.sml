structure HolbuildFileLock =
struct
structure Path = OS.Path
structure FS = OS.FileSys
exception Error of string
datatype t = FileLock of {fd : Posix.IO.file_desc, path : string}
(* Write through an already-held descriptor. Opening and closing the path again
   would drop this process's fcntl lock. *)
fun write_held (FileLock {fd, ...}) text =
  (ignore (Posix.IO.lseek (fd, Position.fromInt 0, Posix.IO.SEEK_SET));
   ignore (Posix.IO.writeVec (fd, Word8VectorSlice.full (Byte.stringToBytes text))))
fun truncate_held (FileLock {fd, ...}) = Posix.FileSys.ftruncate (fd, Position.fromInt 0)
fun remove_tree path = HolbuildRemoveTree.remove path handle HolbuildRemoveTree.Error msg => raise Error msg
fun remove_obsolete_lock_dir kind path =
  case HolbuildRemoveTree.lstat path of
      NONE => ()
    | SOME st =>
        if Posix.FileSys.ST.isDir st then
          ((HolbuildBoundedOutput.text (TextIO.stdErr, "holbuild: warning: removing obsolete directory " ^ kind ^ " lock: " ^ path ^ "\n");
            let
              val dir = FS.openDir path
              fun names acc = case FS.readDir dir of NONE => acc | SOME name => names (name :: acc)
              val entries = (names [] handle e => (FS.closeDir dir; raise e)) before FS.closeDir dir
            in
              List.app (fn name => remove_tree (Path.concat(path, name))) entries;
              (* Another migrator may already have replaced the directory with
                 a held lock file. Never unlink the lock path itself. *)
              FS.rmDir path
            end)
           handle e as OS.SysErr (_, SOME err) =>
             if err = Posix.Error.noent orelse err = Posix.Error.notdir then () else raise e)
        else ()
fun pid_text pid = LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord pid))
fun current_pid_text () = pid_text (Posix.ProcEnv.getpid ())
fun trim text = if size text > 0 andalso String.sub(text, size text - 1) = #"\n" then String.substring(text, 0, size text - 1) else text
fun current_host () = trim (HolbuildFileUtil.read_text "/proc/sys/kernel/hostname") handle _ => Option.getOpt(OS.Process.getEnv "HOSTNAME", "unknown")
fun current_pid_namespace () = FS.readLink "/proc/self/ns/pid" handle _ => "unknown"
fun current_boot_id () = trim (HolbuildFileUtil.read_text "/proc/sys/kernel/random/boot_id") handle _ => "unknown"
fun proc_starttime pid =
  let
    fun after_comm [] = NONE | after_comm (#")" :: #" " :: rest) = SOME (String.implode rest) | after_comm (_ :: rest) = after_comm rest
    val rest = Option.valOf (after_comm (String.explode (HolbuildFileUtil.read_text (Path.concat(Path.concat("/proc", pid), "stat")))))
  in List.nth(String.tokens Char.isSpace rest, 19) end handle _ => "unknown"
fun owner_value key owner = HolbuildKVCodec.find key (HolbuildKVCodec.lines owner)
fun owner_summary owner =
  let fun field name = case owner_value name owner of SOME value => name ^ "=" ^ value | NONE => name ^ "=unknown"
  in String.concatWith " " [field "command", field "pid", field "cwd"] end
fun lock_mode () = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr, Posix.FileSys.S.irgrp, Posix.FileSys.S.iwgrp, Posix.FileSys.S.iroth, Posix.FileSys.S.iwoth]
fun open_lock_file path = Posix.FileSys.createf(path, Posix.FileSys.O_RDWR, Posix.FileSys.O.flags [], lock_mode ())
fun close_fd fd = Posix.IO.close fd handle OS.SysErr _ => ()
(* Hold the launch lock so another child cannot inherit this descriptor
   between open and setting close-on-exec. *)
fun open_cloexec opener =
  HolbuildSpawn.with_launch_lock
    (fn () => let val fd = opener ()
              in (Posix.IO.setfd (fd, Posix.IO.FD.cloexec); fd)
                 handle e => (close_fd fd; raise e)
              end)

local
  open Foreign
  val libc = loadExecutable ()
  val flock_call = buildCall2 (getSymbol libc "flock", (cInt, cInt), cInt)
  (* These flock operation values are shared by Linux and the BSDs. *)
  val lock_sh = 1
  val lock_ex = 2
  val lock_nb = 4
  (* Foreign caches flock's address on the first call without synchronising,
     so concurrent first calls can jump to a half-written address
     (HolbuildHttp has the details).  One call at a time; errno is read
     before unlocking. *)
  val flock_mutex = Mutex.mutex ()
  fun flock mode fd =
    (Mutex.lock flock_mutex;
     (if flock_call (SysWord.toInt (Posix.FileSys.fdToWord fd), mode + lock_nb) = 0 then NONE
      else SOME (Error.getLastError ()))
     before Mutex.unlock flock_mutex)
  (* False when another descriptor holds the lock (EWOULDBLOCK, which is EAGAIN
     on Linux and the BSDs).  Any other failure, such as a filesystem without
     flock, raises: waiting would never end. *)
  fun try_flock mode path fd =
    case flock mode fd of
        NONE => true
      | SOME errno =>
          let val err = Error.fromWord errno
          in
            if err = Posix.Error.again orelse err = Posix.Error.intr
            then false
            else raise Error (path ^ ": flock: " ^ OS.errorMsg err)
          end
in
  val try_flock_exclusive = try_flock lock_ex
  val try_flock_shared = try_flock lock_sh
end

fun set_close_on_exec fd = (Posix.IO.setfd(fd, Posix.IO.FD.flags [Posix.IO.getfd fd, Posix.IO.FD.cloexec]) handle OS.SysErr _ => ())
fun whole_file_lock ltype = Posix.IO.FLock.flock {ltype = ltype, whence = Posix.IO.SEEK_SET, start = 0, len = 0, pid = NONE}
fun try_lock_type ltype fd =
  (ignore (Posix.IO.setlk (fd, whole_file_lock ltype)); true)
  handle e as OS.SysErr (_, SOME err) =>
    if err = Posix.Error.again orelse err = Posix.Error.acces then false
    else if err = Posix.Error.intr then try_lock_type ltype fd
    else raise e
fun try_lock_fd fd = try_lock_type Posix.IO.F_WRLCK fd handle OS.SysErr _ => false
fun wait_lock_fd check ltype fd =
  (check ();
   ignore (Posix.IO.setlk(fd, whole_file_lock ltype))
   handle e as OS.SysErr (_, SOME err) =>
     if err = Posix.Error.again orelse err = Posix.Error.acces orelse err = Posix.Error.intr then
       (OS.Process.sleep (Time.fromReal 0.2); wait_lock_fd check ltype fd)
     else raise e)
fun blocking_lock_owner fd =
  (case Posix.IO.FLock.pid (Posix.IO.getlk(fd, whole_file_lock Posix.IO.F_WRLCK)) of SOME pid => SOME (pid_text pid) | NONE => NONE)
  handle OS.SysErr _ => NONE
(* Returns the pid of a process holding any lock on the path. Closing the probe
   descriptor drops this process's own fcntl locks on the file, so callers must
   hold none. *)
fun lock_holder_pid {path} =
  let val fd = open_lock_file path in blocking_lock_owner fd before close_fd fd end
  handle OS.SysErr _ => NONE
(* Probe by lock type, since the pid can be 0 across PID namespaces.
   Closing the probe drops this process's own locks on the file. *)
fun probe_conflict ltype {path} =
  let val fd = Posix.FileSys.openf (path, Posix.FileSys.O_RDONLY, Posix.FileSys.O.nonblock)
      fun query () = Posix.IO.FLock.ltype (Posix.IO.getlk (fd, whole_file_lock ltype)) <> Posix.IO.F_UNLCK
  in
    (query () before close_fd fd) handle e => (close_fd fd; raise e)
  end
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.noent then false else raise e
val probe_locked = probe_conflict Posix.IO.F_WRLCK
fun lock_conflicts ltype path = probe_conflict ltype path handle OS.SysErr _ => true
val is_locked = lock_conflicts Posix.IO.F_WRLCK
val is_write_locked = lock_conflicts Posix.IO.F_RDLCK
fun try_acquire_path_as ltype {path, obsolete_kind} =
  let
    val _ = HolbuildFileUtil.ensure_parent path
    val _ = Option.app (fn kind => remove_obsolete_lock_dir kind path) obsolete_kind
    val fd = open_lock_file path
    val _ = set_close_on_exec fd
  in
    (if try_lock_type ltype fd then SOME (FileLock {fd = fd, path = path}) else (close_fd fd; NONE))
    handle e => (close_fd fd; raise e)
  end
  handle OS.SysErr (msg, _) => raise Error ("could not acquire lock: " ^ path ^ ": " ^ msg)
val try_acquire_path = try_acquire_path_as Posix.IO.F_WRLCK
(* fcntl locks belong to the process and are dropped when it closes any
   descriptor for the file, so callers must not acquire the same path twice. *)
fun acquire_path_wait check ltype path =
  let
    val _ = HolbuildFileUtil.ensure_parent path
    val fd = open_lock_file path
    val _ = set_close_on_exec fd
  in (wait_lock_fd check ltype fd; FileLock {fd = fd, path = path}) handle e => (close_fd fd; raise e) end
  handle OS.SysErr (msg, _) => raise Error ("could not acquire lock: " ^ path ^ ": " ^ msg)
(* Blocks until no other process holds an exclusive lock on the path. *)
fun acquire_shared_path_wait_checked check {path} = acquire_path_wait check Posix.IO.F_RDLCK path
val acquire_shared_path_wait = acquire_shared_path_wait_checked (fn () => ())
(* Blocks until no other process holds any lock on the path. *)
fun acquire_exclusive_path_wait {path} = acquire_path_wait (fn () => ()) Posix.IO.F_WRLCK path
fun release (FileLock {fd, ...}) = close_fd fd
fun with_exclusive_path_wait_checked check {path} f =
  let val lock = acquire_path_wait check Posix.IO.F_WRLCK path
  in (f () before release lock) handle e => (release lock; raise e) end
fun with_exclusive_path_wait path f = with_exclusive_path_wait_checked (fn () => ()) path f
(* Turns a held lock exclusive in place, without waiting: false while another
   process holds one on the path.  A failed attempt keeps the lock held. *)
fun try_exclusive (FileLock {fd, ...}) = try_lock_fd fd
(* Turns a held lock back to shared in place; it is never released between. *)
fun make_shared (FileLock {fd, ...}) = wait_lock_fd (fn () => ()) Posix.IO.F_RDLCK fd
(* Whether the locked file is still the one at the lock's path: a remover may
   have unlinked it between this process opening it and locking it.  Any other
   failure to inspect either file is an error, not a replaced lock. *)
fun located (FileLock {fd, path}) =
  let val held = Posix.FileSys.fstat fd
      val named = SOME (Posix.FileSys.stat path)
        handle e => if HolbuildFileUtil.missing_entry e then NONE else raise e
  in
    case named of
        SOME named => Posix.FileSys.ST.dev held = Posix.FileSys.ST.dev named andalso
                      Posix.FileSys.ST.ino held = Posix.FileSys.ST.ino named
      | NONE => false
  end
  handle OS.SysErr (msg, _) => raise Error ("could not inspect lock: " ^ path ^ ": " ^ msg)
fun at_path lock = located lock handle Error _ => false
fun with_regular_exclusive {path, open_file} use =
  let
    val fd = open_file ()
    fun run () =
      if Posix.FileSys.ST.isReg (Posix.FileSys.fstat fd) then
        (Posix.IO.setfd (fd, Posix.IO.FD.cloexec);
         if try_lock_type Posix.IO.F_WRLCK fd andalso at_path (FileLock {fd = fd, path = path})
         then SOME (use fd) else NONE)
      else raise OS.SysErr ("not a regular file: " ^ path, NONE)
  in (run () handle e => (close_fd fd; raise e)) before close_fd fd end
fun path (FileLock {path, ...}) = path
(* Lock files that remove_unheld may unlink. A remover unlinks only while it
   holds the lock, and these lockers retry when the inode they locked is no
   longer the one at the path, so no holder is split from a new opener. *)
fun try_acquire_removable_as ltype {path} =
  case try_acquire_path_as ltype {path = path, obsolete_kind = NONE} of
      SOME lock =>
        if (located lock handle e => (release lock; raise e)) then SOME lock
        else (release lock; try_acquire_removable_as ltype {path = path})
    | NONE => NONE
val try_acquire_removable = try_acquire_removable_as Posix.IO.F_WRLCK
val try_acquire_shared_removable = try_acquire_removable_as Posix.IO.F_RDLCK
fun acquire_removable_wait_as ltype {path} =
  let val lock = acquire_path_wait (fn () => ()) ltype path
  in
    if (located lock handle e => (release lock; raise e)) then lock
    else (release lock; acquire_removable_wait_as ltype {path = path})
  end
val acquire_removable_wait = acquire_removable_wait_as Posix.IO.F_WRLCK
val acquire_shared_removable_wait = acquire_removable_wait_as Posix.IO.F_RDLCK
(* Unlinks a removable lock file unless a process holds its lock, and returns
   whether it did. The caller must hold no lock on the path. *)
fun remove_unheld {path} =
  let
    val fd = Posix.FileSys.openf(path, Posix.FileSys.O_RDWR, Posix.FileSys.O.flags [])
    val lock = FileLock {fd = fd, path = path}
  in
    ((try_lock_fd fd andalso at_path lock andalso (FS.remove path; true)) before release lock)
    handle e => (release lock; raise e)
  end
  handle OS.SysErr _ => false
end
