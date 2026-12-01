structure HolbuildCommands =
struct

exception Error of string

(* EX_TEMPFAIL, the exit status of a --remote-only build that stopped where
   a local build would go on (HolbuildHolSharedCache.local_build_needed).
   Poly/ML's OS.Process.status is the exit code, but opaque. *)
val local_build_needed_status : OS.Process.status = RunCall.unsafeCast (75 : int)

(* An interrupted build exits with status 1, whatever else stopped it, so
   that nobody builds locally what its user stopped.  Set before anything
   else the interrupt does, since build threads may still fail after it. *)
val interrupted = ref false

fun err_with_debug_artifacts msg artifacts =
  (HolbuildCommandSummary.exit_code :=
     (if !HolbuildHolSharedCache.local_build_needed andalso not (!interrupted) then 75 else 1);
   if HolbuildStatus.json_mode () then HolbuildStatus.error_with_debug_artifacts msg artifacts
   else HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n");
   OS.Process.exit (if !HolbuildHolSharedCache.local_build_needed andalso not (!interrupted)
                    then local_build_needed_status
                    else OS.Process.failure))

fun err msg = err_with_debug_artifacts msg HolbuildStatus.no_debug_artifacts

fun warn msg = HolbuildStatus.message_stderr ("holbuild: warning: " ^ msg ^ "\n")

fun global_help () = print
  "holbuild: experimental project-aware build frontend for HOL4\n\n\
  \Usage:\n\
  \  holbuild [GLOBAL OPTIONS] [build] [TARGET ...]\n\
  \  holbuild [GLOBAL OPTIONS] COMMAND [ARGS]\n\
  \  holbuild --version\n\n\
  \Primary command:\n\
  \  [build] [TARGET ...]        Build project targets\n\n\
  \Project interaction:\n\
  \  repl [--from THEORY] [ARG ...]  Start HOL REPL with project context\n\
  \  run [--from THEORY] [ARG ...]   Run HOL with project context\n\
  \  context [--trknl]          Show resolved project context\n\n\
  \Inspection and advanced commands:\n\
  \  execution-plan T:[KIND:]NAME Inspect proof-step execution plan\n\
  \  check SELECTOR ...          Check for cheats, oracles, axioms and hypotheses\n\
  \  buildhol                    Build/reuse declared HOL and print its path\n\
  \  heap NAME                   Build a configured heap\n\
  \  executable NAME             Build a configured executable heap\n\
  \  clean THEORY...             Remove local build outputs\n\
  \  export -o FILE [TARGET ...]  Export cached build outputs\n\
  \  action-spec [TARGET ...]   Export uncached theories for remote execution\n\
  \  exec-action SPEC-SHA256    Run one exported theory action as a remote worker\n\
  \  run-action TARGET ...      Run a script in theories' contexts on remote workers\n\
  \  import FILE                  Import cached build outputs\n\
  \  gc                          Remove stale project/cache state\n\n\
  \Global options:\n\
  \  --source-dir PATH\n\
  \  --cache-dir PATH\n\
  \  --offline                  No managed network access (or HOLBUILD_OFFLINE=1)\n\
  \  --remote-cache URL\n\
  \  --json\n\
  \  --quiet, --verbose, --verbosity LEVEL\n\
  \  -j N, -jN, --jobs N\n\
  \  --max-heap MB\n\
  \  --prefetch-concurrency N     Remote cache checks/prefetches at once\n\
  \                               (default: 50 or 2 * jobs, whichever is larger)\n\
  \  --cooperate-dir DIR          Share a machine memory budget with other holbuild\n\
  \                               processes using DIR (or $HOLBUILD_COOPERATE_DIR)\n\
  \  --machine-max-mem MB         Budget to record in DIR/budget if it is missing\n\
  \                               (default without it: MemTotal less a reserve)\n\
  \  --child-charge MB            Reservation per child (default: --max-heap, at\n\
  \                               most 3072; --max-heap + 1024 without\n\
  \                               MemAvailable)\n\n\
  \With --cooperate-dir, each theory, generator or heap-export child reserves\n\
  \--child-charge, and starts only while all reservations in DIR plus its own fit\n\
  \the budget, and, while other children hold reservations, MemAvailable less the\n\
  \charges of children started in the last 30 s covers its charge plus a margin.\n\
  \The reserve is a quarter of MemTotal, at least 1 GiB and at most 30 GiB; the\n\
  \margin is the reserve, or what the budget leaves out of MemTotal if that is\n\
  \less (at least 1 GiB).\n\
  \Where cgroup v2 limits the memory of holbuild's group or of a group enclosing\n\
  \it, a child also starts only while the tightest of them has its charge left,\n\
  \reservations or none. Fingerprint checks and run reserve for their HOL session.\n\
  \This bounds admission; it does not enforce RSS. HOL toolchain builds and repl\n\
  \reserve nothing.\n\
  \To set or resize the budget, write DIR/budget (a byte count) while holding\n\
  \DIR/lock:\n\
  \  flock DIR/lock sh -c 'echo BYTES > DIR/budget.new && mv DIR/budget.new DIR/budget'\n\
  \To return to the default, remove it: flock DIR/lock rm DIR/budget\n\
  \Waiting for DIR/lock gives up after $HOLBUILD_COOPERATE_LOCK_TIMEOUT seconds\n\
  \(default 600; 0 for no limit).\n\n\
  \Use `holbuild COMMAND --help` for command-specific help.\n\
  \Full reference: man holbuild.\n"

fun build_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] [build] [OPTIONS] [TARGET ...]\n\n\
  \Build project targets. With no TARGET, build the project's default targets.\n\n\
  \Options:\n\
  \  --watch\n\
  \  --fail-fast  Stop after the first failure (default: finish independent work).\n\
  \  --check-only\n\
  \      Build the targets no other target depends on for their verdict alone:\n\
  \      no outputs are written or cached, and earlier ones stay as they were.\n\
  \  --dry-run\n\
  \  --force[=theory|project|full]\n\
  \      Bypass cached outputs; valid checkpoints, including failed prefixes, may resume.\n\
  \  --no-cache\n\
  \  --allow-cache-timeout-discrepancy\n\
  \  --no-stat-cache\n\
  \  --skip-checkpoints\n\
  \  --no-checkpoint-saves\n\
  \      Resume from checkpoints as usual, but save, remove and publish none, so\n\
  \      the project's checkpoints stay as they were. Excludes --repl-on-failure.\n\
  \  --checkpoint-seconds SECONDS (default: 2)\n\
  \      Save a theorem or definition context only once SECONDS, and ten times\n\
  \      the last such save's duration, have passed since that save; 0 saves\n\
  \      every one. Remote workers use the same value; no cache key depends on it.\n\
  \  --all-checkpoints\n\
  \      Build targets save checkpoints as they run; other root-package\n\
  \      theories save one only when a proof fails or times out. With this\n\
  \      flag every one saves them as it runs.\n\
  \  --skip-proof-steps\n\
  \  --proof-scope root|all (default: root)\n\
  \  --tactic-timeout SECONDS\n\
  \  --heavy-tactic-timeout SECONDS (default: twice the tactic timeout)\n\
  \      The timeout of steps calling metis_tac, METIS_TAC or BV_DECIDE_TAC;\n\
  \      0 leaves them untimed.\n\
  \  --trace-steps\n\
  \  --repl-on-failure\n\
  \  --retain-debug-artifacts\n\
  \  --emit-output-hashes\n\
  \  --warn-unreachable\n\
  \  --trknl\n\
  \  --tool-cache NAME\n\
  \      Give theory children HOLBUILD_TOOL_CACHE_DIR, a directory a tool keeps\n\
  \      files in from one build to the next: the cache root's tool-cache/NAME\n\
  \      here; on a remote worker, one the remote cache fills and saves per\n\
  \      theory dependencies.\n\
  \  --scratch-input FILE\n\
  \      Give theory children HOLBUILD_SCRATCH_INPUT, the path of FILE (on a\n\
  \      remote worker, a read-only copy), for data a tool reads that must not\n\
  \      change what the build produces. No key covers it: outputs and\n\
  \      checkpoints are cached as if it were absent, so they must not depend on it.\n\
  \      Given more than once, HOLBUILD_SCRATCH_INPUT holds the paths in order,\n\
  \      separated by \":\".\n\
  \  --remote-exec URL [--remote-only] [--priority N] [--speculative-loading[=N]]\n\
  \      [--detach | --attach BATCH-ID]\n\n\
  \With --remote-exec, theories the remote cache lacks and that aren't\n\
  \built here for their current inputs (except with --detach) are built\n\
  \by the coordinator's workers and restored from the remote cache. Needs\n\
  \--remote-cache. A closure that can't run remotely or an unreachable\n\
  \coordinator builds locally; --remote-only fails instead, with exit\n\
  \status 75. --detach submits the batch and exits; --attach follows a\n\
  \submitted batch and restores it. --speculative-loading starts loading a\n\
  \theory's ancestors on a worker before its parents are built, at most N\n\
  \theories of the batch at a time (1-64, default 16); it costs worker time\n\
  \when a parent fails. A batch names its checkout (the host and project\n\
  \root), whose theories' next builds the coordinator sends to the host\n\
  \that built them last; HOLBUILD_CHECKOUT_ROOT, when set, names another\n\
  \project root to follow, as a copy of a project does its original.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun context_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] context [--trknl]\n\n\
  \Show resolved project context. Use --trknl to select the tracing-kernel\n\
  \context. This command resolves metadata but does not build the toolchain.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun repl_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] repl [--from THEORY] [--remote-exec URL [--remote-only]]\n\
  \         [ARG ...]\n\n\
  \Start HOL REPL with project context. Extra arguments are passed to HOL,\n\
  \except two kinds, wherever they appear: holbuild's global options and\n\
  \-h/--help, which holbuild takes itself, and Poly/ML runtime options\n\
  \(--gcthreads, --maxheap, -H, ...), which holbuild's own runtime consumes;\n\
  \holbuild rejects those where it can detect them (Linux).\n\n\
  \Options:\n\
  \  --from THEORY  Start from THEORY's deps_loaded build checkpoint (its\n\
  \                 ancestors loaded) and load THEORY on top when it is built\n\
  \                 for its current sources; without a current checkpoint,\n\
  \                 from [run].heap or the HOL base state. Does not build THEORY.\n\
  \                 Without --from, given .sml scripts, THEORY is inferred:\n\
  \                 of the project theories the scripts depend on, the one\n\
  \                 with the most ancestors.\n\
  \  --remote-exec URL  Build [run].loads and any --from or inferred theory as\n\
  \                 `build --remote-exec` does, on the coordinator's workers,\n\
  \                 then start HOL locally. With --remote-only, fails instead\n\
  \                 of building locally.\n\n\
  \Targets are built without proof steps, as heap targets are: no step timeout\n\
  \applies, and theories built by `build --skip-proof-steps` are reused.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun run_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] run [--from THEORY] [--remote-exec URL [--remote-only]]\n\
  \         [ARG ...]\n\n\
  \Run HOL with project context. Extra arguments are passed to HOL,\n\
  \except two kinds, wherever they appear: holbuild's global options and\n\
  \-h/--help, which holbuild takes itself, and Poly/ML runtime options\n\
  \(--gcthreads, --maxheap, -H, ...), which holbuild's own runtime consumes;\n\
  \holbuild rejects those where it can detect them (Linux).\n\n\
  \Options:\n\
  \  --from THEORY  Start from THEORY's deps_loaded build checkpoint (its\n\
  \                 ancestors loaded) and load THEORY on top when it is built\n\
  \                 for its current sources; without a current checkpoint,\n\
  \                 from [run].heap or the HOL base state. Does not build THEORY.\n\
  \                 Without --from, given .sml scripts, THEORY is inferred:\n\
  \                 of the project theories the scripts depend on, the one\n\
  \                 with the most ancestors.\n\
  \  --remote-exec URL  Build [run].loads and any --from or inferred theory as\n\
  \                 `build --remote-exec` does, on the coordinator's workers,\n\
  \                 then start HOL locally. With --remote-only, fails instead\n\
  \                 of building locally.\n\n\
  \Targets are built without proof steps, as heap targets are: no step timeout\n\
  \applies, and theories built by `build --skip-proof-steps` are reused.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun execution_plan_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] execution-plan THEORY:NAME\n\
  \  holbuild [GLOBAL OPTIONS] execution-plan THEORY:theorem:NAME\n\
  \  holbuild [GLOBAL OPTIONS] execution-plan THEORY:termination:NAME\n\n\
  \Inspect a theorem or explicit termination proof's proof-step plan.\n\
  \Without a kind, a theorem takes precedence over a same-name termination proof.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun check_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] check THEORY[:THEOREM] [THEORY[:THEOREM] ...] [--remote-exec URL [--remote-only]]\n\
  \  holbuild [GLOBAL OPTIONS] check --fingerprint THEORY [THEORY ...] [--remote-exec URL [--remote-only]]\n\
  \  holbuild [GLOBAL OPTIONS] check --with-fingerprints THEORY[:THEOREM] [...] [--remote-exec URL [--remote-only]]\n\n\
  \Build THEORY if needed, load it in HOL and check the tags and hypotheses of its stored\n\
  \theorems, or of THEOREM alone. Prints one line per theorem that depends on an\n\
  \oracle other than DISK_THM (cheat, for instance), per theorem with\n\
  \undischarged hypotheses, per axiom declared in\n\
  \THEORY or its ancestors outside HOL itself, and per use of a kernel-bypass\n\
  \call (Thm.disk_thm, RunCall, ...) in the sources THEORY is built from outside\n\
  \HOL, and exits non-zero if there are any. Otherwise prints a clean line and\n\
  \exits zero. Each selector is checked in order in one HOL session; findings\n\
  \do not stop later checks. Invalid selectors or load errors abort the command.\n\n\
  \With --fingerprint, print instead one line per axiom, definition and theorem\n\
  \stored in the selected theories and their ancestors, HOL's included, sorted\n\
  \and deduplicated:\n\
  \  fingerprint<TAB>THEORY<TAB>KIND<TAB>NAME<TAB>FINGERPRINT<TAB>ORACLES\n\
  \KIND is axiom, definition or theorem; FINGERPRINT is the SHA-256 of the\n\
  \statement's term structure, the same for alpha-equivalent statements;\n\
  \ORACLES lists the oracles other than DISK_THM, comma-separated, or is -.\n\
  \A script computes the same fingerprint with HolbuildFingerprint.thm or\n\
  \HolbuildFingerprint.term.\n\n\
  \With --with-fingerprints, check the selectors and also print the fingerprint\n\
  \lines of their theories, in the same HOL session; the exit status is the\n\
  \check's.\n\n\
  \The build runs without proof steps or checkpoints, so it reuses theories\n\
  \built by build --skip-proof-steps and applies no step timeout. With\n\
  \--remote-exec URL [--remote-only], uncached theories are built on the\n\
  \coordinator's workers and restored from the remote cache.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun buildhol_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] buildhol [--trknl]\n\n\
  \Build/reuse the declared HOL tree and print its path. Use --trknl to select\n\
  \the tracing kernel. A configured remote cache restores toolchains and\n\
  \publishes successful local builds automatically. A global -j N is passed to\n\
  \HOL's bin/build when the toolchain is built here.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun heap_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] heap NAME [--remote-exec URL [--remote-only]]\n\n\
  \Build a configured heap.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun executable_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] executable NAME [--remote-exec URL [--remote-only]]\n\n\
  \Build a configured executable heap.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun clean_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] clean THEORY...\n\n\
  \Remove local build outputs for theories. Subsequent builds may restore outputs\n\
  \from the global cache.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun gc_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] gc [OPTIONS]\n\n\
  \Remove stale project/cache state, including HOL toolchains unused for the\n\
  \retention period.\n\n\
  \Options:\n\
  \  --retention-days DAYS\n\
  \  --max-checkpoints-gb GB\n\
  \  --clean-only        project state only\n\
  \  --cache-only        global cache only; no project needed\n\
  \  --toolchains-only   installed HOL toolchains only; no project needed\n\n\
  \The --*-only options are mutually exclusive.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun cache_help () = print
  "`holbuild cache gc` is deprecated; use `holbuild gc --cache-only`.\n\
  \Full reference: man holbuild.\n"

fun action_spec_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] action-spec [--upload] [--remote-only] [OPTIONS] [TARGET ...]\n\n\
  \Plan TARGETs as build would and write the ActionSpec of every theory the\n\
  \remote cache can't satisfy to .holbuild/action-specs/SHA256, then print the\n\
  \action batch. With --upload, also upload the specs and their sources to the\n\
  \remote cache. Takes build's cache and proof options, --tool-cache and\n\
  \--scratch-input. Needs --remote-cache. With --remote-only, an uncached HOL\n\
  \toolchain exits 75 instead of building locally.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun exec_action_help () = print
  "Usage:\n\
  \  holbuild --remote-cache URL [GLOBAL OPTIONS] exec-action SPEC-SHA256\n\
  \      --cache-limit-gb N [--cache-reserve-gb N] [--cache-min-free-gb N]\n\
  \      [--share-heaps | --share-deps-heap] [--pipeline] [--last-host] [--checkout ID]\n\
  \      [--answer-before-upload]\n\
  \      [--result FILE] [--spec-file FILE]\n\
  \      [--ahead-parent INPUT_KEY:SPEC-SHA256 ... [--ahead-wait-seconds N]]\n\
  \  holbuild [GLOBAL OPTIONS] exec-action --sweep-only\n\
  \      --cache-limit-gb N [--cache-reserve-gb N] [--cache-min-free-gb N]\n\n\
  \Run the ActionSpec stored in the remote cache as SPEC-SHA256 (see\n\
  \action-spec), or the run spec (see run-action), and publish its result to\n\
  \the remote cache. The action runs in CACHE/action, with checkpoints in\n\
  \CACHE/checkpoints, where CACHE is the cache root. Writes a\n\
  \holbuild-action-result-v1 record to FILE, or to stdout.\n\n\
  \Exit status: 0 built or cached; 1 proof, tactic-timeout, script or timeout\n\
  \failure; 2 out of memory; 3 input-missing, publish, toolchain, disk,\n\
  \ahead-abandoned or internal failure; 4 spec rejected.\n\n\
  \--cache-limit-gb N   Before the action, evict least recently used\n\
  \                     checkpoints, toolchains and local cache entries until\n\
  \                     the cache root holds at most N GB minus the reserve.\n\
  \--cache-reserve-gb N Room to keep free under the limit (default: a tenth).\n\
  \--cache-min-free-gb N Also evict while the cache's disk has under N GB\n\
  \                     free, to N GB plus 8 GB (default: 0, off).\n\
  \--sweep-only         Run no action: only evict, as before one, and exit 0.\n\
  \                     For a worker waiting for disk space.\n\
  \--share-heaps        Resume from the deps-loaded heap and theorem checkpoints\n\
  \                     other workers published, and publish this run's. The\n\
  \                     host store CACHE/checkpoint-store keeps their files.\n\
  \--share-deps-heap    As --share-heaps, but share only deps-loaded heaps and\n\
  \                     save no theorem or definition checkpoint: for workers\n\
  \                     whose actions come from users who don't trust each\n\
  \                     other.\n\
  \--pipeline           Build a theory whose spec allows it pipelined: publish\n\
  \                     its outline to the remote cache once its script has\n\
  \                     run, under a key of its own, then prove its deferred\n\
  \                     proofs. With --ahead-parent, also start on a late\n\
  \                     parent's outline, and install nothing until the\n\
  \                     parent's entry is in and matches it. With --result\n\
  \                     FILE, create FILE.outline once the outline is out.\n\
  \--last-host          This host ran the theory's latest action that saved\n\
  \                     checkpoints: with --share-heaps, try the failed prefix\n\
  \                     it recorded then before looking for one in the remote\n\
  \                     cache. A record that fails the checks a remote one\n\
  \                     would is deleted, and the remote cache asked. An\n\
  \                     action that saves no checkpoints only reads it, and\n\
  \                     leaves one it refuses.\n\
  \--checkout ID        The client checkout the action's batch came from: the\n\
  \                     host keeps the failed-prefix record --last-host tries\n\
  \                     per checkout, so checkouts building the same theory\n\
  \                     keep their own.\n\
  \--answer-before-upload\n\
  \                     With --share-heaps, a failed action that left a failed\n\
  \                     prefix on the deps heap it restored puts it in the\n\
  \                     host store and record, writes its result with\n\
  \                     publication=pending, and only then uploads it. With\n\
  \                     --result FILE, FILE.published then says ok or failed.\n\
  \--spec-file FILE     Take the spec from FILE instead of fetching it; refuse\n\
  \                     it (exit status 4) unless it hashes to SPEC-SHA256.\n\
  \--ahead-parent INPUT_KEY:SPEC-SHA256\n\
  \                     Load ahead of this parent, a dependency of the theory\n\
  \                     that another worker is still building from SPEC-SHA256:\n\
  \                     load what is present, wait for the parent's entry in\n\
  \                     the remote cache, then build. Repeat for each such\n\
  \                     parent. A run that cannot go on as a plain build would\n\
  \                     fails as ahead-abandoned (exit status 3).\n\
  \--ahead-wait-seconds N\n\
  \                     How long to wait for the parents (default: 14400).\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun run_action_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] run-action --remote-exec URL [--remote-only]\n\
  \      --outputs-dir D [--profile P] --script S [--support F]... [--load L]...\n\
  \      --output N... [--option timeout=SECONDS] [--closure] [OPTIONS] TARGET...\n\
  \  holbuild [GLOBAL OPTIONS] run-action --fetch-only --outputs-dir D --script S ...\n\
  \  holbuild [GLOBAL OPTIONS] run-action --export-only --script S ...\n\n\
  \Run script S in the context of each TARGET on remote workers, once per\n\
  \set of inputs: runs the remote cache already holds aren't run again. The\n\
  \others go to the coordinator at URL as one batch; then every run's\n\
  \outputs are fetched into D/PACKAGE/THEORY (D/HOL/THEORY for a toolchain\n\
  \theory), beside KEY (the run key) and CONTEXT. Failed runs fetch LOG when\n\
  \available; a missing log warns without changing the run failure. A line is\n\
  \printed: `CONTEXT RUN-KEY done|cached|failed CLASS|missing|held`. Runs\n\
  \never execute locally.\n\n\
  \A TARGET is a project theory (a logical name as build takes, or\n\
  \PACKAGE:NAME), a theory of the HOL toolchain (hol:bool or hol:boolTheory),\n\
  \or hol:* for every theory of the toolchain. A project theory must be built\n\
  \(in the local or remote cache) first; one only the local cache holds is\n\
  \published to the remote cache. Contexts reuse timed and untimed artifacts;\n\
  \proof-step timeouts are checked by build, not by run-action.\n\n\
  \--support F     A file the script reads, under the script's directory.\n\
  \--load L        A library to load before the script, in order.\n\
  \--output N      A file the script writes; at least one.\n\
  \--option timeout=SECONDS  How long the run may take; not part of its key.\n\
  \--closure       Also run in the context of each project TARGET's ancestry.\n\
  \--profile P     The coordinator's memory profile for the batch.\n\
  \--remote-only   Exit 75, not 1, when no --remote-exec is given.\n\
  \--fetch-only    Fetch what the remote cache holds; submit nothing.\n\
  \--export-only   Only write and upload each run's spec and print\n\
  \                `CONTEXT RUN-KEY SPEC-SHA256`.\n\
  \--held FILE     Run keys, one per line, whose outputs the caller already\n\
  \                has: those runs are held, neither run nor fetched.\n\n\
  \Exits 0 when every run ended (done, cached, failed, held or, with\n\
  \--fetch-only, missing), 75 when the coordinator can't take or finish the batch or an\n\
  \ended run can't be fetched, and 1 on errors, a cancelled batch, or a\n\
  \TARGET that isn't built.\n\n\
  \Takes build's cache options. Needs --remote-cache.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun export_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] export [--build [--remote-exec URL [--remote-only]]] [--closure | --sources-only] -o FILE [--metadata-out FILE] [TARGET ...]\n\n\
  \Write the root package as a capsule: its source snapshot and the cached build\n\
  \outputs of its own theories among the targets. Targets in other packages are\n\
  \left out. With --build, build targets first.\n\n\
  \  --closure       Write the cached outputs of the whole target closure, dependencies\n\
  \                  included, and no source snapshot.\n\
  \  --sources-only  Write the source snapshot only. Takes no targets and builds no theories.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun import_help () = print
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] import FILE\n\n\
  \Import cached build outputs from an hbx archive into the global cache.\n\n\
  \Global options: see `holbuild --help`. Full reference: man holbuild.\n"

fun help_arg arg = arg = "--help" orelse arg = "-h"
fun has_help_arg args = List.exists help_arg args

val command_names = HolbuildNames.command_names

fun known_command command =
  List.exists (fn name => name = command) command_names orelse command = "goalfrag-plan"

fun unknown_command command =
  Error ("unknown command: " ^ command ^ HolbuildSuggest.did_you_mean command command_names)

fun command_help command =
  case command of
      "build" => build_help ()
    | "context" => context_help ()
    | "repl" => repl_help ()
    | "run" => run_help ()
    | "execution-plan" => execution_plan_help ()
    | "check" => check_help ()
    | "buildhol" => buildhol_help ()
    | "heap" => heap_help ()
    | "executable" => executable_help ()
    | "clean" => clean_help ()
    | "export" => export_help ()
    | "action-spec" => action_spec_help ()
    | "exec-action" => exec_action_help ()
    | "run-action" => run_action_help ()
    | "import" => import_help ()
    | "gc" => gc_help ()
    | "cache" => cache_help ()
    | "goalfrag-plan" => raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
    | _ => raise unknown_command command

fun maybe_handle_command_help args =
  case args of
      [] => false
    | command :: rest =>
        if has_help_arg rest then
          if known_command command then (command_help command; true)
          else raise unknown_command command
        else false

fun nonnegative_real label text =
  case HolbuildTheoryCacheManifest.parse_nonnegative_finite_real_text text of
      SOME n => n
    | NONE => raise Error (label ^ " must be a non-negative number, got " ^ HolbuildHash.quote text)

fun tactic_timeout_value text =
  let val seconds = nonnegative_real "--tactic-timeout" text
  in if seconds <= 0.0 then NONE else SOME seconds end

fun heavy_tactic_timeout_value text =
  let val seconds = nonnegative_real "--heavy-tactic-timeout" text
  in if seconds <= 0.0 then NONE else SOME seconds end

fun proof_scope_value text =
  case text of
      "root" => HolbuildTacticTimeoutPolicy.ProofRoot
    | "all" => HolbuildTacticTimeoutPolicy.ProofAll
    | _ => raise Error ("--proof-scope must be root or all, got " ^ HolbuildHash.quote text)

fun force_level_value text =
  case text of
      "none" => HolbuildBuildExec.ForceNone
    | "theory" => HolbuildBuildExec.ForceTargets
    | "target" => HolbuildBuildExec.ForceTargets
    | "project" => HolbuildBuildExec.ForceProject
    | "full" => HolbuildBuildExec.ForceAll
    | "all" => HolbuildBuildExec.ForceAll
    | _ => raise Error "--force must be one of: theory, project, full"

