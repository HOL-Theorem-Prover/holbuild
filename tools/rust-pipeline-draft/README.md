# Theory pipeline source drafts

These files contain the in-progress local theory-pipeline port. The parent
commit builds the normal theory path. The drafts have had source review only.

From a new worktree at the parent commit, apply the Python scripts in this
order. Each script reads its adjacent Rust files and writes into the current
worktree.

1. `parent-hash.py` adds the generated-theory digest and parent table parser.
2. `pipeline-theory.py` adds deferred proof rendering and outline publication.
3. `pipeline-scheduler.py` adds speculative scheduling and export validation.
4. `diagnostic-notes.py` installs the lexical opener scanner shared with the
   proof deferral scanner.

The host load-ahead manifest predictor in `ahead_prediction.rs` is standalone.
It still needs the controller and scheduling integration for
`sml/ahead_load_runtime.sml`. The primary reference is
`sml/exec/build_exec_scheduling.sml` (prepare, dispatch and arrival) and
`sml/exec/build_exec_local_build.sml` (stand-ins and prediction).

The checkpoint work also takes the parent table and diagnostic scanner. Use the
respective sources from that branch when merging those modules.
