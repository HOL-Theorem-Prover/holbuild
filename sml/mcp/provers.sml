(* Per-session prover directories for holyHammer.  HolyHammer's shipped shell
   wrappers look for the prover binaries beside themselves; the shared HOL
   toolchain cache is read-only, so every session gets its own directory with
   copies of the wrappers and links to the configured binaries. *)

structure HolbuildMcpProvers =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string

val scripts = ["eprover", "vampire", "z3"]
val counter = ref 0
val owned : string list ref = ref []
val attached : (int * string) list ref = ref []
val mutex = Mutex.mutex ()

fun locked f = (Mutex.lock mutex; f () before Mutex.unlock mutex)

fun safe_name name =
  name <> "" andalso
  List.all (fn c => Char.isAlphaNum c orelse c = #"_" orelse c = #"-")
           (String.explode name)

fun toolchain_holdir () =
  let
    val project = HolbuildProject.discover ()
    val resolution = HolbuildProject.standard_resolution
    val _ = HolbuildProjectGraph.resolve {project = project, resolution = resolution}
  in
    case HolbuildProject.resolved_hol_dependency_with resolution project of
        SOME (HolbuildProject.Dependency
              {source = HolbuildProject.GitSource {git, rev}, ...}) =>
          HolbuildProject.hol_holdir resolution {git = git, rev = rev}
      | _ => raise Error "the project has no HOL toolchain dependency"
  end
  handle HolbuildProject.Error msg => raise Error msg
       | HolbuildProjectGraph.Error msg => raise Error msg

fun unique_dir () =
  let
    val root = OS.Path.concat (HolbuildCacheConfig.cache_root (), "mcp/provers")
    val _ = HolbuildFileUtil.ensure_dir root
    val pid =
      Int.toString (SysWord.toInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())))
      handle _ => "0"
    fun loop () =
      let
        val n = !counter
        val _ = counter := n + 1
        val dir = OS.Path.concat (root, pid ^ "-" ^ Int.toString n)
      in
        ((OS.FileSys.mkDir dir; dir) handle OS.SysErr _ => loop ())
      end
  in loop () end

fun remove_dir dir =
  (HolbuildRemoveTree.remove_untrusted dir handle _ => ())

fun release_dir_locked dir =
  (owned := List.filter (fn d => d <> dir) (!owned);
   attached := List.filter (fn (_, d) => d <> dir) (!attached);
   remove_dir dir)

fun release dir =
  locked (fn () =>
    if List.exists (fn d => d = dir) (!owned) then release_dir_locked dir else ())

fun attach (pid, dir) =
  locked (fn () =>
    attached := (pid, dir) :: List.filter (fn (p, _) => p <> pid) (!attached))

fun release_pid pid =
  locked (fn () =>
    case List.find (fn (p, _) => p = pid) (!attached) of
        NONE => ()
      | SOME (_, dir) => release_dir_locked dir)

fun release_all () =
  let
    val dirs = locked (fn () =>
      let val ds = !owned in owned := []; attached := []; ds end)
  in
    List.app remove_dir dirs
  end

val _ = OS.Process.atExit release_all


fun quote s =
  "'" ^ String.translate (fn #"'" => "'\\''" | c => String.str c) s ^ "'"

(* The implicit HOL package builds its unused default libraries only when a
   target needs them; the worker's runtime load of holyHammer needs the
   package's holyHammer target in the project object tree first. *)
fun ensure_holyhammer root =
  let
    val marker = Path.concat (root, ".holbuild/packages/hol/obj/src/holyhammer/holyHammer.ui")
  in
    if HolbuildFileUtil.path_exists marker then ()
    else
      let
        val command =
          "cd " ^ quote root ^ " && " ^ quote (HolbuildRuntimePaths.executable_path ()) ^
          " build holyHammer > /dev/null 2>&1"
        val status = OS.Process.system command
      in
        if OS.Process.isSuccess status then ()
        else raise Error "could not build holyHammer from the implicit HOL package"
      end
  end

fun prepare provers =
  let
    val holdir = toolchain_holdir ()
    val source_dir = OS.Path.concat (holdir, "src/holyhammer/provers")
    val dir = unique_dir ()
    val _ = HolbuildFileUtil.ensure_dir dir
    val modern_scripts =
      [("vampire",
        "#!/bin/sh\n" ^
        "DIR=\"$2\"; IN=\"$DIR/atp_in\"; OUT1=\"$DIR/out1\"; OUT=\"$DIR/out\";\n" ^
        "STATUS=\"$DIR/status\"; ERROR=\"$DIR/error\"\n" ^
        "timeout \"$1\" ./vampire --time_limit \"$1\" --proof tptp \"$IN\" > \"$OUT1\" 2> \"$ERROR\"\n" ^
        "grep \"% SZS status\" \"$OUT1\" | sed -e 's/^.*SZS status[ ]*//' -e 's/[ ]*for[ ].*$//' | head -n 1 > \"$STATUS\" 2>> \"$ERROR\"\n" ^
        "sed -i 's/[ ]//g' \"$STATUS\" 2>> \"$ERROR\"\n" ^
        "grep \"file(\" \"$OUT1\" | sed -e \"s/^.*,'//\" -e \"s/').*$//\" > \"$OUT\" 2>> \"$ERROR\"\n"),
       ("z3",
        "#!/bin/sh\n" ^
        "DIR=\"$2\"; IN=\"$DIR/atp_in\"; OUT1=\"$DIR/out1\"; OUT=\"$DIR/out\";\n" ^
        "STATUS=\"$DIR/status\"; ERROR=\"$DIR/error\"\n" ^
        "timeout \"$1\" ./z3 -tptp -T:\"$1\" \"$IN\" > \"$OUT1\" 2> \"$ERROR\"\n" ^
        "grep \"% SZS status\" \"$OUT1\" | sed -e 's/^.*SZS status[ ]*//' | head -n 1 > \"$STATUS\" 2>> \"$ERROR\"\n" ^
        "sed -i 's/[ ]//g' \"$STATUS\" 2>> \"$ERROR\"\n" ^
        ": > \"$OUT\"\n")]
    fun copy_script name =
      let
        val target = OS.Path.concat (dir, name ^ ".sh")
      in
        case List.find (fn (n, _) => n = name) modern_scripts of
            SOME (_, text) => HolbuildFileUtil.write_text target text
          | NONE =>
              let val source = OS.Path.concat (source_dir, name ^ ".sh") in
                if HolbuildFileUtil.readable source then
                  HolbuildFileUtil.write_text target (HolbuildFileUtil.read_text source)
                else ()
              end
      end
    fun link_prover (name, binary) =
      let
        val _ = if safe_name name then ()
                else raise Error ("invalid prover name: " ^ name)
        val target = OS.Path.concat (dir, name)
        val absolute = Path.mkAbsolute {path = binary, relativeTo = FS.getDir ()}
        val _ = HolbuildFileUtil.remove_file target
      in
        Posix.FileSys.symlink {old = absolute, new = target}
      end
  in
    ((List.app copy_script scripts;
      List.app link_prover provers;
      locked (fn () => owned := dir :: !owned);
      dir)
     handle e => (remove_dir dir; raise e))
  end

end