fun split_flags args =
  let
    fun extract_flag flag rest =
      let
        fun loop found acc xs =
          case xs of
              [] => (found, rev acc)
            | y :: ys =>
                if y = flag then loop true acc ys
                else loop found (y :: acc) ys
      in
        loop false [] rest
      end
    val (emit_output_hashes, args_without_emit_output_hashes) =
      extract_flag "--emit-output-hashes" args
    val (allow_cache_timeout_discrepancy, args_without_allow_discrepancy) =
      extract_flag "--allow-cache-timeout-discrepancy" args_without_emit_output_hashes
    val (all_checkpoints, args_without_all_checkpoints) =
      extract_flag "--all-checkpoints" args_without_allow_discrepancy
    val (fail_fast, args_without_fail_fast) = extract_flag "--fail-fast" args_without_all_checkpoints
    val (check_only, args_without_check_only) = extract_flag "--check-only" args_without_fail_fast
    val (no_checkpoint_saves, args_without_no_checkpoint_saves) =
      extract_flag "--no-checkpoint-saves" args_without_check_only
    fun extract_checkpoint_seconds seconds acc xs =
      case xs of
          [] => (seconds, rev acc)
        | "--checkpoint-seconds" :: n :: ys =>
            extract_checkpoint_seconds (nonnegative_real "--checkpoint-seconds" n) acc ys
        | ["--checkpoint-seconds"] => raise Error "--checkpoint-seconds requires SECONDS"
        | y :: ys =>
            if String.isPrefix "--checkpoint-seconds=" y then
              extract_checkpoint_seconds
                (nonnegative_real "--checkpoint-seconds" (String.extract (y, size "--checkpoint-seconds=", NONE)))
                acc ys
            else extract_checkpoint_seconds seconds (y :: acc) ys
    val (checkpoint_seconds, args_without_checkpoint_seconds) =
      extract_checkpoint_seconds HolbuildBuildExec.default_checkpoint_seconds [] args_without_no_checkpoint_saves
    fun extract_heavy_tactic_timeout timeout acc xs =
      case xs of
          [] => (timeout, rev acc)
        | "--heavy-tactic-timeout" :: n :: ys =>
            extract_heavy_tactic_timeout (SOME (heavy_tactic_timeout_value n)) acc ys
        | ["--heavy-tactic-timeout"] => raise Error "--heavy-tactic-timeout requires SECONDS"
        | y :: ys =>
            if String.isPrefix "--heavy-tactic-timeout=" y then
              extract_heavy_tactic_timeout
                (SOME (heavy_tactic_timeout_value (String.extract (y, size "--heavy-tactic-timeout=", NONE))))
                acc ys
            else extract_heavy_tactic_timeout timeout (y :: acc) ys
    val (heavy_tactic_timeout, build_args) =
      extract_heavy_tactic_timeout NONE [] args_without_checkpoint_seconds
    fun loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable rest =
      case rest of
          [] => ({dry_run = dry, watch = watch, force = force, use_cache = use_cache,
                  verify_cache = verify_cache,
                  no_stat_cache = no_stat_cache,
                  skip_checkpoints = skip_checkpoints,
                  no_checkpoint_saves = no_checkpoint_saves,
                  checkpoint_seconds = checkpoint_seconds,
                  fail_fast = fail_fast, all_checkpoints = all_checkpoints,
                  proof_steps = proof_steps, new_ir = new_ir, proof_scope = proof_scope,
                  tactic_timeout = tactic_timeout,
                  tactic_timeout_set = tactic_timeout_set,
                  heavy_tactic_timeout = heavy_tactic_timeout,
                  trace_steps = trace_steps,
                  repl_on_failure = repl_on_failure,
                  retain_debug_artifacts = retain_debug_artifacts,
                  warn_unreachable = warn_unreachable,
                  emit_output_hashes = emit_output_hashes,
                  allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy,
                  promote_preload = false, check_only = check_only}, [])
        | "--dry-run" :: xs =>
            loop true watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--watch" :: xs =>
            loop dry true force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--force" :: xs =>
            loop dry watch HolbuildBuildExec.ForceAll use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--force-theory" :: xs =>
            loop dry watch HolbuildBuildExec.ForceTargets use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--force-project" :: xs =>
            loop dry watch HolbuildBuildExec.ForceProject use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--force-full" :: xs =>
            loop dry watch HolbuildBuildExec.ForceAll use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--no-cache" :: xs =>
            loop dry watch force false verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--no-stat-cache" :: xs =>
            loop dry watch force use_cache verify_cache true skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--skip-checkpoints" :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache true proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--skip-proof-steps" :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints false false proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--skip-goalfrag" :: xs =>
            (warn "--skip-goalfrag is deprecated; use --skip-proof-steps";
             loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints false false proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs)
        | "--goalfrag" :: _ =>
            raise Error "--goalfrag has been removed; proof steps are enabled by default"
        | "--new-ir" :: xs =>
            (warn "--new-ir is deprecated and has no effect; proof IR is the default";
             loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps true proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs)
        | "--goalfrag-plan" :: _ => raise Error "--goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
        | "--trace-steps" :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set true repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--goalfrag-trace" :: xs =>
            (warn "--goalfrag-trace is deprecated; use --trace-steps";
             loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set true repl_on_failure retain_debug_artifacts warn_unreachable xs)
        | "--repl-on-failure" :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps true retain_debug_artifacts warn_unreachable xs
        | "--retain-debug-artifacts" :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure true warn_unreachable xs
        | "--warn-unreachable" :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts true xs
         | "--trknl" :: xs =>
             loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--proof-scope" :: scope :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir (proof_scope_value scope) tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--proof-scope" :: [] => raise Error "--proof-scope requires root or all"
        | "--tactic-timeout" :: seconds :: xs =>
            loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope (tactic_timeout_value seconds) true trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
        | "--tactic-timeout" :: [] => raise Error "--tactic-timeout requires SECONDS"
        | x :: xs =>
            if String.isPrefix "--force=" x then
              loop dry watch (force_level_value (String.extract (x, size "--force=", NONE))) use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
            else if String.isPrefix "--proof-scope=" x then
              loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir
                   (proof_scope_value (String.extract (x, size "--proof-scope=", NONE)))
                   tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
            else if String.isPrefix "--tactic-timeout=" x then
              loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope
                   (tactic_timeout_value (String.extract (x, size "--tactic-timeout=", NONE)))
                   true trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
            else if String.isPrefix "--goalfrag-plan=" x then
              raise Error "--goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
            else if String.isPrefix "--trace-steps=" x then
              raise Error "--trace-steps does not take an argument"
            else if String.isPrefix "--goalfrag-trace=" x then
              raise Error "--goalfrag-trace has been replaced by --trace-steps and does not take an argument"
            else if String.isPrefix "--" x then
              raise Error ("unknown build option: " ^ x)
            else
              let val (flags, ys) = loop dry watch force use_cache verify_cache no_stat_cache skip_checkpoints proof_steps new_ir proof_scope tactic_timeout tactic_timeout_set trace_steps repl_on_failure retain_debug_artifacts warn_unreachable xs
              in (flags, x :: ys) end
  in
    loop false false HolbuildBuildExec.ForceNone true true false false true true HolbuildTacticTimeoutPolicy.ProofRoot NONE false false false false false build_args
  end

(* check builds plain: step timeouts are build's check, and a timeout-free
   request reuses any built or cached theory, including ones from build
   --skip-proof-steps --skip-checkpoints. It saves no checkpoints, so a
   theory it builds moves a large preload out of the heap --max-heap
   limits itself (promote_preload). *)
fun plain_build_request targets =
  ({dry_run = false, watch = false, force = HolbuildBuildExec.ForceNone,
    use_cache = true, verify_cache = true, no_stat_cache = false,
    skip_checkpoints = true, no_checkpoint_saves = false, checkpoint_seconds = HolbuildBuildExec.default_checkpoint_seconds,
    fail_fast = false, all_checkpoints = false, proof_steps = false, new_ir = false,
    proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
    tactic_timeout = NONE, tactic_timeout_set = false, heavy_tactic_timeout = NONE,
    trace_steps = false, repl_on_failure = false, retain_debug_artifacts = false,
    warn_unreachable = false, emit_output_hashes = false,
    allow_cache_timeout_discrepancy = false, promote_preload = true, check_only = false},
   targets)

(* heap, executable, run and repl build without proof steps, so no step
   timeout applies and they reuse any built or cached theory, including ones
   from build --skip-proof-steps. Unlike check they keep deps_loaded
   checkpoints. *)
fun heap_build_request targets =
  ({dry_run = false, watch = false, force = HolbuildBuildExec.ForceNone,
    use_cache = true, verify_cache = true, no_stat_cache = false,
    skip_checkpoints = false, no_checkpoint_saves = false, checkpoint_seconds = HolbuildBuildExec.default_checkpoint_seconds,
    fail_fast = false, all_checkpoints = false, proof_steps = false, new_ir = false,
    proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
    tactic_timeout = NONE, tactic_timeout_set = false, heavy_tactic_timeout = NONE,
    trace_steps = false, repl_on_failure = false, retain_debug_artifacts = false,
    warn_unreachable = false, emit_output_hashes = false,
    allow_cache_timeout_discrepancy = false, promote_preload = false, check_only = false},
   targets)

fun has_suffix suffix s =
  let
    val n = size s
    val m = size suffix
  in
    n >= m andalso String.substring(s, n - m, m) = suffix
  end

fun reject_object_target target =
  if has_suffix ".uo" target orelse has_suffix ".ui" target orelse
     has_suffix ".dat" target orelse has_suffix ".art" target then
    raise Error ("build targets are logical names, not object files: " ^ target)
  else ()

fun reject_object_targets targets = List.app reject_object_target targets

fun resolved_packages resolution project =
  HolbuildProjectGraph.packages
    (HolbuildProjectGraph.resolve {project = project, resolution = resolution})

fun project_has_default_targets resolution project =
  List.exists HolbuildSourceIndex.package_has_default_targets
    (resolved_packages resolution project)

fun default_build_targets resolution project index targets =
  if null targets then HolbuildSourceIndex.default_targets_with resolution index project
  else
    (reject_object_targets targets;
     HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project)
       (HolbuildSourceIndex.resolve_path_targets index targets))

fun build_target_plan resolution components holdir project index requested_targets targets =
  if null requested_targets andalso null targets andalso not (project_has_default_targets resolution project) then
    HolbuildBuildPlan.plan_targets components holdir index (HolbuildSourceIndex.root_package_targets index project)
  else
    HolbuildBuildPlan.plan_targets components holdir index targets

fun source_key source =
  #package source ^ "\000" ^ #relative_path source ^ "\000" ^ #logical_name source

fun key_member key keys = List.exists (fn k => k = key) keys

fun rooted_package_names resolution project =
  let
    fun has_rooted_targets package =
      not (null (HolbuildProject.package_roots package)) orelse
      not (null (HolbuildProject.package_root_groups package))
  in
    map HolbuildProject.package_name
      (List.filter has_rooted_targets (resolved_packages resolution project))
  end

fun root_warning_source rooted_packages built_keys source =
  #kind source = HolbuildSourceIndex.TheoryScript andalso
  key_member (#package source) rooted_packages andalso
  not (key_member (source_key source) built_keys)

fun warn_unreachable_root_scripts resolution project index plan =
  let
    val rooted_packages = rooted_package_names resolution project
    val built_keys = map (source_key o HolbuildBuildPlan.source_of) (HolbuildBuildPlan.selected_nodes plan)
    val unreachable = List.filter (root_warning_source rooted_packages built_keys) index
    fun describe source = #package source ^ ":" ^ #relative_path source ^ " (" ^ #logical_name source ^ ")"
    val limit = 20
    fun take (0, _) = []
      | take (_, []) = []
      | take (n, x :: xs) = x :: take (n - 1, xs)
  in
    case unreachable of
        [] => ()
      | _ =>
        (warn (Int.toString (length unreachable) ^
               " discoverable theory script(s) are not reachable from build.roots");
         List.app (fn source => warn ("  unreachable: " ^ describe source))
                  (take (limit, unreachable));
         if length unreachable > limit then
           warn ("  ... " ^ Int.toString (length unreachable - limit) ^ " more")
         else ())
  end

fun read_text path =
  let val ins = TextIO.openIn path
  in TextIO.inputAll ins before TextIO.closeIn ins end

fun theory_source source = #kind source = HolbuildSourceIndex.TheoryScript

fun describe_source source =
  #package source ^ ":" ^ #relative_path source ^ " (" ^ #logical_name source ^ ")"

fun parse_execution_plan_selector selector =
  let
    fun invalid () =
      raise Error ("invalid execution-plan selector: " ^ selector ^
                   "; expected THEORY:NAME, THEORY:theorem:NAME or THEORY:termination:NAME")
    val fields = String.fields (fn c => c = #":") selector
  in
    if List.exists (fn s => s = "") fields then invalid ()
    else
      case fields of
          [theory, theorem] => {theory = theory, theorem = theorem, kind = NONE}
        | [theory, kind, theorem] =>
            if kind = "theorem" orelse kind = "termination" then
              {theory = theory, theorem = theorem, kind = SOME kind}
            else invalid ()
        | _ => invalid ()
  end

type execution_plan_unit = {kind : string, name : string, tactic_start : int,
                            tactic_end : int, tactic_text : string}

fun theorem_match kind theorem source =
  let
    val text = read_text (#source_path source)
    val boundaries =
      if kind = SOME "termination" then []
      else HolbuildBuildExec.discover_theorem_boundaries (#source_path source) text
    val theorem_units =
      map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.boundary) =>
             {kind = "theorem", name = name, tactic_start = tactic_start,
              tactic_end = tactic_end, tactic_text = tactic_text}) boundaries
    val theorem_matches =
      List.filter (fn ({name, ...} : execution_plan_unit) => name = theorem) theorem_units
    fun termination_match () =
      let
        val terminations =
          HolbuildBuildExec.discover_termination_diagnostics_strict (#source_path source) text
        val termination_units =
          map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.termination) =>
                 {kind = "termination", name = name, tactic_start = tactic_start,
                  tactic_end = tactic_end, tactic_text = tactic_text}) terminations
      in
        case List.filter (fn ({name, ...} : execution_plan_unit) => name = theorem)
                         termination_units of
            [] => NONE
          | [unit] => SOME (source, unit)
          | _ => raise Error ("duplicate termination proof in " ^ describe_source source ^ ": " ^ theorem)
      end
  in
    case theorem_matches of
        [] => if kind = SOME "theorem" then NONE else termination_match ()
      | [unit] => SOME (source, unit)
      | _ => raise Error ("duplicate theorem in " ^ describe_source source ^ ": " ^ theorem)
  end

(* The theorem and termination names theorem_match accepts for source. *)
fun proof_unit_names kind source =
  let
    val path = #source_path source
    val text = read_text path
  in
    (if kind = SOME "termination" then [] else
       map (fn ({name, ...} : HolbuildTheoryCheckpoints.boundary) => name)
           (HolbuildBuildExec.discover_theorem_boundaries path text)) @
    (if kind = SOME "theorem" then [] else
       map (fn ({name, ...} : HolbuildTheoryCheckpoints.termination) => name)
           (HolbuildBuildExec.discover_termination_diagnostics_strict path text))
  end

fun write_text_file path text =
  let val out = TextIO.openOut path
  in HolbuildBoundedOutput.text (out, text); TextIO.closeOut out end

fun run_analyser_for_proof_ir_text {name, tactic_start, tactic_end, tactic_text} =
  case HolbuildDependencies.current_analyser_path () of
      NONE => raise Error "internal error: HOL analyser is not configured"
    | SOME analyser =>
        let
          val request = String.concatWith "\n"
            [HolbuildAnalysisProtocol.join ["version", HolbuildAnalysisProtocol.protocol_version],
             HolbuildAnalysisProtocol.join ["command", "proof-ir-plan"],
             HolbuildAnalysisProtocol.join ["theorem", "0", name, Int.toString tactic_start, Int.toString tactic_end, tactic_text],
             HolbuildAnalysisProtocol.join ["end"]] ^ "\n"
          val text = case HolbuildDependencies.analyser_response analyser request of
                         SOME text => text
                       | NONE => raise Error "holbuild-hol-analyser failed"
        in text end

fun int_field s =
  case Int.fromString s of SOME n => n | NONE => raise Error ("bad proof-ir integer field: " ^ s)

fun parse_selector ["first"] = HolbuildProofIr.SelectFirst
  | parse_selector ["matching-first", pats] = HolbuildProofIr.SelectMatchingFirst pats
  | parse_selector ["matching-all", pats] = HolbuildProofIr.SelectMatchingAll pats
  | parse_selector _ = raise Error "bad proof-ir selector"

fun parse_mode "solve" = HolbuildProofIr.SelectSolve
  | parse_mode "keep" = HolbuildProofIr.SelectKeep
  | parse_mode s = raise Error ("bad proof-ir select mode: " ^ s)

fun parse_proof_steps fieldss =
  let
    fun parse_body stops rest acc =
      case rest of
          [] => if List.exists (fn s => s = "end") stops then raise Error "unterminated proof-ir block" else (rev acc, [])
        | fields :: more =>
            (case fields of
                 ["proof-step", "end"] =>
                   if List.exists (fn s => s = "end") stops then
                     if List.exists (fn s => s = "case" orelse s = "alternative") stops then (rev acc, rest)
                     else (rev acc, more)
                   else raise Error "proof-ir end outside block"
               | ["proof-step", "case", _] =>
                   if List.exists (fn s => s = "case") stops then (rev acc, rest)
                   else raise Error "proof-ir case outside cases"
               | ["proof-step", "alternative", _] =>
                   if List.exists (fn s => s = "alternative") stops then (rev acc, rest)
                   else raise Error "proof-ir alternative outside choice"
               | ["proof-step", "step", a, b, label, program] =>
                   parse_body stops more (HolbuildProofIr.StepTactic {start_pos = int_field a, end_pos = int_field b, label = label, program = program} :: acc)
               | ["proof-step", "list-step", a, b, label, program] =>
                   parse_body stops more (HolbuildProofIr.StepList {start_pos = int_field a, end_pos = int_field b, label = label, program = program} :: acc)
               | ["proof-step", "each", a, b] =>
                   let val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepEach {start_pos = int_field a, end_pos = int_field b, body = body} :: acc) end
               | "proof-step" :: "select" :: a :: b :: restfields =>
                   let
                     val (sel_fields, mode_text) =
                       case restfields of
                           [sel, mode] => ([sel], mode)
                         | [sel, pats, mode] => ([sel, pats], mode)
                         | _ => raise Error "bad proof-ir select response"
                     val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepSelect {start_pos = int_field a, end_pos = int_field b, selector = parse_selector sel_fields, mode = parse_mode mode_text, body = body} :: acc) end
               | ["proof-step", "cases", a, b] =>
                   let
                     fun parse_cases n rest cases =
                       (case rest of
                            ["proof-step", "end"] :: more' => (rev cases, more')
                          | ["proof-step", "case", k] :: more' =>
                              if int_field k <> n then raise Error "proof-ir case ordering error"
                              else let val (body, rest'') = parse_body ["case", "end"] more' []
                                   in parse_cases (n + 1) rest'' (body :: cases) end
                          | _ => raise Error "bad proof-ir cases block")
                     val (cases, rest') = parse_cases 1 more []
                   in parse_body stops rest' (HolbuildProofIr.StepCases {start_pos = int_field a, end_pos = int_field b, cases = cases} :: acc) end
               | ["proof-step", "choice", a, b, label] =>
                   let
                     fun parse_alts n rest alts =
                       (case rest of
                            ["proof-step", "end"] :: more' => (rev alts, more')
                          | ["proof-step", "alternative", k] :: more' =>
                              if int_field k <> n then raise Error "proof-ir alternative ordering error"
                              else let val (body, rest'') = parse_body ["alternative", "end"] more' []
                                   in parse_alts (n + 1) rest'' (body :: alts) end
                          | _ => raise Error "bad proof-ir choice block")
                     val (alts, rest') = parse_alts 1 more []
                   in parse_body stops rest' (HolbuildProofIr.StepChoice {start_pos = int_field a, end_pos = int_field b, label = label, alternatives = alts} :: acc) end
               | ["proof-step", "repeat", a, b] =>
                   let val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepRepeat {start_pos = int_field a, end_pos = int_field b, body = body} :: acc) end
               | ["proof-step", "try", a, b] =>
                   let val (body, rest') = parse_body ["end"] more []
                   in parse_body stops rest' (HolbuildProofIr.StepTry {start_pos = int_field a, end_pos = int_field b, body = body} :: acc) end
               | _ => raise Error "bad proof-ir step response")
    val (steps, rest) = parse_body [] fieldss []
  in
    case rest of [] => steps | _ => raise Error "unexpected proof-ir parser residue"
  end

