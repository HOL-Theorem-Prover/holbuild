val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Checked = HolbuildBuildExecSharedCheckpoints.Checked;
structure Storage = HolbuildBuildExecCheckpointStorage;
structure WorkerCache = HolbuildCacheMaintenance;
structure Inputs = HolbuildBuildExecWorkerInputs;
structure Base = HolbuildBuildExecBase;
structure Actions = HolbuildBuildExecTheoryActions;
structure ProofSetup = HolbuildBuildExecProofSetup;
structure LocalBuild = HolbuildBuildExecLocalBuild;
structure Path = OS.Path;

fun env name = valOf (OS.Process.getEnv name);
fun assert msg test = if test then () else raise Fail msg;
val dir = env "CHECKED_TEST_DIR";
val cache = env "HOLBUILD_CACHE";
val store = Storage.share_store cache;
val index_store = Storage.checked_index_store store;
fun read path = HolbuildFileUtil.read_text (Path.concat (dir, path));
fun blob hash = read ("remote/cas/" ^ hash);
val failed = env "CHECKED_VERDICT" = "failed";
val expected = blob (env (if failed then "CHECKED_SPEC_FAILURE" else "CHECKED_SPEC_PASS"));
val passing = blob (env "CHECKED_SPEC_PASS");
val spec = Inputs.parse_action_spec blob expected;
val passing_spec = Inputs.parse_action_spec blob passing;
val header_end = size (hd (HolbuildKVCodec.lines passing)) + 1;
val output_spec = Inputs.parse_action_spec blob
  (String.substring (passing, 0, header_end) ^ "output extra kept-extra.txt\n" ^
   String.extract (passing, header_end, NONE));
val source = read "project/src/AScript.sml";
val failed_source = read "failed.sml";
val holdir = env "CHECKED_HOLDIR";
val tc = {holdir = holdir, maxheap = NONE, kernel_variant = HolbuildToolchain.StandardKernel};
val base_state = HolbuildToolchain.base_state tc;
val _ = HolbuildDependencies.configure_analyser_for_holdir holdir;
fun declaration_ends text =
  let val path = Path.concat (dir, "checked-declarations.sml")
      val _ = Base.write_text path text
  in map #2 (#spans (#declarations (HolbuildTheorySpans.scan_with_proof_ir_plans true path text))) end;
