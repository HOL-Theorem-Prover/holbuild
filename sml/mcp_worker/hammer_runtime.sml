(* Loaded into the worker by HolbuildMcpHammer on the first stage-4 search.
   Uses holyHammer's public pieces (premise selection, FOF export, prover
   wrappers in the session directory, reconstruction), not holyHammer.hh_pb
   which reads the shared toolchain's fixed provers directory. *)
val _ = load "holyHammer";

fun holbuild_hammer_quote s =
  "'" ^ String.translate (fn #"'" => "'\\''" | c => String.str c) s ^ "'"

fun holbuild_hammer_sort xs =
  let
    fun insert (x, []) = [x]
      | insert (x, y :: ys) =
          if String.compare (x, y) = LESS then x :: y :: ys else y :: insert (x, ys)
  in List.foldl insert [] xs end

fun holbuild_hammer_run (dir, goal, premises, timeout_s) =
  let
    (* A worker started from a theory or saved-point checkpoint has no current
       theory segment; holyHammer's theorem database wants one.  This scratch
       segment is never exported (same as HolbuildRetrieval.ensure_segment). *)
    val _ = (ignore (Theory.current_theory ()))
            handle _ => Theory.new_theory "holmcp_scratch"
    val cj = boolSyntax.list_mk_imp goal
    val thmdata = mlThmData.create_thmdata ()
    val prem = mlNearestNeighbor.thmknn_wdep thmdata premises (mlFeature.fea_of_goal true goal)
    val namethml = mlThmData.thml_of_namel prem
    val dir_entries =
      let
        val stream = OS.FileSys.openDir dir
        fun loop acc =
          case OS.FileSys.readDir stream of
              NONE => (OS.FileSys.closeDir stream; holbuild_hammer_sort acc)
            | SOME name => loop (name :: acc)
      in
        (loop [] handle e => (OS.FileSys.closeDir stream handle _ => (); raise e))
      end
    val names =
      List.filter (fn name =>
        not (String.isSuffix ".sh" name) andalso
        OS.FileSys.access (OS.Path.concat (dir, name ^ ".sh"), [OS.FileSys.A_READ]))
        dir_entries
    fun try_prover one =
      let
        val fofdir = OS.Path.concat (dir, one ^ "_files")
        val _ = (OS.FileSys.mkDir fofdir handle OS.SysErr _ => ())
        val _ = hhExportFof.fof_export_pb fofdir (cj, namethml)
        val command =
          "cd " ^ holbuild_hammer_quote dir ^ " && sh " ^
          holbuild_hammer_quote (one ^ ".sh") ^ " " ^ Int.toString timeout_s ^ " " ^
          holbuild_hammer_quote fofdir ^ " > /dev/null 2>&1"
        val _ = OS.Process.system command
        val lemmas =
          hhReconstruct.get_lemmas
            (OS.Path.concat (fofdir, "status"), OS.Path.concat (fofdir, "out"))
      in
        case lemmas of
            NONE => NONE
          | SOME ls =>
              (let val (stac, _) = hhReconstruct.hh_reconstruct ls goal
               in SOME {tactic_text = stac, lemmas = ls} end
               handle Interrupt => raise Interrupt
                    | _ => NONE)
      end
    fun loop [] = NONE
      | loop (one :: rest) =
          (case try_prover one of
               SOME found => SOME found
             | NONE => loop rest)
  in
    loop names
  end;

val _ =
  HolbuildWorker.hammer_runtime :=
    SOME (fn {dir, goal, premises, timeout_s} =>
      holbuild_hammer_run (dir, goal, premises, timeout_s))