fun analyser_proof_ir_plan_for_unit (unit : execution_plan_unit) =
  let
    val {name, tactic_start, tactic_end, tactic_text, ...} = unit
    val lines = String.tokens (fn c => c = #"\n")
      (run_analyser_for_proof_ir_text {name = name, tactic_start = tactic_start,
                                       tactic_end = tactic_end, tactic_text = tactic_text})
    fun loop rest active acc found =
      case rest of
          [] => found
        | line :: more =>
            (case HolbuildAnalysisProtocol.split line of
                 ["begin-proof-ir", "0", _, _, _, _, _] => loop more true [] found
               | ["end-proof-ir", "0"] => loop more false [] (SOME (parse_proof_steps (rev acc)))
               | fields as "proof-step" :: _ =>
                   if active then loop more active (fields :: acc) found
                   else loop more active acc found
               | _ => loop more active acc found)
  in
    case loop lines false [] NONE of
        SOME steps => steps
      | NONE => raise Error ("proof-IR plan missing for execution-plan proof unit: " ^ name)
  end

fun print_static_execution_plan project new_ir source theorem unit_opt =
  (HolbuildBoundedOutput.print (let
            val unit = case unit_opt of SOME value => value | NONE => raise Error "internal error: missing proof-IR unit"
            val plan = analyser_proof_ir_plan_for_unit unit
          in
            "holbuild proof-ir plan " ^
            (if #kind unit = "theorem" then "" else #kind unit ^ " ") ^
            #logical_name source ^ ":" ^ theorem ^ " source=" ^ #relative_path source ^
            " (" ^ Int.toString (HolbuildProofIr.display_step_count plan) ^ " steps)\n" ^
            HolbuildProofIr.format_plan_lines plan
          end);
   TextIO.flushOut TextIO.stdOut)

fun find_theory_source command index theory =
  case List.filter (fn source => theory_source source andalso #logical_name source = theory) index of
      [source] => source
    | [] =>
        raise Error ("theory not found for " ^ command ^ ": " ^ theory ^
                     HolbuildSuggest.did_you_mean theory (HolbuildNames.theory_names index))
    | matches =>
        raise Error ("ambiguous theory for " ^ command ^ ": " ^ theory ^ " in " ^
                     String.concatWith ", " (map describe_source matches))

fun find_theorem_in_source kind theorem source =
  case theorem_match kind theorem source of
      SOME (_, unit) => unit
    | NONE =>
        raise Error ("proof unit not found for execution-plan: " ^ #logical_name source ^ ":" ^
                     (case kind of NONE => "" | SOME k => k ^ ":") ^ theorem ^
                     HolbuildSuggest.did_you_mean theorem (proof_unit_names kind source))

fun print_execution_plan_selector new_ir project selector =
  let
    val {theory, theorem, kind} = parse_execution_plan_selector selector
    val graph = HolbuildProjectGraph.resolve
                  {project = project,
                   resolution = HolbuildProject.standard_resolution}
    val preparation = HolbuildPackagePrepare.prepare graph
    val discovery = HolbuildSourceIndex.discover_prepared_with_inventories [] preparation
    val components = HolbuildComponentProvider.load HolbuildComponentProvider.LiveProvider
                       {preparation = preparation, discovery = discovery}
    val index = HolbuildComponentProvider.sources components
    val source = find_theory_source "execution-plan" index theory
  in
    print_static_execution_plan project new_ir source theorem (SOME (find_theorem_in_source kind theorem source))
  end

fun positive_int label text =
  case Int.fromString text of
      SOME n => if n >= 1 then n else raise Error (label ^ " must be a positive integer")
    | NONE => raise Error (label ^ " must be a positive integer")

fun verbosity_value text =
  case text of
      "quiet" => HolbuildStatus.Quiet
    | "normal" => HolbuildStatus.Normal
    | "verbose" => HolbuildStatus.Verbose
    | _ => raise Error "--verbosity must be one of: quiet, normal, verbose"

fun parse_global_options args =
  let
    fun loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json verbosity rest =
      case rest of
          [] => ({holdir = holdir, source_dir = source_dir, cache_dir = cache_dir, remote_cache = remote_cache, jobs = jobs, maxheap = maxheap, prefetch_concurrency = prefetch_concurrency, json = json, verbosity = verbosity}, [])
        | "--offline" :: xs =>
            (HolbuildOffline.enable (); loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json verbosity xs)
        | "--json" :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap true verbosity xs
        | "--quiet" :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json HolbuildStatus.Quiet xs
        | "--verbose" :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json HolbuildStatus.Verbose xs
        | "--verbosity" :: level :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json (verbosity_value level) xs
        | "--holdir" :: path :: xs => loop prefetch_concurrency (SOME path) source_dir cache_dir remote_cache jobs maxheap json verbosity xs
        | "--source-dir" :: path :: xs => loop prefetch_concurrency holdir (SOME path) cache_dir remote_cache jobs maxheap json verbosity xs
        | "--cache-dir" :: path :: xs => loop prefetch_concurrency holdir source_dir (SOME path) remote_cache jobs maxheap json verbosity xs
        | "--remote-cache" :: url :: xs => loop prefetch_concurrency holdir source_dir cache_dir (SOME url) jobs maxheap json verbosity xs
        | "--jobs" :: n :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache (SOME (positive_int "--jobs" n)) maxheap json verbosity xs
        | "-j" :: n :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache (SOME (positive_int "-j" n)) maxheap json verbosity xs
        | "--max-heap" :: n :: xs => loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs (SOME (positive_int "--max-heap" n)) json verbosity xs
        | "--prefetch-concurrency" :: n :: xs => loop (SOME (positive_int "--prefetch-concurrency" n)) holdir source_dir cache_dir remote_cache jobs maxheap json verbosity xs
        | "--verbosity" :: [] => raise Error "--verbosity requires LEVEL"
        | "--holdir" :: [] => raise Error "--holdir requires PATH"
        | "--source-dir" :: [] => raise Error "--source-dir requires PATH"
        | "--cache-dir" :: [] => raise Error "--cache-dir requires PATH"
        | "--remote-cache" :: [] => raise Error "--remote-cache requires URL"
        | "--jobs" :: [] => raise Error "--jobs requires N"
        | "-j" :: [] => raise Error "-j requires N"
        | "--max-heap" :: [] => raise Error "--max-heap requires MB"
        | "--prefetch-concurrency" :: [] => raise Error "--prefetch-concurrency requires N"
        | arg :: xs =>
            if String.isPrefix "--verbosity=" arg then
              loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json (verbosity_value (String.extract (arg, size "--verbosity=", NONE))) xs
            else if String.isPrefix "--holdir=" arg then
              loop prefetch_concurrency (SOME (String.extract (arg, size "--holdir=", NONE))) source_dir cache_dir remote_cache jobs maxheap json verbosity xs
            else if String.isPrefix "--source-dir=" arg then
              loop prefetch_concurrency holdir (SOME (String.extract (arg, size "--source-dir=", NONE))) cache_dir remote_cache jobs maxheap json verbosity xs
            else if String.isPrefix "--cache-dir=" arg then
              loop prefetch_concurrency holdir source_dir (SOME (String.extract (arg, size "--cache-dir=", NONE))) remote_cache jobs maxheap json verbosity xs
            else if String.isPrefix "--remote-cache=" arg then
              loop prefetch_concurrency holdir source_dir cache_dir (SOME (String.extract (arg, size "--remote-cache=", NONE))) jobs maxheap json verbosity xs
            else if String.isPrefix "--jobs=" arg then
              loop prefetch_concurrency holdir source_dir cache_dir remote_cache (SOME (positive_int "--jobs" (String.extract (arg, size "--jobs=", NONE)))) maxheap json verbosity xs
            else if String.isPrefix "--max-heap=" arg then
              loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs (SOME (positive_int "--max-heap" (String.extract (arg, size "--max-heap=", NONE)))) json verbosity xs
            else if String.isPrefix "--prefetch-concurrency=" arg then
              loop (SOME (positive_int "--prefetch-concurrency" (String.extract (arg, size "--prefetch-concurrency=", NONE)))) holdir source_dir cache_dir remote_cache jobs maxheap json verbosity xs
            else if String.isPrefix "-j" arg andalso size arg > 2 then
              loop prefetch_concurrency holdir source_dir cache_dir remote_cache (SOME (positive_int "-j" (String.extract (arg, 2, NONE)))) maxheap json verbosity xs
            else
              let val (opts, args') = loop prefetch_concurrency holdir source_dir cache_dir remote_cache jobs maxheap json verbosity xs in (opts, arg :: args') end
  in
    loop NONE NONE NONE NONE NONE NONE NONE false HolbuildStatus.Normal args
  end

(* --cooperate-dir, --machine-max-mem and --child-charge, removed from args. *)
fun parse_cooperation_options args =
  let
    fun loop dir mem charge [] = (dir, mem, charge, [])
      | loop _ _ _ ("--cooperate-dir" :: "" :: _) = raise Error "--cooperate-dir requires DIR"
      | loop _ mem charge ("--cooperate-dir" :: path :: xs) = loop (SOME path) mem charge xs
      | loop _ _ _ ["--cooperate-dir"] = raise Error "--cooperate-dir requires DIR"
      | loop dir _ charge ("--machine-max-mem" :: n :: xs) = loop dir (SOME (positive_int "--machine-max-mem" n)) charge xs
      | loop _ _ _ ["--machine-max-mem"] = raise Error "--machine-max-mem requires MB"
      | loop dir mem _ ("--child-charge" :: n :: xs) = loop dir mem (SOME (positive_int "--child-charge" n)) xs
      | loop _ _ _ ["--child-charge"] = raise Error "--child-charge requires MB"
      | loop dir mem charge (arg :: xs) =
          if String.isPrefix "--cooperate-dir=" arg then
            loop dir mem charge ("--cooperate-dir" :: String.extract (arg, size "--cooperate-dir=", NONE) :: xs)
          else if String.isPrefix "--machine-max-mem=" arg then
            loop dir (SOME (positive_int "--machine-max-mem" (String.extract (arg, size "--machine-max-mem=", NONE)))) charge xs
          else if String.isPrefix "--child-charge=" arg then
            loop dir mem (SOME (positive_int "--child-charge" (String.extract (arg, size "--child-charge=", NONE)))) xs
          else
            let val (dir', mem', charge', rest) = loop dir mem charge xs in (dir', mem', charge', arg :: rest) end
  in
    loop NONE NONE NONE args
  end

fun configure_cooperation dir budget_mb charge_mb maxheap =
  let
    val dir =
      case dir of
          SOME _ => dir
        | NONE =>
            (case OS.Process.getEnv "HOLBUILD_COOPERATE_DIR" of
                 SOME "" => NONE
               | env => env)
  in
    case (dir, budget_mb, charge_mb) of
        (SOME dir, _, _) =>
          let
            val default = HolbuildMachineMemory.default_charge_mb
            (* The flat default leans on the MemAvailable check; without it a
               child is charged all it may reach, as before that check. *)
            fun default_charge () =
              if HolbuildMachineMemory.has_mem_available () then
                Int.min (Option.getOpt (maxheap, default), default)
              else
                case maxheap of
                    SOME mb => mb + 1024
                  | NONE => raise Error ("--cooperate-dir requires --max-heap MB or --child-charge MB " ^
                                         "where MemAvailable cannot be read")
          in
            HolbuildMachineMemory.configure
              {dir = dir, budget_mb = budget_mb,
               charge_mb = case charge_mb of SOME mb => mb | NONE => default_charge ()}
          end
      | (NONE, SOME _, _) => raise Error "--machine-max-mem requires --cooperate-dir DIR"
      | (NONE, NONE, SOME _) => raise Error "--child-charge requires --cooperate-dir DIR"
      | (NONE, NONE, NONE) => ()
  end

fun with_input path f =
  let val ins = TextIO.openIn path
  in (f ins before TextIO.closeIn ins)
     handle e => (TextIO.closeIn ins; raise e)
  end

fun detected_processors () =
  let
    fun count ins n =
      case TextIO.inputLine ins of
          NONE => n
        | SOME line =>
            if String.isPrefix "processor" line then count ins (n + 1)
            else count ins n
    val n = with_input "/proc/cpuinfo" (fn ins => count ins 0)
  in
    if n > 0 then n else 2
  end
  handle _ => 2

fun default_jobs () = Int.max (1, detected_processors () div 2)

fun effective_jobs (project : HolbuildProject.t) cli_jobs =
  case cli_jobs of
      SOME jobs => jobs
    | NONE => Option.getOpt (#local_build_jobs project, default_jobs ())

fun apply_project_local_remote_cache_config (project : HolbuildProject.t) =
  (HolbuildRemoteCacheConfig.set_local_url (HolbuildProject.remote_cache_url project);
   HolbuildRemoteCacheConfig.set_local_curl_config (HolbuildProject.remote_cache_curl_config project);
   (* The remote cache settings are final here, and no other thread has
      started yet. *)
   HolbuildRemoteCacheConfig.setup_client ();
   project)

fun load_project () =
  apply_project_local_remote_cache_config (HolbuildProject.discover ())
  handle HolbuildProject.Error msg => raise Error msg

fun context (tc : HolbuildToolchain.t) args =
  let
    val _ =
      case args of
          [] => ()
        | ["--trknl"] => ()
        | _ => raise Error "usage: holbuild context [--trknl]"
    val project = load_project ()
    val resolution = {kernel_variant = #kernel_variant tc}
    val _ = HolbuildProjectGraph.resolve
              {project = project, resolution = resolution}
  in
    HolbuildProject.describe_with resolution project
  end

fun timed_phase name f = HolbuildToolchain.time_phase name f

fun configure_analyser_for_toolchain ({holdir, ...} : HolbuildToolchain.t) =
  HolbuildDependencies.configure_analyser_for_holdir holdir

fun begin_stat_cache _ _ =
  (* A portable stat record cannot establish file content identity, so this
     cache has no safe hit path.  Keep it disabled until a sound criterion is
     available; direct hashing avoids its stats, locks, and cache-file I/O. *)
  (HolbuildStatCache.clear_current_instance (); NONE)

fun emit_stat_cache_stats instance_opt =
  let
    val {hits, recomputes} =
      case instance_opt of
          SOME instance => HolbuildStatCache.stats instance
        | NONE => {hits = 0, recomputes = 0}
  in
    HolbuildToolchain.record_phase_detail 1 "build.stat_cache" (Time.fromMilliseconds 0)
      ["enabled=" ^ Bool.toString (Option.isSome instance_opt),
       "hits=" ^ Int.toString hits,
       "recomputes=" ^ Int.toString recomputes]
  end

fun finish_stat_cache instance_opt =
  (emit_stat_cache_stats instance_opt;
   (case instance_opt of
        SOME instance => (HolbuildStatCache.flush instance handle _ => ())
      | NONE => ());
   HolbuildStatCache.clear_current_instance ())

fun resolution_for_toolchain (tc : HolbuildToolchain.t) =
  {kernel_variant = #kernel_variant tc}

fun prepare_source_index phase_prefix resolution project =
  let
    val graph = timed_phase (phase_prefix ^ ".graph.resolve")
                  (fn () => HolbuildProjectGraph.resolve
                    {project = project, resolution = resolution})
    val scans = timed_phase (phase_prefix ^ ".policies.prevalidate")
                  (fn () => HolbuildSourceIndex.prevalidate_graph graph)
    val preparation = timed_phase (phase_prefix ^ ".generators.prepare")
                        (fn () => HolbuildPackagePrepare.prepare graph)
    val discovery = timed_phase (phase_prefix ^ ".inventory.construct")
                      (fn () => HolbuildSourceIndex.discover_prepared_with_inventories scans preparation)
    val components = timed_phase (phase_prefix ^ ".components.load")
                       (fn () => HolbuildComponentProvider.load
                         HolbuildComponentProvider.LiveProvider
                         {preparation = preparation, discovery = discovery})
  in
    {index = HolbuildComponentProvider.sources components,
     components = components}
  end

(* Under the project lock, before planning: empties the extra-output roots of
   dependencies whose source changed (HolbuildBuildExec.reset_extra_output_roots).
   Whether any was, which makes a source index prepared before stale. *)
fun reset_extra_output_roots resolution project =
  timed_phase "extra_outputs.reset"
    (fn () => not (null (HolbuildBuildExec.reset_extra_output_roots project
                           (HolbuildProjectGraph.resolve {project = project, resolution = resolution}))))

(* A theory script may write SML sources as extra outputs, as EmitML code does.
   A plan made before the theory runs has no node for such a source while it is
   missing, so the sources that use it build without it, and it hashes a stale
   one.  Builds the planned theories that declare such outputs, and returns
   true when the caller must plan again over the sources they wrote. *)
fun build_generated_source_owners build components holdir index plan =
  case HolbuildBuildPlan.generated_source_owners plan of
      [] => false
    | owners => (build (HolbuildBuildPlan.plan_targets components holdir index owners); true)

(* How many times one remote build resubmits its batch after a worker found
   a theory or blob missing, each time for a different one.  A dependency cone
   whose cached copies expired can take a round per layer to heal. *)
val max_resubmissions = 32

(* What a planned build does: build its targets, or export their uncached
   theories for remote execution. *)
datatype build_mode =
    BuildTargets
  | ExportActionSpecs of {upload : bool}
  | ExportRunSpecs of HolbuildBuildExec.run_request
  | RemoteRun of {request : HolbuildBuildExec.run_request, url : string option, fetch_only : bool,
                  outputs_dir : string, profile : string option, held : string list}
  | RemoteExec of {url : string, remote_only : bool, detach : bool, attach : string option, priority : int,
                   speculative_loading : int option}

(* The project root a remote batch names as its checkout: PROJECT's, or
   HOLBUILD_CHECKOUT_ROOT's when set, for a copy of a project (a scratch
   export) whose checks follow the original's last host and record. *)
fun checkout_root (project : HolbuildProject.t) =
  case OS.Process.getEnv "HOLBUILD_CHECKOUT_ROOT" of
      SOME root =>
        (* As a build run there finds it: with symbolic links resolved. *)
        if root = "" then #root project else (OS.FileSys.fullPath root handle OS.SysErr _ => root)
    | NONE => #root project

fun build_once_with_prepared_mode mode tc cli_jobs prepared ({dry_run, watch, force, use_cache, verify_cache, no_stat_cache, skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, fail_fast, all_checkpoints, proof_steps, new_ir, proof_scope, tactic_timeout, tactic_timeout_set, heavy_tactic_timeout, trace_steps, repl_on_failure, retain_debug_artifacts, warn_unreachable, emit_output_hashes, allow_cache_timeout_discrepancy, promote_preload, check_only}, targets) =
  let
    val project =
      case prepared of
          SOME {project, ...} => project
        | NONE => timed_phase "project.discover" load_project
    val resolution = resolution_for_toolchain tc
    val trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)
    (* Tracing builds collect proof traces, so by default they skip the proof
       development artifacts, as --skip-checkpoints --skip-proof-steps would.
       An explicit debugging flag turns back on what it needs. *)
    val debug_proof_steps = trace_steps orelse tactic_timeout_set orelse Option.isSome heavy_tactic_timeout orelse repl_on_failure orelse
                            proof_scope = HolbuildTacticTimeoutPolicy.ProofAll
    val (skip_checkpoints, proof_steps, new_ir) =
      if trknl then
        (skip_checkpoints orelse not repl_on_failure,
         proof_steps andalso debug_proof_steps,
         new_ir andalso debug_proof_steps)
      else (skip_checkpoints, proof_steps, new_ir)
    val _ = HolbuildStatus.set_retain_debug_artifacts retain_debug_artifacts
    val jobs = if repl_on_failure then 1 else effective_jobs project cli_jobs
    val _ = HolbuildDependencies.set_analyser_jobs jobs
    val _ =
      if HolbuildStatus.json_mode () andalso dry_run then
        raise Error "--json does not support build --dry-run yet"
      else if HolbuildStatus.json_mode () andalso trace_steps then
        raise Error "--json does not support --trace-steps until structured proof-step trace events exist"
      else if dry_run andalso trace_steps then
        raise Error "--trace-steps requires build execution; remove --dry-run"
      else if dry_run andalso repl_on_failure then
        raise Error "--repl-on-failure requires build execution"
      else if HolbuildStatus.json_mode () andalso repl_on_failure then
        raise Error "--json does not support --repl-on-failure"
      else if skip_checkpoints andalso repl_on_failure then
        raise Error "--repl-on-failure requires checkpoints; remove --skip-checkpoints"
      else if no_checkpoint_saves andalso repl_on_failure then
        raise Error "--repl-on-failure starts from the checkpoints a failure saves; remove --no-checkpoint-saves"
      else if not proof_steps andalso new_ir then
        raise Error "proof steps are required for proof IR; remove --skip-proof-steps"
      else if not proof_steps andalso tactic_timeout_set then
        raise Error "--tactic-timeout requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso Option.isSome heavy_tactic_timeout then
        raise Error "--heavy-tactic-timeout requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso proof_scope = HolbuildTacticTimeoutPolicy.ProofAll then
        raise Error "--proof-scope=all requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso trace_steps then
        raise Error "--trace-steps requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso repl_on_failure then
        raise Error "--repl-on-failure requires proof steps; remove --skip-proof-steps"
      else if check_only andalso emit_output_hashes then
        raise Error "--check-only writes no outputs to hash; remove --emit-output-hashes"
      else if check_only andalso trknl then
        raise Error "--check-only writes no proof traces; remove --trknl"
      else if check_only andalso repl_on_failure then
        raise Error "--check-only saves no checkpoints for a REPL to start from; remove --repl-on-failure"
      else ()
    val _ =
      if proof_scope = HolbuildTacticTimeoutPolicy.ProofAll andalso
         (force <> HolbuildBuildExec.ForceAll orelse use_cache) then
        warn "proof-scope=all only checks actions that execute; up-to-date and cache-restored actions are not checked; use --force=full --no-cache for a full audit"
      else ()
    val stat_cache = begin_stat_cache project no_stat_cache
    fun default_tactic_timeout () =
      case #build_tactic_timeout project of
          NONE => SOME 2.5
        | SOME timeout => timeout
    (* CHECKPOINT_TARGETS: the theories that save checkpoints as they run
       (checkpoint_targets_for), whatever FORCE_TARGETS this pass forces.
       CHECK_ONLY_TARGETS: the theories built for their verdict alone
       (check_only_targets_for). *)
    fun build_options_for index entry_plan plan force_targets checkpoint_targets check_only_targets =
      {use_cache = use_cache,
       verify_cache = verify_cache,
       force = force,
       force_targets = force_targets,
       checkpoint_targets = checkpoint_targets,
       check_only_targets = check_only_targets,
       fail_fast = fail_fast,
       all_checkpoints = all_checkpoints,
       skip_checkpoints = skip_checkpoints,
       no_checkpoint_saves = no_checkpoint_saves,
       checkpoint_seconds = checkpoint_seconds,
       proof_steps = proof_steps,
       new_ir = new_ir,
       proof_scope = proof_scope,
       heavy_tactic_timeout = heavy_tactic_timeout,
       node_tactic_timeouts =
         let
           (* Resolve all manifest entries even when CLI policy wins, so invalid
              configuration is never hidden by an invocation override. *)
           val node_local = HolbuildTacticTimeoutPolicy.theory_timeouts project index plan
         in
           if not proof_steps then HolbuildTacticTimeoutPolicy.no_timeouts
           else if tactic_timeout_set then
             HolbuildTacticTimeoutPolicy.plan_timeouts proof_scope project plan tactic_timeout
           else
             let
               val selected =
                 HolbuildTacticTimeoutPolicy.combine_timeouts
                   (HolbuildTacticTimeoutPolicy.plan_timeouts proof_scope project plan
                      (default_tactic_timeout ()))
                   (HolbuildTacticTimeoutPolicy.entry_timeouts project index plan)
               val explicit =
                 case entry_plan of
                     NONE => HolbuildTacticTimeoutPolicy.no_timeouts
                   | SOME explicit_plan =>
                       HolbuildTacticTimeoutPolicy.entry_timeouts project index explicit_plan
             in
               HolbuildTacticTimeoutPolicy.replace_timeouts
                 (HolbuildTacticTimeoutPolicy.combine_timeouts selected explicit)
                 node_local
             end
         end,
       trace_steps = trace_steps,
       repl_on_failure = repl_on_failure,
       emit_output_hashes = emit_output_hashes,
       allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy,
       trknl = trknl,
       restore_only = (case mode of RemoteExec {remote_only, ...} => remote_only | _ => false),
       promote_preload = promote_preload}
    (* Whether the locked reset emptied an extra-output root that PREPARED,
       made outside the lock, had read. *)
    val prepared_stale = ref false
    fun with_lock label f =
      HolbuildBuildExec.with_project_lock project label
        (fn () => (if reset_extra_output_roots resolution project then prepared_stale := true else ();
                   f ()))
    fun prepared_sources () =
      case (prepared, !prepared_stale) of
          (SOME {index, components, ...}, false) => {index = index, components = components}
        | _ => prepare_source_index "build" resolution project
    type planned =
      {index : HolbuildSourceIndex.t, targets : string list, entry_plan : HolbuildBuildPlan.t option,
       plan : HolbuildBuildPlan.t, toolchain_key : string,
       components : HolbuildComponentProvider.project_components option}
    fun entry_targets index =
      if proof_steps then map #2 (HolbuildTacticTimeoutPolicy.explicit_entries project index) else []
    fun prepare_plan {index, components} =
      let
        val requested_targets = targets
        val targets = timed_phase "targets.default" (fn () => default_build_targets resolution project index requested_targets)
        val _ = reject_object_targets targets
        val plan = timed_phase "build.plan" (fn () => build_target_plan resolution components (#holdir tc) project index requested_targets targets)
        val entry_plan =
          case entry_targets index of
              [] => NONE
            | entry_targets =>
                SOME (timed_phase "entry_timeout.plan"
                        (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index entry_targets))
        val toolchain_key = timed_phase "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
      in
        {index = index, targets = targets, entry_plan = entry_plan, plan = plan,
         toolchain_key = toolchain_key, components = SOME components}
      end
    fun action_toolchain_key toolchain_key = HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)
    (* The build's targets, or every root-package theory when it has none. *)
    fun checkpoint_targets_for index targets =
      if null targets then HolbuildSourceIndex.root_package_targets index project else targets
    (* Under --check-only, the targets no other target depends on: the
       others are built in full, as what those load. *)
    fun check_only_targets_for index plan targets =
      if not check_only then []
      else
        let
          val targets = checkpoint_targets_for index targets
          fun selected node = List.exists (fn target => target = HolbuildBuildPlan.logical_name node) targets
          val needed =
            List.concat (map (HolbuildBuildPlan.transitive_project_deps plan)
                             (List.filter selected (HolbuildBuildPlan.selected_nodes plan)))
        in
          List.filter (fn target => not (List.exists (fn dep => HolbuildBuildPlan.logical_name dep = target) needed))
            targets
        end
    (* The input keys of a plan, which the plan keeps for execution.  Only
       for plans whose theories that write SML sources are up to date: until
       those run, an extra input naming such a source may not exist. *)
    fun input_keys ({plan, toolchain_key, ...} : planned) options =
      HolbuildBuildPlan.input_keys (HolbuildBuildExec.build_config_lines_for_node options project)
        (action_toolchain_key toolchain_key) plan
    (* The plan, its build options, and its input keys, computed once on
       first use: every pass over the plan takes the same keys. *)
    fun with_options (planned as {index, targets, entry_plan, plan, ...}) =
      let
        val options =
          timed_phase "build.options"
            (fn () => build_options_for index entry_plan plan targets (checkpoint_targets_for index targets)
                        (check_only_targets_for index plan targets))
        val known = ref NONE
        fun keys () =
          case !known of
              SOME keys => keys
            | NONE => let val keys = input_keys planned options in known := SOME keys; keys end
      in
        (planned, options, keys)
      end
    fun warn_unreachable_for ({index, plan, ...} : planned) =
      if warn_unreachable andalso null targets then
        warn_unreachable_root_scripts resolution project index plan
      else ()
    (* The first theory that writes SML sources and is not up to date, whose
       sources a plan cannot yet hold as they will be.  KEYS are computed
       only once every such theory's outputs exist, since an extra input
       may name one. *)
    fun stale_source_owner ({plan, toolchain_key, ...} : planned, options, keys) =
      let
        val owners = HolbuildBuildPlan.generated_source_owner_nodes plan
        fun outputs_exist owner =
          List.all (fn declaration => OS.FileSys.access (HolbuildBuildPlan.extra_output_path owner declaration, []))
            (#extra_outputs (HolbuildBuildPlan.dependencies plan owner))
      in
        case List.find (not o outputs_exist) owners of
            SOME owner => SOME owner
          | NONE =>
              List.find (not o HolbuildBuildExec.node_is_up_to_date options project plan (keys ()) toolchain_key)
                owners
      end
    (* The plan record's write when its planner deferred it: remote_build
       runs it once its batch is submitted, off the path to the POST. *)
    val pending_plan_write = ref (fn () => ())
    (* The plan record of the last plan, as written or as restored unchanged. *)
    val last_plan_record = ref (NONE : HolbuildPlanRecord.t option)
    (* Set when a check reports its fast batch's failure without a plan:
       the plan started meanwhile writes no record. *)
    val plan_dropped = ref false
    (* Set while the plan started at submit is made: its record's write
       waits for the check to keep the plan, in check mode too. *)
    val planning_ahead = ref false
    fun write_pending_plan () =
      let val write = !pending_plan_write
      in pending_plan_write := (fn () => ()); if !plan_dropped then () else write () end
    (* Plans from the record when it holds; AFTER_OWNERS plans again, in
       full, once the theories that write SML sources have run.  With
       DEFER_WRITE the record's write waits for write_pending_plan. *)
    fun plan_with_record defer_write after_owners =
      let
        val start_ns = Time.toNanoseconds (Time.now ())
        (* A generator that runs while planning can rewrite a file planning
           already read, so such a plan is neither restored nor recorded. *)
        val generator_runs = !HolbuildGenerators.runs
        fun generator_ran () = !HolbuildGenerators.runs <> generator_runs
        val record_mode = HolbuildPlanRecord.mode ()
        val _ = last_plan_record := NONE
        val graph = timed_phase "build.graph.resolve"
                      (fn () => HolbuildProjectGraph.resolve {project = project, resolution = resolution})
        val record_dir = HolbuildPlanRecord.record_dir project
        val fingerprint = HolbuildPlanRecord.fingerprint
                            {project = project, graph = graph, holdir = #holdir tc,
                             kernel_variant = #kernel_variant tc, targets = targets}
        fun say text = if HolbuildStatus.verbose_mode () then HolbuildStatus.message_stderr ("holbuild: plan: " ^ text ^ "\n") else ()
        val attempt =
          case record_mode of
              HolbuildPlanRecord.Off => HolbuildPlanRecord.Fallback "plan record is off"
            | _ =>
              if after_owners then HolbuildPlanRecord.Fallback "theories that write SML sources ran"
              else timed_phase "plan.record" (fn () =>
                     HolbuildPlanRecord.restore
                       {dir = record_dir, graph = graph, tc = tc, fingerprint = fingerprint, start_ns = start_ns,
                        targets_of = if null targets then NONE
                                     else SOME (fn index =>
                                                  let val expanded = default_build_targets resolution project index targets
                                                  in reject_object_targets expanded handle Error msg => raise HolbuildSourceIndex.Error msg;
                                                     expanded
                                                  end)})
        fun context {members, dirs, stamps, index, targets, toolchain_key} : HolbuildPlanRecord.context =
          {fingerprint = fingerprint, start_ns = start_ns,
           toolchain = {hol = HolbuildToolchain.hol tc, state = HolbuildToolchain.base_state tc, key = toolchain_key},
           action_toolchain_key = action_toolchain_key toolchain_key,
           graph = graph, members = members, dirs = dirs, stamps = stamps, index = index, targets = targets}
        fun write context prior plan keys =
          let
            val (built, written) =
              timed_phase "plan.record.build" (fn () => HolbuildPlanRecord.writer record_dir context prior plan keys)
            fun write_now () =
              case timed_phase "plan.record.write" written of
                  HolbuildPlanRecord.Written => ()
                | HolbuildPlanRecord.NotWritten reason => say ("plan record not written: " ^ reason)
          in
            if generator_ran () then say "plan record not written: a generator ran"
            else
              (last_plan_record := built;
               (* Check mode compares records as it goes. *)
               if defer_write andalso (record_mode <> HolbuildPlanRecord.Check orelse !planning_ahead)
               then pending_plan_write := write_now
               else write_now ())
          end
        (* Check mode plans in full only to compare, and keeps the record
           the restored plan wrote, so the suite reads such records back. *)
        fun full {reason, record} =
          let
            val _ = say ("full (" ^ reason ^ ")")
            val members = HolbuildPlanRecord.member_kinds graph
            val planned as ({index, targets, plan, toolchain_key, ...}, _, keys) =
              with_options (prepare_plan (prepare_source_index "build" resolution project))
            fun record_plan () =
              case stale_source_owner planned of
                  SOME owner =>
                    say ("plan record not written: " ^ HolbuildBuildPlan.logical_name owner ^
                         " writes SML sources and is not up to date")
              | NONE =>
                  write (context {members = members,
                                  dirs = HolbuildPlanRecord.watched_dirs graph (rev (!HolbuildSourceIndex.observed_dirs)),
                                  stamps = Binarymap.mkDict String.compare, index = index,
                                  targets = targets, toolchain_key = toolchain_key})
                    NONE plan (keys ())
            val _ = if record then record_plan () else ()
          in
            planned
          end
        fun restored {index, targets, plan, toolchain_key, changed, reresolved, sliced, record, stamps, rehashed} =
          let
            (* With every root that has its own tactic timeout selected, the
               plan holds each such root's closure, which is all the entry
               plan would add. *)
            val entry_plan =
              case entry_targets index of
                  [] => NONE
                | entry_targets =>
                    if List.all (fn target => List.exists (fn node => HolbuildBuildPlan.logical_name node = target)
                                                          (HolbuildBuildPlan.selected_nodes plan))
                                entry_targets
                    then SOME plan
                    else raise HolbuildPlanRecord.Fall "a root with its own tactic timeout is not selected"
            val planned =
              with_options {index = index, targets = targets, entry_plan = entry_plan, plan = plan,
                            toolchain_key = toolchain_key, components = NONE}
            val keys = #3 planned ()
            (* The record's generated sources hold only while their writers
               would not run again. *)
            val _ =
              case stale_source_owner planned of
                  SOME owner =>
                    raise HolbuildPlanRecord.Fall (HolbuildBuildPlan.logical_name owner ^
                                                   " writes SML sources and is not up to date")
                | NONE => ()
            val _ = if generator_ran () then raise HolbuildPlanRecord.Fall "a generator ran" else ()
            val changed_keys = HolbuildPlanRecord.changed_keys record index plan keys
            val _ = say ("from record (" ^ Int.toString rehashed ^ " files rehashed, " ^
                         Int.toString changed_keys ^ " keys changed" ^
                         (if reresolved then ", dependencies re-resolved" else "") ^
                         (if sliced then ", sliced from other targets' plan)" else ")"))
            val _ =
              if changed orelse changed_keys > 0 orelse sliced then
                write (context {members = #members record,
                                dirs = map (fn {path, entries, ...} =>
                                              (path, Binarymap.peek(stamps, path), entries)) (#dirs record),
                                stamps = stamps, index = index, targets = targets,
                                toolchain_key = toolchain_key})
                  (if reresolved orelse sliced then NONE else SOME record) plan keys
              else last_plan_record := SOME record
          in
            (* Check mode builds from the record too, once full planning agrees. *)
            case record_mode of
                HolbuildPlanRecord.Check =>
                  let val from_full = full {reason = "checking the plan record", record = false}
                  in HolbuildPlanRecord.compare ((#1 planned, keys), (#1 from_full, #3 from_full ())) end
              | _ => ();
            planned
          end
      in
        case attempt of
            HolbuildPlanRecord.Fallback reason => full {reason = reason, record = record_mode <> HolbuildPlanRecord.Off}
          | HolbuildPlanRecord.Restored restored_plan =>
              restored restored_plan
              handle HolbuildPlanRecord.Fall reason => full {reason = reason, record = true}
      end
    (* Plans the build, from the plan record when it applies; with
       DEFER_WRITE the record's write waits for write_pending_plan. *)
    fun plan_build_with defer_write =
      let
        val planned as (sources, _, _) =
          case prepared of
              SOME _ => with_options (prepare_plan (prepared_sources ()))
            | NONE => if watch then with_options (prepare_plan (prepared_sources ())) else plan_with_record defer_write false
      in
        warn_unreachable_for sources;
        planned
      end
    fun plan_build () = plan_build_with false
    fun describe_dry_run () =
      let val ({plan, toolchain_key, ...}, build_options, _) = plan_build ()
      in
        timed_phase "dry_run.describe"
          (fn () => HolbuildBuildPlan.describe (HolbuildBuildExec.build_config_lines_for_node build_options project)
                      (action_toolchain_key toolchain_key) plan)
      end
    fun execute_build () =
      let
        fun execute (options, plan, toolchain_key) =
          timed_phase "build.execute"
            (fn () => HolbuildBuildExec.build options tc project plan toolchain_key jobs)
        val initial as ({index, entry_plan, plan, toolchain_key, components, ...}, initial_options, _) = plan_build ()
        fun build_owners owner_plan =
          execute (build_options_for index entry_plan owner_plan [] (#checkpoint_targets initial_options) [], owner_plan, toolchain_key)
        fun replan () =
          if Option.isSome prepared orelse watch
          then with_options (prepare_plan (prepare_source_index "build" resolution project))
          else plan_with_record false true
        fun prepare_requested () =
          case components of
              (* A restored plan already holds the writers' current sources. *)
              NONE => initial
            | SOME components =>
                if build_generated_source_owners build_owners components (#holdir tc) index plan then
                  let val replanned as (planned, _, _) = replan ()
                  in warn_unreachable_for planned; replanned end
                else initial
        val ({plan = actual, toolchain_key = actual_key, ...}, actual_options, _) =
          prepare_requested () handle e => (HolbuildCommandSummary.observe_plan project plan; raise e)
        val _ = HolbuildCommandSummary.observe_plan project actual
      in
        execute (actual_options, actual, actual_key)
      end
    fun export_action_specs upload () =
      let val ({plan, toolchain_key, ...}, build_options, keys) = plan_build ()
      in
        timed_phase "action_spec.export"
          (fn () => HolbuildBoundedOutput.print (#batch (HolbuildBuildExec.export_action_specs build_options tc project plan (keys ()) toolchain_key jobs
                             {upload = upload, keep_specs = true, local_resumable = false, forced = [], skip = [], defer = false,
                              publish = [], ledger = false, named_targets = not (null targets)})))
      end
    fun run_with_stat_cache f =
      let val result = f ()
      in finish_stat_cache stat_cache; result end
      handle e => (finish_stat_cache stat_cache; raise e)
    fun planned_runs () =
      if null targets then NONE
      else
        let val ({plan, toolchain_key, ...}, options, _) = plan_build ()
        in SOME {options = options, plan = plan, toolchain_key = toolchain_key} end
    fun export_run_specs request () =
      let
        val {lines, refused} =
          timed_phase "run_action.export"
            (fn () => HolbuildBuildExec.export_run_specs tc project (planned_runs ()) jobs request)
      in
        List.app (fn line => print (line ^ "\n")) lines;
        if refused then raise Error "run-action: some targets aren't built; see above" else ()
      end
    (* Runs the request's runs the remote cache lacks on remote workers, as
       one batch, then fetches every run's outputs into outputs_dir and
       prints a line per run.  A run never runs here. *)
    fun remote_run {request, url, fetch_only, outputs_dir, profile, held} () =
      let
        val outputs = #outputs request
        fun run_keys runs = Binaryset.addList (Binaryset.empty String.compare,
                                               map (fn ({run_key, ...} : HolbuildBuildExec.run) => run_key) runs)
        fun has keys ({run_key, ...} : HolbuildBuildExec.run) = Binaryset.member (keys, run_key)
        val held_keys = Binaryset.addList (Binaryset.empty String.compare, held)
        (* Why the runs didn't all end, and whether a later try may succeed. *)
        val stopped : (string * bool) option ref = ref NONE
        val (remote, runs, uncached, {exported, refused}) =
          with_lock "run-action"
            (fn () => run_with_stat_cache (fn () =>
              let
                val {remote, runs, export} =
                  timed_phase "run_action.plan"
                    (fn () => HolbuildBuildExec.plan_runs tc project (planned_runs ()) jobs {keep_specs = false} request)
                val uncached =
                  if fetch_only then []
                  else
                    HolbuildBuildExec.failing_on_pool remote jobs "checking remote cache" "runs"
                      (fn remote => fn ({run_key, ...} : HolbuildBuildExec.run) =>
                          HolbuildBuildExec.run_already_done remote run_key outputs)
                      (List.filter (not o has held_keys) runs)
                val exported =
                  case (uncached, url) of
                      ([], _) => {exported = [], refused = []}
                    | (_, NONE) => raise Error "internal error: run-action has runs to submit but no coordinator"
                    | (_, SOME _) =>
                        timed_phase "run_action.export" (fn () => export uncached)
                        handle HolbuildBuildExec.Error reason =>
                          (stopped := SOME (reason, true); {exported = [], refused = []})
              in (remote, runs, uncached, exported) end))
        (* The latest state, failure and log of each run in the batch. *)
        val uncached_keys = run_keys uncached
        val refused_keys = run_keys refused
        val states = ref (Redblackmap.mkDict String.compare)
        fun submit_and_follow url exported =
          let
            val batch =
              String.concatWith "\n"
                (HolbuildBuildExec.action_batch_header ::
                 map (fn ({name, run_key, ...} : HolbuildBuildExec.run, spec_sha256) =>
                         String.concatWith " "
                           ["action", run_key, HolbuildRemoteCache.remote_action_key run_key, spec_sha256, name])
                     exported) ^ "\n"
            val query = "?class=run" ^ (case profile of SOME p => "&profile=" ^ p | NONE => "")
            fun on_change (key, state, failure, log, _) = states := Redblackmap.insert (!states, key, (state, failure, log))
          in
            (* A run never runs here, so an unreachable coordinator is waited for. *)
            case HolbuildRemoteExec.submit_with_query true url query (#maxheap tc) NONE batch of
                HolbuildRemoteExec.Refused reason => stopped := SOME (reason, true)
              | HolbuildRemoteExec.Ok batch_id =>
                  HolbuildRemoteExec.while_followed url batch_id (fn () =>
                  let
                    val _ = HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n")
                    val batch = "batch " ^ batch_id
                    val (outcome, _) = HolbuildRemoteExec.follow url batch_id on_change
                  in
                    case outcome of
                        HolbuildRemoteExec.Done => ()
                      | HolbuildRemoteExec.Failed (reason, _) => stopped := SOME (batch ^ " " ^ reason, true)
                      | HolbuildRemoteExec.Cancelled _ => stopped := SOME (batch ^ " cancelled", false)
                      | HolbuildRemoteExec.Unfollowable reason =>
                          stopped := SOME (batch ^ " " ^ reason ^
                                           (if HolbuildRemoteExec.cancel url batch_id then ", cancelled the batch"
                                            else ""),
                                           true)
                      | HolbuildRemoteExec.Unreachable reason =>
                          stopped := SOME (reason ^ "; " ^ batch ^ " is left running", true)
                  end)
          end
        val _ =
          case (exported, url) of
              ([], _) => ()
            | (_, SOME url) => submit_and_follow url exported
            | (_, NONE) => raise Error "internal error: run-action has runs to submit but no coordinator"
        fun ended_as ({run_key, ...} : HolbuildBuildExec.run) =
          case Redblackmap.peek (!states, run_key) of
              SOME ("done", _, _) => "done"
            | SOME ("failed", failure, _) => "failed " ^ Option.getOpt (failure, "unknown")
            | _ => "missing"
        val ended =
          map (fn run =>
                  (run,
                   if has held_keys run then "held"
                   else if fetch_only orelse not (has uncached_keys run) then "cached"
                   else if has refused_keys run then "missing"
                   else ended_as run))
              runs
        val to_fetch = List.mapPartial (fn (run, status) =>
                                           if status <> "missing" andalso status <> "held" then SOME run
                                           else NONE)
                                       ended
        (* A fetch that raises (an output directory it can't write, say)
           counts as not fetched; its error is raised once every line is out. *)
        val fetches = map (fn run => (run, ref NONE)) to_fetch
        val not_fetched =
          map #1 (HolbuildBuildExec.failing_on_pool remote jobs "fetching from remote cache" "runs"
                    (fn remote => fn (run, error) =>
                        (case Redblackmap.peek (!states, #run_key run) of
                             SOME ("failed", _, log) =>
                               (HolbuildBuildExec.fetch_failed_run remote outputs_dir run log; true)
                           | SOME ("done", _, _) =>
                               (* A worker just put it, maybe on its own node only. *)
                               HolbuildRemoteCache.required (fn () =>
                                 HolbuildBuildExec.fetch_run remote outputs_dir outputs run)
                           | _ => HolbuildBuildExec.fetch_run remote outputs_dir outputs run)
                        handle e => (error := SOME e; false))
                    fetches)
        val not_fetched_keys = run_keys not_fetched
        val fetch_error = List.find Option.isSome (map (! o #2) fetches)
        (* Without --fetch-only every run listed ended, so one that didn't
           fetch was lost on the way, which a later try may not lose. *)
        val _ =
          case (not_fetched, !stopped) of
              (_ :: _, NONE) =>
                if fetch_only then ()
                else stopped := SOME ("could not fetch the outputs of " ^ Int.toString (length not_fetched) ^
                                      " runs from the remote cache", true)
            | _ => ()
      in
        List.app (fn (run as {name, run_key, ...} : HolbuildBuildExec.run, status) =>
                     print (String.concatWith " "
                              [name, run_key, if has not_fetched_keys run then "missing" else status] ^ "\n"))
                 ended;
        (case fetch_error of SOME (SOME e) => raise e | _ => ());
        case !stopped of
            SOME (reason, true) =>
              (HolbuildHolSharedCache.local_build_needed := true;
               raise Error ("remote execution: " ^ reason))
          | SOME (reason, false) => raise Error ("remote execution: " ^ reason)
          | NONE =>
              if null refused then ()
              else raise Error "run-action: some targets aren't built; see above"
      end
    (* Theories the remote cache lacks go to the coordinator as a batch; once
       it finishes, the ordinary build restores them from the remote cache. *)
    fun remote_build {url, remote_only, detach, attach, priority, speculative_loading} =
      let
        val _ =
          if Option.isSome (HolbuildRemoteCacheConfig.url ()) then ()
          else raise Error "--remote-exec needs a remote cache: pass --remote-cache URL"
        (* A check of one named theory runs the re-submit record's fast path
           first: when it is ready, its batch is sent before planning, and the
           plan is made while the batch runs. *)
        val _ =
          if Option.isSome attach orelse detach orelse Option.isSome prepared orelse watch orelse
             length targets <> 1 orelse HolbuildPlanRecord.mode () = HolbuildPlanRecord.Off
          then ()
          else
            HolbuildResubmit.start (fn () =>
              let val graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution}
              in
                {project = project, graph = graph, tc = tc,
                 fingerprint = HolbuildPlanRecord.fingerprint
                                 {project = project, graph = graph, holdir = #holdir tc,
                                  kernel_variant = #kernel_variant tc, targets = targets}}
              end)
        fun submit_batch batch =
          let
            val submit_start = Time.now ()
            fun submit_line status =
              HolbuildToolchain.phase_line
                {name = "remote_exec.submit", status = status, start = submit_start, finish = Time.now ()}
            val response =
              HolbuildRemoteExec.submit_with_query (remote_only orelse detach) url
                (case (if fail_fast then ["fail_fast=true"] else []) @
                      (if priority = 0 then [] else ["priority=" ^ Int.toString priority]) @
                      (case speculative_loading of
                           SOME n => ["speculative_loading=" ^ Int.toString n]
                         | NONE => []) of
                     [] => ""
                   | params => "?" ^ String.concatWith "&" params)
                (#maxheap tc) (SOME (HolbuildRemoteExec.checkout_id (checkout_root project))) batch
              handle e => (HolbuildToolchain.append_timing (submit_line "fail"); raise e)
          in
            (response, submit_line (case response of HolbuildRemoteExec.Refused _ => "refused" | _ => "ok"))
          end
        val fast_batch =
          HolbuildResubmit.send
            {spec_dir = OS.Path.concat (HolbuildProject.artifact_root project, ".holbuild/action-specs"), jobs = jobs}
            (fn batch =>
               let val (response, timing) = submit_batch batch
               in
                 (* Registered first, until its follow ends, so that an
                    interrupt from now on cancels it. *)
                 (case response of
                      HolbuildRemoteExec.Ok batch_id => HolbuildRemoteExec.register url batch_id
                    | HolbuildRemoteExec.Refused _ => ());
                 HolbuildToolchain.append_timing timing;
                 (* Once accepted, the batch is the fast path's whatever its
                    announcement does. *)
                 (case response of
                      HolbuildRemoteExec.Ok batch_id =>
                        (HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n")
                         handle Thread.Interrupt => raise Thread.Interrupt | _ => ())
                    | HolbuildRemoteExec.Refused _ => ());
                 response
               end)
        fun finished {built, total} =
          if total = 0 then "the coordinator reported no theories"
          else "remote workers finished " ^ Int.toString built ^ " of " ^ Int.toString total ^ " theories"
        (* Whether a follow left the batch running. *)
        fun live (HolbuildRemoteExec.Unfollowable _, _) = true
          | live (HolbuildRemoteExec.Unreachable _, _) = true
          | live _ = false
        (* An unsampled fast batch is followed at once, while the plan is
           made (a sampled one is compared with the full path's export
           first): what its follow collected for the tail, and where the
           proof units are in its script, worked out meanwhile. *)
        (* The plan, made while the fast batch is followed, and the check of
           what the restore after it would find up to date, started once the
           plan sends the same action.  A check whose batch fails without a
           plan drops both. *)
        val settled_ahead = ref NONE
        val ahead_mutex = Mutex.mutex ()
        fun with_ahead f = (Mutex.lock ahead_mutex; (f () before Mutex.unlock ahead_mutex)
                            handle e => (Mutex.unlock ahead_mutex; raise e))
        fun plan_ahead input_key () =
          let
            val _ = HolbuildHolSharedCache.wait_test_gate "HOLBUILD_TEST_RESUBMIT_PLAN_GATE"
            val planned as ({plan, toolchain_key, ...}, build_options, keys) =
              (planning_ahead := true; plan_build_with true before planning_ahead := false)
              handle e => (planning_ahead := false; raise e)
            fun settle () =
              case HolbuildBuildPlan.root_nodes plan of
                  [root] =>
                    let val keys = keys ()
                    in
                      if null (HolbuildBuildPlan.generated_source_owners plan) andalso
                         HolbuildBuildPlan.input_key_for keys root = input_key
                      then settled_ahead :=
                             SOME (HolbuildBuildExec.start_settled_check
                                     (HolbuildBuildExec.remote_restore_options true build_options) tc project plan
                                     keys toolchain_key jobs [input_key] [])
                      else ()
                    end
                | _ => ()
          in
            with_ahead (fn () => if !plan_dropped then () else settle ());
            planned
          end
        fun drop_ahead planning =
          (with_ahead (fn () =>
             (plan_dropped := true;
              Option.app (fn {settled, ...} => ignore (settled ())) (!settled_ahead);
              settled_ahead := NONE));
           #stop planning ())
        val fast_followed =
          case (fast_batch, HolbuildResubmit.ready ()) of
              (SOME batch_id, SOME ready) =>
                if HolbuildResubmit.comparing () then NONE
                else
                  let
                    val spec = HolbuildBuildExec.parse_action_spec (#text ready)
                    val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
                    val spans = HolbuildBuildExec.start_in_background
                                  (fn () => HolbuildBuildExec.spec_failure_spans spec (#script ready))
                    val planning = HolbuildBuildExec.start_in_background (plan_ahead (#input_key ready))
                    val logs = ref []
                    val seen = ref []
                    val misfit = ref false
                    val done = ref []
                    fun on_change (key, state, _, log, detail) =
                      (HolbuildResubmit.observe_action (key, state);
                       logs := List.filter (fn (k, _) => k <> key) (!logs);
                       if state = "cancelled" then () else seen := (key, log) :: List.filter (fn (k, _) => k <> key) (!seen);
                       if state = "done" then (done := key :: !done; logs := (key, log) :: !logs) else ();
                       case detail of
                           SOME text =>
                             if Option.isSome (HolbuildStatus.find_substring "does not match its parents" text)
                             then misfit := true else ()
                         | NONE => ())
                    val result =
                      HolbuildRemoteExec.while_followed url batch_id (fn () =>
                        timed_phase "remote_exec.follow" (fn () => HolbuildRemoteExec.follow url batch_id on_change))
                      handle e => (#stop spans (); drop_ahead planning; raise e)
                  in
                    SOME {batch_id = batch_id, ready = ready, spec = spec, spans = spans, planning = planning,
                          collected = {result = result, logs = rev (!logs), seen = !seen, misfit = !misfit, done = !done}}
                  end
            | _ => NONE
        (* A proof failure of the fast batch's action, the batch's only one,
           with nothing else built, is reported from the record alone: no
           plan, and no restore of the theory's ancestors.  Otherwise the
           check plans and its tail takes what the follow collected. *)
        val _ =
          case fast_followed of
              SOME {batch_id, ready, spec, spans, planning, collected = {result, ...}} =>
                ((case result of
                      (HolbuildRemoteExec.Failed (reason, [{input_key, kind, log_sha256 = SOME sha, ...}]),
                       progress as {built = 0, ...}) =>
                        (* A source the cone check rehashed may differ from
                           what .holbuild/command-sources holds, as when it went
                           back to the record's content after another build saw
                           it changed: only a plan says what changed then. *)
                        if input_key <> #input_key ready orelse not (kind = "proof" orelse kind = "tactic-timeout") orelse
                           not (#stamps_held ready) orelse
                           (HolbuildHash.file_sha256 (#script ready) handle _ => "") <> #hash ready
                        then ()
                        else
                          let
                            val error =
                              HolbuildBuildExec.spec_proof_failure project spec (#script ready) (fn () => #1 (#wait spans ()))
                                {kind = kind, log_sha256 = sha}
                              handle Thread.Interrupt => raise Thread.Interrupt | _ => NONE
                            val package = #package spec
                            val path = #path (#source spec)
                            val name = #logical spec
                            (* As HolbuildBuildPlan keys the theory's node. *)
                            val key = package ^ "\000" ^ path ^ "\000" ^ name
                          in
                            case error of
                                NONE => ()
                              | SOME error =>
                                  if HolbuildCommandSummary.observe_resubmit_plan project
                                       {root_key = key, package = package, path = path, name = name, hash = #hash ready,
                                        selected = #selected (#plan_size ready), universe = #universe (#plan_size ready)}
                                  then
                                    (drop_ahead planning;
                                     ignore (HolbuildResubmit.confirm_plan input_key);
                                     HolbuildStatus.message_stderr
                                       ("holbuild: remote execution: batch " ^ batch_id ^ " " ^ reason ^ "; " ^
                                        finished progress ^ "\n");
                                     HolbuildStatus.report_remote_failure key name (HolbuildBuildExec.build_error_message error)
                                       (HolbuildBuildExec.build_error_debug_artifacts error);
                                     HolbuildBuildExec.raise_build_failures [(name, error)])
                                  else ()
                          end
                    | _ => ());
                 #stop spans ();
                 (* Registered again, for an interrupt from now on to cancel it. *)
                 if live result then HolbuildRemoteExec.register url batch_id else ())
            | NONE => ()
        (* The plan, and the fast path's batch if the plan sends the same
           action; else that batch is cancelled, unless its follow saw it
           end, for the full path to send its own, and the decline noted. *)
        (* Registered until its cancel answers, for an interrupt then to cancel it. *)
        fun cancel_fast batch_id =
          case fast_followed of
              SOME {collected = {result, ...}, ...} =>
                if live result then (ignore (HolbuildRemoteExec.cancel url batch_id); HolbuildRemoteExec.unregister ())
                else ()
            | NONE => (ignore (HolbuildRemoteExec.cancel url batch_id); HolbuildRemoteExec.unregister ())
        fun confirm (planned as ({plan, ...}, _, keys)) =
          let
            fun drop reason =
              case fast_batch of
                  SOME batch_id => (HolbuildResubmit.note_decline reason; cancel_fast batch_id; NONE)
                | NONE => (HolbuildResubmit.stop (); NONE)
            val confirmed =
              case HolbuildBuildPlan.root_nodes plan of
                  [root] =>
                    if not (null (HolbuildBuildPlan.generated_source_owners plan)) then
                      drop "the plan has theories that write SML sources"
                    else
                      (case fast_batch of
                           SOME batch_id =>
                             if HolbuildResubmit.confirm_plan (HolbuildBuildPlan.input_key_for (keys ()) root)
                             then SOME batch_id
                             else (cancel_fast batch_id; NONE)
                         | NONE => NONE)
                | _ => drop "the plan has more than one root"
          in
            (planned, confirmed)
          end
        val (({index, entry_plan, plan, toolchain_key, components, ...}, build_options, keys), fast_batch) =
          (case fast_followed of
               SOME {planning, ...} => confirm (#1 (#wait planning ()))
             | NONE => (HolbuildHolSharedCache.wait_test_gate "HOLBUILD_TEST_RESUBMIT_PLAN_GATE";
                        confirm (plan_build_with true)))
          handle Thread.Interrupt => raise Thread.Interrupt
               | e => ((case fast_batch of
                            SOME batch_id => (HolbuildResubmit.note_decline "planning failed"; cancel_fast batch_id)
                          | NONE => ());
                       raise e)
        (* The check started ahead serves the restore after the fast batch
           only when the plan kept that batch. *)
        val fast_settled =
          let
            val started = with_ahead (fn () => !settled_ahead before settled_ahead := NONE)
            fun stopped () = (Option.app (fn {settled, ...} => ignore (settled ())) started; NONE)
          in
            case (fast_batch, fast_followed) of
                (SOME batch_id, SOME {batch_id = followed, ...}) => if batch_id = followed then started else stopped ()
              | _ => stopped ()
          end
        (* Writes the re-submit record of the check whose batch held only EXPORTED. *)
        fun write_resubmit_record plan plan_record exported =
          HolbuildResubmit.write project plan_record
            {selected = length (HolbuildBuildPlan.selected_nodes plan), universe = length (HolbuildBuildPlan.universe_nodes plan)}
            {runtime = HolbuildBuildExec.runtime_identity (), action_toolchain_key = action_toolchain_key toolchain_key}
            exported
          handle Thread.Interrupt => raise Thread.Interrupt
               | e => if HolbuildStatus.verbose_mode ()
                      then HolbuildStatus.message_stderr ("holbuild: re-submit record not written: " ^ General.exnMessage e ^ "\n")
                      else ()
        (* FAST: the batch the re-submit record's fast path sent, which the
           plan's tail follows in place of its own export. *)
        fun remote_build_plan (build_options, plan, keys, toolchain_key) attach fast =
          let
            (* The theories the last export deferred: they wait for their
               dependencies' batch, then for early cutoff to settle them. *)
            val deferred = ref []
            (* The theories an earlier pass deferred: whatever settled them,
               a later batch makes sure the remote cache has them. *)
            val held_back = ref []
            (* Records in the ledger what the last export learned, and writes
               the plan record: submit runs it once the batch is submitted,
               or found empty. *)
            val pending_record = ref (fn () => ())
            (* Writes the re-submit record: run once the batch's theories
               restored, whatever it said of them, and not when the restore
               failed, so that a later check's fast path, which restores
               nothing after a failed proof, finds the ancestors this one
               restored. *)
            val pending_resubmit_record = ref (fn () => ())
            fun write_resubmit_pending () =
              (!pending_resubmit_record ()) before pending_resubmit_record := (fn () => ())
            (* The keys of the last export's theories that may be restored but aren't here. *)
            val prefetch_keys = ref []
            val node_with_input_key = HolbuildBuildExec.node_with_input_key plan keys
            (* The fast batch, if followed before planning, and what its
               follow collected. *)
            val fast_collected =
              ref (case (fast, fast_followed) of
                       (SOME batch_id, SOME {batch_id = followed, collected, ...}) =>
                         if batch_id = followed then SOME (batch_id, collected) else NONE
                     | _ => NONE)
            fun record_pending () =
              timed_phase "remote_exec.record_pending" (fn () =>
                ((!pending_record ()) before pending_record := (fn () => ());
                 write_pending_plan ()))
            (* Whether a batch of this build finished: --force and --trace-steps
               are then fulfilled, so later exports rebuild only what they force. *)
            val batch_done = ref false
            fun export defer skip forced =
              let
                val options =
                  if !batch_done then HolbuildBuildExec.remote_restore_options (#restore_only build_options) build_options
                  else build_options
                val {batch, deferred = held, record, prefetch, exported} =
                  timed_phase "action_spec.export"
                    (fn () => HolbuildBuildExec.export_action_specs options tc project plan keys toolchain_key jobs
                                {upload = true, keep_specs = false, local_resumable = not detach, forced = forced, skip = skip,
                                 defer = defer, publish = !held_back, ledger = true,
                                 named_targets = not (null targets)})
                val _ =
                  case HolbuildBuildPlan.root_nodes plan of
                      [root] =>
                        (case (HolbuildResubmit.compare_export project root (HolbuildBuildPlan.input_key_for keys root) exported,
                               !last_plan_record, #lone exported) of
                             (true, SOME plan_record, SOME spec) =>
                               pending_resubmit_record := (fn () => write_resubmit_record plan plan_record spec)
                           | _ => ())
                    | _ => ()
              in
                deferred := held;
                pending_record := record;
                prefetch_keys := prefetch;
                batch
              end
            fun batch_keys batch =
              List.mapPartial (fn line => case String.tokens Char.isSpace line of
                                              "action" :: key :: _ => SOME key
                                            | _ => NONE)
                              (String.tokens (fn c => c = #"\n") batch)
            fun build_locally () =
              timed_phase "build.execute"
                (fn () => HolbuildBuildExec.build_checked NONE [] build_options tc project plan keys toolchain_key jobs)
            (* Under --remote-only the build options only restore (restore_only);
               a detached build has nothing to fall back to. *)
            fun fall_back reason =
              if detach then raise Error ("remote execution: " ^ reason)
              else if remote_only then
                (HolbuildHolSharedCache.local_build_needed := true;
                 raise Error ("remote execution: " ^ reason))
              else (HolbuildBuildExec.warn ("remote execution: " ^ reason ^ "; building locally");
                    build_locally ())
            (* A batch the build stops following is cancelled (a finished one is
               left as it is), before it builds locally or, under --remote-only,
               fails for its caller to build locally. *)
            fun abandon batch_id reason =
              if HolbuildRemoteExec.cancel url batch_id then fall_back (reason ^ ", cancelled the batch")
              else fall_back reason
            (* Builds theory `logical` and what it needs, and nothing else. *)
            fun build_theory_locally logical =
              let
                val {index, components} = prepare_source_index "build" resolution project
                val theory_plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index [logical]
                val entry_plan =
                  case entry_targets index of
                      [] => NONE
                    | entry_targets => SOME (HolbuildBuildPlan.plan_targets components (#holdir tc) index entry_targets)
              in
                timed_phase "build.execute"
                  (fn () => HolbuildBuildExec.build (build_options_for index entry_plan theory_plan targets (#checkpoint_targets build_options)
                                                       (#check_only_targets build_options))
                              tc project theory_plan toolchain_key jobs)
              end
            (* Diagnose every final failure. A missing proof log retains the
               single-theory diagnostic fallback.  EARLY gives the diagnostic
               of a proof that follow diagnosed as it failed, given its input
               key and log; text mode printed it then, so the error here only
               names it. *)
            fun proof_failed reason (failures : HolbuildRemoteExec.action_failure list) spans early restore_finished_logs later =
              let
                val _ = HolbuildStatus.message_stderr ("holbuild: remote execution: " ^ reason ^ "\n")
                val needs_local = ref false
                fun diagnose ({input_key, kind, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
                  case node_with_input_key input_key of
                      NONE => (NONE, input_key, HolbuildBuildExec.Error ("failed remote action " ^ input_key ^ ": " ^ kind), false)
                    | SOME node =>
                        let
                          val name = HolbuildBuildPlan.logical_name node
                          val is_proof = kind = "proof" orelse kind = "tactic-timeout"
                          val shown =
                            case log_sha256 of
                                SOME sha => is_proof andalso Option.isSome (early (input_key, sha))
                              | NONE => false
                          val error =
                            case log_sha256 of
                                NONE => NONE
                              | SOME sha =>
                                  if shown then early (input_key, sha)
                                  else if is_proof then
                                    HolbuildBuildExec.remote_proof_failure build_options tc project plan keys toolchain_key node
                                      (spans node) {kind = kind, log_sha256 = sha}
                                  else
                                    Option.map (fn path => HolbuildBuildExec.error_with_captured_output
                                      (name ^ " failed on a remote worker: " ^ kind)
                                      (SOME (HolbuildBuildExec.RetainedLog path)))
                                      (HolbuildBuildExec.fetch_remote_build_log project node sha)
                        in
                          (SOME (HolbuildBuildPlan.key node), name,
                           case error of
                               SOME e => e
                             | NONE =>
                                 let val msg = "could not fetch the failed theory's build log: " ^ name ^ " (" ^ kind ^ ")"
                                 in
                                   if remote_only then
                                     (needs_local := true; HolbuildBuildExec.Error msg)
                                   else if is_proof then
                                     (HolbuildBuildExec.warn ("remote execution: could not fetch the failed theory's build log; building " ^ name ^ " locally");
                                      (HolbuildStatus.reporting_finished_only (fn () => build_theory_locally name);
                                       HolbuildBuildExec.Error (name ^ " failed remotely: " ^ kind))
                                      handle Thread.Interrupt => raise Thread.Interrupt
                                           | e => e)
                                   else HolbuildBuildExec.Error msg
                                 end,
                           shown andalso not (HolbuildStatus.json_mode ()))
                        end
                val diagnosed = map diagnose failures
                val later_errors = later ()
                val _ = restore_finished_logs ()
                fun report (SOME key, name, e, _) =
                      HolbuildStatus.report_remote_failure key name (HolbuildBuildExec.build_error_message e)
                        (HolbuildBuildExec.build_error_debug_artifacts e)
                  | report (NONE, _, _, _) = ()
                fun final_error (_, name, e, printed) =
                  (name, if printed then HolbuildBuildExec.Error (HolbuildStatus.failure_brief (HolbuildBuildExec.build_error_message e))
                         else e)
              in
                List.app report diagnosed;
                HolbuildHolSharedCache.local_build_needed :=
                  (!needs_local orelse !HolbuildHolSharedCache.local_build_needed);
                HolbuildBuildExec.raise_build_failures (map final_error diagnosed @ later_errors)
              end
            (* A batch that abandon would cancel is cancelled on an interrupt too.
               While it runs, the entries of the theories it finishes, and of a
               submitted batch the theories outside it that the remote cache
               already holds, are copied into the local cache, for the build
               that follows to restore, and where the proof units are in the
               scripts of a small batch's theories is worked out, for the
               diagnostic of a proof that fails.  An attached batch's theories
               are unknown, so none of the others are copied before it ends. *)
            fun follow in_batch batch_id =
              case !fast_collected of
                  SOME (followed, collected) =>
                    if followed = batch_id then (fast_collected := NONE; followed_already collected)
                    else follow_live in_batch batch_id
                | NONE => follow_live in_batch batch_id
            (* The tail of a fast batch followed before planning, from what
               that follow collected: the ledger and plan record writes, and
               the theories it finished noted for the restore. *)
            and followed_already {result, logs, seen, misfit, done} =
              (record_pending ();
               List.app (fn key =>
                           case node_with_input_key key of
                               SOME node =>
                                 if HolbuildBuildExec.check_only_node build_options node
                                 then HolbuildBuildExec.note_checked_verdict key
                                 else HolbuildBuildExec.expect_remote_entry key
                             | NONE => HolbuildBuildExec.expect_remote_entry key)
                        done;
               (result, logs, seen, misfit,
                Option.map (fn {settled, ...} => timed_phase "remote_exec.settled" settled) fast_settled,
                {spans = fn _ => NONE, drain = fn () => (), stop = fn () => ()}, fn _ => NONE))
            and follow_live in_batch batch_id =
              HolbuildRemoteExec.while_followed url batch_id (fn () =>
              let
                val outside_batch =
                  case in_batch of
                      SOME batch_keys =>
                        let val in_batch = Redblackset.addList (Redblackset.empty String.compare, batch_keys)
                        in List.filter (fn key => not (Redblackset.member (in_batch, key))) (!prefetch_keys) end
                    | NONE => []
                val {add, drain, stop} =
                  HolbuildBuildExec.start_remote_exec_prefetch build_options project node_with_input_key jobs
                    outside_batch
                (* What the restore after the batch would find up to date is
                   checked while it runs: on a busy host those reads are slow. *)
                val settled =
                  (case in_batch of
                       SOME batch_keys =>
                         SOME (HolbuildBuildExec.start_settled_check
                                 (HolbuildBuildExec.remote_restore_options true build_options) tc project plan
                                 keys toolchain_key jobs batch_keys (!deferred))
                     | NONE => NONE)
                  handle e => (stop (); raise e)
                val failure_spans =
                  HolbuildBuildExec.start_remote_failure_spans build_options tc project plan keys toolchain_key
                    (Option.getOpt (in_batch, []))
                  handle e => (stop (); Option.app (fn {settled, ...} => ignore (settled ())) settled; raise e)
                (* A proof that fails is diagnosed as soon as the batch says so,
                   while the rest of it runs: printed at once in text mode, so
                   that whoever watches the build can start on it, and recorded
                   for the command summary.  proof_failed reuses it. *)
                val early_diagnoses = ref (Redblackmap.mkDict String.compare)
                val early_mutex = Mutex.mutex ()
                fun diagnose_early (key, kind, sha) =
                  case node_with_input_key key of
                      NONE => ()
                    | SOME node =>
                        case HolbuildBuildExec.remote_proof_failure build_options tc project plan keys toolchain_key node
                               (#spans failure_spans node) {kind = kind, log_sha256 = sha} of
                            NONE => ()
                          | SOME e =>
                              let val msg = HolbuildBuildExec.build_error_message e
                              in
                                Mutex.lock early_mutex;
                                early_diagnoses := Redblackmap.insert (!early_diagnoses, key, (sha, e));
                                Mutex.unlock early_mutex;
                                !HolbuildStatus.command_failure (HolbuildBuildPlan.logical_name node, msg);
                                if HolbuildStatus.json_mode () then ()
                                else HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n")
                              end
                val early_pool = HolbuildBuildExec.start_background_pool 2 diagnose_early
                val early_queued = ref (Redblackset.empty String.compare)
                fun early (key, sha) =
                  case Redblackmap.peek (!early_diagnoses, key) of
                      SOME (diagnosed_sha, e) => if diagnosed_sha = sha then SOME e else NONE
                    | NONE => NONE
                val following = ref true
                (* Planning, export and early cutoff leave garbage that a
                   major collection would only reclaim once the heap grows
                   again; following waits on the coordinator for as long as
                   the batch runs, so collect it once the work started above
                   has finished. *)
                val _ = Thread.fork (fn () =>
                  (drain (); Option.app (fn {drain, ...} => drain ()) settled; #drain failure_spans ();
                   if !following then PolyML.fullGC () else ()), [])
                fun stop_all () =
                  (following := false; stop (); Option.map (fn {settled, ...} => settled ()) settled)
                (* The ledger and plan record writes wait for the work above
                   to start: none of it reads what they write. *)
                val _ = record_pending () handle e => (ignore (stop_all ()); #stop early_pool (); #stop failure_spans (); raise e)
                val logs = ref []
                (* Each action's last log on the stream before it was
                   cancelled: an earlier attempt's, if any. *)
                val seen = ref []
                (* Whether a worker found a theory not to fit its parents in
                   the remote cache, rather than missing from it. *)
                val misfit = ref false
                val follow_start = Time.now ()
                val failure_seen = ref false
                fun note_first_failure () =
                  if !failure_seen then ()
                  else
                    (failure_seen := true;
                     HolbuildToolchain.append_timing
                       (HolbuildToolchain.phase_line_milliseconds
                          {name = "remote_exec.first_failure", status = "ok",
                           ms = Time.toMilliseconds (Time.- (Time.now (), follow_start)), fields = []}))
                fun on_change (key, state, failure, log, detail) =
                  (HolbuildResubmit.observe_action (key, state);
                   logs := List.filter (fn (k, _) => k <> key) (!logs);
                   if state = "cancelled" then () else seen := (key, log) :: List.filter (fn (k, _) => k <> key) (!seen);
                   if state = "done" then
                     ((case node_with_input_key key of
                           SOME node =>
                             if HolbuildBuildExec.check_only_node build_options node
                             then HolbuildBuildExec.note_checked_verdict key
                             else (HolbuildBuildExec.expect_remote_entry key; add key)
                         | NONE => (HolbuildBuildExec.expect_remote_entry key; add key));
                      logs := (key, log) :: !logs)
                   else if state = "failed" then note_first_failure ()
                   else ();
                   case detail of
                       SOME text =>
                         if Option.isSome (HolbuildStatus.find_substring "does not match its parents" text)
                         then misfit := true else ()
                     | NONE => ();
                   case (state, failure, log) of
                       ("failed", SOME kind, SOME sha) =>
                         if (kind = "proof" orelse kind = "tactic-timeout") andalso
                            not (Redblackset.member (!early_queued, key))
                         then (early_queued := Redblackset.add (!early_queued, key); #add early_pool (key, kind, sha))
                         else ()
                     | _ => ())
                fun follow_batch () =
                  let
                    val result = timed_phase "remote_exec.follow" (fn () => HolbuildRemoteExec.follow url batch_id on_change)
                    val settled = timed_phase "remote_exec.settled" stop_all
                    val _ = #drain early_pool ()
                  in
                    (result, rev (!logs), !seen, !misfit, settled, failure_spans, early)
                  end
                  handle e => (stop_all (); #stop early_pool (); #stop failure_spans (); raise e)
              in
                follow_batch ()
              end)
            fun report_failed_log ({input_key, theory, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
              case log_sha256 of
                  NONE => ()
                | SOME sha =>
                    let
                      fun warn_log reason =
                        HolbuildBuildExec.warn ("remote execution: could not fetch the failed theory's build log: " ^
                          input_key ^ ": " ^ reason)
                    in
                      (case node_with_input_key input_key of
                           NONE => HolbuildBuildExec.report_batch_log project theory sha
                         | SOME node =>
                             case HolbuildBuildExec.fetch_remote_build_log project node sha of
                                 NONE => HolbuildBuildExec.warn
                                   ("remote execution: could not fetch the failed theory's build log: " ^
                                    HolbuildBuildPlan.logical_name node)
                               | SOME path => HolbuildStatus.message_stderr (HolbuildBuildExec.child_log_detail path ^ "\n"))
                      handle HolbuildRemoteCache.Unavailable reason => warn_log reason
                           | HolbuildBuildExec.Error reason => warn_log reason
                           | OS.SysErr (reason, _) => warn_log reason
                           | e as IO.Io _ => warn_log (General.exnMessage e)
                    end
            (* A theory that failed on a worker other than in a proof, which
               under --remote-only no local build reports. *)
            fun report_failed_theory ({input_key, kind, ...} : HolbuildRemoteExec.action_failure) =
              case node_with_input_key input_key of
                  NONE => ()
                | SOME node =>
                    let val name = HolbuildBuildPlan.logical_name node
                    in
                      HolbuildStatus.report_remote_failure (HolbuildBuildPlan.key node) name
                        (name ^ " failed on a remote worker: " ^ kind) HolbuildStatus.no_debug_artifacts
                    end
            (* Restores what the remote cache holds, and nothing else: after a
               batch failed, the build must not retry its failed theories.  It
               reports only what it restores: the failures are the batch's.
               SETTLED is what a check during that batch found up to date, and
               FAILED the input keys of the theories that failed. *)
            fun restore_after_failures settled failed =
              ((timed_phase "build.execute" (fn () =>
                  HolbuildStatus.reporting_finished_only (fn () =>
                    HolbuildBuildExec.build_checked settled failed (HolbuildBuildExec.remote_restore_options true build_options)
                      tc project plan keys toolchain_key jobs));
                write_resubmit_pending ())
               handle HolbuildBuildExec.Error _ => ()
                    | HolbuildBuildExec.ErrorWithDebugArtifacts _ => ();
               HolbuildHolSharedCache.local_build_needed := false)
            (* A theory the remote cache holds may not fit the parents it holds,
               as when a nondeterministic theory was built twice, or the cache
               may have lost it; the workers then can't use it, and the
               coordinator fails the batch for resubmission naming it, with any
               other theory its worker found missing.  It is resubmitted with
               those theories, for the workers to rebuild or recheck.  When a
               worker said one doesn't fit its parents, every theory that
               depends on those theories is too, as their cached copies were
               built on the ones that don't fit; MISFITS holds the theories
               named then.  A plain miss forces the missing theory alone:
               forcing its cached dependents would send them to workers that
               restore their other parents, which may be missing too.  A theory or
               blob the remote ledger took the remote cache to hold may be gone
               too: the ledger is forgotten, and a batch missing a blob is
               resubmitted for the export to upload its blobs again.  RETRIED
               lists what each earlier resubmission was for ("theory <key>", or
               "blob" for any blob): a batch missing nothing new isn't resubmitted,
               nor one past max_resubmissions.  A resubmitted batch leaves out
               what the remote cache now holds and reports no log for a theory
               its worker finds built, so the logs of the batches before it are
               carried to its restores, where a theory's log from a later batch
               replaces an earlier one, and a theory that failed in the later
               batch keeps none. *)
            val resubmitted_logs = ref []
            (* The batch the last resubmission came from, with each action's
               last log its events showed before the action was cancelled.  A
               theory its worker finished after the batch failed is left
               cancelled there, and its log arrives on the cancelled action,
               often only after the batch's events (late_logs): a log other
               than an earlier attempt's. *)
            val resubmitted_from = ref NONE
            fun carried_logs () =
              case !resubmitted_from of
                  NONE => !resubmitted_logs
                | SOME (batch_id, seen) =>
                    (resubmitted_from := NONE;
                     !resubmitted_logs @
                     List.mapPartial (fn (key, sha) =>
                                        if List.exists (fn entry => entry = (key, SOME sha)) seen then NONE
                                        else SOME (key, SOME sha))
                       (HolbuildRemoteExec.late_logs url batch_id))
            val misfits = ref []
            (* The input keys of every batch this build submitted. *)
            val submitted_keys = ref ([] : string list)
            (* Whether the batch followed is the fast path's, which sent no
               dependencies. *)
            val following_fast = ref false
            (* The input keys of the "theory <key>" items of a resubmission. *)
            fun theory_keys items =
              List.mapPartial (fn item => if String.isPrefix "theory " item
                                          then SOME (String.extract (item, 7, NONE)) else NONE) items
            fun carry_logs earlier later failed =
              Redblackmap.listItems
                (List.foldl
                   (fn ((key, NONE), table) =>
                         if Redblackmap.inDomain (table, key) then table else Redblackmap.insert (table, key, NONE)
                     | ((key, log), table) => Redblackmap.insert (table, key, log))
                   (Redblackmap.mkDict String.compare)
                   (List.filter (fn (key, _) => not (List.exists (fn k => k = key) failed)) earlier @ later))
            fun finish retried skip in_batch batch_id =
              let
                val (outcome, batch_logs, seen_logs, misfit, settled, failure_spans, early) = follow in_batch batch_id
                val _ = HolbuildResubmit.check_followed ()
                val fast = !following_fast
                val _ = following_fast := false
                val failed =
                  case outcome of
                      (HolbuildRemoteExec.Failed (_, failures), _) => map #input_key failures
                    | _ => []
                val logs = carry_logs (carried_logs ()) batch_logs failed
                val _ = resubmitted_logs := []
                (* Whatever follows (a restore, a resubmission, a local build)
                   doesn't overlap the span analysis; its results stay readable. *)
                val _ = #stop failure_spans ()
              in
              case outcome of
                  (HolbuildRemoteExec.Done, progress) =>
                    let
                      val _ = batch_done := true
                      val log_error =
                        (HolbuildBuildExec.restore_remote_build_logs build_options tc project plan keys toolchain_key logs; NONE)
                        handle HolbuildBuildExec.Error reason => SOME reason
                             | HolbuildRemoteCache.Unavailable reason => SOME reason
                    in
                      case log_error of
                          SOME reason => fall_back reason
                        | NONE =>
                            (HolbuildStatus.message_stderr ("holbuild: remote execution: " ^ finished progress ^ "\n");
                             if not (null (!deferred)) then submit_deferred retried settled []
                             else if not (null skip) then restore_after_failures NONE skip
                             else restore retried skip logs settled)
                    end
                | (HolbuildRemoteExec.Failed (reason, failures), progress) =>
                  let
                    val proof_failure = List.exists (fn {kind, ...} => kind = "proof" orelse kind = "tactic-timeout") failures
                    val reason = "batch " ^ batch_id ^ " " ^ reason ^ "; " ^ finished progress
                    val missing =
                      if proof_failure then []
                      else
                        map (fn key => "theory " ^ key) (HolbuildRemoteExec.resubmit_theory_keys reason) @
                        (if HolbuildRemoteExec.resubmit_missing_blob reason then ["blob"] else [])
                    val resubmit =
                      length retried < max_resubmissions andalso
                      List.exists (fn item => not (List.exists (fn r => r = item) (List.concat retried))) missing
                    val _ = if resubmit andalso misfit then misfits := theory_keys missing @ !misfits else ()
                    val _ = if resubmit then HolbuildResubmit.note_decline "the batch came back for missing inputs" else ()
                    (* Every theory a resubmission was for is rebuilt again: a batch
                       that fails may have cancelled an earlier one's repair.
                       The fast batch sent no dependencies, so what it missed
                       goes first to the full path's export, which checks and
                       republishes the local entries an expired remote one
                       needs: nothing is rebuilt or dropped for it. *)
                    val forced =
                      if not resubmit orelse fast then []
                      else
                        HolbuildBuildExec.theory_keys_depending_on build_options tc project plan keys toolchain_key
                          {missing = theory_keys (List.concat (missing :: retried)), misfits = !misfits}
                    val missing_blob = resubmit andalso List.exists (fn item => item = "blob") missing
                    val final = not (resubmit andalso fast) andalso null forced andalso not missing_blob
                    (* Last, after the required restores and failure logs. *)
                    fun restore_finished_logs () =
                      if final then
                        HolbuildBuildExec.restore_finished_build_logs build_options tc project plan keys toolchain_key logs
                      else ()
                    (* With keep-going, the deferred theories that don't depend
                       on a failed one still go to the workers, after which the
                       restore below runs once, for both batches. *)
                    val build_deferred = final andalso not fail_fast andalso not (null (!deferred))
                    (* Restore before a terminal failure. A resubmission must first
                       repair its inputs, without installing stale cached outputs. *)
                    val _ = if final andalso not build_deferred then restore_after_failures settled (skip @ map #input_key failures) else ()
                    val _ = HolbuildHolSharedCache.local_build_needed := false
                    fun deferred_errors () =
                      if not build_deferred then []
                      else
                        (submit_deferred retried settled (skip @ map #input_key failures); [])
                        handle Thread.Interrupt => raise Thread.Interrupt
                             | e => [("theories deferred for early cutoff", e)]
                  in
                    if proof_failure then
                      proof_failed reason failures (#spans failure_spans) early restore_finished_logs deferred_errors
                    else
                      if final then
                        (List.app report_failed_log failures;
                         (* A --remote-only fallback builds nothing, so their
                            failures are reported here. *)
                         List.app (fn (_, e) => HolbuildStatus.message_stderr
                                     ("holbuild: remote execution: " ^ HolbuildBuildExec.build_error_message e ^ "\n"))
                           (deferred_errors ());
                         restore_finished_logs ();
                         if remote_only then List.app report_failed_theory failures else ();
                         fall_back reason)
                      else
                        (HolbuildStatus.message_stderr
                           ("holbuild: remote execution: " ^ reason ^ "; resubmitting" ^
                            (if null forced then ""
                             else " with " ^ Int.toString (length forced) ^ " theories rebuilt or rechecked") ^ "\n");
                         HolbuildBuildExec.forget_remote_ledger ();
                         (* Their local entries may be the ones that don't fit. *)
                         HolbuildBuildExec.drop_local_cache_entries forced;
                         resubmitted_logs := logs;
                         resubmitted_from := SOME (batch_id, seen_logs);
                         export_and_submit (if fast then retried else missing :: retried) false NONE skip forced)
                  end
                | (HolbuildRemoteExec.Cancelled (cancelled_logs, _), progress) =>
                    let val reason = "batch " ^ batch_id ^ " cancelled; " ^ finished progress
                    in
                      (* What a stopped action printed is its only diagnostic, as
                         for an attached batch someone cancelled. *)
                      List.app (fn (log as {kind, theory, ...} : HolbuildRemoteExec.action_failure) =>
                                  (if kind = "cancelled" then ()
                                   else HolbuildStatus.message_stderr ("holbuild: remote " ^ theory ^ ": " ^ kind ^ "\n");
                                   report_failed_log log))
                               cancelled_logs;
                      (* Whoever cancelled it stopped this work, so a --remote-only
                         build doesn't ask for it to be built locally instead. *)
                      if remote_only then raise Error ("remote execution: " ^ reason) else fall_back reason
                    end
                | (HolbuildRemoteExec.Unfollowable reason, progress) =>
                    abandon batch_id ("batch " ^ batch_id ^ " " ^ reason ^ "; " ^ finished progress)
                | (HolbuildRemoteExec.Unreachable reason, progress) =>
                    if remote_only
                    then fall_back (reason ^ "; " ^ finished progress ^
                                    (* --check-only doesn't attach. *)
                                    (if check_only then "" else
                                     "; reattach with --attach " ^ batch_id ^
                                     (if priority = 0 then "" else " --priority " ^ Int.toString priority) ^
                                     (case speculative_loading of
                                          SOME n => " --speculative-loading=" ^ Int.toString n
                                        | NONE => "")))
                    else abandon batch_id (reason ^ "; " ^ finished progress)
              end
            (* The restore after a batch finished, or after an export found
               nothing to build.  Under --remote-only a theory the export left
               out, taking the remote cache to hold it, may not restore after
               all: a cache node can answer for a blob its store lost, and an
               entry may not fit the parent outputs restored here, as when a
               nondeterministic parent was built again.  Such theories are
               resubmitted as finish resubmits a worker's misses, so the
               restore reports no failure unless none is.  A theory of a batch
               this build submitted that doesn't restore stays a failure, as
               does any miss after an attached batch, whose theories no export
               of this build chose.  LOGS are the worker logs so far, for the
               batch after a resubmission to carry. *)
            and restore retried skip logs settled =
              let
                fun restore_all () =
                  timed_phase "build.execute"
                    (fn () => HolbuildBuildExec.build_checked settled []
                                (HolbuildBuildExec.remote_restore_options (#restore_only build_options) build_options)
                                tc project plan keys toolchain_key jobs)
              in
                if Option.isSome attach orelse not remote_only orelse length retried >= max_resubmissions
                then (restore_all (); write_resubmit_pending ())
                else
                  (ignore (HolbuildBuildExec.take_restore_misses ());
                   (HolbuildStatus.suppressing_failures restore_all; write_resubmit_pending ())
                   handle Thread.Interrupt => raise Thread.Interrupt
                        | e =>
                            let
                              val recorded = HolbuildBuildExec.take_restore_misses ()
                              fun of_batch (key, _) = List.exists (fn k => k = key) (!submitted_keys)
                              val misses = List.filter (not o of_batch) recorded
                              val missing = map (fn (key, _) => "theory " ^ key) misses
                            in
                              (* A theory of a batch this build submitted that doesn't
                                 restore fails the build. *)
                              if not (List.exists of_batch recorded) andalso
                                 List.exists (fn item => not (List.exists (fn r => r = item) (List.concat retried))) missing
                              then
                                let
                                  val _ = misfits := List.mapPartial (fn (key, misfit) => if misfit then SOME key else NONE) misses @
                                                     !misfits
                                  val forced =
                                    HolbuildBuildExec.theory_keys_depending_on build_options tc project plan keys toolchain_key
                                      {missing = theory_keys (List.concat (missing :: retried)), misfits = !misfits}
                                in
                                  HolbuildResubmit.note_decline "the batch came back for missing inputs";
                                  HolbuildStatus.message_stderr
                                    ("holbuild: remote execution: " ^ Int.toString (length misses) ^
                                     " theories the remote cache seemed to hold did not restore; resubmitting with " ^
                                     Int.toString (length forced) ^ " theories rebuilt or rechecked\n");
                                  HolbuildHolSharedCache.local_build_needed := false;
                                  HolbuildBuildExec.forget_remote_ledger ();
                                  HolbuildBuildExec.drop_local_cache_entries forced;
                                  resubmitted_logs := logs;
                                  export_and_submit (missing :: retried) false NONE skip forced
                                end
                              else
                                (List.app (fn (key, _) =>
                                             case node_with_input_key key of
                                                 NONE => ()
                                               | SOME node =>
                                                   let val name = HolbuildBuildPlan.logical_name node
                                                   in
                                                     HolbuildStatus.report_remote_failure (HolbuildBuildPlan.key node) name
                                                       (HolbuildBuildExec.not_in_remote_cache name) HolbuildStatus.no_debug_artifacts
                                                   end)
                                          recorded;
                                 raise e)
                            end)
              end
            (* SETTLED: what earlier checks found up to date, with no batch since. *)
            and submit retried settled skip batch =
              if null (batch_keys batch) then
                (record_pending ();
                 let
                   (* A resubmission can find everything built already. *)
                   val logs = carried_logs ()
                 in
                   case logs of
                       [] => ()
                     | logs =>
                         (HolbuildBuildExec.restore_remote_build_logs build_options tc project plan keys toolchain_key logs;
                          resubmitted_logs := []);
                   if not (null (!deferred)) then submit_deferred retried settled skip
                   else if not (null skip) then restore_after_failures settled skip
                   else
                     (HolbuildStatus.message_stderr "holbuild: remote execution: nothing to build remotely\n";
                      if remote_only orelse Option.isSome settled then restore retried skip logs settled
                      else build_locally ())
                 end)
              else
                let
                  (* The timing is written once the batch is followed, so
                     that an interrupt during the write still cancels it. *)
                  val (response, submit_timing) = submit_batch batch
                in
                  case response of
                      HolbuildRemoteExec.Refused reason =>
                        (HolbuildToolchain.append_timing submit_timing; record_pending (); fall_back reason)
                    | HolbuildRemoteExec.Ok batch_id =>
                        let
                          fun submitted () =
                            (HolbuildToolchain.append_timing submit_timing;
                             HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n");
                             submitted_keys := batch_keys batch @ !submitted_keys;
                             if detach then record_pending () else finish retried skip (SOME (batch_keys batch)) batch_id)
                        in
                          if detach then submitted ()
                          else HolbuildRemoteExec.while_followed url batch_id submitted
                        end
                end
            (* Settles the deferred theories; those early cutoff can't reuse, and
               those that depend on them, go in the next batch, except those
               that are or depend on a theory with its input key in skip.  So
               do those it reused whose entries the remote cache lacks and
               can't take from the local cache. *)
            and submit_deferred retried settled skip =
              let
                val held = !deferred
                val _ = (deferred := []; held_back := held)
                val (reused, settled) =
                  timed_phase "early_cutoff.settle"
                    (fn () => HolbuildBuildExec.settle_deferred settled build_options tc project plan keys toolchain_key held)
              in
                HolbuildStatus.message_stderr
                  ("holbuild: remote execution: early cutoff reused " ^ Int.toString reused ^ " of " ^
                   Int.toString (length held) ^ " deferred theories\n");
                export_and_submit retried false (SOME settled) skip []
              end
            and export_and_submit retried defer settled skip forced =
              case HolbuildRemoteExec.Ok (export defer skip forced)
                   handle HolbuildBuildExec.Error reason => HolbuildRemoteExec.Refused reason of
                  HolbuildRemoteExec.Ok batch => submit retried settled skip batch
                | HolbuildRemoteExec.Refused reason => (record_pending (); fall_back reason)
          in
            (* The outcomes a restore carried are this plan's alone. *)
            ((case (attach, fast) of
                  (SOME batch_id, _) => finish [] [] NONE batch_id
                | (NONE, SOME batch_id) =>
                    let
                      val key = HolbuildBuildPlan.input_key_for keys (hd (HolbuildBuildPlan.root_nodes plan))
                    in
                      (* A sampled check exports as the full path would, for
                         the comparison, and sends nothing.  The root is
                         forced, so that the batch's own result, once
                         published, isn't taken for a cache hit; forcing
                         changes nothing in its action.  A failure only
                         counts: the batch still decides. *)
                      if HolbuildResubmit.comparing () then
                        (HolbuildHolSharedCache.wait_test_gate "HOLBUILD_TEST_RESUBMIT_EXPORT_GATE";
                         ignore (export (not detach) [] [key]))
                        handle Thread.Interrupt => raise Thread.Interrupt
                             | HolbuildBuildExec.Error reason => HolbuildResubmit.export_failed reason
                             | e => HolbuildResubmit.export_failed (General.exnMessage e)
                      else ();
                      submitted_keys := [key];
                      following_fast := true;
                      (* A batch whose early follow saw it end has nothing
                         left for an interrupt to cancel. *)
                      case !fast_collected of
                          SOME (_, {result, ...}) =>
                            if live result then HolbuildRemoteExec.while_followed url batch_id (fn () => finish [] [] (SOME [key]) batch_id)
                            else finish [] [] (SOME [key]) batch_id
                        | NONE => HolbuildRemoteExec.while_followed url batch_id (fn () => finish [] [] (SOME [key]) batch_id)
                    end
                | (NONE, NONE) => export_and_submit [] (not detach) NONE [] [])
             handle e => (HolbuildStatus.forget_carried_outcomes (); raise e))
            before HolbuildStatus.forget_carried_outcomes ()
          end
        (* The owners' batch leaves the requested plan's record write for the
           requested batch: a replan, if the owners rebuilt, queues its own. *)
        fun build_owners owner_plan =
          let
            val owner_options = build_options_for index entry_plan owner_plan [] (#checkpoint_targets build_options) []
            val requested_write = !pending_plan_write
            fun restore () = pending_plan_write := requested_write
          in
            pending_plan_write := (fn () => ());
            (remote_build_plan
               (owner_options, owner_plan,
                HolbuildBuildPlan.input_keys (HolbuildBuildExec.build_config_lines_for_node owner_options project)
                  (action_toolchain_key toolchain_key) owner_plan,
                toolchain_key)
               NONE NONE
             handle e => (restore (); raise e)) before restore ()
          end
        fun replan () =
          if Option.isSome prepared orelse watch
          then with_options (prepare_plan (prepare_source_index "build" resolution project))
          else plan_with_record true true
        val writes_sources = not (null (HolbuildBuildPlan.generated_source_owners plan))
        val reason = "theories that write SML sources build before the rest is planned"
        (* A batch this plan can't take over, since its keys wait on the
           generated sources, is followed to its end without cancelling it: its
           failed or stopped theories' worker logs are printed, under their
           hashes, as their input keys can't be matched to the plan's yet.  A
           failed or cancelled one then fails a --remote-only build, which
           could only restore what it didn't build; otherwise the build goes on
           as one without --attach would. *)
        fun follow_then_build batch_id =
          let
            val (outcome, _) =
              HolbuildRemoteExec.while_followed url batch_id (fn () => HolbuildRemoteExec.follow url batch_id (fn _ => ()))
            fun show ({theory, kind, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
              case log_sha256 of
                  NONE => ()
                | SOME sha =>
                    (HolbuildStatus.message_stderr ("holbuild: remote " ^ theory ^ ": " ^ kind ^ "; its worker log:\n");
                     HolbuildBuildExec.report_batch_log project theory sha)
            val (ended, failed) =
              case outcome of
                  HolbuildRemoteExec.Done => ("finished", false)
                | HolbuildRemoteExec.Failed (why, failures) => (List.app show failures; (why, true))
                | HolbuildRemoteExec.Cancelled (stopped, failed) => (List.app show (failed @ stopped); ("cancelled", true))
                | HolbuildRemoteExec.Unfollowable why => (why, false)
                | HolbuildRemoteExec.Unreachable why => (why, false)
            val ended = "remote execution: batch " ^ batch_id ^ " " ^ ended ^ "; " ^ reason
          in
            if failed andalso remote_only then raise Error (ended ^ ", so this build restored nothing from it")
            else if remote_only then HolbuildStatus.message_stderr ("holbuild: " ^ ended ^ "; restoring from the cache\n")
            else HolbuildBuildExec.warn (ended ^ "; building locally");
            write_pending_plan ();
            execute_build ()
          end
      in
        if writes_sources andalso detach then raise Error ("remote execution: " ^ reason)
        else if writes_sources andalso Option.isSome attach then follow_then_build (valOf attach)
        else
          let
            fun prepare_requested () =
              case components of
                  NONE => ((build_options, plan, keys (), toolchain_key), attach)
                | SOME components =>
                    if build_generated_source_owners build_owners components (#holdir tc) index plan then
                      let val (planned as {plan, toolchain_key, ...}, options, keys) = replan ()
                      in warn_unreachable_for planned; ((options, plan, keys (), toolchain_key), NONE) end
                    else ((build_options, plan, keys (), toolchain_key), attach)
            val (arguments as (_, actual, _, _), attached) =
              prepare_requested () handle e => (HolbuildCommandSummary.observe_plan project plan; raise e)
            val _ = HolbuildCommandSummary.observe_plan project actual
          in remote_build_plan arguments attached fast_batch end
      end
      (* The fast path's batch stays registered until its follow starts: a
         failure before then cancels it. *)
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => (HolbuildRemoteExec.cancel_followed (); raise e)
  in
    case mode of
        ExportActionSpecs {upload} =>
          with_lock "action-spec"
            (fn () => run_with_stat_cache (export_action_specs upload))
      | ExportRunSpecs request =>
          with_lock "run-action"
            (fn () => run_with_stat_cache (export_run_specs request))
      | RemoteRun run => remote_run run ()
      | BuildTargets =>
          with_lock (if dry_run then "dry-run" else "build")
            (fn () => run_with_stat_cache (if dry_run then describe_dry_run else execute_build))
      | RemoteExec remote =>
          with_lock "build"
            (fn () => run_with_stat_cache (fn () =>
                        (remote_build remote handle e => (write_pending_plan (); raise e))
                        before write_pending_plan ()))
  end

fun build_once_with_prepared tc = build_once_with_prepared_mode BuildTargets tc

fun build_once tc cli_jobs parsed = build_once_with_prepared tc cli_jobs NONE parsed

(* Takes build's --tool-cache NAME out of its arguments and sets it up. *)
fun split_tool_cache_flag args =
  let
    fun loop acc xs =
      case xs of
          [] => rev acc
        | "--tool-cache" :: name :: rest =>
            if HolbuildBuildExec.plain_file_name name then
              let val dir = OS.Path.concat (HolbuildBuildExec.cache_root (), "tool-cache/" ^ name)
              in
                HolbuildBuildExec.ensure_dir dir;
                HolbuildBuildExec.tool_cache_name := SOME name;
                HolbuildBuildExec.tool_cache_dir := SOME (OS.FileSys.fullPath dir);
                loop acc rest
              end
            else raise Error ("--tool-cache NAME takes letters, digits, '.', '_' and '-', not " ^
                              HolbuildHash.quote name)
        | ["--tool-cache"] => raise Error "--tool-cache requires NAME"
        | x :: rest => loop (x :: acc) rest
  in
    loop [] args
  end

(* Takes build's --scratch-input FILE out of its arguments and sets it up. *)
fun split_scratch_input_flag args =
  case args of
      [] => []
    | "--scratch-input" :: file :: rest =>
        let val path = OS.FileSys.fullPath file
                       handle OS.SysErr _ => raise Error ("--scratch-input: no file " ^ HolbuildHash.quote file)
        in
          (* A FIFO or device would read differently for the hash, the
             upload and each child. *)
          if not (Posix.FileSys.ST.isReg (Posix.FileSys.stat path)) then
            raise Error ("--scratch-input takes a regular file, not " ^ HolbuildHash.quote file)
          else
            let val files = !HolbuildBuildExec.scratch_input_files @ [path]
            in
              (* Children get the paths joined by ":". *)
              case List.find (fn file => CharVector.exists (fn c => c = #":") file) files of
                  SOME file =>
                    if null (tl files) then ()
                    else raise Error ("--scratch-input given more than once takes no path with \":\": " ^
                                      HolbuildHash.quote file)
                | NONE => ();
              HolbuildBuildExec.scratch_input_files := files;
              HolbuildBuildExec.scratch_input_paths := files;
              split_scratch_input_flag rest
            end
        end
    | ["--scratch-input"] => raise Error "--scratch-input requires FILE"
    | x :: rest => x :: split_scratch_input_flag rest

fun action_spec_command tc cli_jobs args =
  let
    val upload = List.exists (fn arg => arg = "--upload") args
    val parsed as ({dry_run, watch, repl_on_failure, ...}, _) =
      split_flags (split_scratch_input_flag (split_tool_cache_flag
        (List.filter (fn arg => arg <> "--upload" andalso arg <> "--remote-only") args)))
    val _ =
      if dry_run orelse watch orelse repl_on_failure then
        raise Error "action-spec does not run builds: remove --dry-run, --watch and --repl-on-failure"
      else ()
  in
    build_once_with_prepared_mode (ExportActionSpecs {upload = upload}) tc cli_jobs NONE parsed
  end

val run_action_usage =
  "usage: holbuild run-action --remote-exec URL [--remote-only] --outputs-dir D [--profile P]\n\
  \       --script S [--support F]... [--load L]... --output N... [--option timeout=SECONDS]\n\
  \       [--closure] TARGET...\n\
  \   or: holbuild run-action --fetch-only --outputs-dir D --script S ... TARGET...\n\
  \   or: holbuild run-action --export-only --script S ... TARGET..."

fun run_action_command tc cli_jobs args =
  let
    val export_only = ref false
    val fetch_only = ref false
    val closure = ref false
    val remote_only = ref false
    val url = ref NONE
    val outputs_dir = ref NONE
    val profile = ref NONE
    val script = ref NONE
    val supports = ref []
    val loads = ref []
    val outputs = ref []
    val timeout = ref NONE
    val held = ref NONE
    fun push r x = r := !r @ [x]
    fun once flag r value =
      case !r of
          NONE => r := SOME value
        | SOME _ => raise Error ("run-action takes one " ^ flag)
    fun timeout_option text =
      let
        val value = if String.isPrefix "timeout=" text then String.extract (text, size "timeout=", NONE) else ""
        val bad = Error ("run-action: expected --option timeout=SECONDS, a positive integer, got " ^ text)
      in
        case Int.fromString value of
            SOME seconds => if seconds > 0 andalso Int.toString seconds = value then seconds else raise bad
          | NONE => raise bad
      end
    (* A profile goes into the batch's URL as it is. *)
    fun profile_name text =
      if text <> "" andalso
         CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") text
      then text
      else raise Error ("run-action: --profile takes letters, digits, '.', '_' and '-', got " ^
                        HolbuildHash.quote text)
    val valued = ["--script", "--support", "--load", "--output", "--option", "--remote-exec",
                  "--outputs-dir", "--profile", "--held"]
    fun parse args =
      case args of
          [] => []
        | "--export-only" :: rest => (export_only := true; parse rest)
        | "--fetch-only" :: rest => (fetch_only := true; parse rest)
        | "--closure" :: rest => (closure := true; parse rest)
        | "--remote-only" :: rest => (remote_only := true; parse rest)
        | flag :: value :: rest =>
            if List.exists (fn f => f = flag) valued then
              (if String.isPrefix "-" value then raise Error ("run-action: " ^ flag ^ " requires a value")
               else
                 case flag of
                     "--script" => once flag script value
                   | "--support" => push supports value
                   | "--load" => push loads value
                   | "--output" => push outputs value
                   | "--option" => timeout := SOME (timeout_option value)
                   | "--remote-exec" => once flag url value
                   | "--outputs-dir" => once flag outputs_dir value
                   | "--held" => once flag held value
                   | _ => once flag profile (profile_name value);
               parse rest)
            else flag :: parse (value :: rest)
        | [flag] =>
            if List.exists (fn f => f = flag) valued
            then raise Error ("run-action: " ^ flag ^ " requires a value")
            else [flag]
    val rest = parse args
    val (flags as {dry_run, watch, trace_steps, repl_on_failure, use_cache, check_only,
                   tactic_timeout_set, heavy_tactic_timeout, proof_scope, new_ir, ...}, targets) =
      split_flags ("--skip-proof-steps" :: rest)
    val _ =
      if dry_run orelse watch orelse trace_steps orelse repl_on_failure orelse check_only then
        raise Error "run-action does not run builds: remove --dry-run, --watch, --trace-steps, --repl-on-failure and --check-only"
      else if not use_cache then
        raise Error "run-action: a run's context comes from the cache, so --no-cache can't apply"
      else if tactic_timeout_set orelse Option.isSome heavy_tactic_timeout orelse
              proof_scope = HolbuildTacticTimeoutPolicy.ProofAll orelse new_ir then
        raise Error "run-action does not check proof steps: remove --tactic-timeout, --heavy-tactic-timeout, --proof-scope=all and --new-ir"
      else if !export_only andalso
              (!fetch_only orelse !remote_only orelse Option.isSome (!url) orelse
               Option.isSome (!outputs_dir) orelse Option.isSome (!profile) orelse Option.isSome (!held)) then
        raise Error "run-action --export-only takes none of --fetch-only, --remote-exec, --remote-only, --outputs-dir, --profile and --held"
      else if not (!export_only orelse !fetch_only orelse Option.isSome (!url)) then
        if !remote_only then
          (HolbuildHolSharedCache.local_build_needed := true;
           raise Error "run-action --remote-only: no coordinator to run on; pass --remote-exec URL")
        else
          raise Error ("run-action runs scripts only on remote workers: pass --remote-exec URL\n" ^
                       run_action_usage)
      else if not (!export_only) andalso not (Option.isSome (!outputs_dir)) then
        raise Error ("run-action needs --outputs-dir\n" ^ run_action_usage)
      else ()
    val script =
      case !script of
          SOME path => path
        | NONE => raise Error ("run-action needs --script\n" ^ run_action_usage)
    val request =
      HolbuildBuildExec.run_request (#holdir tc)
        {targets = targets, script = script, supports = !supports, loads = !loads,
         outputs = !outputs, timeout = !timeout, closure = !closure}
    val mode =
      if !export_only then ExportRunSpecs request
      else
        RemoteRun {request = request, url = !url, fetch_only = !fetch_only,
                   outputs_dir = OS.Path.mkAbsolute {path = valOf (!outputs_dir), relativeTo = OS.FileSys.getDir ()},
                   profile = !profile,
                   held = case !held of
                              NONE => []
                            | SOME path =>
                                String.tokens Char.isSpace (read_text path)
                                handle IO.Io _ => raise Error ("run-action: could not read --held " ^ path)}
  in
    build_once_with_prepared_mode mode tc cli_jobs NONE
      (flags, HolbuildBuildExec.run_planning_targets request)
  end

fun build_iteration_error_message exn =
  case exn of
      Error msg => SOME msg
    | HolbuildProcessGroup.Error msg => SOME msg
    | HolbuildToolchain.Error msg => SOME msg
    | HolbuildProject.Error msg => SOME msg
    | HolbuildGenerators.Error msg => SOME msg
    | HolbuildGenerators.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildPackagePrepare.Error msg => SOME msg
    | HolbuildPackagePrepare.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildPackageComponent.Error msg => SOME msg
    | HolbuildComponentProvider.Error msg => SOME msg
    | HolbuildSourceIndex.Error msg => SOME msg
    | HolbuildSourceIndex.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildDependencies.Error msg => SOME msg
    | HolbuildBuildPlan.Error msg => SOME msg
    | HolbuildBuildPlan.UnknownTarget unknown => SOME (HolbuildBuildPlan.unknown_target_message unknown)
    | HolbuildBuildExec.Error msg => SOME msg
    | HolbuildBuildExec.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildHolSharedCache.Error msg => SOME msg
    | HolbuildCache.Error msg => SOME msg
    | HolbuildCacheConfig.Error msg => SOME msg
    | HolbuildWatch.Error msg => SOME msg
    | _ => NONE

fun current_watch_state resolution previous_paths =
  let
    val project = timed_phase "watch.project.discover" load_project
    val {index, components} = prepare_source_index "watch" resolution project
    val watch_set = HolbuildWatch.watch_paths_with resolution project index
  in
    {prepared = SOME {project = project, index = index,
                      components = components, paths = #paths watch_set},
     watch_set = watch_set}
  end
  handle exn =>
    case (build_iteration_error_message exn, previous_paths) of
        (SOME msg, SOME watch_set) =>
          (warn ("could not recompute watch set: " ^ msg);
           {prepared = NONE, watch_set = watch_set})
      | (SOME msg, NONE) => raise Error ("could not compute watch set: " ^ msg)
      | (NONE, _) => raise exn

fun build_watch tc cli_jobs parsed =
  let
    val resolution = resolution_for_toolchain tc
    val _ = HolbuildWatch.ensure_inotifywait ()
    (* Each build checks a check-only theory afresh. *)
    fun attempt prepared =
      (HolbuildBuildExec.forget_checked_verdicts ();
       build_once_with_prepared tc cli_jobs prepared parsed; ())
      handle exn =>
        case build_iteration_error_message exn of
            SOME msg => warn ("build failed: " ^ msg)
          | NONE => raise exn
    fun loop previous_paths =
      let
        val {prepared, watch_set = previous} = current_watch_state resolution previous_paths
        val before = HolbuildWatch.snapshot previous
        val _ = attempt prepared
        (* Recompute the watch set after the build so inputs created during the
           build are watched immediately, not only after the next change. *)
        val {prepared = _, watch_set} = current_watch_state resolution (SOME previous)
        val _ =
          if HolbuildWatch.snapshot watch_set <> before then
            warn "project inputs changed during the build; rebuilding"
          else
            (warn ("watching " ^ Int.toString (length (#paths watch_set)) ^
                   " project path(s); waiting for changes");
             HolbuildWatch.wait_for_change watch_set)
      in
        loop (SOME watch_set)
      end
  in
    loop NONE
  end

(* Takes build's remote-execution options out of its arguments. *)
fun split_remote_exec_flags args =
  let
    fun loop (url, remote_only, detach, attach) acc xs =
      case xs of
          [] => ({url = url, remote_only = remote_only, detach = detach, attach = attach}, rev acc)
        | "--remote-exec" :: value :: rest =>
            if String.isPrefix "-" value then raise Error "--remote-exec requires URL"
            else loop (SOME value, remote_only, detach, attach) acc rest
        | ["--remote-exec"] => raise Error "--remote-exec requires URL"
        | "--remote-only" :: rest => loop (url, true, detach, attach) acc rest
        | "--detach" :: rest => loop (url, remote_only, true, attach) acc rest
        | "--attach" :: value :: rest =>
            if String.isPrefix "-" value then raise Error "--attach requires BATCH-ID"
            else loop (url, remote_only, detach, SOME value) acc rest
        | ["--attach"] => raise Error "--attach requires BATCH-ID"
        | x :: rest => loop (url, remote_only, detach, attach) (x :: acc) rest
  in
    loop (NONE, false, false, NONE) [] args
  end

fun split_build_priority args =
  let
    fun parse value =
      if size value > 0 andalso List.all Char.isDigit (String.explode value) then
        (case Int.fromString value of
             SOME n => if n <= 2147483647 then n else raise Error "--priority must be between 0 and 2147483647"
           | NONE => raise Error "--priority must be between 0 and 2147483647")
      else raise Error ("invalid --priority: " ^ value ^ "; expected an integer between 0 and 2147483647")
    fun loop priority acc xs =
      case xs of
          [] => (priority, rev acc)
        | "--priority" :: value :: rest => loop (SOME (parse value)) acc rest
        | ["--priority"] => raise Error "--priority requires an integer between 0 and 2147483647"
        | arg :: rest =>
            if String.isPrefix "--priority=" arg then
              loop (SOME (parse (String.extract (arg, size "--priority=", NONE)))) acc rest
            else loop priority (arg :: acc) rest
  in
    loop NONE [] args
  end

(* --speculative-loading[=N]: how many theories of a batch may load ahead of
   their parents at a time. *)
fun split_speculative_loading args =
  let
    fun parse value =
      (* Two digits at most, so Int.fromString can't overflow. *)
      case if size value <= 2 andalso List.all Char.isDigit (String.explode value) then Int.fromString value else NONE of
          SOME n =>
            if n >= 1 andalso n <= 64 then n
            else raise Error ("invalid --speculative-loading: " ^ value ^ "; expected an integer between 1 and 64")
        | NONE => raise Error ("invalid --speculative-loading: " ^ value ^ "; expected an integer between 1 and 64")
    fun loop cap acc xs =
      case xs of
          [] => (cap, rev acc)
        | "--speculative-loading" :: rest => loop (SOME 16) acc rest
        | arg :: rest =>
            if String.isPrefix "--speculative-loading=" arg then
              loop (SOME (parse (String.extract (arg, size "--speculative-loading=", NONE)))) acc rest
            else loop cap (arg :: acc) rest
  in
    loop NONE [] args
  end

(* After a command that built or imported, outside its project lock: the
   project's automatic GC (when FIND_PROJECT finds one), then the cache's. The
   command has already succeeded, so a project that no longer loads only
   skips automatic GC with a warning. *)
fun auto_gc find_project =
  let
    val project_option = find_project ()
    val {auto, cache_gb, project_builds} =
      case project_option of
          SOME project => HolbuildLocalConfig.gc (HolbuildProject.local_config project)
        | NONE => HolbuildLocalConfig.default_gc
  in
    if not auto orelse OS.Process.getEnv "HOLBUILD_AUTO_GC" = SOME "0" then ()
    else
      (Option.app (fn project => HolbuildBuildExec.auto_project_gc project project_builds) project_option;
       HolbuildBuildExec.auto_cache_gc (Position.fromInt cache_gb * 1073741824))
  end
  handle Error msg => warn ("automatic gc skipped: " ^ msg)
       | e => warn ("automatic gc skipped: " ^ General.exnMessage e)

fun build tc cli_jobs args =
  let
    val _ = HolbuildDiagnosticLimits.validate ()
    val (batch_priority, args) = split_build_priority args
    val priority = Option.getOpt (batch_priority, 0)
    val (speculative_loading, args) = split_speculative_loading args
    val args = split_scratch_input_flag (split_tool_cache_flag args)
    val ({url, remote_only, detach, attach}, args) = split_remote_exec_flags args
    val parsed as ({dry_run, watch, repl_on_failure, trace_steps, check_only, no_checkpoint_saves, ...}, _) =
      split_flags args
    (* Automatic GC evicts and reindexes checkpoints, which a build under
       --no-checkpoint-saves leaves as they were. *)
    val gc_after = not dry_run andalso not no_checkpoint_saves
    val _ =
      if watch andalso HolbuildStatus.json_mode () then
        raise Error "--json does not support build --watch yet"
      else if watch andalso dry_run then
        raise Error "--watch does not support --dry-run"
      else if watch andalso repl_on_failure then
        raise Error "--watch does not support --repl-on-failure"
      else if Option.isSome batch_priority andalso not (Option.isSome url) then
        raise Error "--priority needs --remote-exec URL"
      else if Option.isSome speculative_loading andalso not (Option.isSome url) then
        raise Error "--speculative-loading needs --remote-exec URL"
      else if not (Option.isSome url) andalso (remote_only orelse detach orelse Option.isSome attach) then
        raise Error "--remote-only, --detach and --attach need --remote-exec URL"
      else if Option.isSome url andalso
              (watch orelse dry_run orelse repl_on_failure) then
        raise Error "--remote-exec does not support --watch, --dry-run or --repl-on-failure"
      (* A check-only pass is recorded from the batch's report alone, which
         only a batch this build submits and follows is known to match. *)
      else if check_only andalso (detach orelse Option.isSome attach) then
        raise Error "--check-only takes its verdicts from the batch it submits: remove --detach or --attach"
      else if detach andalso Option.isSome attach then
        raise Error "--detach and --attach exclude each other"
      else ()
  in
    case url of
        SOME url =>
          (build_once_with_prepared_mode
             (RemoteExec {url = url, remote_only = remote_only, detach = detach, attach = attach, priority = priority,
                          speculative_loading = speculative_loading})
             tc cli_jobs NONE parsed;
           if detach orelse not gc_after then () else auto_gc (SOME o load_project))
      | NONE =>
          if watch then build_watch tc cli_jobs parsed
          else
            (build_once tc cli_jobs parsed;
             if gc_after then auto_gc (SOME o load_project) else ())
  end

fun chomp text =
  let
    fun loop n =
      if n > 0 andalso
         (String.sub(text, n - 1) = #"\n" orelse String.sub(text, n - 1) = #"\r") then
        loop (n - 1)
      else String.substring(text, 0, n)
  in
    loop (size text)
  end

fun command_output command =
  let
    val output = HolbuildTempPath.temporary "command-output"
    val status = OS.Process.system (command ^ " > " ^ HolbuildHash.quote output ^ " 2>/dev/null")
    val text = if OS.Process.isSuccess status then chomp (read_text output) else ""
    val _ = OS.FileSys.remove output handle OS.SysErr _ => ()
  in
    if text = "" then NONE else SOME text
  end
  handle _ => NONE

fun git_output root args =
  command_output (HolbuildOffline.git_command () ^ " -C " ^ HolbuildHash.quote root ^ " " ^ args)

fun current_utc_timestamp () =
  Date.fmt "%Y-%m-%dT%H:%M:%SZ" (Date.fromTimeUniv (Time.now ()))

fun hol_dependency_metadata project =
  case HolbuildProject.resolved_hol_dependency project of
      SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
        {hol_repo = SOME (HolbuildRemoteCacheConfig.node_identity git), hol_rev = SOME rev}
    | _ => {hol_repo = NONE, hol_rev = NONE}

fun hbx_export_metadata project =
  let
    val {hol_repo, hol_rev} = hol_dependency_metadata project
  in
    {created_at = SOME (current_utc_timestamp ()),
     source_repo = Option.map HolbuildRemoteCacheConfig.node_identity
                     (git_output (#root project) "config --get remote.origin.url"),
     source_rev = git_output (#root project) "rev-parse HEAD",
     hol_repo = hol_repo,
     hol_rev = hol_rev} : HolbuildCacheArchive.metadata
  end

datatype export_mode = PackageCut | Closure | SourcesOnly

datatype export_args = ExportArgs of {build_first : bool, mode : export_mode, output : string, metadata_out : string option, targets : string list}

fun parse_export_args args =
  let
    val usage = "usage: holbuild export [--build] [--closure | --sources-only] -o FILE [--metadata-out FILE] [TARGET ...]"
    fun done build_first closure sources_only output metadata_out targets =
      let
        val mode =
          if closure andalso sources_only then raise Error "export --closure and --sources-only are exclusive"
          else if closure then Closure
          else if sources_only then SourcesOnly
          else PackageCut
        val _ =
          if sources_only andalso build_first then raise Error "export --sources-only does not build; drop --build"
          else if sources_only andalso not (null targets) then raise Error "export --sources-only takes no targets"
          else ()
      in
        case output of
            SOME path => ExportArgs {build_first = build_first, mode = mode, output = path, metadata_out = metadata_out, targets = rev targets}
          | NONE => raise Error usage
      end
    fun loop build_first closure sources_only output metadata_out targets rest =
      case rest of
          [] => done build_first closure sources_only output metadata_out targets
        | "--build" :: xs => loop true closure sources_only output metadata_out targets xs
        | "--closure" :: xs => loop build_first true sources_only output metadata_out targets xs
        | "--sources-only" :: xs => loop build_first closure true output metadata_out targets xs
        | "-o" :: path :: xs => loop build_first closure sources_only (SOME path) metadata_out targets xs
        | "--output" :: path :: xs => loop build_first closure sources_only (SOME path) metadata_out targets xs
        | "--metadata-out" :: path :: xs => loop build_first closure sources_only output (SOME path) targets xs
        | "-o" :: [] => raise Error "export -o requires FILE"
        | "--output" :: [] => raise Error "export --output requires FILE"
        | "--metadata-out" :: [] => raise Error "export --metadata-out requires FILE"
        | arg :: xs =>
            if String.isPrefix "--output=" arg then
              loop build_first closure sources_only (SOME (String.extract(arg, size "--output=", NONE))) metadata_out targets xs
            else if String.isPrefix "--metadata-out=" arg then
              loop build_first closure sources_only output (SOME (String.extract(arg, size "--metadata-out=", NONE))) targets xs
            else if String.isPrefix "--" arg then
              raise Error ("unknown export option: " ^ arg)
            else loop build_first closure sources_only output metadata_out (arg :: targets) xs
  in
    loop false false false NONE NONE [] args
  end

fun root_package_name project =
  HolbuildProject.package_name (HolbuildProject.project_package project)

fun default_build_options trknl project index entry_plan plan =
  let
    fun default_tactic_timeout () =
      case #build_tactic_timeout project of
          NONE => SOME 2.5
        | SOME timeout => timeout
  in
    {use_cache = true,
     verify_cache = true,
     force = HolbuildBuildExec.ForceNone,
     force_targets = [], checkpoint_targets = [], check_only_targets = [],
     skip_checkpoints = false, no_checkpoint_saves = false, checkpoint_seconds = HolbuildBuildExec.default_checkpoint_seconds,
     proof_steps = true,
     new_ir = true,
     proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
     heavy_tactic_timeout = NONE,
     node_tactic_timeouts =
       HolbuildTacticTimeoutPolicy.replace_timeouts
         (HolbuildTacticTimeoutPolicy.combine_timeouts
            (HolbuildTacticTimeoutPolicy.combine_timeouts
               (HolbuildTacticTimeoutPolicy.plan_timeouts HolbuildTacticTimeoutPolicy.ProofRoot project plan
                  (default_tactic_timeout ()))
               (HolbuildTacticTimeoutPolicy.entry_timeouts project index plan))
            (case entry_plan of
                 NONE => HolbuildTacticTimeoutPolicy.no_timeouts
               | SOME explicit_plan =>
                   HolbuildTacticTimeoutPolicy.entry_timeouts project index explicit_plan))
         (HolbuildTacticTimeoutPolicy.theory_timeouts project index plan),
     trace_steps = false,
     repl_on_failure = false,
     emit_output_hashes = false,
     allow_cache_timeout_discrepancy = false,
     trknl = trknl,
     restore_only = false, fail_fast = false, all_checkpoints = false, promote_preload = false}
  end

(* Input keys a plain `holbuild build` uses for PLAN's nodes; they name the
   cache entries and checkpoints that build leaves behind. *)
fun default_build_input_keys tc project index components plan =
  let
    val explicit_entry_targets =
      map #2 (HolbuildTacticTimeoutPolicy.explicit_entries project index)
    val entry_plan =
      if null explicit_entry_targets then NONE
      else SOME (timed_phase "entry_timeout.plan"
                   (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index explicit_entry_targets))
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key
    val options = default_build_options (HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)) project index entry_plan plan
  in
    HolbuildBuildPlan.input_keys (HolbuildBuildExec.build_config_lines_for_node options project) action_toolchain_key plan
  end

(* Heaps and executables build their ancestors plain: proof steps and their
   tactic timeouts are checked by build, and a timeout-free request can reuse
   any cached theory, including ones from build --skip-proof-steps. *)
fun heap_build_options trknl =
  {use_cache = true,
   verify_cache = true,
   force = HolbuildBuildExec.ForceNone,
   force_targets = [], checkpoint_targets = [], check_only_targets = [],
   skip_checkpoints = false, no_checkpoint_saves = false, checkpoint_seconds = HolbuildBuildExec.default_checkpoint_seconds,
   proof_steps = false,
   new_ir = false,
   proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
   node_tactic_timeouts = HolbuildTacticTimeoutPolicy.no_timeouts,
   heavy_tactic_timeout = NONE,
   trace_steps = false,
   repl_on_failure = false,
   emit_output_hashes = false,
   allow_cache_timeout_discrepancy = false,
   trknl = trknl,
   restore_only = false, fail_fast = false, all_checkpoints = false, promote_preload = false}

fun theory_node node =
  #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript

fun cache_key_usable root key =
  case HolbuildCache.get_action root key of
      SOME text => HolbuildBuildExec.cache_entry_usable root key text
    | NONE => false

fun portable_cache_key_for_node root keys node =
  let
    val logical = HolbuildBuildPlan.logical_name node
    val cache_key = HolbuildBuildPlan.input_key_for keys node
  in
    if cache_key_usable root cache_key then cache_key
    else
      raise Error ("target " ^ logical ^
                   " is not built in the cache; run `holbuild build " ^
                   logical ^ "` first, or use `holbuild export --build`")
  end

fun export_entry_for_node project root keys node =
  let
    val cache_key = portable_cache_key_for_node root keys node
    val source = HolbuildBuildPlan.source_of node
    val package = HolbuildBuildPlan.package node
  in
    {key = cache_key,
     package = package,
     logical = HolbuildBuildPlan.logical_name node,
     source_path = #relative_path source,
     root = package = root_package_name project}
  end

(* The theory outputs an export of the selected targets carries.  A capsule
   keeps the root package's own theories; the others are dropped before their
   keys are asked for, so an unbuilt dependency does not fail it. *)
fun export_entries project mode plan keys =
  let
    val root = HolbuildCache.cache_root ()
    val theory_nodes = List.filter theory_node (HolbuildBuildPlan.selected_nodes plan)
    val _ = if null theory_nodes then raise Error "export found no theory build outputs in the selected targets" else ()
    val kept =
      case mode of
          Closure => theory_nodes
        | _ => List.filter (fn node => HolbuildBuildPlan.package node = root_package_name project) theory_nodes
  in
    map (export_entry_for_node project root keys) kept
  end
  handle HolbuildBuildExec.Error msg => raise Error msg

(* The requested targets a capsule keeps: those naming a root-package node. *)
fun root_package_targets project plan targets =
  List.filter
    (fn target =>
        List.exists (fn node => HolbuildBuildPlan.package node = root_package_name project)
                    (HolbuildBuildPlan.lookup plan target))
    targets

fun fs_cache_source cache : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action cache,
   fetch_blob = HolbuildFSCacheBackend.fetch_blob cache}

fun file_size_string path = Position.toString (OS.FileSys.fileSize path)

fun json_escape text =
  let
    fun escape_char c =
      case c of
          #"\\" => "\\\\"
        | #"\"" => "\\\""
        | #"\n" => "\\n"
        | #"\r" => "\\r"
        | #"\t" => "\\t"
        | _ => if Char.ord c < 32 then "" else str c
  in
    "\"" ^ String.translate escape_char text ^ "\""
  end

fun json_string_field name value = json_escape name ^ ": " ^ json_escape value
fun json_int_field name value = json_escape name ^ ": " ^ Int.toString value
fun json_raw_field name value = json_escape name ^ ": " ^ value
fun json_array_field name values =
  json_escape name ^ ": [" ^ String.concatWith ", " (map json_escape values) ^ "]"

fun optional_json_string_field name value =
  case value of
      SOME text => [json_string_field name text]
    | NONE => []

(* What a sidecar says about the root package, whichever parts the archive has. *)
type package_info =
  {name : string,
   version : string option,
   toolchain_key : string,
   dependencies : HolbuildPackageDefinition.dependency list}

fun json_object fields = "{" ^ String.concatWith ", " fields ^ "}"

(* A dependency as its manifest declares it; a git URL loses any userinfo,
   as the repository URLs of the cache manifest do. *)
fun dependency_json (HolbuildPackageDefinition.Dependency {name, source, ...}) =
  json_object
    (json_string_field "name" name ::
     (case source of
          HolbuildPackageDefinition.GitSource {git, rev} =>
            [json_string_field "git" (HolbuildRemoteCacheConfig.node_identity git),
             json_string_field "rev" rev]
        | HolbuildPackageDefinition.FromSource {from, path, manifest} =>
            [json_string_field "from" from,
             json_string_field "path" path,
             json_string_field "manifest" manifest]))

fun export_metadata_json {archive_path, targets, action_count, metadata, package, has_cache, has_package} =
  let
    val sha256 = HolbuildHash.file_sha256 archive_path
    val {created_at, source_repo, source_rev, hol_repo, hol_rev} : HolbuildCacheArchive.metadata = metadata
    val {name, version, toolchain_key, dependencies} : package_info = package
    val fields =
      [json_string_field "format" "holbuild-hbx-metadata-v1"] @
      (if has_cache then [json_string_field "archive_format" HolbuildCacheArchive.format] else []) @
      (if has_package then [json_string_field "capsule_format" HolbuildCacheArchive.capsule_format] else []) @
      [json_string_field "archive" (OS.Path.file archive_path),
       json_string_field "sha256" sha256,
       json_raw_field "size" (file_size_string archive_path),
       json_string_field "name" name] @
      optional_json_string_field "version" version @
      [json_string_field "toolchain_key" toolchain_key,
       json_raw_field "dependencies" ("[" ^ String.concatWith ", " (map dependency_json dependencies) ^ "]"),
       json_array_field "targets" targets,
       json_int_field "action_count" action_count,
       json_string_field "holbuild_version" HolbuildVersion.version] @
      optional_json_string_field "created_at" created_at @
      optional_json_string_field "source_repo" source_repo @
      optional_json_string_field "source_rev" source_rev @
      optional_json_string_field "hol_repo" hol_repo @
      optional_json_string_field "hol_rev" hol_rev
  in
    "{\n  " ^ String.concatWith ",\n  " fields ^ "\n}\n"
  end

fun write_export_metadata {path, archive_path, targets, action_count, metadata, package, has_cache, has_package} =
  write_text_file path (export_metadata_json {archive_path = archive_path,
                                              targets = targets,
                                              action_count = action_count,
                                              metadata = metadata,
                                              package = package,
                                              has_cache = has_cache,
                                              has_package = has_package})

fun split_remote_prebuild_flags command args =
  let
    val ({url, remote_only, detach, attach}, rest) = split_remote_exec_flags args
    val _ =
      if detach orelse Option.isSome attach then
        raise Error (command ^ " does not support --detach or --attach")
      else if not (Option.isSome url) andalso remote_only then
        raise Error "--remote-only needs --remote-exec URL"
      else ()
  in
    ({url = url, remote_only = remote_only}, rest)
  end

fun export_archive tc jobs args =
  let
    val ({url, remote_only}, args) = split_remote_prebuild_flags "export" args
    val ExportArgs {build_first, mode, output, metadata_out, targets = requested_targets} = parse_export_args args
    val _ =
      if Option.isSome url andalso not build_first then
        raise Error "export --remote-exec requires --build"
      else ()
    val remote_args =
      case url of
          NONE => []
        | SOME u => "--remote-exec" :: u :: (if remote_only then ["--remote-only"] else [])
    val _ = if build_first then build tc jobs (remote_args @ requested_targets) else ()
    val project = timed_phase "project.discover" load_project
    val package_info =
      {name = root_package_name project,
       version = #version project,
       toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key,
       dependencies = HolbuildPackageDefinition.dependencies (HolbuildProject.package_definition project)} : package_info
    val metadata = hbx_export_metadata project
    (* The cache part: the entries of the selected targets, none for --sources-only. *)
    val cache_part =
      case mode of
          SourcesOnly => NONE
        | _ =>
            let
              val resolution = resolution_for_toolchain tc
              val {index, components} = prepare_source_index "export" resolution project
              val targets = timed_phase "targets.default" (fn () => default_build_targets resolution project index requested_targets)
              val _ = reject_object_targets targets
              val plan = timed_phase "build.plan" (fn () => build_target_plan resolution components (#holdir tc) project index requested_targets targets)
              val keys = default_build_input_keys tc project index components plan
              val entries = export_entries project mode plan keys
              val cache = HolbuildFSCacheBackend.default () handle HolbuildFSCacheBackend.Error msg => raise Error msg
              val kept_targets = if mode = Closure then targets else root_package_targets project plan targets
            in
              SOME {source = fs_cache_source cache, entries = entries, targets = kept_targets, metadata = metadata}
            end
    (* The package part: the root package's source snapshot, none for --closure. *)
    val package_part =
      case mode of
          Closure => NONE
        | _ =>
            SOME {name = #name package_info,
                  version = #version package_info,
                  toolchain_key = #toolchain_key package_info,
                  root = #root project,
                  directories = HolbuildPackageSnapshot.directories (HolbuildProject.project_package project)
                                handle HolbuildPackageSnapshot.Error msg => raise Error msg,
                  files = HolbuildPackageSnapshot.files (HolbuildProject.project_package project)
                          handle HolbuildPackageSnapshot.Error msg => raise Error msg}
    val entries = case cache_part of SOME {entries, ...} => entries | NONE => []
    val targets = case cache_part of SOME {targets, ...} => targets | NONE => []
  in
    HolbuildCacheArchive.create_capsule {archive_path = output, cache = cache_part, package = package_part};
    Option.app (fn path => write_export_metadata {path = path,
                                                  archive_path = output,
                                                  targets = targets,
                                                  action_count = length entries,
                                                  metadata = metadata,
                                                  package = package_info,
                                                  has_cache = Option.isSome cache_part,
                                                  has_package = Option.isSome package_part}) metadata_out;
    print ("exported " ^
           String.concatWith " and "
             ((if Option.isSome cache_part then [Int.toString (length entries) ^ " cache action(s)"] else []) @
              (if Option.isSome package_part then ["the source snapshot of " ^ #name package_info] else [])) ^
           " to " ^ output ^ "\n")
  end

fun fs_cache_destination cache : HolbuildCacheTransfer.destination =
  {has_blob = HolbuildFSCacheBackend.verify_blob cache,
   put_action = HolbuildFSCacheBackend.put_action cache,
   publish_blob = HolbuildFSCacheBackend.consume_verified_blob cache}

fun import_archive args =
  case args of
      [archive_path] =>
        let
          val destination = HolbuildFSCacheBackend.default () handle HolbuildFSCacheBackend.Error msg => raise Error msg
          val _ = HolbuildFSCacheBackend.ensure_layout destination
          val result_count = ref 0
          fun validate_action source key =
            case #get_action source key of
                SOME text =>
                  ignore (HolbuildBuildExec.cache_manifest_blobs_from_lines key
                            (HolbuildBuildExec.cache_manifest_lines text))
              | NONE => raise Error ("archive action missing: " ^ key)
          fun copy {source, keys} =
            let
              val _ = List.app (validate_action source) keys
              val results = HolbuildCacheTransfer.copy_entries
                              {source = source,
                               destination = fs_cache_destination destination,
                               stage_dir = HolbuildFSCacheBackend.blobs_dir destination}
                              keys
            in
              result_count := length results
            end
        in
          HolbuildCacheArchive.with_entries
            {archive_path = archive_path,
             stage_parent = HolbuildFSCacheBackend.tmp_dir destination,
             f = copy};
          print ("imported " ^ Int.toString (!result_count) ^ " cache action(s) from " ^ archive_path ^ "\n");
          (* Run inside a project, its [gc] settings apply; one that does not
             load skips automatic GC rather than falling back to the defaults. *)
          auto_gc (fn () =>
                     case HolbuildProject.find_manifest_from (HolbuildProject.source_dir ()) of
                         NONE => NONE
                       | SOME _ => SOME (load_project ()))
        end
    | _ => raise Error "usage: holbuild import FILE"


fun clean_targets args =
  let
    val project = timed_phase "project.discover" load_project
    val _ = if null args then raise Error "usage: holbuild clean THEORY..." else ()
    val _ = reject_object_targets args
    fun execute_clean () =
      let
        val _ = reset_extra_output_roots HolbuildProject.standard_resolution project
        val {index, components} = prepare_source_index "clean"
                                  HolbuildProject.standard_resolution project
        val args = HolbuildSourceIndex.resolve_path_targets index args
        val plan = timed_phase "build.plan"
                     (fn () => HolbuildBuildPlan.plan_targets components "" index args)
        fun target_nodes target =
          case HolbuildBuildPlan.lookup plan target of
              [] => raise Error ("unknown clean target: " ^ target)
            | matches => matches
        fun require_theory node =
          case #kind (HolbuildBuildPlan.source_of node) of
              HolbuildSourceIndex.TheoryScript => node
            | _ => raise Error ("clean only supports theory targets: " ^ HolbuildBuildPlan.logical_name node)
        val nodes = List.concat (map target_nodes args)
        val theory_nodes = map require_theory nodes
        val _ = List.app (HolbuildBuildExec.clean_theory_node project plan) theory_nodes
        val _ = List.app (fn node => print ("cleaned " ^ HolbuildBuildPlan.logical_name node ^ "\n")) theory_nodes
        val _ = print "note: subsequent builds may restore cleaned targets from the global cache; use `holbuild build --no-cache TARGET...` to force a local rebuild\n"
      in
        ()
      end
  in
    HolbuildBuildExec.with_project_lock project "clean" execute_clean
  end

fun heap_kind_name HolbuildProject.HeapImage = "heap"
  | heap_kind_name (HolbuildProject.ExecutableImage _) = "executable"

val heap_kind_matches = HolbuildNames.heap_kind_matches

fun heap_named project command target =
  let
    fun matches (HolbuildProject.Heap {name, ...}) = name = target
  in
    case List.find matches (#heaps project) of
        SOME (heap as HolbuildProject.Heap {kind, ...}) =>
        if heap_kind_matches command kind then heap
        else raise Error (target ^ " is a " ^ heap_kind_name kind ^ " target, not a " ^ command ^ " target")
      | NONE =>
          raise Error ("unknown " ^ command ^ " target: " ^ target ^
                       HolbuildSuggest.did_you_mean target
                         (HolbuildNames.heap_names command (#heaps project)))
  end

fun build_heap_kind tc cli_jobs command args =
  let
    val ({url, remote_only}, args) = split_remote_prebuild_flags command args
    val target =
      case args of
          [target] => target
        | _ => raise Error ("usage: holbuild " ^ command ^ " NAME")
    val project = timed_phase "project.discover" load_project
    val jobs = effective_jobs project cli_jobs
    val _ = HolbuildDependencies.set_analyser_jobs jobs
    val _ =
      case url of
          NONE => ()
        | SOME u =>
            let
              val HolbuildProject.Heap {objects, ...} = heap_named project command target
              val {index, ...} = prepare_source_index "heap" (resolution_for_toolchain tc) project
              val expanded = HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project) objects
              val _ = if null expanded then raise Error (command ^ " target has no objects: " ^ target) else ()
            in
              build_once_with_prepared_mode
                (RemoteExec {url = u, remote_only = remote_only, detach = false, attach = NONE, priority = 0,
                          speculative_loading = NONE})
                tc cli_jobs NONE (heap_build_request objects)
            end
    fun execute_heap () =
      let
        val HolbuildProject.Heap {output, objects, kind, ...} = heap_named project command target
        fun plan_heap () =
          let
            val {index, components} = prepare_source_index "heap"
                                      (resolution_for_toolchain tc) project
            val objects = HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project) objects
            val _ = if null objects then raise Error (command ^ " target has no objects: " ^ target) else ()
            val plan = timed_phase "build.plan" (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index objects)
            (* Unused without proof steps, but resolved so invalid configuration is
               reported here as it is by build. *)
            val _ = HolbuildTacticTimeoutPolicy.theory_timeouts project index plan
          in
            {index = index, components = components, plan = plan}
          end
        val _ = reset_extra_output_roots (resolution_for_toolchain tc) project
        val toolchain_key = timed_phase "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
        val output_path = HolbuildProject.abs_under (#root project) output
        fun build_plan plan =
          HolbuildBuildExec.build (heap_build_options (HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)))
                                 tc project plan toolchain_key jobs
        val {index, components, plan} = plan_heap ()
        fun observe plan = if Option.isSome url then () else HolbuildCommandSummary.observe_plan project plan
        val plan =
          (if build_generated_source_owners build_plan components (#holdir tc) index plan then #plan (plan_heap ())
           else plan) handle e => (observe plan; raise e)
        val _ = observe plan
      in
        build_plan plan;
        HolbuildBuildExec.export_heap tc project plan output_path kind
      end
  in
    HolbuildBuildExec.with_project_lock project (command ^ " " ^ target) execute_heap;
    auto_gc (fn () => SOME project)
  end

fun build_heap tc cli_jobs args = build_heap_kind tc cli_jobs "heap" args
fun build_executable tc cli_jobs args = build_heap_kind tc cli_jobs "executable" args

(* `--from THEORY` leads the HOL arguments; `--remote-exec URL` and
   `--remote-only` may appear before or after the HOL arguments, and everything
   else after `--from` is passed to HOL unchanged. *)
fun split_run_options args =
  let
    fun select NONE theory =
          if theory = "" then raise Error "--from requires THEORY" else SOME theory
      | select (SOME _) _ = raise Error "--from given more than once"
    fun strip_trailing_remote (url, remote_only) acc rest =
      case rest of
          "--remote-exec" :: value :: xs =>
            if String.isPrefix "-" value then raise Error "--remote-exec requires URL"
            else strip_trailing_remote (SOME value, remote_only) acc xs
        | ["--remote-exec"] => raise Error "--remote-exec requires URL"
        | "--remote-only" :: xs => strip_trailing_remote (url, true) acc xs
        | x :: xs => strip_trailing_remote (url, remote_only) (x :: acc) xs
        | [] => (url, remote_only, rev acc)
    fun loop (from, url, remote_only) rest =
      case rest of
          "--from" :: theory :: xs =>
            if String.isPrefix "-" theory then raise Error "--from requires THEORY"
            else loop (select from theory, url, remote_only) xs
        | ["--from"] => raise Error "--from requires THEORY"
        | "--remote-exec" :: value :: xs =>
            if String.isPrefix "-" value then raise Error "--remote-exec requires URL"
            else loop (from, SOME value, remote_only) xs
        | ["--remote-exec"] => raise Error "--remote-exec requires URL"
        | "--remote-only" :: xs => loop (from, url, true) xs
        | arg :: xs =>
            if String.isPrefix "--from=" arg then
              loop (select from (String.extract (arg, size "--from=", NONE)), url, remote_only) xs
            else
              let val (url, remote_only, rest) = strip_trailing_remote (url, remote_only) [] rest
              in ({from = from, url = url, remote_only = remote_only}, rest) end
        | [] => ({from = from, url = url, remote_only = remote_only}, [])
  in
    loop (NONE, NONE, false) args
  end

(* A .sig/.sml pair shares a logical name; a theory's name is unique. *)
fun from_theory_node plan theory =
  let
    val nodes = HolbuildBuildPlan.lookup plan theory
  in
    case (List.filter theory_node nodes, nodes) of
        (node :: _, _) => node
      | ([], node :: _) =>
          raise Error ("--from requires a theory target, not " ^ HolbuildBuildPlan.logical_name node)
      | ([], []) => raise Error ("--from " ^ theory ^ ": unknown build target: " ^ theory)
  end

fun resolve_from_theory tc project theory =
  let
    val {index, components} = prepare_source_index "run.from" (resolution_for_toolchain tc) project
    val target = hd (HolbuildSourceIndex.resolve_path_targets index [theory])
                 handle HolbuildSourceIndex.Error msg => raise Error ("--from " ^ theory ^ ": " ^ msg)
    val plan = timed_phase "run.from.plan"
                 (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index [target])
                 handle HolbuildBuildPlan.Error msg => raise Error ("--from " ^ theory ^ ": " ^ msg)
                      | HolbuildBuildPlan.UnknownTarget unknown =>
                          raise Error ("--from " ^ theory ^ ": " ^ HolbuildBuildPlan.unknown_target_message unknown)
    val node = from_theory_node plan target
  in
    {index = index, components = components, plan = plan, node = node}
  end

fun from_theory_state tc project theory =
  let
    val {index, components, plan, node} = resolve_from_theory tc project theory
    val keys = default_build_input_keys tc project index components plan
  in
    HolbuildBuildExec.run_from_state tc project plan keys node
  end

(* The state HOL starts from, the lines the run context runs first, and the
   modules it loads before [run].loads. *)
type run_start = {holstate : string, context_lines : string list, loads : string list}

fun checkpoint_start path loads =
  {holstate = path, context_lines = HolbuildBuildExec.child_policy_reset_lines, loads = loads}

(* Where run and repl start: an explicit --from theory, the theory inferred
   from the script files HOL is given, or the fallback state (check). *)
datatype run_from = FromTheory of string | FromScripts of string list | NoFrom

(* The arguments HOL loads as scripts. *)
fun script_args args =
  List.filter
    (fn arg => String.isSuffix ".sml" arg andalso
               (OS.FileSys.access (arg, [OS.FileSys.A_READ]) handle OS.SysErr _ => false))
    args

(* Of the root-package targets and their ancestors, pick the theory with
   the most ancestors. *)
fun infer_from_targets tc project {index, components} targets =
  let
    val root = root_package_name project
    fun root_source name =
      List.exists (fn (source : HolbuildSourceIndex.source) =>
                     #logical_name source = name andalso #package source = root)
                  index
    val targets =
      List.foldr (fn (name, kept) => if List.exists (fn k => k = name) kept then kept else name :: kept)
        [] (List.filter root_source targets)
  in
    if null targets then NONE
    else
      let
        val plan = timed_phase "run.infer.plan"
                     (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index targets)
        val theories =
          List.filter (fn node => theory_node node andalso HolbuildBuildPlan.package node = root)
            (HolbuildBuildPlan.selected_nodes plan)
        fun ancestors node =
          length (List.filter theory_node (HolbuildBuildPlan.transitive_project_deps plan node))
        fun deeper (node, NONE) = SOME node
          | deeper (node, SOME best) = SOME (if ancestors node > ancestors best then node else best)
      in
        Option.map HolbuildBuildPlan.logical_name (List.foldl deeper NONE theories)
      end
  end

(* Infer targets from scripts using the same dependency analysis as builds. *)
fun infer_from_theory tc project scripts =
  let
    val _ = configure_analyser_for_toolchain tc
    val prepared = prepare_source_index "run.infer" (resolution_for_toolchain tc) project
    fun referenced script =
      let val {loads, holdep_mentions, ...} = HolbuildDependencies.extract script
      in loads @ holdep_mentions end
  in
    infer_from_targets tc project prepared (List.concat (map referenced scripts))
  end

(* A usable --from checkpoint takes precedence over [run].heap; without one,
   run starts from [run].heap when RUN_HEAP and it is configured, and from the
   base state otherwise. *)
fun run_start tc project run_heap from : run_start =
  let
    val (fallback, fallback_name) =
      case (run_heap, HolbuildProject.abs_run_heap project) of
          (true, SOME heap) => (heap, "[run].heap " ^ heap)
        | _ => (HolbuildToolchain.base_state tc, "the HOL base state")
    val fallback_start = {holstate = fallback, context_lines = [], loads = []}
    fun start label theory =
      let
        fun note text =
          if run_heap then HolbuildStatus.message_stderr ("holbuild: " ^ label ^ ": " ^ text ^ "\n")
          else ()
      in
        case from_theory_state tc project theory of
            HolbuildBuildExec.DepsLoadedState {path, load = SOME stem} =>
              (note ("starting from its deps_loaded checkpoint and loading " ^ OS.Path.file stem);
               checkpoint_start path [stem])
          | HolbuildBuildExec.DepsLoadedState {path, load = NONE} =>
              (note ("it is not built for its current source; starting from its deps_loaded " ^
                     "checkpoint, which has only its ancestors loaded");
               checkpoint_start path [])
          | HolbuildBuildExec.NoRunFromState reason =>
              (note (reason ^ "; starting from " ^ fallback_name); fallback_start)
      end
  in
    case from of
        NoFrom => fallback_start
      | FromTheory theory => start ("--from " ^ theory) theory
      | FromScripts scripts =>
          (* Nobody asked for a theory, so a script or project the analysis or
             checkpoint lookup cannot handle starts HOL as it would without
             inference. *)
          (case infer_from_theory tc project scripts of
               NONE => fallback_start
             | SOME theory => start ("--from " ^ theory ^ " (inferred from the scripts' dependencies)") theory)
          handle exn =>
            case build_iteration_error_message exn of
                SOME msg =>
                  (HolbuildStatus.message_stderr
                     ("holbuild: could not infer --from from the scripts' dependencies: " ^ msg ^
                      "; starting from " ^ fallback_name ^ "\n");
                   fallback_start)
              | NONE => raise exn
  end

fun hol_run_argv tc holstate subcommand context user_args =
  HolbuildToolchain.hol_subcommand_argv tc subcommand @ ["--holstate", holstate, context] @ user_args

fun remote_from_targets tc project from =
  case from of
      NoFrom => []
    | FromTheory theory => [HolbuildBuildPlan.logical_name (#node (resolve_from_theory tc project theory))]
    | FromScripts scripts =>
        ((case infer_from_theory tc project scripts of
              NONE => []
            | SOME theory => [theory])
         handle exn =>
           case build_iteration_error_message exn of
               SOME _ => []
             | NONE => raise exn)

(* With run_heap false, HOL starts from a valid deps_loaded checkpoint or the
   toolchain's base state even when [run].heap is configured. build_request
   builds the [run].loads targets (and on RemoteExec with run_heap true, any
   --from or inferred theory) in build_mode. *)
fun run_hol_status runner tc cli_jobs build_mode build_request run_heap from subcommand user_args =
  let
    val configured_project = timed_phase "project.discover" load_project
    val run_loads = #run_loads configured_project
    val extra_targets =
      case (run_heap, build_mode) of
          (true, RemoteExec _) =>
            List.filter (fn t => not (List.exists (fn l => l = t) run_loads))
              (remote_from_targets tc configured_project from)
        | _ => []
    val prebuild_targets = run_loads @ extra_targets
    val _ =
      if null prebuild_targets then ()
      else build_once_with_prepared_mode build_mode tc cli_jobs NONE (build_request prebuild_targets)
    val project =
      if null prebuild_targets then configured_project
      else timed_phase "run.project.rediscover" load_project
    val {holstate, context_lines, loads} = run_start tc project run_heap from
    val packages = resolved_packages (resolution_for_toolchain tc) project
    fun invoke context =
      runner (hol_run_argv tc holstate subcommand context user_args)
  in
    HolbuildToolchain.with_run_context project packages context_lines loads invoke
  end

fun run_hol_with runner tc cli_jobs subcommand args =
  let
    val ({from, url, remote_only}, user_args) = split_run_options args
    val build_mode =
      case url of
          SOME url => RemoteExec {url = url, remote_only = remote_only, detach = false, attach = NONE, priority = 0,
                          speculative_loading = NONE}
        | NONE =>
            if remote_only then raise Error "--remote-only needs --remote-exec URL"
            else BuildTargets
    val run_from =
      case from of
          SOME theory => FromTheory theory
        | NONE =>
            (case script_args user_args of
                 [] => NoFrom
               | scripts => FromScripts scripts)
  in
    if HolbuildToolchain.success (run_hol_status runner tc cli_jobs build_mode heap_build_request true run_from subcommand user_args) then ()
    else raise Error ("hol " ^ subcommand ^ " failed")
  end

fun run_hol tc cli_jobs subcommand user_args =
  run_hol_with HolbuildToolchain.run_reserved tc cli_jobs subcommand user_args

fun repl_hol tc cli_jobs user_args =
  run_hol_with HolbuildToolchain.run_interactive tc cli_jobs "repl" user_args

fun parse_check_selector selector =
  case String.fields (fn c => c = #":") selector of
      [theory] =>
        if theory = "" then raise Error "check requires THEORY or THEORY:THEOREM"
        else {theory = theory, theorem = NONE}
    | [theory, theorem] =>
        if theory = "" orelse theorem = "" then
          raise Error "check requires THEORY or THEORY:THEOREM"
        else {theory = theory, theorem = SOME theorem}
    | _ => raise Error "check requires THEORY or THEORY:THEOREM"

(* The implicit HOL package's id as source-index nodes carry it, so that
   HOL's own sources can be told apart from the project's. *)
fun hol_package_id tc project =
  let
    val graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution_for_toolchain tc}
    val hol = HolbuildProjectGraph.hol graph
  in
    case List.find (fn package => HolbuildProjectGraph.package_id package = hol)
                   (HolbuildProjectGraph.packages graph) of
        SOME package => HolbuildSourceIndex.source_graph_package_id package
      | NONE => raise Error "dependency graph has no hol package"
  end

(* The theory names HOL itself does not declare: those of the root package
   and its dependency packages.  Axioms in these theories are findings. *)

fun project_theory_names hol index =
  let
    fun project_theory source =
      theory_source source andalso #package_id (#node source) <> hol
  in
    map (HolbuildBuildExec.theory_name_from_logical o #logical_name)
        (List.filter project_theory index)
  end

(* Calls that can forge a theorem or change the logical context while leaving
   no oracle tag or axiom in the exported theory: HOL kernel and theory-loading
   internals, and Poly/ML escapes that defeat type abstraction or run code a
   source scan can't see.  Calls that leave a tag (mk_thm, mk_oracle_thm) or an
   axiom (new_axiom) are reported from the loaded theory instead. *)
val kernel_bypass_names =
  ["disk_thm", "Tag.read_disk_tag", "mk_axiom_thm", "register_replayed_axiom",
   "upd_binding", "incorporate_types", "incorporate_consts", "link_parents",
   "TheoryReader", "RunCall", "unsafeCast", "PolyML.compiler", "PolyML.Compiler",
   "PolyML.use", "OS.Process.system", "Unix.execute"]

(* The kernel-bypass names a source text uses, as (line, name), in order. *)
fun kernel_bypass_uses text =
  let
    val code = HolbuildDependencies.blank_comments_and_strings text
    val n = size code
    fun boundary i = i < 0 orelse i >= n orelse not (HolbuildDependencies.is_word_char (String.sub (code, i)))
    fun name_at i name =
      i + size name <= n andalso String.sub (code, i) = String.sub (name, 0) andalso
      boundary (i - 1) andalso boundary (i + size name) andalso
      String.substring (code, i, size name) = name
    fun scan i line acc =
      if i >= n then rev acc
      else
        let
          val acc = List.foldl (fn (name, acc) => if name_at i name then (line, name) :: acc else acc)
                               acc kernel_bypass_names
          val line = if String.sub (code, i) = #"\n" then line + 1 else line
        in scan (i + 1) line acc end
  in
    scan 0 1 []
  end

(* For each of LOGICAL_NAMES, the kernel-bypass findings in the sources the
   theory is built from, outside HOL.  One plan covers them all; a theory's
   sources are its closure in that plan, in the order its own plan would give,
   and each source is read and scanned once. *)
fun kernel_bypass_findings tc hol components index logical_names =
  let
    val plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index
                 (HolbuildBuildPlan.unique_strings logical_names)
    val scanned : (string, string list) Redblackmap.dict ref = ref (Redblackmap.mkDict String.compare)
    fun findings source =
      case Redblackmap.peek (!scanned, #source_path source) of
          SOME found => found
        | NONE =>
            let
              val found =
                map (fn (line, name) =>
                        #package source ^ ":" ^ #relative_path source ^ ":" ^ Int.toString line ^
                        ": kernel bypass: " ^ name)
                    (kernel_bypass_uses (read_text (#source_path source)))
            in scanned := Redblackmap.insert (!scanned, #source_path source, found); found end
  in
    fn logical_name =>
      List.concat (map findings
        (List.filter (fn source => #package_id (#node source) <> hol)
           (map HolbuildBuildPlan.source_of
              (HolbuildBuildPlan.selected_closure plan (HolbuildBuildPlan.lookup plan logical_name)))))
  end

(* An SML script for `hol run` that loads the theory and prints the
   findings.  Theorems loaded from disk keep their oracles but not the axioms
   they depend on, so axioms are found by scanning the ancestry instead. *)
fun check_script {logical_name, theorem, project_theories, source_findings} =
  let
    val sml_string = HolbuildToolchain.sml_string
    val theory = HolbuildBuildExec.theory_name_from_logical logical_name
    val selected =
      case theorem of
          NONE => "NONE"
        | SOME name => "SOME " ^ sml_string name
  in
    String.concatWith "\n"
      [HolbuildToolchain.run_load_line logical_name,
       "local",
       "  val theory = " ^ sml_string theory,
       "  val selected : string option = " ^ selected,
       "  val project_theories = " ^ HolbuildToolchain.sml_list project_theories,
       "  val source_findings = " ^ HolbuildToolchain.sml_list source_findings,
       "  fun out s = (TextIO.output(TextIO.stdOut, s ^ \"\\n\"); TextIO.flushOut TextIO.stdOut)",
       "  fun fail s = (TextIO.output(TextIO.stdErr, \"holbuild: \" ^ s ^ \"\\n\");",
       "                TextIO.flushOut TextIO.stdErr; OS.Process.exit OS.Process.failure)",
       "  fun qualified thy name = thy ^ \"Theory.\" ^ name",
       "  fun by_name ((a, _), (b, _)) = String.compare(a, b)",
       "  val stored = Listsort.sort by_name (DB.thms theory)",
       "  val checked =",
       "    case selected of",
       "        NONE => stored",
       "      | SOME name =>",
       "          (case List.filter (fn (n, _) => n = name) stored of",
       "               [] => fail (\"theorem not found: \" ^ qualified theory name)",
       "             | found => found)",
       "  fun theorem_oracles (name, th) =",
       "    case List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th))) of",
       "        [] => []",
       "      | oracles => [qualified theory name ^ \": \" ^ String.concatWith \", \" oracles]",
       "  fun theorem_hypotheses (name, th) =",
       "    if null (Thm.hyp th) then []",
       "    else [qualified theory name ^ \": undischarged hypotheses\"]",
       "  fun project_theory thy = List.exists (fn t => t = thy) project_theories",
       "  fun theory_axioms thy =",
       "    map (fn (name, _) => qualified thy name ^ \": axiom\")",
       "        (Listsort.sort by_name (DB.axioms thy))",
       "  val findings =",
       "    source_findings @",
       "    List.concat (map theorem_oracles checked) @",
       "    List.concat (map theorem_hypotheses checked) @",
       "    List.concat (map theory_axioms",
       "                   (List.filter project_theory (theory :: Theory.ancestry theory)))",
       "  fun count n noun = Int.toString n ^ \" \" ^ noun ^ (if n = 1 then \"\" else \"s\")",
       "  val subject =",
       "    case selected of NONE => theory ^ \"Theory\" | SOME name => qualified theory name",
       "in",
       "  val _ = List.app out findings",
       "  val _ =",
       "    if null findings then",
       "      out (subject ^ \": clean (\" ^ count (length checked) \"theorem\" ^ \")\")",
       "    else",
       "      (out (subject ^ \": \" ^ count (length findings) \"finding\");",
       "       HolbuildCheckFailed := true)",
       "end;",
       ""]
  end

(* An SML script for `hol run` that loads the theory and prints one line per
   axiom, definition and theorem stored in it and its ancestors.  The lines
   start with "fingerprint" to tell them from build and HOL messages, which
   share stdout. *)
fun fingerprint_script logical_names =
  let
    val logical_names = HolbuildBuildPlan.unique_strings logical_names
    val theories = map HolbuildBuildExec.theory_name_from_logical logical_names
  in
    String.concatWith "\n"
      (["local"] @ map HolbuildToolchain.run_load_line logical_names @
      ["  val theories = " ^ HolbuildToolchain.sml_list theories,
       "  fun oracles th =",
       "    case Listsort.sort String.compare",
       "           (List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th)))) of",
       "        [] => \"-\"",
       "      | names => String.concatWith \",\" names",
       "  fun items thy (kind, stored) =",
       "    map (fn (name, th) =>",
       "            String.concatWith \"\\t\"",
       "              [\"fingerprint\", thy ^ \"Theory\", kind, name, HolbuildFingerprint.thm th,",
       "               oracles th] ^ \"\\n\")",
       "        (stored thy)",
       "  fun theory_items thy =",
       "    List.concat (map (items thy)",
       "      [(\"axiom\", DB.axioms), (\"definition\", DB.definitions), (\"theorem\", DB.theorems)])",
       "  val ancestry = Redblackset.listItems (Redblackset.addList",
       "    (Redblackset.empty String.compare,",
       "     List.concat (map (fn thy => thy :: Theory.ancestry thy) theories)))",
       "  val lines = List.concat (map theory_items ancestry)",
       "in",
       "  val _ = List.app (fn line => TextIO.output (TextIO.stdOut, line))",
       "                   (Listsort.sort String.compare lines)",
       "  val _ = TextIO.flushOut TextIO.stdOut",
       "end;",
       ""])
  end

(* Build once for all selectors, then inspect the restored artifacts. *)
fun with_check_targets tc cli_jobs build_mode theories inspect =
  let
    val project = timed_phase "project.discover" load_project
    val {index, ...} = prepare_source_index "check" (resolution_for_toolchain tc) project
    val logical_names = map (#logical_name o find_theory_source "check" index) theories
    val targets = HolbuildBuildPlan.unique_strings logical_names
    val _ = build_once_with_prepared_mode build_mode tc cli_jobs NONE (plain_build_request targets)
    val project = timed_phase "check.project.rediscover" load_project
    val {index, components} = prepare_source_index "check" (resolution_for_toolchain tc) project
  in
    inspect {project = project, index = index, components = components,
             logical_names = logical_names}
  end

(* Fingerprinting needs HOL terms; ordinary checks only need stored metadata. *)
fun run_check_script tc cli_jobs build_mode theories make_script =
  with_check_targets tc cli_jobs build_mode theories
  (fn context as {project, index, components, logical_names} =>
  let
    val targets = HolbuildBuildPlan.unique_strings logical_names
    val from =
      case targets of
          [target] => FromTheory target
        | _ =>
            (* These targets were just built, so their plan needs no script-analysis fallback. *)
            (case infer_from_targets tc project {index = index, components = components} targets of
                 SOME target => FromTheory target
               | NONE => NoFrom)
    val script_path = HolbuildToolchain.invocation_sml_file project "holbuild-check"
    val _ = write_text_file script_path
              (make_script context)
    fun cleanup () = OS.FileSys.remove script_path handle OS.SysErr _ => ()
    val status =
      (* A run heap may hold an older copy of the theory, which load would keep. *)
      run_hol_status HolbuildToolchain.run_reserved tc cli_jobs build_mode plain_build_request false from "run" [script_path]
      handle e => (cleanup (); raise e)
  in
    cleanup ();
    if HolbuildToolchain.success status then () else OS.Process.exit OS.Process.failure
  end)

type check_theorem = {oracles : string list, hypotheses : bool, axiom : bool}
type check_data = {parents : string list, stored : (string * check_theorem) list}

(* Read no terms: tags and the presence of hypotheses are in the export metadata. *)
fun read_check_data path theory : check_data =
  let
    open HolbuildBuildExec
    fun items sexp =
      let fun loop (SSymbol "nil") acc = rev acc
            | loop (SCons (a, b)) acc = loop b (a :: acc)
            | loop _ _ = raise BadTheoryData
      in loop sexp [] end
    fun tagged tag (SCons (SSymbol name, rest)) =
          if name = tag then rest else raise BadTheoryData
      | tagged _ _ = raise BadTheoryData
    fun string (SString s) =
          (case String.scan Substring.getc (Substring.full s) of
               SOME (value, rest) => if Substring.isEmpty rest then value else raise BadTheoryData
             | NONE => raise BadTheoryData)
      | string _ = raise BadTheoryData
    val (header, core) =
      case items (parse_sexp (read_text path)) of
          [SSymbol "theory", header, core, _, _] => (header, core)
        | _ => raise BadTheoryData
    val parents =
      case header of
          SCons (name, parents) =>
            if string name <> theory then raise BadTheoryData
            else map (fn SCons (name, _) => string name | _ => raise BadTheoryData) (items parents)
        | _ => raise BadTheoryData
    val (tables, exports) =
      case tagged "core-data" core of
          SCons pair => pair
        | _ => raise BadTheoryData
    val strings =
      case items (tagged "tables" tables) of
          table :: _ => Vector.fromList (map string (items (tagged "string-table" table)))
        | _ => raise BadTheoryData
    val theorems =
      case items (tagged "exports" exports) of
          [_, _, theorems] => items theorems
        | _ => raise BadTheoryData
    fun theorem entry =
      case items entry of
          [SInteger name, SCons (_, tags), info, terms] =>
            let
              val name =
                case strict_nonnegative_int name of
                    SOME i => Vector.sub (strings, i)
                  | NONE => raise BadTheoryData
              val axiom =
                case items info of
                    SInteger class :: SInteger _ :: _ =>
                      if List.exists (fn c => c = class) ["0", "1", "2"] then class = "0"
                      else raise BadTheoryData
                  | _ => raise BadTheoryData
              val hypotheses =
                case items terms of [] => raise BadTheoryData | _ :: hyps => not (null hyps)
              val oracles = Redblackset.listItems (Redblackset.addList
                (Redblackset.empty String.compare, List.filter (fn s => s <> "DISK_THM") (map string (items tags))))
            in (name, {oracles = oracles, hypotheses = hypotheses, axiom = axiom}) end
        | _ => raise BadTheoryData
    (* DB.bindl replaces an earlier binding with the same exact name. *)
    val stored = List.foldl (fn (entry, acc) => Redblackmap.insert (acc, #1 entry, #2 entry))
                  (Redblackmap.mkDict String.compare) (map theorem theorems)
  in
    {parents = parents, stored = Redblackmap.listItems stored}
  end
  handle HolbuildBuildExec.BadTheoryData => raise Error ("malformed theory data: " ^ path)
       | Subscript => raise Error ("invalid string index in theory data: " ^ path)

fun check_stored_data tc cli_jobs build_mode selections {project, index, components, logical_names} =
  let
    val run_loads = #run_loads project
    val _ = if null run_loads then () else
      build_once_with_prepared_mode build_mode tc cli_jobs NONE (plain_build_request run_loads)
    val hol = hol_package_id tc project
    val bypass_findings = kernel_bypass_findings tc hol components index logical_names
    val sources = List.filter theory_source index
    val project_theories = Redblackset.addList
      (Redblackset.empty String.compare, project_theory_names hol index)
    val paths = List.foldl (fn (source, acc) =>
      Redblackmap.insert (acc, HolbuildBuildExec.theory_name_from_logical (#logical_name source),
        HolbuildBuildExec.one_with_suffix ".dat" (#theory_data (#artifacts source))))
      (Redblackmap.mkDict String.compare) sources
    val summaries : (string, check_data) Redblackmap.dict ref = ref (Redblackmap.mkDict String.compare)
    fun data thy =
      case Redblackmap.peek (!summaries, thy) of
          SOME summary => summary
        | NONE =>
            let
              val path = case Redblackmap.peek (paths, thy) of
                  SOME path => path | NONE => raise Error ("theory data not found: " ^ thy ^ "Theory")
              val summary = read_check_data path thy
            in summaries := Redblackmap.insert (!summaries, thy, summary); summary end
    fun qualified thy name = thy ^ "Theory." ^ name
    fun count n noun = Int.toString n ^ " " ^ noun ^ (if n = 1 then "" else "s")
    fun out s = (HolbuildBoundedOutput.text (TextIO.stdOut, s ^ "\n"); TextIO.flushOut TextIO.stdOut)
    fun check (logical_name, {theory = _, theorem}) =
      let
        val thy = HolbuildBuildExec.theory_name_from_logical logical_name
        val summary = data thy
        val checked = case theorem of
            NONE => #stored summary
          | SOME name =>
              (case List.filter (fn (n, _) => n = name) (#stored summary) of
                   [] => raise Error ("theorem not found: " ^ qualified thy name)
                 | found => found)
        (* Theory.Graph.ancestryl folds left, prepending before visiting parents. *)
        fun ancestors parents state = List.foldl (fn (parent, (seen, acc)) =>
          if not (Redblackset.member (project_theories, parent)) orelse
             Redblackset.member (seen, parent) then (seen, acc)
          else ancestors (#parents (data parent)) (Redblackset.add (seen, parent), parent :: acc)) state parents
        val (_, ancestry) = ancestors (#parents summary) (Redblackset.empty String.compare, [])
        val ancestry = if Redblackset.member (project_theories, thy) then thy :: ancestry else ancestry
        fun axioms ancestor = map (fn (name, _) => qualified ancestor name ^ ": axiom")
          (List.filter (fn (_, info) => #axiom info) (#stored (data ancestor)))
        val findings = bypass_findings logical_name @
          List.mapPartial (fn (name, info) => if null (#oracles info) then NONE
            else SOME (qualified thy name ^ ": " ^ String.concatWith ", " (#oracles info))) checked @
          List.mapPartial (fn (name, info) => if #hypotheses info
            then SOME (qualified thy name ^ ": undischarged hypotheses") else NONE) checked @
          List.concat (map axioms ancestry)
        val subject = case theorem of NONE => thy ^ "Theory" | SOME name => qualified thy name
      in
        List.app out findings;
        out (subject ^ ": " ^ (if null findings then "clean (" ^ count (length checked) "theorem" ^ ")"
                                else count (length findings) "finding"));
        not (null findings)
      end
    val failed = ListPair.mapEq check (logical_names, selections)
  in
    if List.exists (fn failure => failure) failed then OS.Process.exit OS.Process.failure else ()
  end

(* with_fingerprints also prints the fingerprint listing of the selected
   theories, in the same HOL session, before the exit status is decided. *)
fun check_selectors tc cli_jobs build_mode {with_fingerprints} selectors =
  let
    val selections = map parse_check_selector selectors
    fun make_script {project, index, components, logical_names} =
      let
        val hol = hol_package_id tc project
        val project_theories = project_theory_names hol index
        val bypass_findings = kernel_bypass_findings tc hol components index logical_names
        fun block (logical_name, {theory, theorem}) =
          check_script {logical_name = logical_name, theorem = theorem,
                        project_theories = project_theories,
                        source_findings = bypass_findings logical_name}
      in
        "local val HolbuildCheckFailed = ref false in\n" ^
        String.concat (ListPair.mapEq block (logical_names, selections)) ^
        (if with_fingerprints then fingerprint_script logical_names else "") ^
        "val _ = if !HolbuildCheckFailed then OS.Process.exit OS.Process.failure else ();\nend;\n"
      end
  in
    if with_fingerprints then
      run_check_script tc cli_jobs build_mode (map #theory selections) make_script
    else
      with_check_targets tc cli_jobs build_mode (map #theory selections)
        (check_stored_data tc cli_jobs build_mode selections)
  end

fun check_fingerprint tc cli_jobs build_mode selectors =
  let
    fun theory selector =
      case parse_check_selector selector of
          {theory, theorem = NONE} => theory
        | _ => raise Error "check --fingerprint takes a theory, not THEORY:THEOREM"
  in
    run_check_script tc cli_jobs build_mode (map theory selectors) (fingerprint_script o #logical_names)
  end

fun check_command tc cli_jobs args =
  let
    val ({url, remote_only}, args) = split_remote_prebuild_flags "check" args
    val selectors =
      case args of
          "--fingerprint" :: rest => rest
        | "--with-fingerprints" :: rest => rest
        | _ => args
    val _ =
      case List.find (String.isPrefix "-") selectors of
          SOME flag => raise Error ("unknown check option: " ^ flag)
        | NONE => ()
    val build_mode =
      case url of
          SOME u => RemoteExec {url = u, remote_only = remote_only, detach = false, attach = NONE, priority = 0,
                          speculative_loading = NONE}
        | NONE => BuildTargets
  in
    case args of
        "--fingerprint" :: (theories as _ :: _) => check_fingerprint tc cli_jobs build_mode theories
      | [] => raise Error "usage: holbuild check THEORY[:THEOREM] [THEORY[:THEOREM] ...] | check --fingerprint THEORY [THEORY ...]"
      | ["--fingerprint"] => raise Error "check --fingerprint requires at least one theory"
      | "--with-fingerprints" :: (selectors as _ :: _) =>
          check_selectors tc cli_jobs build_mode {with_fingerprints = true} selectors
      | ["--with-fingerprints"] => raise Error "check --with-fingerprints requires at least one selector"
      | selectors => check_selectors tc cli_jobs build_mode {with_fingerprints = false} selectors
  end

fun removed_legacy_plan_command _ _ =
  raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"

fun execution_plan_command tc args =
  (configure_analyser_for_toolchain tc;
   case args of
       [selector] => print_execution_plan_selector true (load_project ()) selector
     | _ => raise Error "usage: holbuild execution-plan THEORY:[theorem:|termination:]NAME")

fun reject_json command =
  if HolbuildStatus.json_mode () then
    raise Error ("--json does not support " ^ command ^ " yet")
  else ()

fun dispatch tc jobs args =
  case args of
      [] => build tc jobs []
    | "context" :: rest => (reject_json "context"; context tc rest)
    | "execution-plan" :: rest => (reject_json "execution-plan"; execution_plan_command tc rest)
    | "check" :: rest => (reject_json "check"; check_command tc jobs rest)
    | "goalfrag-plan" :: rest => removed_legacy_plan_command tc rest
    | "build" :: rest => build tc jobs rest
    | "clean" :: rest => (reject_json "clean"; clean_targets rest)
    | "heap" :: rest => (reject_json "heap"; build_heap tc jobs rest)
    | "executable" :: rest => (reject_json "executable"; build_executable tc jobs rest)
    | "run" :: rest => (reject_json "run"; run_hol tc jobs "run" rest)
    | "repl" :: rest => (reject_json "repl"; repl_hol tc jobs rest)
    | "export" :: rest => (reject_json "export"; export_archive tc jobs rest)
    | "action-spec" :: rest => (reject_json "action-spec"; action_spec_command tc jobs rest)
    | "run-action" :: rest => (reject_json "run-action"; run_action_command tc jobs rest)
    | "import" :: rest => (reject_json "import"; import_archive rest)
    | cmd :: _ =>
        if known_command cmd then raise Error ("unknown command: " ^ cmd)
        else
          (* A first word that is no target may be a mistyped command. *)
          build tc jobs args
          handle HolbuildBuildPlan.UnknownTarget (target, candidates) =>
            raise HolbuildBuildPlan.UnknownTarget
                    (target, if target = cmd then command_names @ candidates else candidates)

datatype gc_scope = GcProjectAndCache | GcProjectOnly | GcCacheOnly | GcToolchainsOnly

fun gc_scope_flag scope =
  case scope of
      GcProjectAndCache => ""
    | GcProjectOnly => "--clean-only"
    | GcCacheOnly => "--cache-only"
    | GcToolchainsOnly => "--toolchains-only"

fun select_gc_scope scope selected =
  if scope = GcProjectAndCache orelse scope = selected then selected
  else raise Error (gc_scope_flag scope ^ " and " ^ gc_scope_flag selected ^ " are mutually exclusive")

fun parse_gc_args args =
  let
    fun loop days max_checkpoints_gb scope rest =
      case rest of
          [] => (days, max_checkpoints_gb, scope)
        | "--retention-days" :: n :: xs => loop (HolbuildCache.parse_days n) max_checkpoints_gb scope xs
        | "--days" :: n :: xs => loop (HolbuildCache.parse_days n) max_checkpoints_gb scope xs
        | "--max-checkpoints-gb" :: n :: xs =>
            (case Int.fromString n of
                 SOME gb => if gb >= 0 then loop days (SOME gb) scope xs
                            else raise Error "--max-checkpoints-gb must be non-negative"
               | NONE => raise Error "--max-checkpoints-gb requires an integer")
        | "--max-checkpoints-gb" :: [] => raise Error "--max-checkpoints-gb requires GB"
        | "--clean-only" :: xs => loop days max_checkpoints_gb (select_gc_scope scope GcProjectOnly) xs
        | "--cache-only" :: xs => loop days max_checkpoints_gb (select_gc_scope scope GcCacheOnly) xs
        | "--toolchains-only" :: xs => loop days max_checkpoints_gb (select_gc_scope scope GcToolchainsOnly) xs
        | arg :: _ => raise Error ("unknown gc option: " ^ arg)
  in
    loop HolbuildCache.default_retention_days NONE GcProjectAndCache args
  end

fun run_project_gc (days, max_checkpoints_gb_option) =
  let
    val project = load_project ()
    val max_checkpoints_gb = Option.getOpt(max_checkpoints_gb_option, HolbuildBuildExec.project_checkpoint_limit_gb project)
    fun clean_project () = HolbuildBuildExec.clean_project project days max_checkpoints_gb
  in
    HolbuildBuildExec.with_project_lock project "gc" clean_project
  end

fun gc args =
  let
    val (days, max_checkpoints_gb, scope) = parse_gc_args args
    fun cache_gc () =
      (HolbuildCache.gc_root (HolbuildCache.cache_root ()) days;
       HolbuildBuildExec.gc_checkpoint_store days)
  in
    case scope of
        GcProjectAndCache => (run_project_gc (days, max_checkpoints_gb); cache_gc ())
      | GcProjectOnly => run_project_gc (days, max_checkpoints_gb)
      | GcCacheOnly => cache_gc ()
      | GcToolchainsOnly => HolbuildCache.gc_toolchains_root (HolbuildCache.cache_root ()) days
  end

fun reject_holdir holdir =
  case holdir of
      SOME _ => raise Error "--holdir is no longer supported; declare dependencies.hol"
    | NONE => ()

fun project_hol_holdir kernel_variant jobs project =
  let val resolution = {kernel_variant = kernel_variant}
  in
    (ignore (HolbuildProjectGraph.resolve {project = project, resolution = resolution});
     case HolbuildProject.resolved_hol_dependency_with resolution project of
         SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
           HolbuildHolSharedCache.ensure_built_with_kernel jobs
             {git = git, rev = rev, kernel_variant = kernel_variant}
       | _ => raise Error "schema 2 project has no dependencies.hol")
  end

fun effective_toolchain_for kernel_variant holdir maxheap jobs =
  let
    val project = load_project ()
    val _ = reject_holdir holdir
  in
    {holdir = project_hol_holdir kernel_variant jobs project, maxheap = maxheap,
     kernel_variant = kernel_variant}
  end

fun effective_toolchain holdir maxheap jobs =
  effective_toolchain_for HolbuildHolToolchainConfig.StandardKernel holdir maxheap jobs

fun tracing_toolchain holdir maxheap jobs =
  effective_toolchain_for HolbuildHolToolchainConfig.TracingKernel holdir maxheap jobs

fun context_toolchain_for kernel_variant holdir maxheap =
  let
    val _ = load_project ()
    val _ = reject_holdir holdir
  in
    {holdir = "", maxheap = maxheap, kernel_variant = kernel_variant}
  end

fun parse_context_args args =
  case args of
      [] => HolbuildHolToolchainConfig.StandardKernel
    | ["--trknl"] => HolbuildHolToolchainConfig.TracingKernel
    | _ => raise Error "usage: holbuild context [--trknl]"

fun parse_buildhol_args args =
  case args of
      [] => HolbuildHolToolchainConfig.StandardKernel
    | ["--trknl"] => HolbuildHolToolchainConfig.TracingKernel
    | _ => raise Error "usage: holbuild buildhol [--trknl]"

fun buildhol holdir maxheap jobs args =
  let
    val kernel_variant = parse_buildhol_args args
    val project = load_project ()
    val _ = reject_holdir holdir
    val holdir = project_hol_holdir kernel_variant jobs project
  in
    print (holdir ^ "\n")
  end

fun exec_action_command maxheap jobs args =
  let
    fun gb label text =
      case Int.fromString text of
          SOME n => if n >= 0 then IntInf.fromInt n * 1073741824
                    else raise Error (label ^ " must be a non-negative integer")
        | NONE => raise Error (label ^ " must be a non-negative integer")
    val sweep_only = List.exists (fn arg => arg = "--sweep-only") args
    val pipeline = List.exists (fn arg => arg = "--pipeline") args
    val last_host = List.exists (fn arg => arg = "--last-host") args
    val answer_before_upload = List.exists (fn arg => arg = "--answer-before-upload") args
    val deps_heap_only = List.exists (fn arg => arg = "--share-deps-heap") args
    val args = List.filter (fn arg => arg <> "--sweep-only" andalso arg <> "--pipeline" andalso
                                      arg <> "--last-host" andalso arg <> "--share-deps-heap" andalso
                                      arg <> "--answer-before-upload") args
    fun parse (opts as {spec, result, spec_file, limit, reserve, floor, share}) rest =
      case rest of
          [] => opts
        | "--result" :: file :: xs =>
            parse {spec = spec, result = SOME file, spec_file = spec_file, limit = limit, reserve = reserve,
                   floor = floor, share = share} xs
        | "--spec-file" :: file :: xs =>
            parse {spec = spec, result = result, spec_file = SOME file, limit = limit, reserve = reserve,
                   floor = floor, share = share} xs
        | "--cache-limit-gb" :: n :: xs =>
            parse {spec = spec, result = result, spec_file = spec_file, limit = SOME (gb "--cache-limit-gb" n),
                   reserve = reserve, floor = floor, share = share} xs
        | "--cache-reserve-gb" :: n :: xs =>
            parse {spec = spec, result = result, spec_file = spec_file, limit = limit,
                   reserve = SOME (gb "--cache-reserve-gb" n), floor = floor, share = share} xs
        | "--cache-min-free-gb" :: n :: xs =>
            parse {spec = spec, result = result, spec_file = spec_file, limit = limit, reserve = reserve,
                   floor = gb "--cache-min-free-gb" n, share = share} xs
        | "--share-heaps" :: xs =>
            parse {spec = spec, result = result, spec_file = spec_file, limit = limit, reserve = reserve,
                   floor = floor, share = true} xs
        | ["--result"] => raise Error "--result requires FILE"
        | ["--spec-file"] => raise Error "--spec-file requires FILE"
        | ["--cache-limit-gb"] => raise Error "--cache-limit-gb requires N"
        | ["--cache-reserve-gb"] => raise Error "--cache-reserve-gb requires N"
        | ["--cache-min-free-gb"] => raise Error "--cache-min-free-gb requires N"
        | arg :: xs =>
            if String.isPrefix "-" arg then raise Error ("unknown exec-action option: " ^ arg)
            else
              case spec of
                  NONE =>
                    parse {spec = SOME arg, result = result, spec_file = spec_file, limit = limit, reserve = reserve,
                           floor = floor, share = share} xs
                | SOME _ => raise Error "exec-action takes one SPEC-SHA256"
    val ahead_parents = ref []
    val checkout = ref (NONE : string option)
    fun ahead_parent text =
      case String.fields (fn c => c = #":") text of
          [input_key, spec_sha256] =>
            if input_key <> "" andalso spec_sha256 <> "" then {input_key = input_key, spec_sha256 = spec_sha256}
            else raise Error ("--ahead-parent takes INPUT_KEY:SPEC-SHA256, not " ^ text)
        | _ => raise Error ("--ahead-parent takes INPUT_KEY:SPEC-SHA256, not " ^ text)
    fun take_ahead [] = []
      | take_ahead ("--ahead-parent" :: text :: xs) =
          let val parent = ahead_parent text
          in
            if List.exists (fn {input_key, ...} => input_key = #input_key parent) (!ahead_parents)
            then raise Error ("--ahead-parent names " ^ #input_key parent ^ " twice")
            else (ahead_parents := parent :: !ahead_parents; take_ahead xs)
          end
      | take_ahead ("--ahead-wait-seconds" :: n :: xs) =
          (case Int.fromString n of
               SOME seconds =>
                 if seconds > 0 then HolbuildBuildExec.ahead_wait_limit := Time.fromSeconds (IntInf.fromInt seconds)
                 else raise Error "--ahead-wait-seconds must be a positive integer"
             | NONE => raise Error "--ahead-wait-seconds must be a positive integer";
           take_ahead xs)
      | take_ahead ("--checkout" :: id :: xs) = (checkout := SOME id; take_ahead xs)
      | take_ahead ["--checkout"] = raise Error "--checkout requires ID"
      | take_ahead ["--ahead-parent"] = raise Error "--ahead-parent requires INPUT_KEY:SPEC-SHA256"
      | take_ahead ["--ahead-wait-seconds"] = raise Error "--ahead-wait-seconds requires N"
      | take_ahead (x :: xs) = x :: take_ahead xs
    val {spec, result, spec_file, limit, reserve, floor, share} =
      parse {spec = NONE, result = NONE, spec_file = NONE, limit = NONE, reserve = NONE, floor = 0,
             share = deps_heap_only} (take_ahead args)
    val _ =
      if deps_heap_only andalso List.exists (fn arg => arg = "--share-heaps") args then
        raise Error "exec-action takes --share-heaps or --share-deps-heap, not both"
      else ()
    val cache_cap =
      case limit of
          SOME limit =>
            {limit_bytes = limit, reserve_bytes = Option.getOpt (reserve, limit div 10), min_free_bytes = floor}
        | NONE => raise Error "exec-action requires --cache-limit-gb N"
    val _ =
      if not sweep_only then ()
      else if Option.isSome spec then raise Error "exec-action --sweep-only takes no SPEC-SHA256"
      else
        (HolbuildBuildExec.sweep_worker_cache cache_cap;
         TextIO.flushOut TextIO.stdErr;
         Posix.Process.exit 0w0)
    val spec = case spec of SOME s => s | NONE => raise Error "exec-action requires SPEC-SHA256"
    fun toolchain {git, rev, kernel = _} =
      let
        val _ = HolbuildActionSandbox.require_trusted_repository {git = git, rev = rev}
                handle HolbuildActionSandbox.Rejected msg =>
                  raise HolbuildBuildExec.ActionFailed (HolbuildBuildExec.SpecRejected, msg)
        (* Every worker must run the published archive's bytes, so a build
           whose own publish lost is replaced by the stored archive. *)
        val _ = HolbuildHolSharedCache.adopt_published_archive := true
        val kernel_variant = HolbuildHolToolchainConfig.StandardKernel
        val holdir = HolbuildHolSharedCache.ensure_built_with_kernel jobs
                       {git = git, rev = rev, kernel_variant = kernel_variant}
        val tc = {holdir = holdir, maxheap = maxheap, kernel_variant = kernel_variant}
      in
        configure_analyser_for_toolchain tc; tc
      end
    (* An error outside the action itself (no remote cache, the action lock,
       writing the record) is an infrastructure failure, never a final one. *)
    val code =
      (HolbuildRemoteCacheConfig.setup_client ();
       HolbuildBuildExec.exec_action
         {spec_sha256 = spec, spec_file = spec_file, result_file = result, cache_cap = cache_cap, share_heaps = share,
          deps_heap_only = deps_heap_only,
          toolchain = toolchain, ahead_parents = rev (!ahead_parents), pipeline = pipeline,
          last_host = last_host, checkout = !checkout, answer_before_upload = answer_before_upload})
      handle e =>
        (HolbuildStatus.message_stderr
           ("holbuild: exec-action failed: " ^
            Option.getOpt (build_iteration_error_message e, General.exnMessage e) ^ "\n");
         3)
  in
    TextIO.flushOut TextIO.stdOut;
    TextIO.flushOut TextIO.stdErr;
    Posix.Process.exit (Word8.fromInt code)
  end

fun removed_legacy_proof_step_build_arg arg =
  arg = "--goalfrag" orelse arg = "--goalfrag-plan" orelse String.isPrefix "--goalfrag-plan=" arg

fun trace_steps_build_arg arg = arg = "--trace-steps" orelse arg = "--goalfrag-trace"

fun dispatch_with_options {holdir, source_dir, cache_dir, remote_cache, jobs, maxheap, prefetch_concurrency, json, verbosity} args =
  (HolbuildStatus.set_json_mode json;
   HolbuildStatus.set_verbosity verbosity;
   HolbuildStatus.set_retain_debug_artifacts false;
   Option.app HolbuildProject.set_source_dir source_dir;
   Option.app HolbuildCacheConfig.set_cache_root cache_dir;
   Option.app HolbuildRemoteCacheConfig.set_url remote_cache;
   Option.app HolbuildRemoteCacheConfig.set_prefetch_concurrency prefetch_concurrency;
   if args = ["--version"] then print ("holbuild " ^ HolbuildVersion.version ^ "\n")
   else if args = ["--help"] orelse args = ["-h"] then global_help ()
   else if maybe_handle_command_help args then () else
   (* A build, explicit or implicit, under --remote-only must not build HOL. *)
   (HolbuildHolSharedCache.restore_only := List.exists (fn arg => arg = "--remote-only") args;
   case args of
       (* Workers run it before a release's first action; exec-action has no
          sandbox left to check, only its trust configuration. *)
       ["sandbox-check"] => ignore (HolbuildActionSandbox.trusted_repositories ())
     | "gc" :: rest => (reject_json "gc"; gc rest)
     | "cache" :: rest => (reject_json "cache"; HolbuildCache.dispatch rest)
     | "import" :: rest => (reject_json "import"; import_archive rest)
     | "buildhol" :: rest => buildhol holdir maxheap jobs rest
     | "exec-action" :: rest =>
         (reject_json "exec-action"; reject_holdir holdir;
          exec_action_command maxheap jobs rest)
     | "goalfrag-plan" :: _ => raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
     | [] => dispatch (effective_toolchain holdir maxheap jobs) jobs args
     | "build" :: rest =>
         if List.exists removed_legacy_proof_step_build_arg rest then
           (case List.find removed_legacy_proof_step_build_arg rest of
                SOME "--goalfrag" => raise Error "--goalfrag has been removed; proof steps are enabled by default"
              | SOME _ => raise Error "--goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
              | NONE => dispatch (effective_toolchain holdir maxheap jobs) jobs args)
         else if json andalso List.exists trace_steps_build_arg rest then
           raise Error "--json does not support --trace-steps until structured proof-step trace events exist"
         else if List.exists (fn arg => arg = "--trknl") rest then
           dispatch (tracing_toolchain holdir maxheap jobs) jobs args
         else dispatch (effective_toolchain holdir maxheap jobs) jobs args
     | "context" :: rest =>
         dispatch (context_toolchain_for (parse_context_args rest) holdir maxheap) jobs args
     | _ =>
         if List.exists (fn arg => arg = "--trknl") args then
           dispatch (tracing_toolchain holdir maxheap jobs) jobs args
         else dispatch (effective_toolchain holdir maxheap jobs) jobs args))

fun is_broken_pipe (IO.Io {cause = OS.SysErr (msg, _), ...}) = msg = "Broken pipe"
  | is_broken_pipe _ = false

fun install_signal_handlers () =
  let
    fun handler _ =
      (interrupted := true;
       HolbuildToolchain.cleanup_active_children ();
       HolbuildRemoteExec.cancel_followed ();
       err "interrupted")
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE handler)
    val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE handler)
  in
    ()
  end

(* The process's own command line, without argv[0], or [] where /proc is
   unavailable. Each argument ends in a NUL, so the last field is empty. *)
fun process_arguments () =
  (case String.fields (fn c => c = #"\000") (with_input "/proc/self/cmdline" TextIO.inputAll) of
       [] => []
     | _ :: args => (case rev args of "" :: rest => rev rest | _ => args))
  handle IO.Io _ => []

(* The Poly/ML runtime removes its own options (--maxheap, --gcthreads, -H,
   ...) and their values from the command line before CommandLine.arguments,
   so they set holbuild's own runtime and never reach HOL. The process's own
   arguments, readable where /proc exists, still hold them: those that
   CommandLine.arguments lacks and that start with "-", as every runtime
   option does, are such options. Others (an option's value; the program
   path, when a dynamic loader started holbuild) are skipped. *)
fun runtime_options args =
  let
    fun consumed [] _ = []
      | consumed (x :: xs) (y :: ys) = if x = y then consumed xs ys else missing x xs (y :: ys)
      | consumed (x :: xs) [] = missing x xs []
    and missing x xs ys = if String.isPrefix "-" x then x :: consumed xs ys else consumed xs ys
  in
    consumed (process_arguments ()) args
  end

(* --maxheap would cap holbuild's own heap, never HOL's, so it is always an
   error. Other runtime options may tune holbuild's own runtime on purpose,
   except with run and repl, whose extra arguments are meant for HOL. *)
fun reject_runtime_options options args =
  let
    val consumed = " is consumed by holbuild's Poly/ML runtime and does not reach child HOL processes"
  in
    case (List.find (String.isPrefix "--maxheap") options, options, args) of
        (SOME arg, _, _) => raise Error (arg ^ consumed ^ "; use --max-heap MB")
      | (NONE, arg :: _, command :: _) =>
          if command = "run" orelse command = "repl" then raise Error (arg ^ consumed) else ()
      | _ => ()
  end

fun main raw_args =
  (let
     val _ = HolbuildCommandSummary.initialize ()
     val _ = HolbuildOffline.initialize ()
     val _ = install_signal_handlers ()
     (* exec-action leaves through Posix.Process.exit, which skips this, so
        fleet workers, whose cache their cap sweep bounds, keep no journal. *)
     val _ = OS.Process.atExit HolbuildFSCacheBackend.flush_growth
     val _ = HolbuildStatus.set_json_mode (List.exists (fn s => s = "--json") raw_args)
     val runtime_options = runtime_options raw_args
     val _ =
       if raw_args = ["--version"] then
         (print ("holbuild " ^ HolbuildVersion.version ^ "\n"); HolbuildCommandSummary.exit_code := 0; OS.Process.exit OS.Process.success)
       else if raw_args = ["--help"] orelse raw_args = ["-h"]
       then (global_help (); HolbuildCommandSummary.exit_code := 0; OS.Process.exit OS.Process.success)
       else ()
     val (cooperate_dir, machine_max_mem, child_charge, raw_args) = parse_cooperation_options raw_args
     val (options, args) = parse_global_options raw_args
     val _ =
       if HolbuildOffline.enabled () then
         (if Option.isSome (#remote_cache options) then
            raise Error "--offline conflicts with explicit --remote-cache" else ();
          if List.exists (fn arg => arg = "--remote-exec") args then
            raise Error "--offline conflicts with explicit --remote-exec" else ();
          if has_help_arg args then () else case args of
              "exec-action" :: _ => HolbuildOffline.require_online "execute a remote action"
            | "action-spec" :: rest =>
                if List.exists (fn arg => arg = "--upload") rest then
                  HolbuildOffline.require_online "upload action specs" else ()
            | _ => ())
       else ()
     val _ = reject_runtime_options runtime_options args
   in
     configure_cooperation cooperate_dir machine_max_mem child_charge (#maxheap options);
     dispatch_with_options options args;
     HolbuildCommandSummary.exit_code := 0
   end)
  handle Thread.Interrupt => (interrupted := true; HolbuildToolchain.cleanup_active_children (); err "interrupted")
       | HolbuildOffline.Error msg => err msg
       | Error msg => err msg
       | HolbuildToolchain.Error msg => err msg
       | HolbuildProject.Error msg => err msg
       | HolbuildProjectGraph.Error msg => err msg
       | HolbuildGenerators.Error msg => err msg
       | HolbuildGenerators.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildPackagePrepare.Error msg => err msg
       | HolbuildPackagePrepare.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildPackageComponent.Error msg => err msg
       | HolbuildComponentProvider.Error msg => err msg
       | HolbuildSourceIndex.Error msg => err msg
       | HolbuildSourceIndex.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildDependencies.Error msg => err msg
       | HolbuildBuildPlan.Error msg => err msg
       | HolbuildPlanRecord.Error msg => err msg
       | HolbuildBuildPlan.UnknownTarget unknown => err (HolbuildBuildPlan.unknown_target_message unknown)
       | HolbuildBuildExec.Error msg => err msg
       | HolbuildBuildExec.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildHolSharedCache.Error msg => err msg
       | HolbuildProcessGroup.Error msg => err msg
       | HolbuildCache.Error msg => err msg
       | HolbuildCacheArchive.Error msg => err msg
       | HolbuildCacheTransfer.Error msg => err msg
       | HolbuildCacheConfig.Error msg => err msg
       | HolbuildRemoteCacheConfig.Error msg => err msg
       | HolbuildWatch.Error msg => err msg
       | e => if is_broken_pipe e then
                (HolbuildCommandSummary.exit_code := (if HolbuildStatus.json_mode () then 1 else 0);
                 OS.Process.exit (if HolbuildStatus.json_mode () then OS.Process.failure else OS.Process.success))
              else err (General.exnMessage e)

end