val original = if failed then failed_source else source;
val edit = size (read "first.sml");
val identity = {package = #package spec, relative_path = #path (#source spec)};
val deps_key = env "CHECKED_DEPS_KEY";
val action = Inputs.spec_theory_action "" spec {deps_key = deps_key, loads = []};
val parent = ("hol", env "CHECKED_PARENT");
val timeouts = ProofSetup.proof_timeouts (Inputs.spec_policy spec);
val unbounded = {normal = NONE, heavy = NONE};
val empty_evidence_path = Path.concat (dir, "empty-declarations");
val _ = Base.write_text empty_evidence_path "complete\n";
val empty_evidence = Checked.read_evidence empty_evidence_path;

val _ =
  if env "CHECKED_VERDICT" <> "parent-check" then ()
  else
    let
      val child = Inputs.parse_action_spec blob (blob (env "CHECKED_DEPENDENT_SPEC"))
      val identity = {package = #package child, relative_path = #path (#source child)}
      val parents = valOf (Checked.with_slot cache (SOME "parent-check") identity (fn slot =>
        Checked.with_record slot (fn record => #parents (hd (#points record)))))
      val hash = #2 (valOf (List.find (fn (name, _) => name = "P") parents))
      val wrong_hash = (if String.isPrefix "0" hash then "1" else "0") ^ String.extract (hash, 1, NONE)
      val remote = HolbuildRemoteCache.remote (env "CHECKED_REMOTE")
      val deps = Inputs.theory_spec_deps child
    in
      assert "the recorded parent hash matches the accepted output" (Inputs.remote_parent_hashes_match remote deps parents);
      assert "a different captured hash cannot validate against that output"
        (not (Inputs.remote_parent_hashes_match remote deps [("P", wrong_hash)]));
      OS.Process.exit OS.Process.success
    end;

fun check_installed_state_publication () =
  let
    val fixture = Path.concat (dir, "installed-state-publication")
    val installed = Path.concat (fixture, "hol/bin/root.state")
    val root = OS.FileSys.fullPath (List.last (Actions.saved_chain [] base_state))
    val _ = Base.ensure_parent installed
    val linked = Path.concat (Path.dir installed, "linked.state")
    val _ = Posix.FileSys.symlink {old = root, new = linked}
    val _ = assert "the installed parent root comes from HOLDIR through a state symlink"
      (Storage.state_toolchain linked = OS.FileSys.fullPath (Path.concat (fixture, "hol")))
    val _ = Base.copy_binary root installed
    val store = Path.concat (fixture, "checkpoint-store")
    val sha = HolbuildHash.file_sha256 installed
    val family = "probe-publisher"
    val target = Actions.store_path store family sha
    val publish = Actions.checkpoint_publisher store family installed
    val future = Time.+ (Time.now (), Time.fromSeconds 60)
    fun rejects publish path =
      (ignore (publish [path]); false)
      handle Base.Error msg => String.isPrefix "invalid installed checkpoint copy:" msg
    fun check_carried () =
      let
        val previous = "probe-damaged-copy"
        val next = "probe-inherited-copy"
        val cached = Actions.store_path store previous sha
        val publish = Actions.checkpoint_publisher store next base_state
        val stamp = valOf (Storage.state_ident root)
        fun rejects_inherited () =
          (ignore (publish [cached]); false) handle Storage.UnusableState _ => true
      in
        Storage.with_store_family_lease store previous (fn () =>
          Storage.with_store_family_lease store next (fn () =>
            (Base.ensure_parent cached;
             Base.write_text cached "wrong inherited checkpoint contents";
             Storage.bind_toolchain_state cached root stamp;
             assert "a carried installed state is verified even with a matching installed-file stamp"
               (rejects_inherited () andalso not (Storage.file_exists (Actions.store_path store next sha))))))
      end
  in
    check_carried ();
    Storage.with_store_family_lease store family (fn () =>
      let
        val _ = Base.ensure_parent target
        val _ = Base.write_text target "wrong checkpoint contents"
        val _ = assert "publication rejects an existing installed state with the wrong digest"
          (rejects publish installed andalso Base.read_text target = "wrong checkpoint contents")
        val _ = OS.FileSys.remove target
        val _ =
          let
            val regular = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr]
            fun create tmp =
              (Base.write_text tmp "replacement";
               Base.write_text target "already retained";
               Posix.FileSys.chmod (target, Posix.FileSys.S.flags []))
            val refused =
              (ignore (Actions.write_checked_state store family sha create);
               OS.FileSys.access (target, [OS.FileSys.A_READ]))
              handle Base.Error msg => String.isPrefix "checked state is not a readable regular file:" msg
            val _ = Posix.FileSys.chmod (target, regular)
          in
            assert "checked publication cannot replace an unreadable state"
              (refused andalso Base.read_text target = "already retained");
            OS.FileSys.remove target
          end
        val _ = OS.FileSys.setTime (installed, SOME future)
        val [stored] = publish [installed]
        val _ = assert "a racy installed state is copied without a verified identity"
          (HolbuildHash.file_sha256 stored = sha andalso not (Storage.file_exists (stored ^ ".toolchain")))
        val ident = valOf (Storage.state_ident installed)
        val _ = Storage.bind_toolchain_state stored installed ident
      in
        assert "a racy installed-state binding cannot authorize direct loading"
          (not (Storage.matches_toolchain_binding (Time.toNanoseconds (Time.now ())) stored installed ident))
      end)
  end;

val _ = if failed then check_installed_state_publication () else ();

fun with_context_identity ({input_key, package, logical, relative_path, source_file, script_dir,
                           inputs, loads, outputs, extra_outputs, ...} : Base.theory_action)
                         deps_key inputs_key source_name : Base.theory_action =
  {input_key = input_key, deps_key = deps_key, inputs_key = inputs_key, package = package, logical = logical,
   relative_path = relative_path, source_file = source_file, source_name = source_name, script_dir = script_dir,
   inputs = inputs, loads = loads, outputs = outputs, extra_outputs = extra_outputs};

fun select_edit_context slot ({source_hash, contexts, ...} : Checked.record)
                        {action, source, first_changed, deps_output_key, heap_key, declaration_ends, requested_timeouts} =
  let
    fun selected ({id, ...} : Checked.edit_state) = List.find (fn (state : Checked.state) => #id state = id) contexts
  in
    Checked.with_edit_resume slot source_hash
      {action = action, source = source, first_changed = first_changed, deps_output_key = deps_output_key,
       heap_key = heap_key, declaration_ends = declaration_ends, requested_timeouts = requested_timeouts,
       theorem_checkpoints = [], parents_match = fn _ => true}
      {resume = Option.map SOME o selected, replay = fn () => NONE}
  end;

fun resume_point slot inputs (state : Checked.state) saved_timeouts (hole : Checked.state) family heap_key previous_declarations =
  let
    val replay = Path.concat (dir, "replay")
    val policy = Inputs.spec_policy passing_spec
    val passing_action = Inputs.spec_theory_action replay passing_spec {deps_key = deps_key, loads = []}
    val checkpoint_root = Path.concat (replay, "checkpoints")
    fun chain family (point : Checked.state) =
      let val blobs = OS.FileSys.fullPath (Path.concat (store, family))
          val generation = Path.concat (blobs, #reference point ^ ".gen")
          fun path line = Option.map (fn sha => Path.concat (blobs, sha)) (HolbuildKVCodec.strip_prefix "state " line)
      in List.mapPartial path (HolbuildKVCodec.lines (Base.read_text generation)) end
    val saved_chain = chain family state
    fun resume family (saved : Checked.state) start chain =
      let
        val reference = #reference saved
        val generation = Actions.probe_generation_path store family reference
        val {source_name_key, continuation_ok, states, ...} = Actions.probe_generation store family reference
        val deps_heap = Option.map (Actions.store_path store family) (Actions.probe_deps_heap generation states)
      in {start = start, chain = chain, deps_heap = deps_heap, timeouts = saved_timeouts,
          source_name_key = source_name_key, continuation_ok = valOf continuation_ok} end
    val point = resume family state (#start state) saved_chain
    val _ =
      let
        val reference = #reference state ^ ".legacy"
        val original = Actions.probe_generation_path store family (#reference state)
        val legacy = Actions.probe_generation_path store family reference
        val copy = legacy ^ ".save"
        val heap = valOf (#deps_heap point)
        val staged = Path.concat (Path.dir legacy, "old-staging/deps_loaded.save")
        val child = #1 (valOf (List.find (fn (_, parent) => parent = heap)
          (ListPair.zip (saved_chain, tl saved_chain))))
        val _ = Base.copy_binary child copy
        val _ = PolyML.SaveState.renameParent {child = copy, newParent = staged}
        val sha = HolbuildHash.file_sha256 copy
        val _ = OS.FileSys.rename {old = copy, new = Actions.store_path store family sha}
        fun replace line = if line = "state " ^ Path.file child then "state " ^ sha else line
        val original_text = Base.read_text original
        val legacy_text = HolbuildKVCodec.render (map replace (HolbuildKVCodec.lines original_text))
        val _ = Base.write_text legacy legacy_text
        val _ = Base.ensure_parent (#source_file passing_action)
        val _ = Base.write_text (#source_file passing_action) source
        val {theorem_checkpoints, ...} = LocalBuild.action_checkpoints tc policy checkpoint_root passing_action source
        val digest = HolbuildHash.string_sha256 failed_source
        val deps_output_key = #deps_output_key state
        fun select legacy_slot =
          Checked.with_edit_resume legacy_slot digest
            {action = passing_action, source = source, first_changed = #start state,
             deps_output_key = deps_output_key, heap_key = heap_key,
             declaration_ends = declaration_ends source, requested_timeouts = saved_timeouts,
             theorem_checkpoints = theorem_checkpoints, parents_match = fn parents => parents = [parent]}
            {resume = SOME o SOME o #resume, replay = fn () => NONE}
        fun check_unreadable_header legacy_slot =
          let
            val state = Actions.store_path store family sha
            val intact = state ^ ".intact"
            fun restore_state () = OS.FileSys.rename {old = intact, new = state}
            val _ = OS.FileSys.rename {old = state, new = intact}
          in
            ((Base.write_text state "truncated checkpoint";
              assert "a legacy point with an unreadable state header cannot be selected"
                (case select legacy_slot of SOME (Actions.CheckedFailedPoint _) => false | _ => true))
             before restore_state ()) handle e => (restore_state (); raise e)
          end
        fun check_legacy legacy_slot =
          case select legacy_slot of
              SOME (Actions.CheckedFailedPoint {deps_heap, ...}) =>
                (assert "selecting a legacy failure preserves the heap before the proof can replace its header"
                   (Option.map OS.FileSys.fullPath deps_heap = SOME (OS.FileSys.fullPath heap));
                 check_unreadable_header legacy_slot)
            | _ => raise Fail "the legacy failed point was not selected"
        val _ = Checked.with_slot cache (SOME "legacy-failure") identity (fn legacy_slot =>
          let
            val points = Checked.read_points store family {action = passing_action, deps_output_key = deps_output_key,
              handles = [], continuations = [(#start state, reference)]}
            val _ = assert "the legacy generation is indexed" (isSome (Checked.write legacy_slot
              {generation = Actions.run_stamp (Time.now ()), carry_previous = false, edit_base = NONE,
               attempt = "legacy-failure", inputs = SOME inputs, action = passing_action, base_state = base_state,
               context_use = Checked.CheckedOnly, source = failed_source, source_hash = digest, context_paths = [],
               resumed = NONE, resume_before = 0, prefix_complete = false, declaration_ends = declaration_ends failed_source,
               theorem_checkpoints = theorem_checkpoints, evidence = empty_evidence, points = points,
               deps_output_key = deps_output_key, heap_key = heap_key, timeouts = saved_timeouts, preload_family = NONE}))
          in check_legacy legacy_slot end)
        val carried = family ^ "-legacy-copy"
        val publish = Actions.checkpoint_publisher store carried base_state
      in
        Storage.with_store_family_lease store carried (fn () =>
          let
            val states = Actions.carry_probe_generation store family carried publish reference
            val generation = Actions.probe_generation_path store carried reference
            val pairs = ListPair.zipEq (saved_chain, states)
          in
            assert "carrying a legacy failed point preserves the dependency heap from its recorded parent"
              (Actions.probe_deps_heap generation states =
                 Option.map #2 (List.find (fn (path, _) => path = heap) pairs))
          end)
      end
    val deps_output_key = #deps_output_key state
    val children = ref 0
    fun run policy (action : Base.theory_action) text (point : Actions.failed_point_resume) observe =
      let
        val _ = children := 0
        val _ = Base.ensure_parent (#source_file action)
        val _ = Base.write_text (#source_file action) text
        val {boundaries, theorem_checkpoints, declaration_checkpoints, termination_diagnostics, declarations, ...} =
          LocalBuild.action_checkpoints tc policy checkpoint_root action text
        val _ = Actions.run_theory_action (fn () => ()) (fn () => ())
          (fn _ => children := !children + 1) observe NONE NONE NONE false policy
          tc replay (Storage.stage_root_at replay (#input_key action)) replay checkpoint_root (HolbuildBuildExecTheoryCache.toolchain_base_context tc)
          (SOME (Actions.CheckedFailedPoint point)) action
          {original_source = text, script_source = text, completion_checkout = NONE,
           call_sources = [], commit_sources = ignore}
          boundaries theorem_checkpoints declaration_checkpoints termination_diagnostics declarations
      in
        #boundary (valOf (List.find (fn c => #theorem_start c = #start point) theorem_checkpoints))
      end
    val strict_spec = Inputs.parse_action_spec blob (blob (env "CHECKED_SPEC_STRICT"))
    val strict_policy = Inputs.spec_policy strict_spec
    val heavy_spec = Inputs.parse_action_spec blob (blob (env "CHECKED_SPEC_HEAVY"))
    val heavy_policy = Inputs.spec_policy heavy_spec
    fun check_from_source label expected_children policy action text point =
      let
        val checked = ref false
        val _ = run policy action text point (SOME (fn {publishable, resume_before, ...} =>
          if publishable then checked := resume_before = 0 else ()))
      in
        assert label (!checked);
        assert (label ^ ": launched " ^ Int.toString (!children) ^ " children") (!children = expected_children)
      end
    val _ = check_from_source "a stricter request checks the prefix instead of loading the looser point" 1
      strict_policy passing_action source point
    val _ = check_from_source "a tighter heavy timeout alone requires replaying the source" 1
      heavy_policy passing_action source point
    val _ = check_from_source "a different source name requires replaying the source" 1
      policy (with_context_identity passing_action deps_key (#inputs_key passing_action) "moved.sml") source point
    fun replace text from to =
      let val pos = valOf (HolbuildBuildExecTheoryCache.find_substring from text)
      in String.substring (text, 0, pos) ^ to ^ String.extract (text, pos + size from, NONE) end
    val changed_statement = replace source "Theorem tail_thm:\n  T\n" "Theorem tail_thm:\n  F\n"
    val checked_changed_statement = ref false
    val _ =
      (ignore (run policy passing_action changed_statement point (SOME (fn {resume_before, ...} =>
         checked_changed_statement := resume_before = 0)));
       raise Fail "the changed theorem passed using the old goal")
      handle Base.Error _ =>
        assert "the changed theorem was checked from source" (!checked_changed_statement)
    val _ = check_from_source "a changed declaration above the point requires replaying the source" 1
      policy passing_action (replace source "val tail_value = 1;" "val tail_value = 2;") point
    val _ = check_from_source "an unusable point retries from source" 2 policy passing_action source
      (resume family state (#start state) (chain family hole))
    val _ = check_from_source "a point whose state vanished retries from source" 2 policy passing_action source
      (resume family state (#start state) [Path.concat (replay, "missing-point.save")])
    val _ =
      let
        val text = source ^ "\nval _ = TextIO.closeOut (TextIO.openOut \"kept-extra.txt\");\n"
        val action = Inputs.spec_theory_action replay output_spec {deps_key = deps_key, loads = []}
      in check_from_source "a declared output requires replaying the source" 1 policy action text point end
    val still_failing = failed_source ^ "\nval after_failure = ();\n"
    val edited_hash = HolbuildHash.string_sha256 still_failing
    val {spec = edited_spec_text, ...} = Checked.assemble inputs
      {source_hash = edited_hash, source_size = Int.toLarge (size still_failing)}
    fun edited_blob hash = if hash = edited_hash then still_failing else blob hash
    val edited_spec = Inputs.parse_action_spec edited_blob edited_spec_text
    val edited_action = Inputs.spec_theory_action replay edited_spec {deps_key = deps_key, loads = []}
    val edit_dir = Path.concat (store, Actions.probe_family deps_key edited_hash)
    val original_ancestor = valOf (PolyML.SaveState.showParent (List.nth (saved_chain, 1)))
    val resumed_failure = ref false
    fun fail_again (point : Actions.failed_point_resume) =
      (resumed_failure := false;
       ignore (run policy edited_action still_failing point (SOME (fn {resume_before, resumed, ...} =>
         resumed_failure := (resume_before = #start point andalso
           Option.map Actions.resume_chain resumed = SOME (#chain point)))));
       raise Fail "the resumed proof should fail again")
      handle Base.Error msg =>
        assert ("resuming must preserve the proof failure: " ^ msg)
          (String.isSubstring "tail failure" msg)
    val _ =
      if String.isPrefix (dir ^ "/") original_ancestor andalso Storage.file_exists original_ancestor then
        let
          val moved = original_ancestor ^ ".away"
          val {start, chain, deps_heap, timeouts, source_name_key, continuation_ok} = point
          fun retained path = if path = original_ancestor then moved else path
          val relocated = {start = start, chain = map retained chain, deps_heap = Option.map retained deps_heap,
                           timeouts = timeouts, source_name_key = source_name_key, continuation_ok = continuation_ok}
          fun restore () = OS.FileSys.rename {old = moved, new = original_ancestor}
        in
          OS.FileSys.rename {old = original_ancestor, new = moved};
          (fail_again relocated before restore ()) handle e => (restore (); raise e)
        end
      else fail_again point
    val _ = assert "the second failure came from the immutable state" (!resumed_failure)
    val _ = assert "a new failed point is stored from the restored ancestry"
      (List.exists (String.isSuffix ".gen") (Storage.children edit_dir))
    val ends = declaration_ends source
    val {theorem_checkpoints, ...} = LocalBuild.action_checkpoints tc policy checkpoint_root passing_action source
    fun observe {publishable, context_paths, resumed, declaration_path, handles, continuations,
                 resume_before, prefix_complete, source_hash, saves_before_contexts = _, fresh_preload = _} =
      let val _ = assert "the completed continuation can update the index" publishable
          val points = Checked.read_points store (Actions.probe_family deps_key source_hash)
             {action = passing_action, deps_output_key = deps_output_key, handles = handles, continuations = continuations}
      in ignore (Checked.write slot
        {generation = Actions.run_stamp (Time.now ()), carry_previous = true, edit_base = NONE,
         attempt = "resumed", inputs = SOME inputs, action = passing_action,
         base_state = base_state, context_use = Checked.CheckedOnly,
         source = source, source_hash = source_hash, context_paths = context_paths, resumed = resumed, evidence = Checked.read_evidence declaration_path,
         points = points, deps_output_key = deps_output_key, heap_key = heap_key, resume_before = resume_before,
         prefix_complete = prefix_complete,
         declaration_ends = ends, theorem_checkpoints = theorem_checkpoints, timeouts = timeouts,
         preload_family = NONE})
      end
    val boundary = run policy passing_action source point (SOME observe)
    val (pass_family, kept) = valOf (Checked.with_record slot (fn record =>
      (#family record, valOf (List.find (fn saved => #reference saved = #reference state) (#points record)))))
    val kept_chain = chain pass_family kept
    val generation = Path.concat (Path.concat (store, pass_family), #reference kept ^ ".gen")
    val _ = assert "the passing index counts the carried generation and chain"
      (Checked.with_retained_paths slot (fn paths =>
        List.all (fn path => List.exists (fn retained => retained = path) paths) (generation :: kept_chain)) = SOME true)
    val carried = resume pass_family kept (#start kept) kept_chain
    val _ = assert "a carried failure identifies the corresponding heap in its own chain"
      (case (#deps_heap point, #deps_heap carried) of
           (SOME original, SOME carried) => List.exists (fn pair => pair = (original, carried))
             (ListPair.zipEq (saved_chain, kept_chain))
         | _ => false)
    val _ = fail_again carried
    val _ = assert "the next failure resumed from the point kept by the passing check" (!resumed_failure)
  in
    assert "the worker indexes a context after finishing an immutable failed point"
      (Checked.with_record slot (fn record =>
        #attempt record = "resumed" andalso not (#prefix_complete record) andalso
        (case select_edit_context slot record
                {action = passing_action, source = source, first_changed = boundary, deps_output_key = deps_output_key,
                 heap_key = heap_key, declaration_ends = ends, requested_timeouts = timeouts} of
             SOME context => #boundary context = boundary andalso #parents context = [parent]
           | NONE => false)) = SOME true);
    assert "a resume keeps the timings and kept flags for earlier declarations"
      (Checked.with_record slot (fn record =>
         List.filter (fn d => #boundary d <= #start state) (#declarations record)) =
         SOME (List.filter (fn d => #boundary d <= #start state andalso #finished d) previous_declarations))
  end;

val _ = assert "a separate checkout has no record"
  (Checked.with_slot cache (SOME "other") identity (fn slot => Checked.with_record slot #source_hash) = NONE);
val _ =
  if env "CHECKED_VERDICT" <> "check-only" then ()
  else
    (assert "marked check-only retains a context"
       (Checked.with_slot cache (SOME "check-only") identity (fn slot =>
          Checked.with_record slot (fn record => not (null (#contexts record)))) = SOME true);
     OS.Process.exit OS.Process.success);
val _ = Checked.with_slot cache (SOME "kept") identity (fn slot =>
  let
    val input_key = #input_key spec
    val source_hash = HolbuildHash.string_sha256 original
    val dependencies = Checked.edit_dependencies slot
  in
    assert "the worker recorded script dependency facts"
      (Option.map (List.exists (fn name => name = "boolTheory") o #holdep_mentions)
         (dependencies {input_key = input_key, source_hash = source_hash}) = SOME true);
    assert "a different action cannot reuse dependency facts"
      (dependencies {input_key = "wrong", source_hash = source_hash} = NONE);
    assert "a different source cannot reuse dependency facts"
      (dependencies {input_key = input_key, source_hash = "wrong"} = NONE)
  end);
val recorded_inputs = ref (NONE : Checked.inputs option);
val _ = Checked.with_slot cache (SOME "kept") identity (fn slot =>
  valOf (Checked.with_record slot (fn record =>
    let
      val {contexts, points, family, inputs = saved_inputs, input_key, source_hash, declarations, attempt, ...} = record
      val inputs = valOf saved_inputs
      val heap_key = valOf (#heap_key record)
      val _ = assert "worker recorded the checked action"
        (input_key = #input_key spec andalso source_hash = HolbuildHash.string_sha256 original)
      val _ = recorded_inputs := SOME inputs
      val context = hd contexts
      val cone_key = #deps_output_key context
      val parent_refs = contexts @ points
      val _ = assert "each kept state names its cone and actual HOL parents"
        (not (null points) andalso size cone_key = 64 andalso List.all
          (fn state => #deps_key state = deps_key andalso #deps_output_key state = cone_key andalso
                       #parents state = [parent]) parent_refs)
      val _ = assert "records include elapsed time for finished declarations and retained contexts"
        (length declarations >= 4 andalso List.exists (fn d => #kept d andalso #finished d andalso #elapsed_us d > 0) declarations
         andalso List.exists (fn d => not (#finished d)) declarations = failed)
      val dir = Path.concat (store, family)
      fun state_files folder (context : Checked.state) =
        List.mapPartial (fn (name, hash) =>
          if String.isSuffix ".ok" name then NONE else SOME (Path.concat (folder, hash))) (#files context)
      fun check_chain copied folder (context : Checked.state) =
        let
          val states = state_files (OS.FileSys.fullPath folder) context
          val installed = OS.FileSys.fullPath holdir ^ "/"
          fun check [] = raise Fail "a checked context has no states"
            | check [root] = assert "the saved chain reaches its root" (PolyML.SaveState.showParent root = NONE)
            | check (child :: (ancestors as parent :: _)) =
                let
                  val recorded = valOf (PolyML.SaveState.showParent child)
                  fun same_file () = OS.FileSys.compare (OS.FileSys.fileId recorded, OS.FileSys.fileId parent) = EQUAL
                in
                  assert "the header names a retained parent or a byte-identical installed state"
                    (recorded = parent orelse (copied andalso same_file ()) orelse
                     String.isPrefix installed (OS.FileSys.fullPath recorded) andalso
                     HolbuildHash.file_sha256 recorded = Path.file parent);
                  check ancestors
                end
        in
          List.app (fn (_, hash) => assert "the stored chain uses content-addressed blobs"
                      (HolbuildHash.file_sha256 (Path.concat (folder, hash)) = hash)) (#files context);
          assert "the head of the chain is the selected context" (Path.file (hd states) = #reference context);
          check states
        end
      val _ = List.app (check_chain failed dir) contexts
      val {input_key = assembled_key, action_text, spec = assembled} =
        Checked.assemble inputs {source_hash = HolbuildHash.string_sha256 source,
                                 source_size = Int.toLarge (size source)}
      val _ = assert "recorded parts reconstruct the normal action text and spec"
        (assembled_key = #input_key passing_spec andalso action_text = #action_text passing_spec andalso assembled = passing)
      val source_ends = declaration_ends source
      val failure_ends = declaration_ends failed_source
      val selected as {boundary, reference, ...} = valOf (select_edit_context slot record
        {action = action, source = if failed then source else failed_source, first_changed = edit, deps_output_key = cone_key,
         heap_key = heap_key, declaration_ends = if failed then source_ends else failure_ends, requested_timeouts = timeouts})
      val _ = assert "an edit below a checked context selects the unchanged prefix"
        (#boundary context = boundary andalso boundary <= edit andalso Storage.file_exists (Path.concat (dir, reference)))
      val output_action = Inputs.spec_theory_action "" output_spec {deps_key = deps_key, loads = []}
      val _ = assert "a declared output excludes a context at an unchanged prefix"
        (not (Option.isSome (select_edit_context slot record
          {action = output_action, source = if failed then source else failed_source, first_changed = edit,
           deps_output_key = cone_key, heap_key = heap_key, declaration_ends = if failed then source_ends else failure_ends,
           requested_timeouts = timeouts})))
      val _ = assert "changed cone excludes a context"
        (not (Option.isSome (select_edit_context slot record
          {action = action, source = source, first_changed = edit, deps_output_key = "changed",
           heap_key = heap_key, declaration_ends = source_ends, requested_timeouts = timeouts})))
      val _ = assert "a changed exact heap key excludes a context"
        (not (Option.isSome (select_edit_context slot record
          {action = action, source = source, first_changed = edit, deps_output_key = cone_key,
           heap_key = "different exact heap", declaration_ends = source_ends, requested_timeouts = timeouts})))
      val _ = List.app (fn changed => assert "changed dependency context or source identity excludes a context"
        (not (Option.isSome (select_edit_context slot record
          {action = changed, source = source, first_changed = edit, deps_output_key = cone_key,
           heap_key = heap_key, declaration_ends = source_ends, requested_timeouts = timeouts}))))
        [with_context_identity action "changed dependency context" (#inputs_key action) (#source_name action),
         with_context_identity action deps_key (SOME "changed extra inputs") (#source_name action),
         with_context_identity action deps_key (#inputs_key action) "changed.sml"]
    in
      if failed then
        let fun candidate (state : Checked.state) =
              case #kind state of Checked.FailedStep budget => SOME (state, budget) | _ => NONE
            val (state, budget) = hd (List.mapPartial candidate points)
            val hole = valOf (List.find (fn (state : Checked.state) => case #kind state of Checked.Hole => true | _ => false) points)
        in resume_point slot inputs state budget hole family heap_key declarations end
      else
        let
          val selection = {action = action, source = source, first_changed = edit,
                           deps_output_key = cone_key, heap_key = heap_key, declaration_ends = source_ends, requested_timeouts = timeouts}
          val unrelated = "a state from another checkout"
          val unrelated_path = Path.concat (dir, HolbuildHash.string_sha256 unrelated)
          fun file_bytes () = Checked.with_retained_paths slot WorkerCache.retained_bytes
          val retained = valOf (file_bytes ())
          val host_bytes = WorkerCache.checked_store_bytes cache
          val _ = Base.write_text unrelated_path unrelated
          val _ = assert "an unrelated blob in the same family only increases host bytes"
            (retained > 0 andalso file_bytes () = SOME retained andalso
             WorkerCache.checked_store_bytes cache = host_bytes + OS.FileSys.fileSize unrelated_path)
          val _ = OS.FileSys.remove unrelated_path
          val leaf = Path.concat (dir, reference)
          val moved = leaf ^ ".away"
          fun restore () = OS.FileSys.rename {old = moved, new = leaf}
          val _ = OS.FileSys.rename {old = leaf, new = moved}
          val _ =
            (assert "selection skips a context whose state blob is gone"
               (Option.map #reference (select_edit_context slot record selection) <> SOME reference)
             before restore ()) handle e => (restore (); raise e)
          fun write generation heap new_timeouts text ends = ignore (Checked.write slot
            {generation = StringCvt.padLeft #"0" 24 generation, carry_previous = true, edit_base = NONE,
             attempt = attempt, inputs = SOME inputs, action = action,
             base_state = base_state, context_use = Checked.CheckedOnly,
             source = text, source_hash = HolbuildHash.string_sha256 text, context_paths = [], resumed = NONE, resume_before = edit,
             prefix_complete = true, evidence = empty_evidence, declaration_ends = ends, theorem_checkpoints = [],
             points = [], deps_output_key = cone_key, heap_key = heap, timeouts = new_timeouts, preload_family = NONE})
          fun current () = valOf (Checked.with_record slot #source_hash)
          val _ = write "1" heap_key timeouts failed_source failure_ends
          val _ = assert "an older generation cannot replace the current one" (current () = source_hash)
          val last = foldl (fn (c : Checked.state, prev : Checked.state) =>
                            if #boundary c > #boundary prev then c else prev) context contexts
          val stop = #boundary last
          val extended = String.substring (source, 0, stop) ^ ";" ^ String.extract (source, stop, NONE)
          val extended_ends = declaration_ends extended
          val appended = String.substring (source, 0, stop) ^ "\n(* After the declaration. *)" ^
                         String.extract (source, stop, NONE)
          val appended_ends = declaration_ends appended
          val _ = assert "the extension changes the last declaration's end"
            (stop > boundary andalso not (List.exists (fn last => last = stop) extended_ends))
          val _ = assert "an edit at a valid declaration end can reuse its context"
            (Option.map #reference (select_edit_context slot record
              {action = action, source = appended, first_changed = stop, deps_output_key = cone_key, heap_key = heap_key,
               declaration_ends = appended_ends, requested_timeouts = timeouts}) = SOME (#reference last))
          val _ = assert "a matching prefix without a declaration end cannot be selected"
            (Option.map #reference (select_edit_context slot record
              {action = action, source = extended, first_changed = stop, deps_output_key = cone_key, heap_key = heap_key,
               declaration_ends = extended_ends, requested_timeouts = timeouts}) <> SOME (#reference last))
          val _ = write "879999999999999999999999" heap_key unbounded appended appended_ends
          val (appended_dir, appended_context) = valOf (Checked.with_record slot (fn new =>
            (Path.concat (store, #family new),
             valOf (List.find (fn state => #boundary state = stop andalso #prefix state = #prefix last) (#contexts new)))))
          val _ = check_chain false appended_dir appended_context
          val original_root = List.last (state_files dir last)
          val carried_root = List.last (state_files appended_dir appended_context)
          val _ = assert "retained bytes count an unchanged root shared across families once"
            (WorkerCache.retained_bytes [original_root, carried_root] = OS.FileSys.fileSize original_root)
          val index_dir = hd (Storage.store_families false index_store)
          val mode = Posix.FileSys.ST.mode (Posix.FileSys.stat index_dir)
          val _ = Posix.FileSys.chmod (index_dir, Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.ixusr])
          fun restore_mode () = Posix.FileSys.chmod (index_dir, mode)
          val _ =
            ((if OS.FileSys.access (index_dir, [OS.FileSys.A_WRITE]) then ()
              else assert "an index write in a read-only directory fails without superseding the last record"
                ((write "989999999999999999999999" heap_key unbounded extended extended_ends; false)
                 handle IO.Io {cause = OS.SysErr (_, SOME error), ...} =>
                   error = Posix.Error.acces andalso current () = HolbuildHash.string_sha256 appended))
             before restore_mode ()) handle e => (restore_mode (); raise e)
          val _ = write "899999999999999999999999" heap_key unbounded extended extended_ends
          val _ = assert "a matching prefix without a declaration end cannot be carried"
            (Checked.with_record slot (fn new => not (List.exists (fn state => #boundary state = stop) (#contexts new))) = SOME true)
          val _ = write "919999999999999999999999" heap_key unbounded failed_source failure_ends
          val _ = assert "a newer generation replaces the current one"
            (current () = HolbuildHash.string_sha256 failed_source)
          val (carried_dir, carried) = valOf (Checked.with_record slot (fn new =>
              (Path.concat (store, #family new), valOf (select_edit_context slot new
                {action = action, source = failed_source, first_changed = edit, deps_output_key = cone_key,
                 heap_key = heap_key, declaration_ends = failure_ends, requested_timeouts = timeouts}))))
          val _ = assert "the new index selects the unchanged context and keeps its theory parents"
            (#boundary carried = boundary andalso #prefix carried = #prefix selected andalso
             #parents carried = #parents selected)
          val _ = check_chain false carried_dir carried
          val _ = assert "retained bytes count repeated visits to a single-link file once"
            (WorkerCache.retained_bytes [empty_evidence_path, empty_evidence_path] = OS.FileSys.fileSize empty_evidence_path)
          fun rejects_stricter requested_timeouts =
            Checked.with_record slot (fn new =>
              isSome (select_edit_context slot new {action = action, source = failed_source, first_changed = edit,
                deps_output_key = cone_key, heap_key = heap_key, declaration_ends = failure_ends,
                requested_timeouts = requested_timeouts})) = SOME false
          val _ = assert "a carried context keeps both original timeout budgets"
            (rejects_stricter {normal = SOME 0.0001, heavy = #heavy timeouts} andalso
             rejects_stricter {normal = #normal timeouts, heavy = SOME 0.0001})
          val _ = write "999999999999999999999999" "different exact heap" unbounded failed_source failure_ends
          val _ = assert "a changed exact heap key cannot carry a context"
            (Checked.with_record slot (null o #contexts) = SOME true)
          val _ = assert "replacement and eviction respect the prior family's lease"
            (not (Option.isSome (Storage.evict_store_family false dir)) andalso
             Storage.file_exists (Path.concat (dir, reference)))
        in () end
    end)));

val _ =
  if failed then ()
  else
    let
      val index_dir = hd (Storage.store_families false index_store)
      val current = Path.concat (index_dir, "current")
      val newest = Base.read_text current
      val ordinary = Path.concat (store, "legacy-eviction-candidate")
      val _ = OS.FileSys.mkDir ordinary
      val _ = List.app (fn path => OS.FileSys.setTime (path, SOME Time.zeroTime)) [ordinary, index_dir]
      (* Older collectors remove aged immediate family directories without a fence. *)
      val _ = List.app (fn path =>
        if OS.FileSys.modTime path = Time.zeroTime then Base.remove_tree path else ()) (Storage.store_families false store)
      val _ = assert "legacy eviction removes the ordinary family and preserves the checked index"
        (not (Storage.path_exists ordinary) andalso Base.read_text current = newest)
      fun stale_writer () = Checked.with_slot cache (SOME "kept") identity (fn slot =>
        let
          val inputs = valOf (!recorded_inputs)
        in
          Checked.write slot
            {generation = "899999999999999999999999", carry_previous = true, edit_base = NONE,
             attempt = "old", inputs = SOME inputs, action = action,
             base_state = base_state, context_use = Checked.CheckedOnly,
             source = source, source_hash = HolbuildHash.string_sha256 source, context_paths = [], resumed = NONE, resume_before = 0,
             prefix_complete = true, evidence = empty_evidence, declaration_ends = [], theorem_checkpoints = [],
             points = [], deps_output_key = "unused", heap_key = "unused", timeouts = timeouts, preload_family = NONE}
        end)
      val _ = stale_writer ()
      val _ = assert "an older writer cannot replace the checked index after legacy eviction"
        (Base.read_text current = newest)
      val _ = assert "the current collector evicts the aged index" (WorkerCache.collect_checkpoint_store cache 7 = 1)
      val fence_bytes = OS.FileSys.fileSize (index_dir ^ ".generation")
      val family_bytes = WorkerCache.retained_bytes (List.filter Storage.is_probe_family (Storage.store_families false store))
      val _ = assert "the host counts the generation fence after index eviction"
        (fence_bytes = 24 andalso WorkerCache.checked_store_bytes cache >= family_bytes + fence_bytes)
    in
      stale_writer ();
      assert "an older writer cannot recreate the evicted index family" (not (Storage.path_exists index_dir))
    end;
