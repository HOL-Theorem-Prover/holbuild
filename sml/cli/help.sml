structure HolbuildHelp : sig
  exception Error of string
  val handle_global : string list -> bool
  val has_flag : string list -> bool
  val handle_command : string list -> bool
end =
struct

exception Error of string

fun is_flag arg = arg = "--help" orelse arg = "-h"
fun has_flag args = List.exists is_flag args

fun show_global () = print
  "holbuild: experimental project-aware build frontend for HOL4\n\n\
  \Usage:\n\
  \  holbuild [GLOBAL OPTIONS] [build] [TARGET ...]\n\
  \  holbuild [GLOBAL OPTIONS] COMMAND [ARGS]\n\
  \  holbuild --version [--json]\n\n\
  \Primary command:\n\
  \  [build] [TARGET ...]        Build project targets\n\n\
  \Project interaction:\n\
  \  repl [--from THEORY] [ARG ...]  Start HOL REPL with project context\n\
  \  run [--from THEORY] [ARG ...]   Run HOL with project context\n\
  \  context [--trknl]          Show resolved project context\n\n\
  \Inspection and advanced commands:\n\
  \  plan --json [TARGET ...]     Print a machine-readable theory plan\n\
  \  run-theory --target THEORY  Execute one planned theory locally\n\
  \  run-script --context T     Execute a HOL script locally\n\
  \  write-modules --list FILE  Write the theory modules a run-theory load lacked\n\
  \  execution-plan T:[KIND:]NAME Inspect proof-step execution plan\n\
  \  check SELECTOR ...          Check for cheats, oracles, axioms and hypotheses\n\
  \  call --request F --results F  Run a solver entry at a proof point\n\
  \  buildhol                    Build/reuse declared HOL and print its path\n\
  \  heap NAME                   Build a configured heap\n\
  \  executable NAME             Build a configured executable heap\n\
  \  clean THEORY...             Remove local build outputs\n\
  \  export -o FILE [TARGET ...]  Export cached build outputs\n\
  \  action-spec [TARGET ...]   Export uncached theories for remote execution\n\
  \  exec-action SPEC-SHA256    Run one exported theory action as a remote worker\n\
  \  run-action TARGET ...      Run a script in theories' contexts locally or on the fleet\n\
  \  cancel-batch --remote-exec URL BATCH-ID  Cancel a remote batch by id\n\
  \  import FILE                  Import cached build outputs\n\
  \  gc                          Remove stale project/cache state\n\n\
  \Global options:\n\
  \  --source-dir PATH\n\
  \  --cache-dir PATH\n\
  \  --offline                  No managed network access (or HOLBUILD_OFFLINE=1)\n\
  \  --remote-cache URL\n\
  \  --json                      JSON events, or compatibility data with --version\n\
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

fun show_version_json () =
  let
    open HolbuildStatus
    val fields =
      [json_string_field "release" HolbuildVersion.version,
       json_int_field "api_version" 1,
       json_int_field "machine_plan" HolbuildMachinePlanRecords.version,
       json_int_field "theory_descriptor" HolbuildTheoryDescriptor.version,
       json_int_field "theory_handoff" HolbuildTheoryHandoff.version,
       json_string_field "runtime" (HolbuildBuildExecProofSetup.runtime_identity ()),
       json_string_field "manifest" HolbuildTheoryCacheManifest.header,
       json_int_field "cutoff" HolbuildBuildExecTheoryCache.cutoff_version,
       json_bool_field "generated_inputs" true,
       json_string_field "theory_manifest" HolbuildBuildExecProofSetup.theory_manifest_version]
  in
    print (json_fields fields)
  end

fun handle_global ["--version", "--json"] = (show_version_json (); true)
  | handle_global ["--version"] = (print ("holbuild " ^ HolbuildVersion.version ^ "\n"); true)
  | handle_global [arg] = is_flag arg andalso (show_global (); true)
  | handle_global _ = false

