# Keep-going and failing proofs

**Question.** Does any existing holbuild mode finish a theory whose proof
fails, with the failing theorem stored under an oracle?

**Answer: no.** A failing theorem proof raises out of the prover and stops
that theory. "Keep-going" is build-plan scheduling for independent targets;
it does not convert a failed theorem into an oracle theorem. The only
`mk_oracle_thm` use in `sml/` is the temporary stub for pipelined/deferred
proofs, which must be resolved before the theory is published.

## Evidence

- **Build options.** `bin/holbuild build --help` (text in `sml/cli/help.sml`)
  lists `--fail-fast` and no `--keep-going` or `--cheat-failures`
  (`sml/cli/help.sml:114`). The option parser in
  `sml/cli/build_options.sml:58-127` has no such switches either; unknown
  `--` arguments raise `unknown build option` (`build_options.sml:124-125`).
- **Keep-going is target scheduling only.** `README.md:389-394`: "Keep-going
  applies within a resolved build plan. Setup or dependency-planning errors
  still stop the command." It lets independent actions finish; it does not
  say a failed theory is saved.
- **Proof failure re-raises.** `prove_outer_theorem`
  (`sml/proof_runtime.sml:3075-3086`) calls `atomic_prove` or
  `proof_ir_prove` and returns the theorem on success. `atomic_prove`
  reports the failure and re-raises (`proof_runtime.sml:2541-2544`);
  `proof_ir_prove` also re-raises (`proof_runtime.sml:2599-2600`).
  `proof_ir_prover` catches only to reset state and re-raises
  (`proof_runtime.sml:3095-3101`). Nothing on this path builds a theorem
  under an oracle.
- **Sole `mk_oracle_thm` use is a deferred stub.**
  `grep -rn 'mk_oracle_thm' sml` finds only
  `sml/deferred_proofs_runtime.sml:55`, which makes a stub with oracle
  `holbuild_deferred_<k>` (`deferred_proofs_runtime.sml:25,50-55`) so a
  pipelined script can export before proofs run. `prove_all` retries a failed
  deferred proof alone; if it still fails, the error is raised
  (`deferred_proofs_runtime.sml:533-546,580-593`), and `README.md:1554-1558`
  says the theory then builds again with its proofs in place. The outline is
  not committed as a finished theory.
- **`cheat` is an explicit tactic, not failure handling.** The `check`
  help names an oracle "other than DISK_THM (cheat, for instance)"
  (`sml/cli/help.sml:212`) and `README.md:744-745` shows
  `MyTheory.my_theorem: cheat`. That oracle comes from a proof script
  explicitly applying `cheat`, not from a build mode that catches a failed
  proof.

## What this means for Task 7

No existing mode does this, so Task 7 **must add `--cheat-failures`**. It
should make a failing theorem store its goal as a theorem under an oracle
and let the theory carry on, while never citing that theorem as passing or
published; `hol_build {cheat_failures:true}` would pass that flag to the
build.
