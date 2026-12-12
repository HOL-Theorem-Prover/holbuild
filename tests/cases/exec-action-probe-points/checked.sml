val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Checked = HolbuildBuildExecSharedCheckpoints.Checked;
structure Storage = HolbuildBuildExecCheckpointStorage;
structure Inputs = HolbuildBuildExecWorkerInputs;
structure Base = HolbuildBuildExecBase;
structure Setup = HolbuildBuildExecProofSetup;
structure Path = OS.Path;

fun env name = valOf (OS.Process.getEnv name);
fun assert msg test = if test then () else raise Fail msg;
val dir = env "CHECKED_TEST_DIR";
val cache = Path.concat (dir, "worker-built");
val store = Storage.share_store cache;
fun read path = HolbuildFileUtil.read_text (Path.concat (dir, path));
fun blob hash = read ("remote/cas/" ^ hash);
val failed = env "CHECKED_VERDICT" = "failed";
val expected = blob (env (if failed then "CHECKED_SPEC_FAILURE" else "CHECKED_SPEC_PASS"));
val passing = blob (env "CHECKED_SPEC_PASS");
val spec = Inputs.parse_action_spec blob expected;
val passing_spec = Inputs.parse_action_spec blob passing;
val source = read "project/src/AScript.sml";
val failed_source = read "failed.sml";
val original = if failed then failed_source else source;
val edit = size (read "first.sml");
val identity = {package = #package spec, relative_path = #path (#source spec)};
val action = Inputs.spec_action_here spec (#path (#source spec));
val parent = ("hol", env "CHECKED_PARENT");

fun resume_script (state : Checked.state) family =
  let
    val replay = Path.concat (dir, "replay")
    val source_file = Path.concat (dir, "project/src/AScript.sml")
    val _ = HolbuildDependencies.configure_analyser_for_holdir (env "CHECKED_HOLDIR")
    val {boundaries, boundary_plans, declarations, ...} =
      HolbuildTheorySpans.scan_with_proof_ir_plans true source_file source
    val policy = Inputs.spec_policy passing_spec
    val checkpoints =
      Setup.theorem_checkpoint_specs (HolbuildBuildExecTheoryActions.proof_engine policy)
        (Setup.tactic_timeout policy) (Path.concat (replay, "checkpoint")) (#deps_key action)
        (#inputs_key action) NONE source boundary_plans boundaries
    val cp = valOf (List.find (fn c => #theorem_start c = #start state) checkpoints)
    val body = Setup.failed_prefix_resume_source Setup.ProbePoint policy true
      (Path.concat (replay, "timeout")) (#source_name action) source checkpoints [] [] declarations cp
    val blobs = Path.concat (store, family)
    val generation = Path.concat (blobs, #reference state ^ ".gen")
    fun path line = Option.map (fn sha => Path.concat (blobs, sha))
      (if String.isPrefix "state " line then SOME (String.extract (line, 6, NONE)) else NONE)
    val chain = List.mapPartial path (HolbuildKVCodec.lines (Base.read_text generation))
    val _ = Base.ensure_parent (#context_path cp)
    val _ = Base.write_text (Path.concat (replay, Base.generated_script_file)) body
    val start_script = Path.concat (replay, Base.script_start_file)
    val _ = Base.write_theory_script_start true start_script source_file
    val _ = Base.write_text (Path.concat (dir, "replay.sml"))
      ("val _ = PolyML.SaveState.loadHierarchy " ^ HolbuildToolchain.sml_list (rev chain) ^ ";\n" ^
       "val _ = OS.FileSys.chDir " ^ HolbuildToolchain.sml_string replay ^ ";\n" ^
       "val _ = use " ^ HolbuildToolchain.sml_string start_script ^ ";\n")
  in
    Base.write_text (Path.concat (dir, "resumed-context")) (#context_path cp ^ "\n")
  end;

val _ = assert "a separate checkout has no record"
  (Checked.with_slot cache (SOME "other") identity (fn slot => Checked.with_record slot #source_hash) = NONE);
val _ = Checked.with_slot cache (SOME "kept") identity (fn slot =>
  valOf (Checked.with_record slot (fn record =>
    let
      val {contexts, points, family, inputs, input_key, source_hash, files, declarations, attempt} = record
      val _ = assert "worker recorded the checked action"
        (input_key = #input_key spec andalso source_hash = HolbuildHash.string_sha256 original)
      val context = hd contexts
      val cone_key = #deps_output_key context
      val parent_refs = contexts @ points
      val _ = assert "each kept state names its cone and actual HOL parents"
        (not (null points) andalso size cone_key = 64 andalso List.all
          (fn state => #deps_output_key state = cone_key andalso #parents state = [parent]) parent_refs)
      val _ = assert "the worker recorded script dependency facts"
        (List.exists (fn name => name = "boolTheory") (#holdep_mentions (Checked.dependency_facts inputs)))
      val _ = assert "records include checked ML declarations and retained contexts"
        (length declarations >= 4 andalso List.exists (fn d => #kept d andalso #finished d) declarations
         andalso List.exists (fn d => not (#finished d)) declarations = failed)
      val dir = Path.concat (store, family)
      val _ = List.app (fn (_, hash) => assert "the stored chain uses content-addressed blobs"
                 (HolbuildHash.file_sha256 (Path.concat (dir, hash)) = hash)) files
      fun check_chain reference =
        Option.app (fn path => check_chain (#2 (valOf (List.find (fn (file, _) => file = path) files))))
          (PolyML.SaveState.showParent (Path.concat (dir, reference)))
      val _ = List.app (check_chain o #reference) contexts
      val {input_key = assembled_key, action_text, spec = assembled} =
        Checked.assemble inputs {source_hash = HolbuildHash.string_sha256 source,
                                 source_size = Int.toLarge (size source)}
      val _ = assert "recorded parts reconstruct the normal action text and spec"
        (assembled_key = #input_key passing_spec andalso action_text = #action_text passing_spec andalso assembled = passing)
      val {boundary, reference, ...} = valOf (Checked.select_context record
        {source = if failed then source else failed_source, first_changed = edit, deps_output_key = cone_key})
      val _ = assert "an edit below a checked context selects the unchanged prefix"
        (#boundary context = boundary andalso boundary <= edit andalso Storage.file_exists (Path.concat (dir, reference)))
      val _ = assert "changed cone excludes a context"
        (not (Option.isSome (Checked.select_context record
          {source = source, first_changed = edit, deps_output_key = "changed"})))
    in
      if failed then resume_script (valOf (List.find (fn state => #kind state = Checked.FailedStep) points)) family
      else
        let
          fun write generation text = ignore (Checked.write slot
            {generation = StringCvt.padLeft #"0" 24 generation, attempt = attempt, inputs = inputs, action = action,
             source = text, context_paths = [], evidence = [], handles = [], deps_output_key = cone_key})
          fun current () = valOf (Checked.with_record slot #source_hash)
          val _ = write "1" failed_source
          val _ = assert "an older generation cannot replace the current one" (current () = source_hash)
          val _ = write "999999999999999999999999" failed_source
          val _ = assert "a newer generation replaces the current one"
            (current () = HolbuildHash.string_sha256 failed_source)
          val _ = assert "replacement and eviction respect the prior family's lease"
            (not (Option.isSome (Storage.evict_store_family dir)) andalso
             Storage.file_exists (Path.concat (dir, reference)))
        in () end
    end)));