fun hol_session_text command intro =
  "Usage:\n\
  \  holbuild [GLOBAL OPTIONS] " ^ command ^
   " [--from THEORY] [--remote-exec URL [--remote-only]]\n\
  \         [ARG ...]\n\n" ^
   intro ^ " with project context. Extra arguments are passed to HOL,\n\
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

val theory_run_options =
    "Run options: --holdir PATH, --trknl, --tactic-timeout SECONDS|none,\n\
    \  --skip-proof-steps, --check-only, --skip-checkpoints,\n\
    \  --no-checkpoint-saves, --probes-may-follow, --goal-differences\n\
    \"

fun command_text "build" =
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
    \  --strict-target-cache-timeouts\n\
    \      With --allow-cache-timeout-discrepancy, still check the recorded proof\n\
    \      timeout of each explicitly named target before reusing it.\n\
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
    \  --scan-failures SECONDS\n\
    \      Continue a failed proof check for diagnostics within SECONDS\n\
    \      of its first failure. The build still fails and exports no theory.\n\
    \      Cannot be combined with --tool-cache.\n\
    \  --heavy-tactic-timeout SECONDS (default: twice the tactic timeout)\n\
    \      The timeout of steps calling metis_tac, METIS_TAC, BV_DECIDE_TAC,\n\
    \      AUTO_TAC, FORCE_TAC, AESOP_TAC or BLAST_TAC; 0 leaves them untimed.\n\
    \  --trace-steps\n\
    \  --repl-on-failure\n\
    \  --goal-differences\n\
    \      Show a failed step's later goals as differences from its first goal.\n\
    \  --probes-may-follow\n\
    \      Print a handle for each failing step and each hole (an unqualified\n\
    \      cheat) and save a state at those that are a step of the proof, in the\n\
    \      host's checkpoint store. Replays every proof it runs, to report every\n\
    \      point. No cache key depends on it.\n\
    \  --retain-debug-artifacts\n\
    \  --emit-output-hashes\n\
    \  --warn-unreachable\n\
    \      Report unused theory scripts in rooted packages on untargeted builds.\n\
    \  --deny-unreachable\n\
    \      Fail untargeted builds if the root package declares build roots and\n\
    \      any of its theory scripts are unreachable. Dry runs check their plan.\n\
    \  --library-warnings\n\
    \      After a successful build, compile its selected consumer SML libraries\n\
    \      in a fresh local HOL session, with warnings for unreferenced bindings\n\
    \      and discarded non-unit expressions. Excludes theory scripts, generated\n\
    \      sources and HOL sources. Warnings are informational and the pass writes\n\
    \      no build artifacts or cache entries. A compile or load error fails it.\n\
    \      Excludes --dry-run, --watch, --detach, --attach and --check-only.\n\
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
    \  --remote-exec URL [--remote-only [--wait-for-heaps]] [--priority N] [--speculative-loading[=N]]\n\
    \      [--batch-deadline SECONDS] [--probe | --no-probe] [--detach | --attach BATCH-ID]\n\n\
    \With --remote-exec, theories the remote cache lacks and that aren't\n\
    \built here for their current inputs (except with --detach) are built\n\
    \by the coordinator's workers and restored from the remote cache. Needs\n\
    \--remote-cache. A closure that can't run remotely or an unreachable\n\
    \coordinator builds locally; --remote-only fails instead, with exit\n\
    \status 75. --detach submits the batch and exits; --attach follows a\n\
    \submitted batch and restores it. --probe marks remote builds as checks;\n\
    \--no-probe clears the mark. By default, holbuild marks the first wave\n\
    \of a followed build with checkpoints enabled. A replacement batch\n\
    \submitted by --attach defaults to --no-probe.\n\
    \--wait-for-heaps exits 0 only once each target theory's shared\n\
    \dependency heap is restorable from the remote cache: its entry and every\n\
    \blob it names fetch, waiting up to 60 s for one still uploading. Cached\n\
    \targets go to the fleet too, unforced, to name their heap. It refuses\n\
    \--detach and --attach.\n\
    \--batch-deadline sends a positive number of whole seconds from the\n\
    \new batch's submission. Overrides HOLBUILD_BATCH_DEADLINE_SECONDS.\n\
    \Detached builds ignore the variable and reject this option.\n\
    \The options have no effect on local builds.\n\
    \--speculative-loading starts loading a\n\
    \theory's ancestors on a worker before its parents are built, at most N\n\
    \theories of the batch at a time (1-64, default 16); it costs worker time\n\
    \when a parent fails. A batch names its checkout (the host and project\n\
    \root), whose theories' next builds the coordinator sends to the host\n\
    \that built them last; HOLBUILD_CHECKOUT_ROOT, when set, names another\n\
    \project root to follow, as a copy of a project does its original.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "context" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] context [--trknl]\n\n\
    \Show resolved project context. Use --trknl to select the tracing-kernel\n\
    \context. This command resolves metadata but does not build the toolchain.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "repl" = hol_session_text "repl" "Start HOL REPL"
  | command_text "run" = hol_session_text "run" "Run HOL"
  | command_text "plan" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] plan --json [RUN OPTIONS] [--plan-out FILE | --base-slice FILE] [TARGET ...]\n\
    \  holbuild [GLOBAL OPTIONS] plan --json [RUN OPTIONS] [--plan-out FILE | --base-slice FILE]\n\
    \    [--context C]... [--load L]... [--stage T]...\n\
    \Print a single JSON line with the HOL toolchain's theories and the project\n\
    \theory inputs, keys and direct dependencies. With --context, --load or\n\
    \--stage, plan only the project dependencies of those inputs. For toolchain\n\
    \contexts use hol:NAME or hol:*. --stage requires the single context hol:bool.\n\
    \--plan-out FILE writes an opaque handoff for the selected theories.\n\
    \--load-index-out FILE and --plan-deps-out FILE write opaque planner tables.\n\
    \--base-slice FILE reads a prior plan slice and reports a delta or typed fallback.\n\
    \--plan-deps-delta-out FILE writes a cumulative overlay for a base slice.\n\
    \--base-plan-deps-delta FILE carries forward the prior overlay.\n\
    \--generated-inputs accepts theories whose outputs planning reads: the\n\
    \generated files present are taken as current, and the plan lists them.\n\
    \--base-load-index FILE and --base-plan-deps FILE, the tables of the base plan, let\n\
    \the delta cover edits that change dependencies.\n\
    \" ^ theory_run_options ^
    "See man holbuild for details.\n"
  | command_text "run-theory" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] run-theory --target THEORY\n\
    \    --input-key SHA256 --event-fd N [--control-fd M] [--plan FILE] [--write-cone-index DIR] [RUN OPTIONS]\n\
    \Run one planned theory against the local cache. Events use the named\n\
    \descriptor (1 for stdout). The control descriptor receives JSON lines.\n\
    \The matching HOL toolchain must be ready in the cache. If supplied,\n\
    \--holdir PATH must name that toolchain. --plan FILE consumes a handoff\n\
    \from plan --plan-out and validates the theory, key, HOL and proof options.\n\
    \Repeat --late-parent THEORY to wait for dependencies on that descriptor.\n\
    \Takes the run options of plan and also --max-heap MB, --force=theory,\n\
    \  --checkpoint-target, --allow-cache-timeout-discrepancy, --tool-cache-dir PATH,\n\
    \  --generated-inputs (use the generated files present),\n\
    \  --scratch-input FILE (repeatable), --edit-base-sha SHA256, --scan-failures SECONDS.\n\
    \--scan-failures cannot be combined with --tool-cache-dir.\n\
    \Use --descriptor FILE --cone-index-dir DIR --deps-output-key KEY --holdir PATH\n\
    \for a saved run. --cone-index PATH selects the cone directly.\n\
    \Use --confirm-descriptor FILE on a saved run to load HOL before the edited\n\
    \script's plan is ready. The script waits for descriptor_ready.\n\
    \Use --descriptor FILE --cone-index-dir DIR --plan-deps-key KEY --holdir PATH\n\
    \for a cold run. --plan-deps-delta FILE applies a planner overlay.\n\
    \Use --write-cone-index (without an operand) to publish the verified cold cone.\n\
    \Use --load-index FILE or --plan-deps FILE to seed missing planner tables.\n\
    \Use --first-changed-byte N to count only proof steps reaching past the edit.\n\
    \Use --session-checkpoints DIR to share checked states across attempts.\n\
    \Use --failed-prefix-only to save only a failed proof, in DIR if there is one.\n\
    \Use --call FILE --results-fd N to run a solver at places in a checked script.\n\
    \Use --prepare on a saved run with --session-checkpoints to save more checked\n\
    \states for the next edit instead of checking.\n\
    \" ^ theory_run_options ^
    "See man holbuild for details.\n"
  | command_text "run-script" =
    "Usage:\n\
    \  holbuild run-script --context THEORY --script FILE [--support FILE]...\n\
    \    [--input SHA256|RUN_KEY:OUTPUT]... [--load NAME]... [--stage THEORY]...\n\
    \    (--output NAME... | --streams) [--toolchain-exact SHA256]\n\
    \    [--timeout SECONDS] [--held FILE] [--fetch-only] [--probe-point HANDLE]\n\
    \    [--generated-inputs]\n\
    \    --cache-dir DIR --event-fd N [--control-fd M]\n\n\
    \Run offline in the selected theory context using the local cache.\n\
    \Write JSON events on N and optionally read cache readiness and cancellation on M.\n\
    \Results go under .holbuild/run-output/PACKAGE/THEORY.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "write-modules" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] --holdir PATH write-modules --list FILE --event-fd N\n\
    \    [--trknl]\n\n\
    \Run offline from the run-theory artifact root. Write theory modules named by the\n\
    \list from its modules_need event to the local cache. One call writes a limited\n\
    \number; later calls continue. The modules_written event names each new file.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "execution-plan" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] execution-plan THEORY:NAME\n\
    \  holbuild [GLOBAL OPTIONS] execution-plan THEORY:theorem:NAME\n\
    \  holbuild [GLOBAL OPTIONS] execution-plan THEORY:termination:NAME\n\n\
    \Inspect a theorem or explicit termination proof's proof-step plan.\n\
    \For a shared name, look for a top-level theorem, a top-level termination\n\
    \proof, a theorem in a local block, then a termination proof in a local block.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "call" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] call --request FILE --results FILE [--remote-exec URL] [--build-record FILE]\n\
    \  holbuild [GLOBAL OPTIONS] call --request FILE --results-fd N\n\n\
    \Run a compiled solver function in a fresh HOL process started on the state saved\n\
    \at a proof point, and write each result it emits to the results file as it is\n\
    \found. The request names the point by the handle a `build --probes-may-follow`\n\
    \build printed for it, files by content hash (blobs of the cache: module= for\n\
    \compiled modules, read-only= for files that the solver only reads, data= for\n\
    \others), the entry `Structure.function`, an arguments blob, the solver's cores\n\
    \and limits, an optional wall limit and an invocation id. Exits zero only when\n\
    \the solver returned; the last frame of the results file says how the call ended.\n\
    \A local call needs the project that printed the handle, or\n\
    \--holdir PATH naming a ready toolchain in the cache (--trknl if it traces).\n\
    \Use --session-checkpoints DIR for states that run-theory saved there.\n\
    \Use --results-fd N to write the frames to an open descriptor and end with one\n\
    \of phase times. These options are for local calls.\n\
    \Use --remote-exec URL or --build-record FILE to call a fleet. The build record\n\
    \supplies the coordinator and header file from the marked build.\n\
    \See docs/machine-interface.md, \"Calling a solver\".\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "check" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] check [--json] THEORY[:THEOREM] [THEORY[:THEOREM] ...] [--remote-exec URL [--remote-only]]\n\
    \  holbuild [GLOBAL OPTIONS] check --fingerprint [--json] THEORY [THEORY ...] [--remote-exec URL [--remote-only]]\n\
    \  holbuild [GLOBAL OPTIONS] check --with-fingerprints [--json] THEORY[:THEOREM] [...] [--remote-exec URL [--remote-only]]\n\n\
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
    \With --json, report lines and fingerprints are JSON message events.\n\
    \A final check_finished event carries the boolean ok.\n\n\
    \The build runs without proof steps or checkpoints, so it reuses theories\n\
    \built by build --skip-proof-steps and applies no step timeout. With\n\
    \--remote-exec URL [--remote-only], uncached theories are built on the\n\
    \coordinator's workers and restored from the remote cache. Fingerprint\n\
    \modes also run their HOL session on a worker. Checks with configured\n\
    \[run].loads rerun every time so those loads' output is included.\n\
    \--remote-only requires --remote-exec. --priority N sets batch priority.\n\n\
    \--keep-generated FILE=KEY (repeatable) keeps a generated file as it is while\n\
    \its generator's input key is KEY. --generated-inputs starts from the files\n\
    \that dependency packages' theories have already generated.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "buildhol" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] buildhol [--trknl] [--remote-only] [--archive-out FILE]\n\
    \  holbuild [GLOBAL OPTIONS] buildhol [--trknl] --restore-only\n\
    \          [--remote-only | --archive FILE]\n\
    \  holbuild [GLOBAL OPTIONS] buildhol [--trknl] --archive-id\n\n\
    \Build/reuse the declared HOL tree and print its path. Use --trknl to select\n\
    \the tracing kernel. A configured remote cache restores toolchains and\n\
    \publishes successful local builds automatically. A global -j N is passed to\n\
    \HOL's bin/build when the toolchain is built here. --remote-only prints\n\
    \the path to a ready toolchain in the local cache or exits 75.\n\
    \--restore-only reuses a ready toolchain or restores an archive from the\n\
    \remote cache. It exits 75 if no usable archive is available. It starts a\n\
    \restored HOL once to check it, and with --remote-only too it starts no HOL:\n\
    \run buildhol before using that HOL on this machine.\n\
    \--archive-out writes the toolchain to FILE, and --restore-only --archive\n\
    \restores it from there on a machine with the same cache path. --archive-id\n\
    \prints the name of the archive this machine can use, without building.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "heap" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] heap NAME [--remote-exec URL [--remote-only]]\n\n\
    \Build a configured heap.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "executable" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] executable NAME [--remote-exec URL [--remote-only]]\n\n\
    \Build a configured executable heap.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "clean" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] clean THEORY...\n\n\
    \Remove local build outputs for theories. Subsequent builds may restore outputs\n\
    \from the global cache.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "export" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] export [--build [--remote-exec URL [--remote-only]]] [--closure] -o FILE [--metadata-out FILE] [TARGET ...]\n\n\
    \Write the cached outputs of the selected targets and their dependencies.\n\
    \With --build, build the targets first. --closure is accepted for compatibility.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "action-spec" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] action-spec [--upload] [--remote-only] [OPTIONS] [TARGET ...]\n\n\
    \Plan TARGETs as build would and write the ActionSpec of every theory the\n\
    \remote cache can't satisfy to .holbuild/action-specs/SHA256, then print the\n\
    \action batch. With --upload, also upload the specs and their sources to the\n\
    \remote cache. Takes build's cache and proof options, --tool-cache and\n\
    \--scratch-input. Needs --remote-cache. With --remote-only, an uncached HOL\n\
    \toolchain exits 75 instead of building locally.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "exec-action" =
    "Usage:\n\
    \  holbuild --remote-cache URL [GLOBAL OPTIONS] exec-action SPEC-SHA256\n\
    \      --cache-limit-gb N [--cache-reserve-gb N] [--cache-min-free-gb N]\n\
    \      [--share-heaps | --share-deps-heap] [--pipeline] [--last-host] [--checkout ID]\n\
    \      [--answer-before-upload] [--cone-records] [--inline-log] [--scan-frames]\n\
    \      [--result FILE] [--spec-file FILE] [--blob-file FILE ...]\n\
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
    \                     With --share-heaps, a failed action can write its\n\
    \                     result with publication=pending before uploading a\n\
    \                     saved checkpoint. It stages deps-backed checkpoints\n\
    \                     on the host before the result and adds standalone\n\
    \                     prefixes to the host store after upload.\n\
    \                     With --result FILE, FILE.published says ok or failed.\n\
    \--cone-records       Keep and use the host's per-cone records of a light\n\
    \                     check's dependency cutoff. Only for a worker that\n\
    \                     holds CACHE/action-locks/legacy-manifests.lock while\n\
    \                     an older release runs on the cache.\n\
    \--spec-file FILE     Take the spec from FILE instead of fetching it; refuse\n\
    \                     it (exit status 4) unless it hashes to SPEC-SHA256.\n\
    \--blob-file FILE     Put FILE in the local cache under its SHA-256 before\n\
    \                     the action fetches its inputs, so they need not come\n\
    \                     from the remote cache. Repeat for each file.\n\
    \--inline-log         A proof, tactic-timeout, script or timeout failure\n\
    \                     whose log is at most 64 KiB also carries the log, as\n\
    \                     hex, in its result record (log-inline=).\n\
    \--scan-frames        Write running failure scan frames beside --result.\n\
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
  | command_text "run-action" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] run-action [--remote-exec URL [--remote-only] [--prefer-host HOST]]\n\
    \      --outputs-dir D [--profile P] --script S [--support F]... [--load L]...\n\
    \      [--input SHA256|RUN_KEY:OUTPUT]... [--stage T]...\n\
    \      (--output N... | --streams) [--option timeout=SECONDS]\n\
    \      [--toolchain-exact SHA256] [--closure] [--priority N] [OPTIONS] TARGET...\n\
    \  holbuild [GLOBAL OPTIONS] run-action --fetch-only --outputs-dir D --script S ...\n\
    \  holbuild [GLOBAL OPTIONS] run-action --export-only --script S ...\n\n\
    \Run script S in the context of each TARGET, locally or on the fleet.\n\
    \Both modes use the same run key and reuse cached outputs. Local runs\n\
    \share a per-key lock, and fleet runs can join an active producer.\n\
    \Outputs are installed under D/PACKAGE/THEORY (D/HOL/THEORY for a toolchain\n\
    \theory), beside KEY (the run key) and CONTEXT. Failed runs fetch LOG when\n\
    \available; a missing log warns without changing the run failure. A line is\n\
    \printed: `CONTEXT RUN-KEY done|cached|failed CLASS|missing|held`.\n\n\
    \A TARGET is a project theory (a logical name as build takes, or\n\
    \PACKAGE:NAME), a theory of the HOL toolchain (hol:bool or hol:boolTheory),\n\
    \or hol:* for every theory of the toolchain. A project theory must be built\n\
    \(in the local or remote cache) first; one only the local cache holds is\n\
    \published to the remote cache. Contexts reuse timed and untimed artifacts;\n\
    \proof-step timeouts are checked by build, not by run-action.\n\n\
    \--support F     A file the script reads, under the script's directory.\n\
    \--input SHA256|RUN_KEY:OUTPUT\n\
    \                A cached blob or an earlier run's output. Staged in\n\
    \                order as files 1, 2, ... in HOLBUILD_RUN_INPUT_DIR.\n\
    \--load L        A library to load before the script, in order.\n\
    \--stage T       With hol:bool, make a theory and its ancestors available\n\
    \                to the script's own loads if the cache holds their outputs.\n\
    \--output N      A file the script writes; at least one.\n\
    \--streams       Run every time and fetch STDOUT, STDERR and STATUS instead.\n\
    \                STATUS holds 'exit N', 'timeout' or 'queued-timeout'.\n\
    \--option timeout=SECONDS  How long the run may take; not part of its key.\n\
    \--closure       Also run in the context of each project TARGET's ancestry.\n\
    \--profile P     The coordinator's memory profile for the batch.\n\
    \--prefer-host HOST  Prefer a fleet worker on this host.\n\
    \--toolchain-exact SHA256  Key the run for this exact HOL toolchain.\n\
    \--priority N    The coordinator's priority for the batch.\n\
    \--remote-only   Exit 75, not 1, when no --remote-exec is given.\n\
    \--fetch-only    Fetch cached outputs without running the script.\n\
    \--export-only   Only write and upload each run's spec and print\n\
    \                `CONTEXT RUN-KEY SPEC-SHA256`.\n\
    \--held FILE     Run keys, one per line, whose outputs the caller already\n\
    \                has: those runs are held, neither run nor fetched.\n\n\
    \Exits 0 when every run ended (done, cached, failed, held or, with\n\
    \--fetch-only, missing), 75 when the coordinator can't take or finish the batch or an\n\
    \ended run can't be fetched, and 1 on errors, a cancelled batch, or a\n\
    \TARGET that isn't built.\n\n\
    \Takes build's cache options. Fleet runs and export need --remote-cache.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "cancel-batch" =
    "Usage:\n\
    \  holbuild cancel-batch --remote-exec URL BATCH-ID\n\n\
    \Cancel a legacy remote-exec batch with one request, timed out after five\n\
    \seconds. Uses HOLBUILD_REMOTE_EXEC_CURL_CONFIG for auth as in build.\n\
    \No project or HOL toolchain is needed. Exit 0 for cancelled, already ended\n\
    \or unknown batches, 75 if the outcome could not be confirmed, and 1 for\n\
    \invalid arguments. Full reference: man holbuild.\n"
  | command_text "import" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] import FILE\n\n\
    \Import cached build outputs from an hbx archive into the global cache.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "gc" =
    "Usage:\n\
    \  holbuild [GLOBAL OPTIONS] gc [OPTIONS]\n\n\
    \Remove stale project/cache state, including HOL toolchains unused for the\n\
    \retention period.\n\n\
    \Options:\n\
    \  --retention-days DAYS\n\
    \  --max-checkpoints-gb GB\n\
    \  --clean-only        project state only\n\
    \  --cache-only        global cache only; no project needed\n\
    \  --cache-limit-gb GB     size cap with --cache-only\n\
    \  --cache-min-free-gb GB  free disk floor with --cache-limit-gb\n\
    \  --toolchains-only   installed HOL toolchains only; no project needed\n\n\
    \The --*-only options are mutually exclusive. A capped sweep fails if an\n\
    \attempted eviction fails or a requested bound remains unmet. Entries\n\
    \with busy leases are skipped. The sweep waits for the worker action lock\n\
    \on this cache root, then holds the shared cache GC lock until it finishes.\n\n\
    \Global options: see `holbuild --help`. Full reference: man holbuild.\n"
  | command_text "cache" =
    "`holbuild cache gc` is deprecated; use `holbuild gc --cache-only`.\n\
    \Full reference: man holbuild.\n"
  | command_text "goalfrag-plan" =
      raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
  | command_text command =
      raise Error ("unknown command: " ^ command ^
                   HolbuildSuggest.did_you_mean command HolbuildNames.command_names)

fun handle_command (command :: args) =
      has_flag args andalso (print (command_text command); true)
  | handle_command [] = false

end
