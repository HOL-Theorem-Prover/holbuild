structure HolbuildTerminationCheckpointRuntime =
struct

fun suffixes () = (!Defn.def_suffix, !Defn.ind_suffix)

fun scoped_flags attrs =
  List.mapPartial
    (fn "nocompute" => SOME (computeLib.auto_import_definitions, false)
      | "schematic" => SOME (TotalDefn.allow_schema_definition, true)
      | "allow_rebind" => SOME (Theory.allow_rebinds, true)
      | _ => NONE)
    attrs

fun settings () =
  (suffixes (),
   List.map HOLFlags.get_bflag
     [computeLib.auto_import_definitions, TotalDefn.allow_schema_definition,
      Theory.allow_rebinds, Defn.storage_message],
   HOLFlags.current_trace "Definition.delete_support_defs")

fun save_scope flags =
  let
    val (def_suffix, ind_suffix) = suffixes ()
    val saved = List.map (fn flag => (flag, HOLFlags.get_bflag flag)) flags
  in
    fn () =>
      (Defn.def_suffix := def_suffix;
       Defn.ind_suffix := ind_suffix;
       List.app HOLFlags.set_bflag saved)
  end

(* Evaluated once as the native tactic argument and again when HOL calls it
   after preparation. Keep the two scopes so replay can unwind the native one. *)
fun prepare name attrs =
  let
    val scoped = scoped_flags attrs
    val flags = map #1 scoped
    val restore_outer = save_scope flags
    val traces = if List.null scoped then NONE
                 else SOME (HOLFlags.with_bflags scoped HOLFlags.traces ())
  in
    fn () =>
      let
        val restore_inner = save_scope flags
        val inner_settings = settings ()
        fun unchanged () =
          settings () = inner_settings andalso
          (case traces of NONE => true | SOME ts => HOLFlags.traces () = ts)
        val reusable = ref true
        fun ready () = !reusable andalso unchanged ()
        fun observe () = reusable := ready ()
        val completed = ref false
        (* The REPL can change display traces while inspecting goals. Only
           build replay continues the source and needs the full trace check. *)
        fun finish {interactive} th =
          if !completed then raise Fail "termination definition is already complete"
          else if boolLib.has_suspended_subgoals th orelse
                  Bool.not (if interactive then settings () = inner_settings else ready ()) then
            (* Only native source expansion records the induction binding for Finalise. *)
            raise Fail "termination checkpoint cannot complete in native scope"
          else
            let
              val _ = restore_outer ()
              val equations = TotalDefn.complete_definition name th
                handle e => (restore_inner (); raise e)
              val _ = completed := true
            in equations end
      in {ready = ready, observe = observe, finish = finish} end
  end

fun induction name = DB.fetch "-" name handle Feedback.HOL_ERR _ => boolTheory.TRUTH

val repl_result = ref (NONE : Thm.thm option)
fun repl_equations () = Option.valOf (!repl_result)

fun bind_repl name ind equations =
  let
    val _ = repl_result := SOME equations
    val _ =
      (CompilerSpecific.quietbind
        ("val " ^ name ^ " = HolbuildTerminationCheckpointRuntime.repl_equations ();");
       CompilerSpecific.quietbind
        ("val " ^ ind ^ " = HolbuildTerminationCheckpointRuntime.induction " ^
         "\"" ^ String.toString ind ^ "\";"))
      handle e => (repl_result := NONE; raise e)
  in repl_result := NONE end

end
