# holbuild

`holbuild` is a build tool for HOL4 projects. It lets a project describe its
sources, HOL revision, and dependencies in a `holproject.toml` file (or a
`holbuild.toml`, see [Manifest discovery](#manifest-discovery)), then builds
logical targets such as `MyTheory` without requiring users to manage `.uo`,
`.ui`, `.dat`, or Holmake state directly.

If you know HOL and Holmake, the main difference is that `holbuild` is
project-oriented: the project manifest selects the HOL checkout to use, build
outputs live under `.holbuild/`, and dependency projects can be fetched from
exact git revisions.

## Status

`holbuild` is usable but still experimental. It supports only the current
manifest language, with an optional legacy `schema = 2` marker. The manifest
format and CLI may still change before any future
upstreaming into HOL.

`holbuild` reserves top-level SML identifiers beginning with `Holbuild` for its
own generated code and runtime support. User project code should not define
values, structures, signatures, or functors with that prefix.

### HOL revision compatibility

The same holbuild executable supports the current HOL pin in `vendor/hol/REV`
and the legacy compatibility floor recorded in `tests/HOL_LEGACY_TACTICS_REV`.
CI runs the full suite at the current pin and the same focused tactic tests at
the compatibility floor and at `tests/HOL_PROOF_STEP_PLAN_REV` (`9783a499`),
which has `ProofStepPlan` and predates `TacticLeafSource`.
Theory-module loading is also checked against the HOL revision in
`tests/HOL_THEORY_MODULES_REV`, which includes the optional loader API.

Compatibility boundaries select implementations by the installed HOL API,
not branch names or revision ordering. In particular, the analyser retains its
legacy planner when `ProofStepPlan` is absent and supports both shared-parser
constructor shapes, before and after HOL added combinator-token spans. Small
adapter tests cover both shapes.
The new token annotations do not change existing proof-step labels or extents.

On HOL and Poly/ML versions supporting theory modules, holbuild
automatically keeps each loaded theory's decoded data in a module under
`<cache root>/theory-modules/<toolchain>`, so later loads skip reading its `.dat` file.
Loading a module still registers the theory's types, constants and theorems
and runs its load hooks in the usual dependency order. ML libraries retain
their usual source-loading behavior. Older toolchains and missing or
incompatible module files load from the `.dat` file automatically.

These module files belong to one exact HOL saved state. They stay in the local
cache and do not change portable theory artifacts or action keys. Remote
workers also share them through the remote cache, keyed by that exact
toolchain, so a fresh worker fetches the modules another one wrote. Checkpoint-free builds also produce and use them. Cache
garbage collection and worker cache limits include the module files; deleting
them only causes source loading and regeneration.

Remote execution keeps worker credentials out of HOL's environment and gives
each action a home and temporary directory of its own, but doesn't confine
submitted HOL code; see [action isolation](remote-exec/README.md#action-isolation)
for the trust boundary and the client upgrade requirement.

## Install

### Download a release

Download the archive for your platform and `SHA256SUMS` from the
[GitHub Releases page](https://github.com/HOL-Theorem-Prover/holbuild/releases):

- `holbuild-vX.Y.Z-linux-x86_64.tar.gz`: Linux x86_64, glibc 2.35 or newer.
- `holbuild-vX.Y.Z-macos-arm64.tar.gz`: macOS 15 or newer, Apple Silicon.

Verify the archive against its line in `SHA256SUMS` (`shasum -a 256` works on
both platforms), then extract it:

```sh
tar -xzf holbuild-vX.Y.Z-linux-x86_64.tar.gz
export PATH="$PWD/holbuild-vX.Y.Z-linux-x86_64/bin:$PATH"
holbuild --version
```

Keep the extracted directory together: `bin/holbuild` loads runtime and
analyser sources from `share/holbuild`. You can move the directory or symlink
the executable into a directory already on `PATH`. The manual page is
`share/man/man1/holbuild.1`; read it with `man -l share/man/man1/holbuild.1`,
or put `share/man` on `MANPATH` and run `man holbuild`.

The executable includes the Poly/ML runtime, so running it does not require
an installed Poly/ML. Building HOL toolchains still requires `poly` and
`polyc`, plus HOL's other build dependencies. Archives include holbuild's
`LICENSE`, the SML/NJ notice, and Poly/ML's license in `share/holbuild`.
The same release also offers `polyml-v5.9.2-seq19-source.tar.gz`, the exact
Poly/ML sources used for both binaries. Poly/ML is built with
`--disable-shared --without-gmp`; the holbuild sources for rebuilding/relinking
are available at the release tag.

### Build from source

You need Poly/ML. The small set of HOL source files needed to compile the
`holbuild` executable is vendored under `vendor/hol`.

```sh
make
```

If `polyc` is not on `PATH`, select it at build time with `POLYC`:

```sh
make POLYC=/custom/polyml/bin/polyc
```

`POLYC` selects the compiler used to build the `holbuild` executable, and
`POLY` the `poly` it compiles with (by default the one next to `POLYC`, after links). They
are separate from `HOLBUILD_POLY`, which selects the `poly` executable used when
holbuild builds or runs project HOL toolchains.

Check the resulting binary:

```sh
bin/holbuild --version
```

Optional install:

```sh
make install
```

Maintainers can update the pinned HOL revision and refresh the vendored HOL
source files with:

```sh
tools/update-vendored-hol.sh [--from /path/to/HOL-checkout] <40-char-HOL-commit>
```

By default this installs to:

```text
$HOME/.local/bin/holbuild
$HOME/.local/share/man/man1/holbuild.1
```

`man holbuild` finds the manual page when `$HOME/.local/share/man` is on the
manpath (most systems add it when it exists). The page lists every command,
option and environment variable.

You can override the destination with `PREFIX`, `BINDIR`, `MANDIR`, or `DESTDIR`.
Installation also places runtime sources and notices in
`$PREFIX/share/holbuild`; keep that directory beside `$PREFIX/bin` when moving
an installation.
Custom `BINDIR`/`DATADIR` layouts are also supported: `make install` rebuilds
the executable with that data path. Keep custom data at the configured path;
use the standard layout for an installation that can move as a directory.

`make install` also installs shell completion for Bash, Zsh and Fish, under
`$PREFIX/share` (`BASHCOMPDIR`, `ZSHCOMPDIR` and `FISHCOMPDIR` override each
directory). Bash with bash-completion, and Fish, load it from there when
`$PREFIX` is `$HOME/.local` or `/usr/local`. Zsh needs the directory on its
`fpath` before `compinit`, in `~/.zshrc`:

```sh
fpath=("$HOME/.local/share/zsh/site-functions" $fpath)
autoload -Uz compinit && compinit
```

To use the completion from a checkout instead, source
`completions/holbuild.bash` in Bash, add `completions/` to Zsh's `fpath`, or
source `completions/holbuild.fish` in Fish. It completes commands, options,
option values, build targets, `@group` names, theory names, heap and
executable names, reading the project in the current directory (or the one
`--source-dir` names) and the dependencies already on disk. It never builds,
fetches or locks anything. Where it has nothing to offer, the shell completes
file names.

## A minimal project

Create `holproject.toml` in the root of your HOL project (`holbuild.toml`
works too; see [Manifest discovery](#manifest-discovery)):

```toml
[holbuild]
schema = 2
minimum_version = "<MAJOR.MINOR.PATCH>"  # optional version floor

[project]
name = "example"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "0123456789abcdef0123456789abcdef01234567"

[build]
members = ["src"]
roots = ["src/ExampleScript.sml"]
```

Then run:

```sh
holbuild
```

With no explicit command, `holbuild` builds the default roots. You can also build
a specific logical target:

```sh
holbuild ExampleTheory
```

The target is the logical theory/module name, not an object filename. A target
that looks like a source path (it contains `/` or ends in `.sml`/`.sig`) is
resolved relative to the current directory instead, so `holbuild
src/ExampleScript.sml` builds the same target. The explicit `build` command
remains accepted, for example `holbuild build` and `holbuild build
ExampleTheory`.

To inspect how the project is resolved, run:

```sh
holbuild context
holbuild context --trknl  # inspect the tracing-kernel context
```

`context` resolves metadata for the selected kernel variant without building the
HOL toolchain.

## How HOL is selected

A project must declare exactly one HOL dependency:

```toml
[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "0123456789abcdef0123456789abcdef01234567"
```

That revision is the HOL checkout used to analyse and build the project.
`holbuild` builds or reuses it under:

```text
$HOLBUILD_CACHE/hol-toolchains/<key>/hol
```

Only one holbuild process builds or restores a given toolchain at a time.
Another process that needs the same toolchain waits for it, however long that
takes, and reports the owning process on stderr when the wait starts and every
30 s.

For schema 2 projects, the shared HOL toolchain is warmed with HOL's reduced
`upto-hol` build sequence rather than a full default HOL build:

```sh
bin/build --no-helpdocs --seq=tools/sequences/upto-hol
```

This produces the standard HOL executable, `hol.state`, Holmake, and the base
`sigobj` context needed by normal project builds. Source directories that would
be reached by HOL's default build after this reduced toolchain sequence are
exposed as an implicit package named `hol` and built by holbuild on demand. The
generated implicit HOL source manifest is cached next to the shared toolchain as
`hol-source.manifest.toml` with a companion `hol-source.members` file.

While HOL issue https://github.com/HOL-Theorem-Prover/HOL/issues/2021 remains
unfixed, holbuild uses a narrow temporary parser for Holmake `--json` target
lines when generating that manifest. This is intended to be replaced by proper
JSON parsing once the pinned HOL revision provides valid Holmake JSON output.

`--cache-dir PATH` overrides the global cache location for a command.
`HOLBUILD_CACHE` defaults to the platform cache directory, normally:

```text
$HOME/.cache/holbuild
```

Workers sharing a writable cache should run under the same user ID so they
can refresh timestamps on read-only blobs when publishing manifests. Use
separate writable caches for workers running under different user IDs.

Project builds do not use `HOLDIR`, `HOLBUILD_HOLDIR`, or `--holdir` to select
HOL. If a command needs HOL, it uses `[dependencies.hol]` from the manifest.

To build that HOL toolchain ahead of time, for example in CI, run:

```sh
holbuild buildhol
```

Commands using `--remote-only` require a ready toolchain in the local cache.
If only the current analyser is missing, holbuild compiles it against the
installed HOL sources without loading a HOL heap.
If the entry is absent, available only as an archive, or incomplete, the
command exits 75 without restoring the toolchain or testing its saved heap.
Run `holbuild buildhol` with the same cache and project to prepare it.
If the diagnostic identifies an entry with a missing heap, remove that entry
before seeding.
`holbuild buildhol --remote-only` prints the ready toolchain's path.
Use `holbuild buildhol --restore-only` to reuse a ready toolchain or restore it
from the configured remote cache. An archive miss or rejection exits 75.
This mode cannot be combined with `--remote-only`.
An unusable Poly/ML installation or a cache lease error is a configuration
error and exits 1.

### Tracing-kernel toolchains

Proof-tracing builds use HOL's tracing kernel:

```sh
HOLBUILD_POLY=/path/to/tracing-poly holbuild buildhol --trknl
HOLBUILD_POLY=/path/to/tracing-poly holbuild build --trknl MyTheory
```

`--trknl` requires a Poly/ML build that provides the tracing-kernel export
support used by HOL. CI tracks the `exportSmall` branch of
https://github.com/digama0/polyml; local users should set `HOLBUILD_POLY` to the
corresponding `poly` executable when warming or using a tracing toolchain.
Standard and tracing HOL builds have distinct toolchain identities and are
cached separately under `$HOLBUILD_CACHE/hol-toolchains/`.

A tracing build records the aggregate proof trace for each theory as
`MyTheory.tr.gz`. The trace is a normal build output: holbuild requires it for
up-to-date checks, includes it in output metadata, and publishes and restores it
through the action cache. Standard-kernel builds do not require trace outputs.
Tracing is a property of the selected bootstrapped HOL kernel; holbuild does not
pass `--trknl` to each child HOL process.

`build --trknl` collects traces, not proof-development artifacts, so it builds
root-package theories as `--skip-checkpoints --skip-proof-steps` would, as
dependency packages are by default. Kernel inference checking and the `.tr.gz`
outputs are unaffected. An explicit debugging flag turns back on what it needs:
`--trace-steps`, `--tactic-timeout`, `--proof-scope=all`, and `--goal-differences`
enable proof steps, and `--repl-on-failure` enables proof steps and
checkpoints. Explicit `--skip-proof-steps` conflicts with those flags.
`--skip-checkpoints` conflicts with `--repl-on-failure`.

## Common commands

Builds finish independent work after a theory or library fails. Nodes that
depend on a failure are skipped, with the failed dependency named in the
diagnostic. Successful outputs are cached normally; failed or skipped nodes
publish no successful outputs. Every failure is reported as it happens and in
the final diagnostic, and the build exits nonzero. Pass `build --fail-fast`
to stop after the first failure and cancel unfinished work instead.

`build --check-only` builds the targets no other target depends on for their
verdict alone, locally or on remote workers: the theory script runs as in a
plain build and its proofs pass or fail as there, but nothing is exported, so
a failure to export the theory or to write a declared extra output goes
unnoticed. No outputs of it are written or cached, and its earlier outputs and
their metadata stay as they were. Outputs that are up to date or would be cut
off, and a local cache entry whose `.dat` records the parent outputs installed
here, pass it without a build; an entry only the remote cache holds isn't
fetched, and with `--remote-exec` a worker checks it. What it loads is built
and cached as usual. The next build or check can resume from any failed prefix
the check saves. It excludes `--emit-output-hashes`,
`--trknl` and `--repl-on-failure`, and with `--remote-exec`, `--detach` and
`--attach`: a check takes its verdicts from the batch it submits and follows.

`build --probes-may-follow` marks the build's targets as ones whose proofs are
probed afterwards, for a caller that checks an edited file and then runs
tactics at its failing steps and holes. Each failing step and each hole, an
unqualified `cheat`, prints a handle on standard output: a line starting with
`holbuild probe-point` of tab-separated `key=value` fields (theory,
declaration, proof path, hole span as offsets in the declaration's tactic
text, visit, focused goal and the number of focused goals, file hash, deps heap
key, runtime identity, generation, whether a state was saved). A generation
names a state saved at exactly that point. A hole that is a step of the proof
saves a state just before it on each visit. An unsplit hole has a location
handle with no generation. A timeout inside `TRY` or a failure inside a
restored choice can leave a continuation state at an enclosing combinator.
The failing step's handle names its own location when the continuation is
elsewhere. A step applied to several goals (`ALLGOALS`) shows the first in its
handle and its state holds them all. A hole in a proof inside `local`, whose tactics are built in the
local scope, is not marked. Nor is a proof given to an ML call such as
`store_thm` or `prove` at the top of a script: only `Theorem`, `Resume` and
termination proofs are planned, so a hole or failure there reports no point.

The states go into the host's checkpoint store, in one family per source file,
deps heap and runtime. States and their parent chains are named by content.
The store copies installed HOL states and rewrites unstable parent paths in
private copies. `POINT.GENERATION.gen` names the states and
theory modules, records the parent theory hashes, source-name digest and proof
timeout, and says whether a failed proof can continue from this state.
Continuation requires the same source name, preceding script and theorem header
including the statement, and a saved timeout at least as strict as requested.
The generation digest includes these bindings along with the exact HOL toolchain
and its directory, the action's extra inputs, its tool cache and scratch inputs,
and the script's process environment.
States remain after later checks. The store evicts a family at a time.
A marked build replays every proof it runs, so it reports every point; a
theory served whole from a cache runs no proof and reports none.

Handles can print while their states are still saving. The build's log ends
with a block of them (the line `holbuild probe-points:`, the handles, the line
`holbuild probe-points-end`). With `--remote-exec` the workers store the states
and upload that log, and the client prints the handles from the logs of the
targets that ran and of a failed proof; a marked target whose log or block is
missing fails the build instead of building locally. A worker keeps the first
16 MiB and last 48 MiB of a log over 64 MiB. For a failure scan it
instead reserves the scan summary and proof footer, retains as much of the
log ending at the first failure as fits, and uses any spare room for the
final log tail. To leave room for that diagnostic, the retained scan
summary keeps a prefix of whole additional-failure rows (up to 8 MiB on
marked builds, 47 MiB otherwise, reduced to reserve the first diagnostic). It preserves the stop reason and reports
`additional_failures_omitted` in JSON if any rows were omitted from the
summary. This retention limit does not change the live failure and ready-point events.
The proof timing rows and probe handles share a 47 MiB footer limit. The worker fails the marked action if the
footer would exceed that limit. A marked build refuses
`--no-checkpoint-saves`, `--skip-proof-steps`, the tracing kernel, `--attach`
and `--detach`, a target that is not pure and a target outside the proof scope, and fails when the analysis of a theory's proofs is unavailable.
The switch is off by default and in no cache key; a build without it prints no
handle and saves no extra state.

A worker keeps the latest accepted marked check for its checkout, including
declaration timings and any saved contexts that still end a declaration, match
the script prefix and dependency outputs, and have a complete saved chain.
Declaration timing hooks preserve source positions set by the script.
The index can carry a failed-step state through a pass if its source prefix,
theorem header and verified parents still match. Saved contexts and failed-step
continuations require compatible ordinary and heavy tactic timeouts. A
failure in the script or during export can keep contexts saved before it.
Marked check-only runs keep their dependency
heap and contexts on the worker. A new heap must match the one captured before
the script ran. A later marked check with matching dependency outputs can load
the heap even if the earlier run saved no context. A failed check can still
share a standalone failed prefix. With `--answer-before-upload`, the worker
reports the verdict before uploading that prefix. If the worker cannot verify
the saved states' parents or record complete declaration evidence, it leaves
the previous index in place. The file's retained-byte count follows the
surviving index and includes the compatible dependency heap. The file and host
totals each count hard-linked files once. The worker's checkpoint cache limit
applies to these states. After index eviction, the worker keeps a 24-byte
generation record for that checkout to prevent older actions from restoring
an evicted index. The host total includes these records.

A marked build of one theory eligible for remote execution also keeps the
checkout's inputs in `.holbuild/resubmit/` when it reaches a verdict,
including a proof failure. It does so even with `HOLBUILD_PLAN_RECORD=off`
and after each verdict in `--watch` mode. Scripts that are themselves generator
files use the ordinary build path on rechecks.
Install the standalone Python module with `pip install ./python`. Its
`holbuild_checkout.validate_checkout` function checks the record against the
same build invocation and the current checkout without starting a process.
Marked records require the exact argument list, including any
submission-only flags, so a caller need not reparse holbuild's command line.
It returns no record when the inputs cannot be verified. Both readers require
evidence of the selected Poly/ML runtime. On glibc, holbuild uses `readelf`
and the loader to check the libraries selected by Poly/ML and HOL. Wrappers
and other unverified installations use the ordinary build path. The build or probe
request still needs to check the edited script's own dependency declarations.
Like a plan record, it checks the files planning read in pinned HOL and git
dependency checkouts, but does not detect files added there by hand.

Keep-going applies within a resolved build plan. Setup or dependency-planning
errors still stop the command. A theory that generates SML sources must finish
before those sources and their consumers can be planned: if that preliminary
phase fails, independent actions already in its plan finish, but the later
phase does not start. Planning from missing or stale generated sources could
otherwise miss dependencies or compute incorrect input keys. When one such
theory reads another's sources, holbuild runs them in that order and plans
again after each.

`build` is the default command, so it can usually be omitted:

```sh
holbuild                 # build default roots
holbuild MyTheory        # build one logical target
holbuild build MyTheory  # equivalent explicit form
```

Other useful commands:

```sh
holbuild --version
holbuild --help
holbuild repl
holbuild run script.sml
holbuild repl --from MyTheory
holbuild context
holbuild context --trknl
holbuild execution-plan MyTheory:my_theorem
holbuild plan --json MyTheory
holbuild run-theory --target MyTheory --input-key SHA256 --event-fd 1
holbuild check MyTheory OtherTheory:my_theorem
holbuild check --fingerprint MyTheory OtherTheory
holbuild check --with-fingerprints MyTheory:my_theorem
holbuild buildhol
holbuild buildhol --trknl
holbuild build --trknl MyTheory
holbuild heap main
holbuild executable runtests
holbuild export -o build-output.hbx MyTheory
holbuild import build-output.hbx
holbuild --remote-cache URL action-spec --upload MyTheory
holbuild --remote-cache URL run-action --export-only --script s.sml --output out MyTheory
holbuild --remote-cache URL run-action --remote-exec URL --outputs-dir out --script s.sml --output out MyTheory
holbuild clean MyTheory
holbuild gc
```

`plan --json` writes diagnostics to stderr. An invalid request exits with
status 4. A missing or incomplete HOL toolchain exits with status 3.
An explicit SML or signature target must be a dependency of a planned theory.

A full plan has `api_version: 3`. Its `strings` and `lists` arrays provide
zero-based references for the plan tables. Each row of `lists` contains
indices into `strings`. The request, config environment and toolchain
fields keep their JSON values.

- Text fields in `nodes`, `records`, `entry_sources`, `guards` and
  `load_index` are string references. This includes both columns of a
  module or owner row in `load_index`, which is null when
  `--load-index-out` writes it to a file.
- An ordered list of text values in those tables is a list reference.
  Theory scheduling edges remain indices into `nodes`. Record edges are
  a list reference whose decoded strings are record keys. A source's
  `facts.dependencies` is an array of list references.
- In a record's `action.deps` array, an external dependency is a string
  reference and a project dependency is a pair of string references
  for its record key and name.
- A non-null `descriptor` is an array of rows. Resolve the first element
  of each row as a string. For the `L` row, resolve the remaining
  elements as lists and join each list with byte `0x02`. For other
  rows, resolve each remaining element as a string. Join the resulting
  fields of each row, including its first element, with byte `0x01`
  and append a newline. The resulting bytes are the theory descriptor.

`--base-slice` accepts a standalone v3 slice with expanded text, lists
and descriptor strings. The optional ordered `edges` in a boundary
row are zero-based indices into the slice's `boundary` rows followed by
its `records` rows. The command returns expanded replacement records
and nodes or a typed fallback. Scheduling edges in a delta refer to
indices in the full plan. `--plan-out` writes a separate handoff file
for `run-theory --plan`.

Planning runs no theories, so `plan --json` refuses a target whose inputs
other planned theories write. `plan --json --generated-inputs` accepts it for
a caller that runs those theories and plans again. The generated files present
are taken as current and never overwritten. The plan then has two more fields:

- `generators` has a row for each planned theory with outputs that planning
  reads: SML sources, and files that another planned theory's extra inputs
  name. `outputs` gives each file's `declaration` and `path`. `waits` names the
  other generators whose outputs the theory, or anything it depends on, reads
  or mentions. A generator whose files are missing or out of date must run
  before the plan is final, after those it waits for. Text fields are string
  references.
- `complete` is false while an extra input is missing that a planned theory
  writes. The plan then covers only the generators that can already run, with
  their dependencies, and can't be the base of a slice. Run them and plan again.

Pass `--generated-inputs` to `run-theory` and `run-script` too when the
checkout holds generated files.

`run-theory` uses the local cache and requires the input key from the current
`plan --json`. The matching HOL toolchain must already be ready in the cache.
If supplied, `--holdir` must point to that toolchain.
It sends newline-delimited JSON to `--event-fd`. In an
ordinary run, a passing `verdict` arrives after all script declarations finish
and before automatic export.
A pipelined run can stage an outline first. It sends the verdict after
verifying the final parents and before installing the theory. Wait for
`outputs` before using the theory. A subsequent `failed` event means the
run did not finish storing its outputs.
The verdict's `hol_start_ms` measures the HOL load phase. Its
`hol_started_at_ms` gives the HOL child's start time in Unix milliseconds
when a child ran.
When HOL identifies a failed proof declaration, the verdict includes
`proof_failure` with the same fields as a failure-scan row. It gives the
theorem name, its 1-based `declaration_line` and the diagnostic location.
When available, `exception` gives the originating HOL structure, function and
message. A field larger than 256 KiB carries a UTF-8 prefix and a truncation
marker. The same fields appear in live scan rows and in `additional_failures`.

`plan --json` includes each portable theory's descriptor in its node.
Expand it as described above, write the bytes to a file, and pass
`--descriptor FILE` with the plan's target and input key. Supply the same
build flags as the plan for a full run. A full run can also take
`--write-cone-index DIR` to index the verified dependency outputs and emit
a `cone_index` event with the completed index's path. Keep that index on
the worker that holds the saved states, alongside the shared load index
used to resolve generated ML dependencies.

A run with `--descriptor FILE --cone-index PATH --holdir PATH` can use a
disposable artifact root holding just the script and its declared inputs.
It requires a cone verified under the planned dependency timeouts unless
`--allow-cache-timeout-discrepancy` is set. It checks the normalized parent
digests in the index and the toolchain before a verdict. An
`incremental_fallback` event with exit status 3 asks the caller to rerun
with the full dependency installation. After a
passing verdict, it exports and materializes the theory in the artifact
root and publishes its cache entry. An export or parent mismatch at this
stage is a publication failure.

Pass `--first-changed-byte N` to bound saved-state selection and compute
`required_steps_ms` from accepted execution intervals ending after that
byte. Without an offset, all accepted intervals count.

Use `--session-checkpoints DIR` to retain checked states when a theory runs,
using the same session directory on subsequent edits. An eligible proof
failure can send its verdict before saving the continuation, including when
`--probes-may-follow` requests probe handles. Wait for the terminal `failed`
event before starting the next edit in that session.
Use `--probes-may-follow` to also retain proof points and receive their
handles in the verdict. On a later edit, pass the SHA-256 of the previously
checked script bytes to `--edit-base-sha`. If the matching state is
unavailable or its dependencies changed, holbuild checks the edited
script from its dependencies. To run a script at a saved point, pass
the handle from `verdict.probe_points` to `--probe-point` together with
`--probe-script FILE`. The script output streams to stderr. A successful
probe verdict reports `restored_probe_point`, the saved generation's
`point` and `gen` fields joined with a period. If the saved state's inputs
no longer match the current run, the command exits with status 4 before
executing the probe script.
Pass the same tool cache and scratch inputs with `--tool-cache-dir`
and `--scratch-input` when probing a run that used them.
Edit and probe requests with late parents wait for those parents' final
outputs before starting HOL.

When a command, target, heap or executable, or an `execution-plan` theory or
theorem isn't found, the error is followed by a line of up to three of the
nearest known names, nearest first, ignoring case:

```text
holbuild: unknown build target: listLemasTheory
did you mean listLemmasTheory?
```

The line is left out when no name is close.

Global options go before the command, or before the target list when using the
default build command:

```sh
holbuild -j4 MyTheory
holbuild --max-heap 4096 MyTheory
holbuild --source-dir /path/to/project MyTheory
holbuild --cache-dir /path/to/cache MyTheory
holbuild --remote-cache http://cache.example.org MyTheory
holbuild --json MyTheory
```

Build-specific options follow the `build` command. If you omit `build`, put the
option before the targets:

```sh
holbuild build --force=project MyTheory
holbuild --no-cache MyTheory
holbuild --allow-cache-timeout-discrepancy --tactic-timeout 5 MyTheory
holbuild --tactic-timeout 5 MyTheory
holbuild --watch MyTheory
holbuild --dry-run MyTheory
holbuild clean MyTheory && holbuild build --force=theory MyTheory
```

`--force=theory` bypasses cached outputs for the requested targets, but still
reuses valid checkpoints, including failed proof prefixes. To execute a theory
from the beginning while retaining cache hits for its ancestors, run
`holbuild clean MyTheory` followed by `holbuild build --force=theory MyTheory`;
cleaning alone permits a global cache hit.

Common global options:

- `--source-dir PATH`: project source directory. Defaults to
  `HOLBUILD_SOURCE_DIR` or the current working directory.
- `--cache-dir PATH`: global cache directory. Overrides `HOLBUILD_CACHE` and the
  platform default cache location.
- `--offline`: disable holbuild-managed network access. Also enabled by
  `HOLBUILD_OFFLINE=1`; see [Offline builds](#offline-builds).
- `--remote-cache URL`: optional comma-separated Bazel-style HTTP remote cache endpoints. Also
  configurable with `HOLBUILD_REMOTE_CACHE_URL` or project-local
  `.holconfig.toml`.
- `--json`: emit newline-delimited JSON where supported.
  Build node events include `source_path`, the absolute path of the selected
  source file in the client project, including dependency roots and generated
  overlays. The `source` field is relative to the source's package.
- `--quiet`, `--verbose`, `--verbosity LEVEL`: adjust status output.
- `-j N`, `-jN`, `--jobs N`: build parallelism. When holbuild builds a HOL
  toolchain, it also passes `-j N` to HOL's `bin/build`; without it, `bin/build`
  uses HOL's own default.
- `--max-heap MB`: Poly/ML maximum heap size for child HOL processes, including
  remote workers. Without it, remote workers use their configured default
  (12000 MB by default). Do not
  use `--maxheap`: holbuild is itself a Poly/ML program, and its runtime takes
  `--maxheap MB` as the cap on holbuild's own heap, so the option never reaches
  holbuild and child HOL processes run uncapped. holbuild rejects `--maxheap`
  where it can detect it (Linux), so there it cannot be used to cap holbuild's
  own heap either.
- `--cooperate-dir DIR` (or `HOLBUILD_COOPERATE_DIR`): share a machine memory
  budget with every holbuild process using `DIR`. See below.
- `--machine-max-mem MB`: the budget to record in `DIR/budget` when that file
  does not exist yet; a value that differs from the file at this process's
  first admission is an error.
- `--child-charge MB`: what each child reserves against that budget. Defaults
  to `--max-heap`, but at most 3072 (3072 without `--max-heap`); where
  `MemAvailable` can't be read, to `--max-heap` + 1024, and then `--max-heap`
  or `--child-charge` is required.
- `--prefetch-concurrency N`: how many remote cache entries a build copies into
  the local cache at once, ahead of the build workers. Defaults to 50 or twice
  the build's jobs, whichever is larger; also limits remote-cache existence
  checks before batch export and concurrent reads when fetching published
  theory value modules, which have a separate maximum of 16. Only used with a
  remote cache.

### Calls at proof points

`holbuild call --request FILE --results FILE` runs a compiled solver in a
fresh HOL process at a point from `build --probes-may-follow`. Run it in the project that printed the handle
with its built HOL runtime in the local toolchain cache.
The solver sees the saved goals and declaration statement. Each result
appears in the results file as the solver emits it. The request and results
paths must be regular files. The call creates the results file if needed.

For a fleet point, add `--remote-exec URL` or `--build-record FILE`.
A marked build that submits fleet work writes `call_coordinator` and, if
configured, the absolute `call_curl_config` path in its command record.
`--build-record` uses those fields. If you also give a URL, it must match the
record. With just a URL, the client uses `HOLBUILD_REMOTE_EXEC_CURL_CONFIG`.
The file must be regular and contain only curl `header` options with literal
values. The call sends these headers only to its coordinator and follows no
redirects. The fleet fetches call inputs from the remote cache.

Local and fleet calls can replay to a proof visit, a declaration boundary or the
end of a checked revision. An unsaved handle replays its location. Replay returns
any new state generations it saves, which later calls can open directly.

On a build with both `--probes-may-follow` and `--scan-failures`, use
`--json` to receive a `point_ready` event once each callable failure
state is installed. The event contains the complete `handle` and the
zero-based `failure_index` for the theory's `proof_failure` events.
A call can use the handle as soon as the event arrives. Fleet events also
identify the batch, action input key and attempt token. Fleet calls at
these points must supply the checkout of the scanning build.

Later failures have `kind=scan-failed` handles. Their states live on the
host that ran the scan and are usable only by `holbuild call`. A newer
verdict in the same checkout and theory makes them stale. A lost state
returns `unavailable`. Neither case starts a replay.
`HolbuildCall.scan_provenance ()` gives the solver the assumed and skipped
declarations from the state record. Each result from a scan point carries
that provenance alongside the solver's text.

For a local location request, use an entry under `local_actions[].action` in the
marked build's command record. Set `action` to `input_key`, `attempt` to
`proof_lease`, and `checked-file` and `checked-deps` to the two `proof_source`
digests. Use the same digests for `file` and `deps`. Keep the build's local
cache available when calling. A build with `--no-cache` leaves no local replay
entry, and a call that needs an evicted entry or input returns `unavailable`.
The [call protocol](remote-exec/CALLS.md#submit) describes location syntax.

The fleet acknowledges each solver frame after the coordinator commits it.
The client writes those frames to the results file in cursor order and can
resume following after a dropped stream. Its command record includes
`call_id` and `call_cursor`. Use those fields with the
[fleet call protocol](remote-exec/CALLS.md) to collect results after accepting
or dropping every candidate. Until collection or expiry, a running worker may
keep its saved-state pin after it starts another job.

Start the request with `holbuild-call-request-v1`, followed by one field
per line.

- `handle=` takes the whole tab-separated `holbuild probe-point` line.
- `file=` and `deps=` name the checked file's SHA-256 and the dependency
  heap key. They must agree with the handle and its store family.
- `entry=` names the solver function as `Structure.function`.
- `arguments=` gives the SHA-256 of the byte string passed to the solver.
- Each `module=SHA256 NAME` or `data=SHA256 NAME` names a blob in the local
  cache at `blobs/SHA256` for a local call or in the remote cache for a
  fleet call. Names are distinct single path components.
  The worker copies them under `files/NAME` relative to the solver's working
  directory and loads the modules in request order.
- `cores=` is the solver's core budget, defaulting to 1. `limits=` is the
  solver's own limit string, defaulting to empty. The entry can read them
  with `HolbuildCall.cores ()` and `HolbuildCall.limits ()`.
- Optional `wall=` gives a positive whole number of seconds, including waits
  for the save and for memory. If absent, the solver's own limits apply.
- `invocation=` gives an ID copied to the results file.

The entry has type `HolbuildCall.input -> unit` from `sml/call_runtime.sml`.

```sml
type goal = {goal : Abbrev.goal, focused : bool}
type result = {checked : bool, text : string}
type input =
  {goals : goal list, statement : Abbrev.goal, arguments : string,
   emit : result -> unit}
```

`focused` marks the goals the saved step applies to. Compile the entry
against the same HOL base as the saved point. When using
`PolyML.SaveState.saveDependentModule`, include the base state's ID from
`PolyML.SaveState.showHierarchyWithIds ()` as a dependency with an empty
path. That lets the module share the loaded kernel's term types. Use
`checked = true` only for a result the solver checked. `emit` returns after the local call syncs the record to the results file
or the fleet coordinator commits it.

Each result frame consists of `TAG LENGTH`, a newline, and exactly `LENGTH`
payload bytes. The first frame is `invocation`. Solver frames use
`candidate` or `checked`. The last frame uses `status` with one of these
payloads.

- `completed` when the entry returned. This is the only zero exit status.
- `cancelled` on SIGTERM, `interrupted` on SIGINT, or `limit` on wall expiry.
- `unavailable WHY` when the named generation never saved a state or its
  saved hierarchy or theory modules are missing, or the current HOL
  executable cannot restore the hierarchy.
- `failed WHY` when the runtime could not start, the solver raised, or HOL exited early.

A call waits while the saver has marked the named generation as pending.
It opens the exact saved hierarchy once the ready record appears. If the
save ends without a ready record the call returns `unavailable`. A stop
interrupts the solver and continues draining complete frames. After a
two-second grace period it kills any remaining writers. The call writes
the final status after draining and retains the checkpoint lease until
its process group has finished. On macOS a helper that leaves the process
group must keep its inherited file descriptors open until it exits.

The local command record uses `"kind":"call"` and includes the timings for finding
the state, waiting for the save, pinning the hierarchy, memory admission,
starting HOL, loading modules, entering the solver, and writing the first
and last results. It defaults to `RESULTS.command.json`. Use separate paths
for the request, results, command record, and any timing log. A second call
using the same results file fails while the first holds it open.

### Offline builds

Use `holbuild --offline build MyTheory` (or `HOLBUILD_OFFLINE=1`) to build
using only dependencies and HOL toolchains already available locally. First
prepare the same project and cache directory with offline mode unset:

```sh
holbuild buildhol
holbuild context
holbuild build MyTheory
holbuild --offline build MyTheory
```

A pinned shared checkout can be linked into a fresh project offline. A
dependency with generators gets a writable private copy from that checkout.
Existing private checkouts at the pinned revision also work offline. A bare
mirror alone cannot materialize a missing checkout offline. Holbuild 0.14.75
names shared checkouts differently from earlier releases, so a project
prepared with one of those needs one more run with offline mode unset. A missing
or invalid HOL toolchain also fails before restore or replacement. The error names what needs
preparing; rerun without `--offline` and with `HOLBUILD_OFFLINE` unset. Valid
local toolchains can regenerate analyser and source metadata offline.
Local artifact caching stays enabled, including reads and writes.

Offline mode ignores remote-cache settings in the environment and
`.holconfig.toml`, including HTTP-client setup. Explicit `--remote-cache` or
`--remote-exec` conflicts with offline mode and fails before project work.
`action-spec` and `exec-action` require a remote cache; help, version and
other local commands remain available. Setting
`HOLBUILD_OFFLINE=0` leaves online behavior unchanged; `--offline` always
enables offline mode.

This policy covers holbuild-managed Git, remote-cache and coordinator access,
including Git's implicit fetching of missing objects. It is not a network
sandbox: user generators, build scripts and invoked programs can still access
the network themselves.

### Sharing a machine's memory between holbuild processes

`-j` limits children within one holbuild process. Independent processes on one
machine (several users, CI jobs, containers with a shared bind mount) can share
a memory budget instead: with `--cooperate-dir DIR`, every theory, generator and
heap-export child reserves `--child-charge`, and starts only while the
reservations of all processes using `DIR` fit the budget, and `MemAvailable`
covers the charge plus a margin kept free. The reserve is a quarter of
`MemTotal`, at least 1 GiB and at most 30 GiB; the default budget is
`MemTotal` less the reserve, and the margin is the reserve, or what the budget
leaves out of `MemTotal` if that is less (at least 1 GiB), so a budget set
above the default can be used. Any held lease younger than 30 seconds counts
against `MemAvailable` by its full charge, even once its child's allocations
begin to show in `MemAvailable` (so a starting child's memory can be counted
twice during that window).
The charge is an expected size, not a ceiling: `--max-heap` caps each child,
and the `MemAvailable` check holds new children back when running ones, or
anything else on the machine, grow. While no reservation is held in `DIR`, a
child that fits the budget starts whatever `MemAvailable` says, so a build
never waits on memory none of its children use. Where `/proc/meminfo` has no
`MemAvailable` (outside Linux), only the reservations count, and the default
charge is `--max-heap` + 1 GiB, what a child can reach. `/proc/meminfo` shows
the whole machine, not a container's memory limit. Where cgroup v2 limits the
memory of holbuild's group or of a group enclosing it (a container, a systemd
or Slurm scope), a child also starts only while the tightest of those groups
has its charge left (`memory.max` less `memory.current`, plus its reclaimable
`inactive_file` page cache, less the charges of children still starting),
whether or not any reservation is held, and a charge larger than the least
`memory.max` fails at once. Under cgroup v1, or another memory limit holbuild
can't read, set `--child-charge` to what a child can reach. A child
that waits shows as `(waiting for memory)` in the status line, as a
`waiting for machine memory` line otherwise, and as a `waiting_for_memory`
event with `--json`. A charge larger than the whole budget fails at once.

This bounds admission; it does not enforce RSS: children already running can
still grow together, up to their `--max-heap`, past what the machine has left,
since nothing re-checks a child once it has started. When the machine runs
out, Linux's OOM killer, which weighs each process's memory use and its
`oom_score_adj`, is steered to a theory child: each starts with
`oom_score_adj` 200, and a child loading ahead, which holds its loaded
dependencies while it waits, 700, where the child may write
`/proc/self/oom_score_adj` (otherwise it starts with its parent's).
holbuild itself keeps its own, so it is the likelier to live and report the
failure. The HOL session of
fingerprint checks and `run` takes a reservation like a theory child; HOL toolchain
builds and `repl` take none.

- The budget is the byte count in `DIR/budget`, which `--machine-max-mem`
  creates on first use. Without that file, it is the default, recomputed from
  `MemTotal` at each admission. To set or resize it, write the file while
  holding `DIR/lock`:
  `flock DIR/lock sh -c 'echo BYTES > DIR/budget.new && mv DIR/budget.new DIR/budget'`.
  Running children keep their reservations; new ones use the new value. To
  return to the default, remove it: `flock DIR/lock rm DIR/budget`. A
  `DIR/budget` that an older holbuild wrote with its default counts as set
  this way, since nothing tells the two apart.
- Each running child has a file `DIR/lease-*` holding its byte charge,
  `flock`ed by holbuild and inherited by the child, so a killed holbuild's
  reservation ends with its children, with no timeout. A lease nobody holds no
  longer counts and is removed by the next process that scans `DIR`.
- Each admission scans `DIR` while holding `DIR/lock`. A child waits for that
  lock while another process holds it, printing
  `holbuild: waiting Ns for machine-memory lock DIR/lock` every 30 s, for up
  to `HOLBUILD_COOPERATE_LOCK_TIMEOUT` seconds (default 600; `0` waits with no
  limit), and then the build fails. If `flock` itself fails (a filesystem
  without it), the build fails at once.
- For several users, create `DIR` writable by all of them (for example mode
  `1777`, or `2775` with a shared group) on a local filesystem. holbuild makes
  its files readable by everyone.

`holbuild build --watch MyTheory` runs an initial build, then watches project
inputs with `inotifywait` and rebuilds after changes. The directory of each
manifest in use is watched as well (not recursively), so a `holbuild.toml` or
`.holconfig.toml` appearing beside the manifest triggers a rebuild. Watch mode
currently requires `inotifywait` from `inotify-tools` and does not support
`--json`, `--dry-run`, or `--repl-on-failure`.

`holbuild check MyTheory` builds the theory if needed, then reads the restored
`Theory.dat` files directly, without starting HOL or loading ancestor terms.
It checks the tags and hypotheses of its stored theorems. It prints one line per
theorem whose tag carries an oracle other than `DISK_THM` (for instance
`MyTheory.my_theorem: cheat`) and one per axiom declared in the theory or its
ancestors outside HOL itself, that is, in the root package or a dependency
package (`DepTheory.my_axiom: axiom`). Each stored theorem with undischarged
hypotheses is also a finding (`MyTheory.my_theorem: undischarged hypotheses`),
even when it has no oracle tag. Theorems loaded from disk do not record
which axioms they use, so every such axiom in the ancestry is reported. It also
scans the sources the theory is built from outside HOL (theory scripts and the
SML libraries they load) for calls that can forge a theorem or change the
logical context without leaving an oracle or axiom in the built theory, such as
`Thm.disk_thm`, `Thm.mk_axiom_thm`, `TheoryReader` and `RunCall`, and prints one
line per use (`mypkg:src/MyScript.sml:12: kernel bypass: disk_thm`). Names in
comments and string literals don't count; the scan is a backstop, not a
sandbox. With findings it exits non-zero; otherwise it prints
`MyTheory: clean (N theorems)` and exits zero. `holbuild check MyTheory:my_theorem` checks one theorem.
Pass several selectors to share one build of the distinct targets:
`holbuild check MyTheory OtherTheory:my_theorem`. Each selector keeps
its own findings or clean line, in argument order (including repeated selectors).
Findings do not stop later checks; the command exits non-zero if any selector
has findings. Invalid selectors, missing theorems and unreadable theory data abort the
command.

`check` builds the theories, and any `[run].loads`, without proof steps or
checkpoints: it applies no step timeout (that is `build`'s check) and reuses
theories built by `holbuild build --skip-proof-steps`. A theory it builds whose
loaded ancestors take 1 GiB or more of the heap first saves them to a temporary
child heap, which it deletes at once, as `build`'s `deps_loaded` checkpoint does:
the save moves them out of the heap `--max-heap` limits. The theory's build log
says how much was in use and whether it did. Plain checks do not execute
`[run].loads`; fingerprint modes load them in HOL. The tags are those
recorded in the built theory, which may have been restored from a cache;
run `holbuild build --no-cache MyTheory` first to check a fresh build.

In a fresh checkout, `check` replaces a generated file that differs from what
its theory writes. `--keep-generated FILE=KEY` (repeatable) keeps the file as it
is while the theory's input key is `KEY`, as a build does in a checkout that ran
the theory. `--generated-inputs` starts from the files that dependency
packages' theories have already written, and replaces only those that differ.

`holbuild check --fingerprint MyTheory` builds the theory, then loads it in HOL
and prints one tab-separated line per axiom, definition and theorem stored
in it and in each of its ancestors, HOL's own theories included, sorted
bytewise so that two runs diff cleanly. Several theories can be passed together
(`holbuild check --fingerprint MyTheory OtherTheory`); their shared ancestors
and repeated target theories are emitted only once:

```text
fingerprint	DepTheory	axiom	my_axiom	9a02…(64 hex digits)	-
fingerprint	MyTheory	theorem	my_theorem	3f1c…	-
fingerprint	MyTheory	theorem	other_theorem	77d0…	cheat
```

`holbuild check --with-fingerprints MyTheory:my_theorem` does both in one HOL
session: it checks the selectors as plain `check` does and prints the
fingerprint lines of their theories, and exits with the check's status. A
tool that wants both pays for one theory load. Both fingerprint modes start HOL
from a valid dependency checkpoint or the toolchain's base state, never from
`[run].heap`, which may hold an older copy of a theory. These HOL sessions use
one GC thread and take the same `--cooperate-dir` memory reservation as builds.

With `--remote-exec URL`, both fingerprint modes run their HOL session on a
worker after the theory build. Clean results are cached when `[run].loads` is
empty. Failed checks and checks with configured loads return the session's
output on every invocation. Cached check output contains the report and
fingerprint rows. `--remote-only` requires `--remote-exec`, and `--priority N`
sets the priority of both the build and check batches.

Build progress and HOL's own messages share stdout, so keep the lines that
start with `fingerprint` and a tab (`grep '^fingerprint'`). After that column
come the theory, the kind (`axiom`, `definition` or `theorem`), the
name, the statement's fingerprint and the theorem's oracles other than
`DISK_THM`, comma-separated, or `-` for none. The fingerprint is the SHA-256 of
the statement's term structure, hypotheses included: constants and types by
theory and name, free variables by name and type, bound variables by de Bruijn
index. It doesn't depend on pretty-printing or on how the theory was built, and
alpha-equivalent statements get the same one. Comparing the output before and
after a change shows whether any existing statement or definition changed, an
axiom appeared, or an oracle was added or dropped. `[local]` theorems are not
stored in the theory and are not listed. The command exits zero; it reports,
and the comparison is the caller's.

Every HOL session holbuild starts, theory builds included, has the same
function as `HolbuildFingerprint.thm : thm -> string`, and
`HolbuildFingerprint.term : term -> string` for a statement not yet proved:
`HolbuildFingerprint.term t` equals the fingerprint of a theorem `|- t`.

`holbuild clean MyTheory` removes project-local generated artifacts, dependency
metadata, and checkpoints for the named theory target. This is primarily a
recovery/debugging command for suspect local state; normal builds should not
require it. Clean does not remove global cache entries, so use
`holbuild build --no-cache MyTheory` afterwards if you also want to avoid
restoring the target from the global cache.

`--source-dir PATH` or `HOLBUILD_SOURCE_DIR` chooses where to look for
the project manifest. Build output is written under `.holbuild/` in the current
working directory.

### Manifest discovery

holbuild looks for the manifest in the source directory and then in each
parent. In each directory it selects `holbuild.toml` if present, otherwise
`holproject.toml`, and moves to the parent only when neither exists. So the
nearest directory with a manifest wins, and within that directory
`holbuild.toml` wins; a nearer `holproject.toml` still beats an ancestor's
`holbuild.toml`. Only the selected file is parsed, with the same schema
whichever name it has. The files are never merged, and an invalid
`holbuild.toml` is an error even when a valid `holproject.toml` sits beside it.

Dependencies discovered on disk (git dependencies and `.holconfig.toml` path
overrides) use the same preference. An explicit shim `manifest` path is used as
declared. A nested directory containing either file is a separate project and
is excluded from its parent's automatic source discovery.

`holbuild.toml` exists so that a project can also carry a `holproject.toml`
written for another tool: Holmake reads `holproject.toml` with its own schema,
which holbuild's validator rejects. Such a project keeps that file for Holmake
and adds `holbuild.toml` for holbuild. This is a compatibility measure; the
shared-schema and workspace design questions of issue #110 are not settled by it.

## Manifest guide

### `[holbuild]`

```toml
[holbuild]
schema = 2
minimum_version = "<MAJOR.MINOR.PATCH>"
```

`[holbuild].minimum_version` is an optional `MAJOR.MINOR.PATCH` version floor.
When present, the running holbuild version must be at least that version; when
omitted, holbuild performs no minimum-version check. The legacy `schema = 2`
marker is optional. Other schema values and `required_version` are rejected.

### `[project]`

```toml
[project]
name = "example"
```

`project.name` is required and identifies the logical package. A dependency
manifest's name must match its dependency key.

Holbuild parses committed semantics into separate metadata, source, entrypoint,
dependency, runtime, action-input, action-dependency, action-execution, and
generator layers. `holbuild context` reports canonical IDs for the package and
independently reusable policy layers; TOML formatting and table order do not
affect these IDs. It also reports typed package provenance: authoritative source
snapshot, definition and retrieval origins, logical/source roots, and implicit
HOL toolchain origin. For Git-retrieved dependencies it prints
`package-cache-checkout: <name> <path>` with the absolute path reserved for
the shared checkout, including when the project uses a private copy or the
cache entry has been collected. Retrieval and materialization paths are
excluded from semantic package identities. Package declarations are resolved into
one typed project graph per kernel variant; context, source discovery, watching, and HOL
selection reuse its stable package instances rather than reparsing manifests.
Commands that need sources then run an explicit impure generator-preparation
phase before read-only source discovery; metadata-only context does not execute
generators. Source-requiring commands use one layered pipeline:

```text
package definitions -> resolved package instances -> generator preparation
-> source inventories -> package components -> reachable source analysis
-> resolved dependency graph -> ordered build plan
-> action keys and execution
```

Package components match dependency facts by package and relative source path.
Hashing and dependency extraction follow the reachable frontier. The planner
uses the resolved dependency graph for ordering, action keys and diagnostics.

### `[dependencies.*]`

Direct git dependencies use exact commit hashes:

```toml
[dependencies.foo]
git = "https://github.com/acme/foo"
rev = "0123456789abcdef0123456789abcdef01234567"
```

A dependency may also refer to a subdirectory of another direct dependency, using
a shim manifest:

```toml
[dependencies.keccak]
from = "hol"
path = "examples/Crypto/Keccak"
manifest = "shims/keccak.toml"
```

Current dependency limits:

- `rev` must be an exact lowercase 40-character commit hash.
- Branches, tags, version ranges, registries, solvers, lockfiles, manifest path
  dependencies, and multiple versions of one package are not supported.
- Direct git dependencies use only `git` and `rev`.
- Subtree dependencies use `from`, `path`, and `manifest`.
- `path` and `manifest` must be relative and must not contain `..`.

### `[build]`

```toml
[build]
members = ["src", "lib", "gen"]
exclude = ["src/generated", "src/OneOff.sml"]
exclude_globs = ["*/selftest.sml", "*/examples/*"]
roots = ["src/MainScript.sml"]
root_groups = ["@generated"]
tactic_timeout = 10.0
install_dependencies_first = false

[build.groups.generated]
include = ["gen/fixtures"]
include_globs = ["gen/*Script.sml"]
exclude = ["gen/fixtures/known-broken"]
exclude_globs = ["gen/*ExperimentalScript.sml"]
allow_empty = false

[build.theory_tactic_timeouts]
"SlowTheory" = 30.0

[build.root_tactic_timeouts]
"src/SlowScript.sml" = 60.0
```

- `members` tells `holbuild` where to discover source files. Membership makes a
  source available as a logical target and as a dependency of other targets, but
  does not by itself make the source part of the default build.
- `exclude` removes concrete package-root-relative paths from discovery; a
  directory entry excludes its subtree, and a file entry excludes just that file.
- `exclude_globs` removes package-root-relative glob matches from discovery.
  For backwards compatibility, glob patterns in `exclude` are accepted with a
  deprecation warning and treated as `exclude_globs`; new manifests should use
  the explicit field.
- `roots` are the default entry points when `holbuild build` is run with no
  target. Entries may be logical names (`MainTheory`), package-root-relative
  source paths, or `@name` build group references. Logical-name and source-path
  roots must name sources of this package discovered through `members` and not
  removed by `exclude` or `exclude_globs`; the `.sml` suffix of a path may be
  omitted. If no package in the dependency graph declares roots or root
  groups, `holbuild build` defaults to all discovered sources in the root project
  package only. Dependency packages, including the implicit `hol` package, are
  not default-built merely because they have members. Use `holbuild build
  --warn-unreachable` to report discoverable theory scripts that are outside the
  root dependency closure.
- `root_groups` adds build groups to the default build. Group names may use the
  uniform `@name` form (`"@generated"`) or the bare form (`"generated"`).
- `[build.groups.NAME]` defines a build-system-only group; `NAME` is the group
  name used by `@NAME`. `include` and
  `exclude` are concrete package-root-relative paths; a directory entry matches
  its whole subtree. `include_globs` and `exclude_globs` use the same glob
  dialect as `build.exclude_globs`: `*` and `?` only, `*` crosses `/`, no `**`,
  and no character classes. `allow_empty` is optional and defaults to `false`.
- `@name` is the group-reference syntax (`@` followed by a group name) accepted
  by `holbuild build @name`, `[build].roots`, `[build].root_groups`,
  `[[heap]].objects`, and `[[executable]].objects`. It is not accepted in
  `[actions.*].deps` or `[actions.*].loads`, which remain real dependency/load
  edges.
- A build group has phony-target semantics: it expands after generation and
  source discovery into ordinary logical targets, builds those targets only, and
  creates no aggregate HOL theory to load or export.
- `tactic_timeout` sets the default root-project proof-step timeout in seconds.
  The built-in default is `2.5`; `0` disables the timeout.
- `theory_tactic_timeouts` sets a timeout for exactly the named theory, given as
  a logical name (`SlowTheory`) or a package-root-relative script path
  (`src/SlowScript.sml`); it does not affect dependencies or consumers. Naming
  the same theory twice is an error. `0` disables the timeout for
  that theory. An explicit CLI `--tactic-timeout` overrides this table.
- `root_tactic_timeouts` lets individual root source files set timeout contracts
  for their dependency closures. Keys must spell the root exactly as it appears
  in `roots` (or, for a group root, as the member's package-root-relative path).
- `install_dependencies_first`, for a project whose scripts read a
  dependency's `.sig`, `.sml`, `.dat`, `.ui` or `.uo` files themselves: a remote
  worker then installs every dependency before HOL starts. By default a worker
  checking a named target or a `--check-only` one that resumes from a
  checkpoint installs none until the theory passes, since the checkpoint has
  them loaded (a host that may rebuild the checkpoint's heap with theory
  modules installs them first, unless the check resumes from its failed
  prefix on that heap); a script that loads one it didn't either reads a
  current copy the worker kept or fails to find its file, and then the worker
  installs them all and builds the theory again. A script that loads, by a
  path it builds itself, a theory its dependencies don't name may find an
  earlier action's copy, current or not. The key needs holbuild
  0.15.16 or later: earlier clients reject it as an unknown field.

### Action overrides

Most source dependencies are inferred automatically. Use `[actions.NAME]` when a
logical target needs extra information:

```toml
[actions.MyTheory]
deps = ["MyProjectLib"]
loads = ["SomeExternalLib"]
extra_deps = ["data/table.txt"]
cache = false
always_reexecute = true
```

- `deps` adds logical project dependencies.
- `loads` adds modules/libraries to load before the action. A name that is a
  project module is loaded from its object path, like an inferred dependency;
  any other name is loaded by name from HOL's load path.
- `extra_deps` adds package-root-relative filesystem inputs that are hashed
  into the action key and copied into the action's stage directory at their
  path relative to the script, so `data/table.txt` for `src/FooScript.sml` is
  read as `../data/table.txt` (the stage mirrors the package layout, so such
  copies stay inside it); absolute paths and `..` components are rejected. A
  directory or glob names the files under it, skipping any `.holbuild/`
  directory inside it. Before hashing or staging these files, holbuild runs
  the generators whose declared outputs match the file, directory, or glob,
  including outputs that do not exist yet. Unrelated generators stay idle.
- `cache = false` disables global cache restore/publish for the action.
- `always_reexecute = true` disables local up-to-date skipping for the action.

Cache keys hash sources, not built outputs, so a cached theory is reusable only
if its build is reproducible: a deterministic script, with its inputs declared
and the same HOL toolchain, must produce a byte-identical `Theory.dat` in any
project directory. holbuild sorts the exported parent list by theory name and
updates the data hash in `Theory.sml`, so parent load order does not change
these outputs for new exports. Existing valid cache bundles are not rewritten;
older parent orders can still conflict with new bundles during cache import.
A script that reads the clock, environment variables,
undeclared files, or host paths must declare those files in `extra_deps`, or set
`cache = false` for what can't be declared. Builds stay correct either way,
because holbuild rejects a restored theory whose parents' `.dat` files differ
from the local ones, but descendants of a nondeterministic theory then miss the
cache wherever the local build of it differs from the one their cache entries
were built against. A parent-incompatible local cache entry is removed, and
the remote cache's entry for the same key is tried before rebuilding; a rebuilt
child replaces the local entry, which does not change the remote cache's
conflict checks. An entry rejected only by the requested proof policy is retained until
a successful rebuild can publish its stronger contract.

Source files may also declare source-file-relative extra dependencies. Define the
no-op function before calling it; HOL does not provide it, and holbuild scans the
literal list in the source:

```sml
fun holbuild_extra_deps (_ : string list) = ();
val () = holbuild_extra_deps ["../data/table.txt"];
```

Theory scripts may declare deterministic extra output files with the same pattern:

```sml
fun holbuild_extra_outputs (_ : string list) = ();
val () = holbuild_extra_outputs ["results/test.nsv"];
```

Each path is relative to the declaring source file and must be a fixed file path
inside the package: absolute paths, `.`/`..` components, trailing slashes, and
glob syntax are rejected. A dependency's sources may be shared with other
projects, so a theory in a dependency package writes its extra outputs under the
consuming project's `.holbuild/packages/<name>/extra-outputs/` instead, at the
path the declaration gives relative to the script's directory in the package;
SML sources a theory of the package currently declares there are discovered as
the package's own, and the package's extra inputs that name its declared outputs,
by path or through a directory or glob, read them there. The action must
produce every declaration. Extra outputs participate in up-to-date checks and
cache publication/restoration, and `holbuild clean TARGET` removes them. Holbuild
records ownership lazily. A theory can take over a declared path if it is
unclaimed or its previous owner no longer declares it in the project.
Two theories that still declare the same path conflict. During a build or
cache restore, an existing regular file with identical contents stays in
place. Holbuild replaces symlinks with regular files. A normal build after
cleaning may restore the outputs from cache. To require source execution, use
the no-cache, impure, or always-reexecute controls.

When such an action needs source execution, holbuild reruns its script from the
start: script checkpoints retain ML state, not the files the script wrote.
The dependency-loaded checkpoint remains reusable, and proof checkpoints remain
available for diagnostics.

Extra outputs must be byte-identical for the same inputs, including during a
forced rebuild. Put elapsed times and other execution-specific data in the
build log instead. A remote worker rejects a conflicting publication, keeping
the existing cache entry, and reports both sets of output hashes.

A theory may write SML sources (`.sml` or `.sig`) as extra outputs, as EmitML
code does. A plan made before the theory runs has no node for such a source, so
when a planned theory declares one, holbuild builds the planned theories that
declare SML outputs first and then plans again over the sources they wrote.
Only outputs that discovery would find count: a `.sml` or `.sig` file whose
name and directories don't start with `.` and that isn't under `_build`, so
SML written under a directory such as `.emit/` for another compiler doesn't.
A source that uses a generated structure names its theory in `deps`, so that a
fresh checkout plans the theory:

```toml
[actions.UseLib]
deps = ["GenTheory"]
```

In the same way, a planned theory whose output another planned theory names in
`extra_deps`, by path or through a directory or glob, runs before the rest is
planned, so its reader is keyed on the file it writes and not on an old copy.
Such a theory runs only then, also under `--force` or `always_reexecute`: running
it again later would rewrite the file under its readers' keys. Theories that name
each other's outputs have no right order. They run one at a time, again when a
file they read has changed, and the build fails if they never settle.

### Generated source

Generated HOL source can be declared with `[[generate]]` entries:

```toml
[build]
members = ["src", "gen"]

[[generate]]
name = "opcodes"
command = ["python3", "scripts/gen_opcodes.py", "data/opcodes.toml", "-o", "gen/OpcodeScript.sml"]
inputs = ["scripts/gen_opcodes.py", "data/opcodes.toml"]
outputs = ["gen/OpcodeScript.sml"]
deps = []
```

Declared outputs participate in source discovery as virtual entries. A generator
runs only when a selected source reaches one of its outputs, either as HOL/SML
source or through a manifest/inline `extra_deps` declaration. Its transitive
`deps` run first, and all declared outputs are then checked. Unreachable
generators do not require their command-line tools to be installed. Broad groups
and default roots still demand every generated output they select.

For repeated commands and file families, share the arrays in a named template
and list the selected file stems once:

```toml
[generate_templates.packet]
command = ["python3", "tools/packet.py", "{file}.spec"]
inputs = ["tools/packet.py", "{file}.spec"]
outputs = ["{file}Script.sml"]

[[generate]]
name = "packet-batch"
template = "packet"
files = ["gen/Alpha", "gen/Beta"]

[[generate]]
name = "packet-with-library"
template = "packet"
files = ["gen/Gamma"]
inputs = ["tools/packet.py", "{file}.spec", "data/library.spec"]
```

Each `[[generate]]` still declares one invocation: the first runs the command
once with both `gen/Alpha.spec` and `gen/Beta.spec`. In `command`, `inputs`, and
`outputs`, each array element containing `{file}` expands in place into one
element per listed stem, in list order. Literal elements remain once; repeated
`{file}` occurrences within one element use the same stem. The stems are
explicit strings, with no globbing or filesystem discovery.

Templates accept only `command`, `inputs`, and `outputs`. An array supplied on
the generator replaces the template's entire array, so supporting inputs and
compiler options stay explicit. Templates do not inherit from other templates;
`name`, `files`, and `deps` belong to each generator. `files` can also be used
without a template and must contain at least one nonempty string. Without
`files`, all array strings remain literal, including `{file}`.

Expansion happens during manifest parsing, before normal path validation,
output ownership checks and source discovery. The expanded records determine
generator state and cache identities: replacing explicit arrays with an exactly
equivalent template preserves them. No generator runs during parsing.

### Heaps and run contexts

```toml
[[heap]]
name = "main"
output = "build/main.heap"
objects = ["MainTheory"]

[[executable]]
name = "runtests"
output = "tests/runtests.exe"
objects = ["runtests"]
main = "main"

[run]
heap = "build/main.heap"
loads = ["MyLib"]
```

`holbuild heap main` builds the listed logical objects and uses HOL `buildheap`
to save the heap. `[[heap]].objects` may name theory and SML logical targets.
`holbuild executable runtests` builds the listed logical objects and uses HOL
`buildheap --exe=<main>` to produce an executable; `main` defaults to `"main"`
and executable objects may also include signature targets. Heap and executable
targets build their objects without proof steps, so no tactic timeout applies
and they reuse theories built by `holbuild build --skip-proof-steps`; use
`holbuild build` to check proof-step timeouts. Before starting HOL,
`holbuild run` and `holbuild repl` build every target named by `[run].loads`
(on remote workers with `--remote-exec`; see
[Building on remote workers](#building-on-remote-workers)), create an
invocation-private project context under `.holbuild/`, and then load the
configured targets followed by user arguments. Like heap targets, these are
built without proof steps, so no tactic timeout applies and theories built by
`holbuild build --skip-proof-steps` are reused. Two kinds of argument never
reach HOL this way, wherever they appear: holbuild's global options and
`-h`/`--help`, which holbuild takes itself, and Poly/ML runtime options
(`--gcthreads`, `--maxheap`, `-H`, ...), which holbuild's own Poly/ML runtime
removes from its command line, so holbuild rejects them where it can detect
them (Linux).

`holbuild run --from THEORY` and `holbuild repl --from THEORY` start HOL from a
checkpoint that building `THEORY` left behind, instead of loading its ancestry
again. `THEORY` is a logical name or source path; only root-package theories
have checkpoints. `--from` must come before the arguments passed to HOL. The
starting state is:

| Condition | State |
| --- | --- |
| Its `deps_loaded` checkpoint matches its current dependencies and `THEORY` is built for its current source | ancestors loaded from the checkpoint, then `THEORY` loaded |
| Only `THEORY` changed since it was built, or the project directory moved (`THEORY`'s objects name the old directory, so loading it fails with a warning): its `deps_loaded` checkpoint matches its current dependencies | ancestors loaded, `THEORY` not loaded |
| Otherwise: not built yet, built only as a dependency of other targets (build `THEORY` itself, or use `--all-checkpoints`), restored from the cache without a local build, built with `--skip-checkpoints`, checkpoints removed by `gc`, a dependency or the HOL toolchain changed, or `THEORY` is in a dependency package | `[run].heap` if configured, else the HOL base state |

A usable checkpoint takes precedence over `[run].heap`. holbuild prints one
line naming the state it chose and, on fallback, why. `--from` does not build
`THEORY` itself. To refresh its checkpoints when `THEORY` is up to date or a
cache hit, run `holbuild build --force --no-cache THEORY`.
`[run].loads` are still built first and loaded on top of the chosen state.
Checkpoints are saved with `TheoryPP.include_docs` and
`TheoryPP.include_html_docs` off, so a session started from one resets both to
their defaults; under `repl` this also overrides a value set in your HOL
config. An unknown `THEORY` is an error.

Without `--from`, `holbuild run script.sml` and `holbuild repl script.sml`
choose `THEORY` themselves. holbuild finds the root-package theories the `.sml`
scripts among the HOL arguments depend on (their `load` calls and the modules
Holdep finds, as for build sources), takes the one with the most ancestors
(when one has all the others as ancestors, that one), and starts from it as
`--from` would. Its line names the theory and says it was inferred. Scripts
that use no root-package theory, and a `repl` without scripts, start from
`[run].heap` or the HOL base state as before; so do scripts whose analysis
fails, with a line saying why. An explicit `--from` overrides the inferred
theory.

## Proof steps and checkpoints

By default, `holbuild` instruments modern theorem and explicit termination
proofs in the root package and executes them as proof steps. This gives better
failure locations, per-step tactic timeouts, and optional traces. Theorem proofs
without proof execution attributes also support failed-prefix checkpoints.
When a failed proof changes the HOL theory, holbuild keeps only its previously
accepted failed prefix, if there is one.

With HOL versions that support staged definition completion, a failed
`Termination` proof can save the prepared definition and its successful proof
steps. A build after a suffix edit reuses compatible steps. On older HOL
versions, or when the saved state is missing or incompatible, the build starts
the termination proof from the preceding clean checkpoint or from source.
Termination proofs that suspend before `Finalise` also use native replay.
`--repl-on-failure` opens the remaining goals when a termination prefix is
available. Finish them in the proof manager to register the definition and its
induction theorem in that session. Edit the script to keep the fix.

A failed termination proof reports its definition, proof source and termination
goal. Once the definition succeeds, that goal is cleared so a later error in the
theory is not attributed to the completed termination proof.

`Proof[...]` attributes such as `exclude_simps` and `exclude_frags`, including
those on `Resume`, remain active across the entire stepped proof. They retain
leaf diagnostics, timeouts and traces. Attributed proofs save theorem-context state
after the declaration is bound and the temporary modifier has unwound; they do not
save or restore failed-prefix checkpoints.

Theories in dependency packages build without proof-step instrumentation or checkpoints
by default. To audit their proofs too, select `--proof-scope=all`.

Ordinary timed builds record steps taking more than half their step limit in
`build.log`, without enabling tracing or changing theory action keys or cached
outputs. To list the recorded steps, slowest first, give the collector the logs
from the execution:

```sh
python3 tools/slow-proof-steps.py .holbuild/logs/current/mypackage/MyTheory/build.log
```

For a remote build, save its finished batch status and collect its original
worker logs from the cache. Repeat `--batch` in submission order for a build
that submitted several batches or for retries you want to combine. A cache
hit, cancelled attempt, or lease expiry can point to an earlier execution log.
A stopped attempt's partial log fills in only when there is no execution record
for the same key, including in earlier batches. A failed execution contributes
its own log when available. A newer completed execution supersedes the same key's
prior rows even if the new log is unavailable:

```sh
curl --fail https://exec.example.org/v1/batches/BATCH_ID > batch.json
python3 tools/slow-proof-steps.py --batch batch.json --cache-url https://cache.example.org
```

Use curl's `--config` for authenticated batch requests; the collector takes
`--curl-config` for authenticated cache requests. The table gives the theory
(with its input key in batch mode), theorem, display step index, kind, status,
elapsed milliseconds, limit and tactic label. Indices are zero-based and match
the failure diagnostic's display index. An atomic proof without a step index
says `unknown`. The measured invocation includes tactic argument evaluation and
any half-budget retry; repeated invocations of the same source step remain
separate rows.

This is a report of executed work, not a complete profile: checkpoint resumes
omit their restored prefix, and a batch lists only actions submitted to it.
The collector explicitly reports unavailable timings for old or untimed logs
and for cached actions whose original log was not retained. A blob-fetch error
names the affected theory and leaves the rest of the collection running. Such actions are
not counted as having zero slow steps. A fully cached build may contribute no
new timing data. Existing log files can be from an earlier invocation; pass
only logs belonging to the execution you want, or use its saved batch records.

Useful commands and options:

```sh
holbuild execution-plan MyTheory:my_theorem
holbuild build --tactic-timeout 10 MyTheory
holbuild build --force=full --no-cache --proof-scope=all --tactic-timeout 5 MyTheory
holbuild build --trace-steps MyTheory
holbuild build --repl-on-failure MyTheory
holbuild build --skip-proof-steps MyTheory
holbuild build --skip-checkpoints MyTheory
```

- `execution-plan THEORY:NAME` prints the proof-step plan for one theorem or
  explicit termination proof. For a shared name, it looks for a top-level
  theorem, a top-level termination proof, a theorem in a `local` block, then a
  termination proof in a `local` block. Use `THEORY:termination:NAME` to
  select the termination proof, or `THEORY:theorem:NAME` to select only a theorem.
  Both explicit forms restrict name suggestions to the selected kind.
- `--tactic-timeout SECONDS` changes the per-step timeout; `0` disables it.
  Steps containing public `HolSmtLib` tactic names (such as `Z3_TAC`, `CVC_TAC`,
  or `z3_tac`) are automatically untimed, including under other structure
  qualifiers. Other work in the same step shares that exemption; separate steps
  retain their limits. Steps containing `metis_tac`, `METIS_TAC` or
  `BV_DECIDE_TAC` (a bit-vector decision procedure that calls an external SAT
  solver), matched the same way, get twice the timeout (5 seconds at the 2.5
  second default).
- `--scan-failures SECONDS` lets `build` and `run-theory` report more failures
  after an ordinary theorem proof fails. The budget starts at the first
  failure and includes its normal diagnostic and checkpoint save. Later
  failures list which failed theorems they assumed. After the first failure,
  the scan may assume proofs that completed in an earlier opted-in run with
  the same dependencies, earlier declarations and proof text. This local
  record ignores edits to earlier proof bodies. A suspend/Resume group needs
  a record for every proof in the group. Ordinary runs ignore the record, and
  a scan still fails the build and exports no theory. A marked scan can save
  [states for calls](#calls-at-proof-points) with the skipped declarations
  recorded as provenance. JSON builds emit
  `proof_failure` events as failures are found. The final failure includes
  `additional_failures` and `scan_stop`. When a `run-theory` verdict reaches
  the budget for repeated failures, `additional_failures_omitted` gives the
  number of rows omitted from the summary. Deferred proofs use the plain rebuild
  to scan when a pipelined attempt fails. Fleet builds with the option
  receive live failure and point-ready events through the batch follow
  stream. Ordinary shared-checkpoint publication retains eligible states saved
  before the first failure was assumed. The attached final verdict comes from
  the retained scan log even if the client omits the scan option.
  Builds and sessions reject combinations with `--tool-cache` and
  `--tool-cache-dir` to keep the scan from writing to a persistent tool cache.
- `--heavy-tactic-timeout SECONDS` sets the timeout of steps containing
  `metis_tac`, `METIS_TAC` or `BV_DECIDE_TAC` instead; `0` leaves them
  untimed. It applies only where steps are timed at all.
  A timed-out step retries once at half the timeout if the HOL theory stays
  unchanged during the first attempt. A successful retry lets the proof
  continue and appears in the theory's build log
  (`holbuild tactic timeout retry passed: ...`). A timeout that remains fails
  the build, even inside `TRY` or an `ORELSE` alternative.
- `--proof-scope root|all` (also `--proof-scope=root|all`) selects which
  theories receive proof instrumentation and the invocation's timeout. `root`
  is the default. `all` includes dependency theories in the selected build
  plan; unselected theories and packages are untouched. Existing root-package
  timeout overrides keep their usual scope.
  Use `--force=full --no-cache` for a full audit. Otherwise holbuild warns that
  up-to-date and cache-restored actions are not checked. Scope and timeout
  do not change action keys; existing timeout compatibility checks still apply
  when reusing outputs. `all` conflicts with `--skip-proof-steps`.
- `--trace-steps` executes and records proof-step traces for theories covered by
  the selected proof scope, including up-to-date theories. It skips checkpoint
  replay so their trace covers every proof step.
- `--repl-on-failure` starts a HOL REPL from the newest useful checkpoint after a
  theory failure. It serialises the build and is not supported with `--json`.
- `build --goal-differences` and `run-theory --goal-differences` keep the first
  failed input goal in full and give the later goals a separate 4096-byte
  section. Each later goal keeps its original number and shows its shared
  leading assumptions, remaining assumptions, and conclusion. A goal is
  shown in full when it has no shared prefix or when that is shorter.
  The log marks omissions due to the byte limit or printer deadline.
  This option requires proof steps and conflicts with `--skip-proof-steps`.
- `HOLBUILD_FAILED_GOALS_LIMIT` sets the byte limit for the default all-input-goals
  section of `instrumented-failure.log`; `HOLBUILD_GOAL_STATE_LIMIT` separately
  sets the top-goal preview limit in text and JSON diagnostics. Both default to
  `4096`. Set either environment variable to a nonnegative decimal integer to
  change its limit, or to `0` or `unlimited` to remove the configured limit.
  The logged top goal has a separate 1 MiB ceiling, and the all-goals section
  has a 4 MiB safety ceiling. Rendering has a shared five-second budget.
  If the top goal cannot finish within these bounds, its log reports why
  and the failure report still identifies the failing step.
  Invalid settings fail the build with an error. For example,
  `HOLBUILD_FAILED_GOALS_LIMIT=65536 holbuild build MyTheory` keeps a larger goal
  log while retaining bounded summaries. These settings are read at runtime,
  including after checkpoint restores; no rebuild of holbuild is needed. For
  remote execution, the log limit uses the worker's environment.
- `--skip-proof-steps` opts out of proof-step execution.
- `--skip-checkpoints` disables checkpoint `.save`/`.ok` creation.
- `--no-checkpoint-saves` resumes from saved checkpoints and failed prefixes
  as usual, locally and on remote workers, but saves, removes and publishes
  none: the project's checkpoint tree, the host's deps heap store and the
  shared heaps stay as they were, and neither checkpoint budget eviction nor
  automatic GC runs. It is for throwaway builds, such as experiments or
  scratch copies, that must not replace a project's resume state. A checkpoint that cannot be resumed
  is kept, and the theory runs again restoring none. With
  `--skip-checkpoints` nothing is restored either; it combines with
  `--check-only`, and excludes `--repl-on-failure`, whose REPL starts from the
  checkpoints a failure saves. No cache or action key depends on it.
- Checkpoints are restored in every theory included by `--proof-scope`
  (root-package theories by default). The build's requested targets (the
  default targets when none are given, or every root-package theory when
  there are none of those either) save them as they run: the
  `deps_loaded` checkpoint and theorem and declaration contexts, unless a
  local parallel build pipelines one (below) that it didn't name. Any other
  theory can save a checkpoint only when one of its proofs fails or times out:
  the failed proof's prefix, which the next build resumes from. A theory that
  passes is then not slowed by saving checkpoints nobody will resume from,
  though editing it later loads its ancestors again. `--all-checkpoints`,
  and `--repl-on-failure`, make every such theory save them as it runs, and
  keep it unpipelined (below). Checkpoint policy does not change theory
  outputs or cache keys. Remote action specs carry this policy to the
  workers.

A theory's `deps_loaded` checkpoint, its dependencies loaded into the
toolchain's base state, is also kept once per host in
`$HOLBUILD_CACHE/checkpoint-store/`, keyed by the dependencies' input keys
and their theories' `.dat` and generated `.sml` files, the theory's loads (by path relative to the project), the toolchain and the
holbuild runtime sources compiled into the heap (not those the theory's script
loads after it, so a release that changes only those keeps every stored heap).
The project's directory isn't part of the key, so every
worktree or copy of a project that uses the cache (not with `--no-cache`,
nor for a theory with `cache = false`) shares one heap per
dependency set: a theory with no valid `deps_loaded` hard-links the stored
one (a copy across file systems) and resumes from it, and one it saves is
linked into the store. A stored heap whose parent isn't the build's base
state is ignored, and one HOL can't resume from is discarded and replaced by
the build's fresh heap. The heap is saved without the project's directories,
which HOL puts on `Meta.loadPath` when it starts, so a tree resuming from it
searches only its own. Each build removes stored heaps no tree links any
more (its checkpoint budget evicted them, or the tree was deleted) that no
build used for a day, and `holbuild gc` removes every store directory no
build used within the retention window, except a heap a tree still links. A heap keeps HOL's record of the directories
its files were loaded from, so in a theory resumed from another tree's heap
`Meta.fileDirMap()` names that tree's directories, as it names the old
ones after a project is moved. Loading is unaffected, but TacticToe
recording reads that map: its workers search those directories first
(`tttUnfold`'s includes) and it finds ancestor scripts there
(`tttManifest.find_script`). Run a local TacticToe recording in a tree
whose `deps_loaded` heaps weren't restored from the store (build it with
`--no-cache` from a clean checkout, say).

For source-executed theory builds, holbuild writes a live child log at
`.holbuild/logs/current/<package>/<logical>/build.log`. You can inspect it during
a long build with `tail -f`; after the child exits, the same path is kept as the
latest log.
In text mode, an instrumented build failure leaves its diagnostics in
`instrumented-failure.log` in the same directory. A later successful source execution removes
that failure log, including when execution resumes from a checkpoint.
Up-to-date and cache-restored targets do not produce a new log; use
`--force --no-cache` to regenerate one.

Compatibility aliases:

- `--skip-goalfrag` warns and behaves like `--skip-proof-steps`.
- `--goalfrag-trace` warns and behaves like `--trace-steps`.

Removed legacy interfaces:

- `goalfrag-plan`
- `--goalfrag`
- `--goalfrag-plan`
- `--new-ir`
- `--no-stat-cache`

### Pipelined builds

A theory's children need its declarations, not its proofs. So in a local
build with `-j` greater than 1, a cold theory builds *pipelined* when a child
of it could start on its outline (one whose other parents are built or being
built) and a job slot would still be free once every ready theory at least as
deep has one. Workers take the deepest work first: the longest chain of
dependents below a theory. On equal depth, ready theories go first, then
queued attempts, then attempts that can start early (below); within each,
the theory with more descendants goes first.
A pipelined theory:

1. Its HOL process runs the script with each `Theorem ... Proof ... QED` proof
   deferred, and exports the theory. That export is the theory's *outline*.
2. The theory's cold children start at once, loading the outline in place of
   the finished theory. A child can even start before the outline is out,
   while a slot is idle: it loads its other ancestors and the parent's
   predicted ones meanwhile, then the parent's outline (or outputs) once they
   come, checking that they load exactly what was predicted: the same files
   as a plain build, with the parent's signature after its dependencies. At most `-j` / 3 (up to 6) children wait like
   this at once; one whose parent's build stops, or whose prediction was
   wrong, is abandoned and builds later without starting early. With
   `--cooperate-dir`, children don't start early: one waiting would hold a
   memory reservation its parent's build may need.
3. Meanwhile the deferred proofs run on up to 4 threads (at most `-j`;
   `HOLBUILD_PROOF_THREADS` overrides), each in the context its goal was
   stated in. The theory's data is then written with their dependencies and
   oracles.

Once the theory has built, a *gate* checks that its outline matches the
real export: the same digest, theorem numbering, and save and tag indices.
A child built on the outline is committed only after every outline it loaded
has passed its gate. A committed theory's outputs are those of a plain build
on its real parents, and they go to the local and remote caches as a plain
build's do. One difference: a proof that runs after the export can record
other dependencies than it would in place (metis's search depends on a
global variable counter), so a theory's data can differ from a plain build's
in the dependencies of its theorems, though not in what its digest covers.
Any failure costs only time. A deferred proof that fails (a tactic step
timeout included), leaves an extra hypothesis, changes the theory, or writes theory data makes the
theory build again with its proofs in place. So does one that runs past 600 s
(`HOLBUILD_DEFERRED_PROOF_TIMEOUT` sets the bound in seconds): run after the
script, a proof can read state that later top-level code changed in place
(an EVAL compset's entries, say) and never end. A fleet worker also retries
once with proofs in place when a pipelined build on final dependencies
fails with `memory-cause=poly-out-of-store`. "Changes the theory" means a
theory change HOL reports (a new constant, type or saved theorem) or a write
to theory data of a type holbuild knows. A proof that changes some other ML
state that a later declaration reads isn't caught, since the declaration
already ran with the state as it was: a tactic that writes a `ref`, directly or
through a helper, still runs deferred (Poly has no write barrier, and a
helper's writes can't be seen), and the theory is built as if that were fine.
A script that relies on this must build with `HOLBUILD_PIPELINE=off`, or not
use the pattern. Likewise, until the script ends a deferred theorem's ML value
is the stub, so top-level code that reads `Thm.tag` of its own theorem and
branches without failing (prints, or saves a theorem conditionally, rather than
raising) sees the `holbuild_deferred_<k>` oracle and marker dependency in the
tag, and what it outputs goes to the caches under the ordinary key. A failed
gate drops everything that loaded the outline. Either way the theory's input key is remembered
in `.holbuild/plan/outline-skip`, and that input is never pipelined again.

Proofs that use `cheat` or `suspend`, theorems the script `Resume`s, and
`Resume` blocks whose header names `smlname` (the stub would give the name a
theorem with the subgoal's assumptions as hypotheses) run in place; a label
that only contains the word `smlname` is run in place too, and so is a
`Resume` block that uses a top-level helper whose body mentions `suspend` or
`cheat`.

One exception: when HOL's markerLib drops finalised suspensions from a
theory's export (it defines `susp_uptodate`), a theorem that the script's
`Resume X[label]` blocks resume and its `Finalise X` saves is deferred with
those blocks as one proof. The outline suspends a placeholder goal per label,
so the script's `Resume` and `Finalise` run on placeholders and save the
theorem where a plain build does; after the export the theorem's proof and
each block run in order and are put together as `Finalise` does. As in place,
a block whose label the theorem's proof (or an earlier block) never
suspended, because its `suspend` ran on no goal, doesn't run; a theorem whose
proof suspends no goal at all builds plain, since a plain build saves it at
its statement, with its attributes. A group with a block inside
`local ... in ... end` runs in place. The group also runs in place if one
of its blocks uses `cheat` or `smlname`, a
`Resume X` names no label or comes after the `Finalise`, or the source from
the theorem to its `Finalise` calls markerLib's `lookup_suspension`, `lookup_resumption`,
`resume`, `prim_resume`, `set_suspended_goal`, `prim_set_suspended_goal` or
`finalise_suspended_thm` (itself or through a top-level helper whose body
mentions them), names `X` anywhere but those headers (until the `Finalise`, `X`'s value
is the stub, whose hypotheses are the placeholders), or, outside the proofs of
groups, mentions `suspend` or a top-level helper that may suspend, or holds a
theorem the script resumes. As with `Thm.tag` above, code that reaches `X`'s
stub some other way (a lookup in a library or inside a structure) and branches
on its hypotheses without failing outputs what it saw. A theory is not pipelined if it saves checkpoints and is a
requested target or the build passes `--all-checkpoints`, if it declares
extra outputs, or under `--trace-steps`, `--repl-on-failure` or a tracing
kernel.

A theory that would cut off early (its own inputs unchanged and its
dependencies' outputs as at its last build) runs no HOL, so it isn't
pipelined: not once its dependencies have built, and not while the outlines it
would load export what those theories' outputs on disk do. If such a
dependency's gate then fails, the theory builds once that dependency has.

A pipelined theory saves no checkpoints, not even `deps_loaded`, so the first
rebuild after editing it reloads its ancestors. Remote-exec workers never
pipeline. `HOLBUILD_PIPELINE=off` turns pipelining off. Tools that read
theorems' dependency lists (holyhammer's exports, say) and need a plain
build's should rebuild with `HOLBUILD_PIPELINE=off holbuild build
--force=full --no-cache`: a pipelined theory's data has the same input key
as a plain build's, so it is reused from the local build and the caches.
`HOLBUILD_CACHE_TRACE=1` prints a `pipeline:` line for each step and a
summary of failures.

## Caches and cleanup

Important paths:

```text
.holbuild/src/<package>               # dependency source checkouts (shared links or private trees)
.holbuild/packages/<package>          # package build artefacts
.holbuild/plan/<fingerprint>          # plan records
.holbuild/resubmit/<fingerprint>-<identity>  # re-submit records
$HOLBUILD_CACHE/hol-toolchains/       # built HOL toolchains and analysers
$HOLBUILD_CACHE/git/checkouts/        # read-only dependency source checkouts
$HOLBUILD_CACHE/analysis/             # sources' dependency analyses
```

Restored theory data (`.dat`), signatures (`.sig`), and proof traces
(`.tr.gz`) are hard-linked to verified, read-only cache blobs when the
filesystem permits it. Set `HOLBUILD_NO_BLOB_HARDLINKS=1` to copy those
files on future restores. Use a fresh worktree and a separate cache for
builds outside your trust boundary. Existing hard links survive a cache
change or opt-out, and a process running as you can change a shared
inode's permissions.

Planning analyses each source for its dependencies (its `load`s, `use`s,
Holdep mentions and declared extra inputs and outputs) and keeps the result in
`.holbuild/obj` and in the cache's `analysis/` directory. An entry there is
named after the source's content, the analyser's version and the HOL sources
the analyser is built against, so another checkout of the same sources on the
machine reads it instead of analysing again, and a different HOL pin never
uses it.

An analyser failure reports its exit status or signal and stderr. On systems
with cgroup v2, it also reports available `memory.events` counters before and
after the attempt. These counters cover a shared group; they do not identify
the analyser as an OOM victim or establish why it was killed. SIGKILL or exit
status 137 retries at most twice, after 100 ms and 200 ms, with fresh temporary
files. Caller cancellation and other failures do not retry. Exit status 137 is compatible with a shell
reporting SIGKILL, but can also be an explicit program exit.

### Keeping a tool's files between builds

A tool run from theory scripts (a proof search with an index of the
ancestry's theorems, say) can keep files from one build to the next in a
tool cache. `holbuild build --tool-cache NAME` gives each theory's HOL
processes the environment variable `HOLBUILD_TOOL_CACHE_DIR`, naming a
directory the tool may read and write. NAME is letters, digits, `.`, `_` and
`-`. Locally the directory is `$HOLBUILD_CACHE/tool-cache/NAME`, shared by
every build that names it and never cleaned by holbuild. A theory built on a
remote worker (`--remote-exec`) gets a directory filled from the remote cache
and saved back to it after the build, keyed by the theory's built dependency
outputs and toolchain. Changes to the preload list or order keep the same entry
when those outputs match (see "Running one theory action as a remote worker").
The flag doesn't change a theory's cache key: a theory built or cached
without it is reused as is.

### Giving a tool a file it reads

`holbuild build --scratch-input FILE` gives each theory's HOL processes the
environment variable `HOLBUILD_SCRATCH_INPUT`, the path of FILE, a regular file:
locally FILE itself, on a remote worker a link to the worker's read-only cached
copy, fetched from the remote cache (see "Running one theory action as a remote
worker"). It is a
niche option for data a tool reads during a build that must not change what
the build produces, such as the index a proof search consults to suggest
tactics that the build then checks. No key covers it: not a theory's cache key nor any checkpoint's, so
outputs and checkpoints built with one FILE, or none, are reused with another.
A script whose outputs depend on what FILE holds builds wrongly cached
theories; declare such a file as an extra input instead.

The option may be given more than once, for files that change at different
rates: `HOLBUILD_SCRATCH_INPUT` then holds their paths in the order given,
separated by `:`, and no path may contain a `:`. Each file is hashed, uploaded
and staged on its own, so one that stays the same costs little while another
changes.

### The plan record

Planning a build discovers every source, analyses its dependencies and
computes every action key. After it plans, holbuild writes what it found to
a plan record in `.holbuild/plan/`, and the next build with the same
non-file inputs (holbuild version, working directory, HOL directory and
kernel, requested targets, `HOLBUILD_*` environment but the variables that
only run a build, manifests and `.holconfig.toml`, package roots) starts
from it, whatever its other options: it checks each recorded file and directory with `stat`,
hashes again only the files whose size, modification time, change time or
inode moved (and any recorded within a second of its last change), analyses
again the sources whose content changed, and recomputes the keys of those
nodes and everything that depends on them. When a changed source's
dependencies changed too (it mentions a module it didn't before, or no
longer does), it plans again over the recorded sources, analysing only
what it hasn't analysed before. A source or directory added, removed,
renamed or made readable sends the build back to full planning, except
inside HOL and the git dependencies holbuild
checked out at their pinned revision: there only the files planning read are
checked, so edits to their content are still caught, but a change made by
hand to such a checkout's directories (an added source or `holproject.toml`,
a file replaced by a symlink) goes unnoticed. So does a build whose targets leave out a root with
its own tactic timeout, and one during whose planning a `[[generate]]` step
ran, which may have rewritten a file planning had read. An unmarked build that
runs a generator during planning keeps no record. Ordinary `--watch` plans in full.
Marked watch can start from a plan record and refreshes the checkout facts each
iteration. The record keeps the inputs, outputs
and `.key` file of each generator that is up to date, and a build plans in
full when any of them changed. With theories that write
SML sources, the record keeps the plan made once they are up to date, with
the sources they wrote, and a later build uses it only while every such
theory is still up to date and its sources are unchanged; then it builds
without running those theories first or planning again. A build of other
targets with no record of its own starts from the newest record of the same
other inputs whose plan holds all its targets: after the same checks, it
plans again over that record's sources from the new targets and writes the
result as its own record. The four newest records are kept.

`--verbose` prints which way a build planned and why (`sliced from other
targets' plan` for a build that started from another targets' record), and the timing log has
a `plan.record` phase. `HOLBUILD_PLAN_RECORD=off` turns the record off;
`HOLBUILD_PLAN_RECORD=check` plans in full as well, and fails the build if
the two plans differ in any source, dependency edge, fact or key.

The global build cache stores selected semantic artefacts such as `Theory.sig`,
`Theory.sml`, `Theory.dat`, and tracing-kernel `Theory.tr.gz` files by action
key. Cache hits materialise validated artefacts into the local `.holbuild/`
tree. Standard cache entries do not require a trace blob.

Source, action and toolchain keys and cache blobs are SHA-256 digests, the
digest Bazel-style remote caches use for `/cas/`. holbuild 0.13.0 switched
them from SHA-1, so it reads none of the local cache entries, remote cache
entries or HOL toolchains that earlier releases wrote: its first build of a
project builds the toolchain and every theory again (or restores what other
0.13.0 builds have published), and is never served an old entry. `holbuild gc`
removes the old entries once they age out. Two uses of SHA-1 remain. A
theory's `.dat` names each parent by a SHA-1 (HOL's format): the hash in the
parent's `Theory.sml`, which holbuild's exporter takes over the parent's data
without its proof-dependent parts, so a proof-only edit of the parent keeps
it (see `DESIGN.md`, early cutoff); holbuild checks those names. Git
dependency mirrors under the cache's `git/remotes/` keep their SHA-1-of-URL
names, so existing mirrors stay in use.

Completed theory artifacts are reused only when their recorded proof timeout
satisfies the requested timeout. `--allow-cache-timeout-discrepancy` waives that
check for project-local artifacts and all build-cache sources, including remote
and HBX-imported entries. It does not change source-execution watchdogs or
checkpoint compatibility. When this waiver permits reuse, project metadata
retains the artifact's recorded timeout, so a later build without the flag
applies the strict check.

A build can also consult and publish to Bazel-style HTTP remote caches:

```sh
holbuild --remote-cache https://cache.example.org build MyTheory
HOLBUILD_REMOTE_CACHE_URL=https://cache.example.org holbuild build MyTheory
# or in project-local .holconfig.toml:
# [remote_cache]
# url = "https://cache.example.org"
```

To spread the cache across replicas, give a comma-separated list of base URLs
in `--remote-cache`, `HOLBUILD_REMOTE_CACHE_URL`, or `.holconfig.toml`'s `url`.
Whitespace can also separate URLs. Trailing slashes and duplicate nodes are
removed. Node identity also excludes authority userinfo (`user:password@`),
so inline credentials and curl-config credentials give the same ranking;
the HTTP request retains its full URL. Every client and worker must use the same normalized URL spellings
and node set; different public/private hostnames give different rankings.

For each `/ac/<digest>` or `/cas/<digest>` request, nodes rank by descending
SHA256 of `node identity + ":" + digest` (ascending identity breaks a tie).
`HOLBUILD_REMOTE_CACHE_PREFERRED_URLS`, a comma-separated list of ring nodes,
moves those nodes to the front, each group keeping that order: a client in
one data center can name the replicas there, so it writes to them and reads
from them first. Reads try the next node after a connection failure, timeout,
429 or 5xx, and end at the first 404: every node serves what the shared
backing store holds, so a miss costs one request, and only an entry another
node took moments ago (a node writes a new entry to the backing store shortly
after answering the PUT) is missed, which the build then makes again. Reads of
an entry that must exist go through the whole ring instead: a remote worker's
action inputs and spec, the outputs and logs a remote batch reported finished,
and the read-back after a write, which may have gone to a later node. After two
nodes answer 404, such a read asks the rest of the ring at once with HEAD (on
up to 16 helper threads per process) and then reads the body only from a node
that has the entry. Writes try the second node after a connection failure,
timeout, 429 or 5xx. A theory's `/ac` read also tries the next node when the
first one's entry was built under a weaker tactic-timeout contract than the
build asks for, and then goes through the whole ring looking for a stronger
one; the build's prefetch takes the same stronger one, never a weaker one it
could not restore. When publishing or confirming an
existing timed theory, workers also strengthen older compatible manifests on
reachable replicas, so a reader with a narrower cache view can restore the
result. A manifest is compatible when its outputs are the same, or differ only
in the `.dat` (two builds whose proofs took different paths record different
dependencies there). This repair preserves stronger contracts, does not create
missing replicas, and never changes manifests whose other outputs differ. Secondary repair
failures warn without failing successful primary publication; timeout checks
still apply on every restore. A write whose nodes all failed without an HTTP response (an unresolvable
name, no connection, a timeout) goes on down the ranking until a node answers,
so one more healthy node takes it. A single-node list keeps the ordinary single-cache behavior. A successful
backup keeps the ring available; the circuit breaker below counts the final
outcome of a request. If no node hits, a 404 from any node gives a miss, even if
others failed transiently; this allows a new action to build and publish on a
healthy node. Transient failures from every node remain unavailable. Reads of an
entry that must exist (above, and the coordinator checking that a finished
parent is still cached) are the exception: a 404 beside a transient failure is
unavailable, since the failed node may hold the entry. Replicas should share a
backing store, so that any node can serve an entry another node wrote once it
is uploaded.

Remote cache misses or errors fall back to the local cache/source build path.
A request waits at most 5 s for its connection. After three requests in a row
get no response at all (no connection, or a timeout), holbuild warns and
skips remote requests for 60 seconds. After that cooldown, one request probes
the cache while other requests are skipped. A failed probe starts another
60-second cooldown, bounding the cost of an unreachable cache. Any HTTP
response, including an error status, resets the failure count and reopens the
cache; holbuild reports when the cache is available again. In the status line
and `--json`'s `build_finished` event, `from_cache` counts every theory restored
from a cache, and `from_remote` the ones among them whose entries this run
copied from the remote cache.
While a build runs, `--prefetch-concurrency` background threads (by default 50
or twice `-j`, whichever is larger) also copy the remote entries of the plan's
out-of-date theories into the local cache in build order, so a theory's restore
usually finds its entry already local. This prefetch is best-effort and silent;
whatever it misses is fetched when the theory is reached, as before.
`HOLBUILD_CACHE_TRACE=1` shows the prefetch thread count as
`remote cache prefetch threads: <n>` and each prefetched entry as
`remote cache prefetched: <key>`.
A missing HOL toolchain is restored from the same remote cache when its HOL
commit, build arguments other than `-j`, installation path (with symlinks
resolved, as HOL's build records it), platform, C library, Poly/ML runtime
(release and architecture variant, as `poly -v` reports them) and resolved
`poly` executable path match. The source-analysis helper is not archived; holbuild
rebuilds it against the restored toolchain. After a remote miss, a successful
local toolchain build is published automatically unless another builder
published it meanwhile; an archive that is missing its blob or fails to extract
or validate is replaced by the local build (a failed download is not). Local and remote hits are not re-uploaded, and publication
failure is only a warning.

The remote endpoint stores content blobs under `/cas/<sha256>` and holbuild
cache metadata under `/ac/<sha256>`; a blob's CAS digest is the same one
holbuild uses locally. CAS transfers use zstd compression when
supported by the server; action metadata stays small and is sent uncompressed.
Blobs fetched by digest alone (a remote worker's spec, sources and checkpoint
chain) and blobs listed at 64 MiB or larger are downloaded still zstd-encoded.
When the frames each give their content size, as in bazel-remote's zstd storage,
libzstd (`libzstd.so.1` or Homebrew's library on macOS) decodes them on 4 threads.
Other framing, smaller listed blobs and systems without libzstd use curl's
decoder. Uploads use single-threaded libzstd level 1, with automatic fallback to
`zstd -1 -T1` and then to an uncompressed upload.

When a worker finds a matching remote result and a GET confirms an output
blob, the worker skips re-uploading that blob. The backing store's expiry
still runs from the last write. A subsequent worker that finds an output blob
missing uploads it again.
This is a live accelerator, not remote execution and not an immutable release
registry. Remote cache contents are trusted build inputs: cache hits can load
Poly/ML objects, and restored toolchains execute cached binaries. Use an
authenticated HTTPS endpoint with trusted writers. Content hashes detect
corruption but do not authenticate the cache publisher.

A checkout is trusted too, its `.holbuild` directory included. Plan records,
dependency metadata (the `.key` files that decide up-to-date checks and early
cutoff), installed objects, checkpoints and re-submit records are read without
being authenticated, and a build publishes to the local and remote caches
under keys derived from them. Theory scripts and the ML they load also run
unconfined, as the calling user locally and as the worker's user on remote
workers. So whoever can write a checkout can get outputs of their choosing
published under a genuine key; holbuild doesn't guard against that. Build
checkouts you don't trust only against caches and remote workers that trusted
builds don't restore from, and confine them at the operating-system level.

holbuild talks to the remote cache through libcurl (7.68 or later, with an
asynchronous DNS resolver), loaded at run time: `libcurl.so.4` on Linux, the
system `/usr/lib/libcurl.4.dylib` on macOS. If it can't be loaded or lacks
those, holbuild says why once and runs the `curl` command for each request
instead, as it did before it used libcurl. As with the curl command,
`CURL_CA_BUNDLE`, `SSL_CERT_FILE` and `SSL_CERT_DIR` select the CA certificates
that HTTPS connections trust. With libcurl 7.87 or later, holbuild drops
libcurl's built-in default CA directory (not one `SSL_CERT_DIR` names), so that
libcurl parses the CA bundle once per process instead of on every new
connection; if a server's certificate then fails to verify, holbuild goes
back to libcurl's default for the rest of the run and retries the request.

For private caches, put credentials in local/CI configuration, not in
the project manifest. CLI `--remote-cache` overrides `HOLBUILD_REMOTE_CACHE_URL`,
which overrides `.holconfig.toml`'s `[remote_cache].url`. `bazel-remote`
supports HTTP Basic Auth; the safest holbuild path is a credentials file in
curl's config syntax:

```sh
cat > "$RUNNER_TEMP/holbuild-remote-cache.curl" <<'EOF'
user = "build-user:secret-password"
EOF
chmod 600 "$RUNNER_TEMP/holbuild-remote-cache.curl"
HOLBUILD_REMOTE_CACHE_CURL_CONFIG="$RUNNER_TEMP/holbuild-remote-cache.curl" \
  holbuild --remote-cache https://cache.example.org build MyTheory
```

`HOLBUILD_REMOTE_CACHE_CURL_CONFIG` overrides `.holconfig.toml`'s
`[remote_cache].curl_config`. Through libcurl, holbuild reads only the `user`
option from this file (`user = "name:password"`, `user name:password` or
`--user name:password`; `#` starts a comment line). A file with any other
option (`proxy`, `cacert`, `netrc`, ...) makes holbuild say so once and use the
`curl` command, which reads the whole file.

The URL form `https://user:password@cache.example.org` also works, but can
expose credentials via process listings or shell history; prefer the config
file form for CI and shared machines. holbuild redacts URL userinfo in its own
remote-cache diagnostics, but it cannot hide secrets from the operating system if
they are passed as command-line arguments.

Portable build-output archives (`.hbx`) use the same cache representation:

```sh
holbuild build MyTheory
holbuild export -o my-build.hbx --metadata-out my-build.hbx.json MyTheory
holbuild --cache-dir /path/to/other/cache import my-build.hbx
```

`export` writes the cached theory outputs for the selected targets and their
dependencies. The archive (`holbuild-cache/`, format `holbuild-hbx-v2`) holds
deduplicated blobs and action manifests, with views for the root package under
`project/` and dependencies under `deps/<package>/`. Pass `--build` to build
the targets first. `--closure` is accepted for compatibility.
`--metadata-out` writes a JSON sidecar with the archive's digest, size, targets
and package metadata.

`import` hydrates the global cache. Before unpacking, it checks that every
archive member is a regular file or directory with a relative path and no
`..` component. It names any member it rejects. A later `holbuild build MyTheory`
restores the outputs through the normal cache path, including offline when
the required outputs and dependencies are available. Import archives only from
trusted publishers because Poly/ML can load the cached outputs.

### Exporting theory actions for remote execution

`action-spec` plans targets as `build` would, without building, and exports
each theory the remote cache can't yet satisfy as an ActionSpec: a text blob
with everything another machine needs to build that one theory from the remote
cache alone. A theory counts as satisfied only if its remote entry would
restore for this build: a usable manifest whose timeout contract is at least
as strict as the one requested, and every blob it names still in the cache
(`HEAD /cas/<sha256>` answering anything but 404), since a cache may expire
an entry's blobs before the entry. The command takes `build`'s cache and proof
options (`--tactic-timeout`, `--skip-proof-steps`, ...) and needs a remote
cache:

```sh
holbuild --remote-cache https://cache.example.org action-spec --upload MyTheory
```

Each spec is written to `.holbuild/action-specs/<sha256>`, named by its
SHA-256. With `--upload`, the specs and every source file they name are also
uploaded to the remote cache's `/cas/`. `build --remote-exec` writes and uploads
the same specs, then removes its local copies, since workers fetch them from
the remote cache. The command prints the batch, the
uncached theories with the uncached theories each waits for:

```text
holbuild-action-batch-v1
action <input_key> <ac-key> <spec-sha256> <package>:<logical>
edge <input_key> <parent input_key>
```

A theory is ready to build once all its `edge` parents' results are in the
remote cache, that is once `/ac/<ac-key>` exists for each;
`ac-key = sha256("holbuild-remote-ac-v1\n" ^ input_key ^ "\n")` is where
holbuild stores a theory's entry. An edge names the nearest uncached theories
a theory depends on, looking through libraries and cached theories.

`action-spec` refuses a closure containing a theory that can't run remotely,
and says which and why: one with `cache = false` or `always_reexecute`,
one whose script or extra input lies outside its package root, one that loads a HOL theory or library by path, one with a path
containing whitespace, and any theory with `--trknl`. Such a closure builds
locally.

An ActionSpec names no path on the exporting machine:

```text
holbuild-action-spec-v1
holbuild-version=<version>
holbuild-runtime=<sha256 of the holbuild sources a theory child loads>
toolchain git=<url> rev=<rev> kernel=<variant>
input-key=<input_key>
action-text-sha256=<sha256 of the action text below>
deps-key=<dependency context key>
target <package>:<logical>
source <package> <relpath> <sha256> <size>
file input <relpath> <sha256> <size>
file library <relpath> <sha256> <size>
dep theory <package>:<logical> <stem> <input_key>
lib <package>:<logical> <stem> <suffix> <load>...
order <package>:<logical> <tier> <package-or-.> <dir-or-.>
load theory|library|object <name-or-stem>
deps-bundle <sha256>              (in place of the file library through load lines, when they reach 16 KiB)
output sig|sml|dat <relpath>
output extra <declaration>
option proof-steps=<bool>
option tactic-timeout=<seconds|none>
option heavy-tactic-timeout=<seconds|none>  (only when it differs from twice the tactic timeout)
option new-ir=<bool>
option theorem-checkpoints=false   (only for a theory that saves none)
option checkpoint-target=true      (only for a theory that saves checkpoints as it runs)
option skip-checkpoints=true      (when checkpoint reuse is disabled)
option promote-preload=true       (only for a theory of `check`'s prebuild)
option check-only=true            (only for a target of `build --check-only`)
option no-checkpoint-saves=true   (only under `build --no-checkpoint-saves`)
option force=true                 (only for a forced theory)
option trace-steps=true            (only for a traced theory)
option pipeline=true               (only for a theory that may build pipelined)
action-text
<the action text, verbatim to the end of the blob>
```

- The action text is the one whose SHA-256 is `input-key`, so a reader can
  check the spec against the key it claims. It names the source's SHA-256 and
  the keys of the direct dependencies.
- `source` is the theory's script, by its path in its package. `file input`
  lines are its extra inputs, relative to the package root. `file library`
  lines are the sources of the project libraries it loads, and `lib` lines are
  those libraries' `.uo`/`.ui` manifests, with their loads in order.
- Every other path (`file library`, a `dep theory` or `lib` object stem, a
  `load object`, an `output`) is relative to the action root, the directory
  that holds the `.holbuild/` tree. In a `lib` line, a load containing `/` is
  such a path; any other load is a HOL name. Library sources are placed under
  `.holbuild/action-src/<package>/`.
- `dep theory` lines list every theory the target depends on, directly or not,
  with the object stem its outputs restore to.
- `order` lines give each `dep theory` and `lib` target's load-order key (see
  "Artifacts and local materialization" in DESIGN.md); a worker sorts the `.uo`
  manifests it writes for restored theories by them. `.` stands for an empty
  package or directory. `load` lines and a `lib` line's loads are already in
  that order.
- `deps-bundle` names a CAS blob holding the `file library`, `dep theory`,
  `lib`, `order` and `load` lines, which stay the same from one edit of the
  theory to the next. The spec reads as if those lines stood in its place. The
  client writes the blob to `.holbuild/action-deps/<sha256>` and uploads it
  once like a source. A worker that can't fetch it reports the blob missing,
  and the client uploads it again and resubmits.
- `deps-key` identifies the target's dependency context with the toolchain's
  semantic identity, for naming a saved dependency heap.
- The `option` lines are how the theory is run, which the action key leaves
  out; the entry built under them carries the timeout contract the exporting
  build will ask for. Optional `force`, `trace-steps` and `skip-checkpoints`
  default to false. `force` or `trace-steps` disables whole-action cache reuse
  and early cutoff on the worker; `trace-steps` also enables proof-step tracing
  and requires `proof-steps=true`. `skip-checkpoints` disables checkpoint reuse
  and saving, including shared heaps. `pipeline` defaults to false; with it, a
  worker whose claim asks it to (`exec-action --pipeline`) builds the theory
  pipelined, unless the spec shows the theory can't be (extra outputs, proof
  steps without the proof IR, a forced or traced run) or its HOL lacks the
  context-taking tactics; otherwise it builds plain.
- `check-only` defaults to false; with it, the worker runs the theory for its
  verdict alone: it exports nothing, and publishes no entry, early-cutoff pair,
  deps heap, context checkpoint or tool cache. A failed proof still publishes
  its failed prefix. An entry or early-cutoff pair already in the cache that
  restores and fits the parent outputs passes it without HOL, and it never
  loads ahead of its parents. Unless it is forced, or a dependency's `.sml`
  carries no `.dat` hash, its dependencies are installed only when it would
  start from a fresh preload rather than a checkpoint, or passes on a cached
  entry or early-cutoff pair: a heap that loaded them spares the install.
- `no-checkpoint-saves` defaults to false; with it, the worker restores
  shared checkpoints as usual, but its run saves none, and it publishes no
  deps heap, checkpoint, failed prefix or checkpoint index.

### Exporting script runs for remote execution

A *run* is an SML script run in the context of a built theory: HOL started
from the toolchain, the theory's ancestry restorable, libraries loaded, and
the script's declared output files kept. Its result is keyed by what it
reads, so the same run is done once. `run-action --export-only` writes and
uploads the run spec of each target, which a worker runs with `exec-action`
(below); `run-action --remote-exec` also submits them and fetches their
outputs (see "Running scripts on remote workers").

```sh
holbuild --remote-cache https://cache.example.org run-action --export-only \
  --script run.sml [--support F]... [--load L]... [--input SHA256|RUN_KEY:OUTPUT]... --output N... \
  [--option timeout=SECONDS] TARGET...
```

A TARGET is a project theory (a logical name as `build` takes it, or
`<package>:<logical>`), a theory of the HOL toolchain (`hol:bool` or
`hol:boolTheory`), or `hol:*` for every theory in the toolchain's `sigobj`.
`--closure` adds, after the targets, every theory a project target depends
on. The worker restores a project context, the theories it depends on and
those the `--load` libraries need from the remote cache, so each must be
there or in the local cache for its current inputs, from where it is
published to the remote cache first. A target with one in neither is
refused with `build it first`, the others are still exported, and the
command exits 1. A fetched run's directory holds `KEY`, `CONTEXT` and `LOG`, so
those aren't output names. `--support` files must lie under the
script's directory and are named by their given path relative to it, without
resolving symbolic links. `--load` names a library: one
in the toolchain's `sigobj`, or a source the project plans (including the
implicit `hol` package's libraries). The command takes `build`'s cache
options, reuses timed and untimed contexts without checking proof-step
timing, and prints one line per exported target:

```text
<context> <run_key> <spec-sha256>
```

The spec is written to `.holbuild/run-specs/<spec-sha256>` and uploaded to
`/cas/` with every file it names. `run-action --remote-exec` writes and uploads
the same specs, then removes its local copies. The run key is the SHA-256 of the run text:

```text
holbuild-run-v1
toolchain=<semantic toolchain key>
toolchain-exact=<SHA256>                 (only with --toolchain-exact)
context=<package>:<logical>@<input_key>   (or context=HOL:<logical>)
context-input-layout=package-v1          (only contexts declaring extra inputs)
script=<sha256>
support=<relpath>@<sha256>                  (sorted)
run-input=<sha256 or run_key:output>        (one per --input, in order)
load=<package>:<logical>@<input_key>        (a project library; in order)
load=<name>                                 (a toolchain or hol package library)
output=<name>                               (sorted)
```

The toolchain key fixes HOL's own theories and libraries, so they carry no
key of their own. Options such as the timeout stay out of the key: a longer
timeout doesn't make a new run. The input-layout marker distinguishes runs
with staged declared inputs from earlier runs that could not read those files.
Input-free and HOL context run keys are unchanged when no exact digest is given.
A run's result is stored, like a theory's,
under `ac-key = sha256("holbuild-remote-ac-v1\n" ^ run_key ^ "\n")`.

A run spec names no path on the exporting machine:

```text
holbuild-run-spec-v1
holbuild-version=<version>
holbuild-runtime=<sha256 of the holbuild sources a theory child loads>
toolchain git=<url> rev=<rev> kernel=<variant>
run-key=<run_key>
context <package>:<logical> <stem> <input_key>   (or context HOL:<logical>)
file library <relpath> <sha256> <size>
dep theory <package>:<logical> <stem> <input_key>
lib <package>:<logical> <stem> <suffix> <load>...
order <package>:<logical> <tier> <package-or-.> <dir-or-.>
load theory|library|object <name-or-stem>
file context-script <relpath> <sha256> <size>
file input <relpath> <sha256> <size>
script <sha256> <size>
file support <relpath> <sha256> <size>
run-load <package>:<logical>|HOLLIB:<name>
output <name>
option timeout=<seconds>                         (only when given)
run-text
<the run text, verbatim to the end of the blob>
```

- For a project context, the `toolchain`, `file library`, `dep theory`, `lib`
  and `load` lines are the context theory's ActionSpec lines, followed by the
  `file library`, `lib` and `dep theory` lines of what the `--load` libraries
  need beyond them. A HOL context has only the latter.
- `context` names the theory to restore, as a `dep theory` line does, and
  an `order` line gives its load-order key.
- `file context-script` lines are the scripts of the context theory and of
  every theory it depends on, under `.holbuild/action-src/<package>/`, for
  scripts that read their ancestry's sources. For a project context the
  first is the context theory's own.
- `file input` lines carry the context theory's declared runtime files
  (`holbuild_extra_deps` and manifest `extra_inputs`) under that same
  package-relative source tree. A script replaying the context can run from
  the directory of `HOLBUILD_RUN_SOURCE` so source-relative reads resolve.
  Ancestors are restored as objects; their runtime inputs are not inherited.
  Undeclared files are not copied, and inputs outside the package are refused.
  These contents already contribute to the context input key and run key.
- `run-load` lines are the libraries to load, in order: a project library by
  its `lib` line's name, a toolchain library as `HOLLIB:<name>`.
- `output` lines are the file names the script must write.

### Running one theory action as a remote worker

`exec-action` builds the ActionSpec stored in the remote cache under
`SPEC-SHA256`, with nothing but the remote cache as input, publishes the
result there, and exits:

```sh
HOLBUILD_CACHE=/var/cache/holbuild holbuild --remote-cache https://cache.example.org \
  --max-heap 32000 --cooperate-dir /var/lib/holbuild/memory \
  exec-action SPEC-SHA256 --result result.txt --cache-limit-gb 200 [--share-heaps | --share-deps-heap]
```

`--spec-file FILE` gives it a copy of the spec, from a worker that already
fetched it: it refuses one that doesn't hash to `SPEC-SHA256` (`spec-rejected`)
and doesn't fetch the spec again. `--blob-file FILE`, repeatable, puts FILE
in the local cache under its SHA-256 before the action looks for its inputs,
as a worker does with the files a claim carried inline. With `--inline-log`,
the result of a `proof`, `tactic-timeout`, `script` or `timeout` failure whose
log is at most 64 KiB also carries the log (`log-inline`, below).

It runs in `<cache root>/action`, which it locks. The dependencies it
restores there stay for the next action, which keeps those it names again and
removes the rest; HOL may read them but writes only the action's stage, logs,
tool cache and load-ahead markers, which are emptied before and after each
action. Without its records (`<cache root>/action-resident`), as after a
worker stopped part way, or a release that keeps no records ran there, and
before every script run, the action root is emptied first. Dependency heaps and checkpoints in `<cache root>/checkpoints`
are private to each action and are emptied before and after it. Unmarked
actions save heaps or checkpoints for reuse across actions with `--share-heaps`
or, for heaps alone, `--share-deps-heap` (below). Marked actions can retain
probe points and contexts on the worker without either flag. Marked check-only
actions can also retain a verified dependency preload there. Proof steps and
timeouts follow the spec in all cases. A saved heap records the absolute paths it was
built at, so every worker should use the same cache root. One `exec-action`
runs per cache root at a time; a second waits for the first. The cache root
is the worker's own: other holbuild commands shouldn't share it, since the
cache cap below sweeps it.

In order, it checks the spec (its holbuild version and runtime must equal the
worker's, and its action text must hash to its input key and agree with its
source and direct dependencies), ensures the HOL toolchain (restoring the
remote toolchain archive, or building one, and when another worker's archive
was published first, switching to that archive), fetches the sources by
SHA-256 (keeping them in the cache root's blob store, so it fetches each
once), restores every dependency through the normal cache restore and its
checks, and reports `cached` if the theory's own entry already restores, or
if an earlier build of the same action text on byte-identical dependency
outputs left one, which it then publishes under the action's input key (early
cutoff, DESIGN.md). Forced and traced actions bypass both reuse checks.
Otherwise it builds the theory as a local build would,
with the spec's proof options, publishes it to the remote cache (a local
build would publish it at once; the worker waits for the checks below), and
checks that the remote cache then holds an entry for it whose outputs equal
the build's. An entry there with other outputs is replaced only when it records parents other than the restored
ones, each restored from an entry with the remote cache's outputs, since no
build against them can use it. The worker's local copy of an entry goes out
of date when the remote cache's entry changes. So before it checks for the
theory's own entry, the worker replaces its copies that differ from the
remote cache's entries with those: the copies of the theories the build
loads directly or through project libraries, and, when a restored
dependency doesn't match its parents, all of them. It does the same for the
theory's own entry when that doesn't match the restored parents. A theory
still built against local copies of its parents that differ from the remote
cache's (an entry replaced during the build) is not published but fails as a
`publish` failure, and the worker drops those copies for the action's retry.
A missing dependency fails the action; the worker never builds one. When the
remote cache gives no answer, answers 429 or 5xx, or is in its 60-second
cooldown after requests got no response, whatever the worker was fetching or
publishing, the action fails as `unavailable` rather than reading that as a
miss or a conflict: the cache failed, not the action.

A theory exported with `--tool-cache NAME` (see "Keeping a tool's files
between builds" above) gets a tool cache. Before the theory script runs, the
worker fills `.holbuild/tool-cache/NAME` under the action root from the remote
cache's entry for the key, read with `Cache-Control: no-cache` (a cache in
front of the store, such as a host's, may serve an entry another host's
publish has replaced since)

```text
sha256("holbuild-tool-cache-v1\nname=" ^ NAME ^ "\ndeps_key=" ^ <deps_key> ^ "\ntoolchain=" ^ <toolchain key>)
```

and gives the theory's HOL processes that directory as
`HOLBUILD_TOOL_CACHE_DIR`. The `<deps_key>` is the built dependency outputs
digest. The choice and order of preloads do not enter that digest.

```text
deps_output_key = sha256(lines("holbuild-remote-deps-output-v1", theory files, libraries, library manifests))
```

Here `lines` joins the records with newlines and ends with a newline.
The output records are `theory-file <path> <digest>` for each dependency's
`.dat` and then each dependency's `.sig`, `.sml`, `.ui` and `.uo`, followed
by `library <path> <sha256>` and `lib <target> <stem> <suffix> <loads...>`
records from the spec. Theory paths are relative to the action root. A
`.dat` uses the digest from its generated theory source, or its SHA-1 if
that digest is unavailable. The other files use SHA-256, with the action
root prefix stripped from lines in `.ui` and `.uo` files before hashing.
An edit that leaves these records unchanged keeps the same entry. If the
worker cannot compute early cutoff, it uses the input-based `deps-key`
from the spec.

The worker keeps the entry's files in its host store
(`<cache root>/checkpoint-store`), so it fetches each from the remote cache
once. If the remote cache has lost a file's blob, the worker restores the
files whose blobs are left and warns for each lost one. After HOL exits, built or failed, the
worker publishes the directory again if its files changed or the entry lost a
blob, uploading every file, which renews each blob the entry names in a store
that expires them (a later restore heals an entry whose blob expired first).
Files must be regular, with names of letters, digits, `.`, `_` and `-`; the
files HOL wrote or changed may be at most 16, 256 MiB in all. Right before
replacing the entry, the worker reads it again with `Cache-Control: no-cache`
and keeps the files other theories published to it since the restore, unless
this action wrote a file of the same name or removed it; so theories built at
the same time each add their files rather than drop the others'. The entry
keeps at most 16 files: the ones HOL wrote, then the ones it kept as restored,
in name order while they fit in 256 MiB, then the others' files. An entry that
can't be restored otherwise, or a directory that breaks these limits, only
warns: the action goes on without the tool cache. A tool should write each
file whole (to a temporary name, then renamed) and treat the directory as a
cache it may find empty or holding another theory's files.

A theory exported with `--scratch-input FILE` (see "Giving a tool a file it
reads") names FILE by its SHA-256 in the spec's `option scratch-input` line,
one line per FILE in the order given, and the client uploads each FILE with the
spec's sources. Before HOL starts, the worker fetches each one its local
cache lacks into that cache, links the read-only blob to
`.holbuild/scratch/<sha256>` under the action root, and gives the theory's HOL
processes those paths as `HOLBUILD_SCRATCH_INPUT`. Across file systems the
link is symbolic. A missing blob fails the action like a missing source.

With `--ahead-parent INPUT_KEY:SPEC-SHA256`, given once per dependency that
another worker is still building from that spec (a late parent), the worker
loads ahead of those parents rather than waiting to be claimed after them. It
restores the other dependencies and starts HOL at once. In each late parent's
place, HOL loads a stand-in manifest that names what the parent's manifest
will name, predicted from its spec, then waits. The worker polls the remote
cache every 2 seconds. It restores each parent's entry outside the directories
HOL may write, checks it against the parents it records, and moves it into
place. HOL then checks the stand-in: loading the parent's real manifest from
where HOL stood must load exactly the files the stand-in loaded. Once every
parent has arrived, the worker takes a plain run's reuse checks: the theory's
own entry, an earlier build on the same dependency outputs, or with
`--share-heaps` a shared dependency heap. If one applies, it stops HOL and
runs as without the option. Otherwise the parents' real manifests replace
the stand-ins, so a parent the script loads itself is the real one, and HOL
goes on to build the theory; everything after is as in a plain run. A forced or traced action, or one
whose late parents are all in the remote cache by the time it starts, runs
as without the option. The action fails as `ahead-abandoned` (exit status 3)
when it can't go on as a plain run would:
* its own entry is in the remote cache already;
* a late parent's spec or source, which only the prediction reads, isn't in
  the remote cache;
* a stand-in doesn't match;
* a restored dependency was built on another build of a late parent;
* HOL stops early;
* the parents don't all arrive within `--ahead-wait-seconds` (default 14400, counted from the start of the run).
A retry without the option builds it. The result's `phase-ms` adds
`aheadwait`, the time HOL spent waiting: at each stand-in from its wait to
that parent's arrival, and at the end of the preload until every parent has
arrived and the script is written; and `aheadload`, the rest of the time
from HOL's start to then.

A run spec (`holbuild-run-spec-v1`, see "Exporting script runs for remote
execution") is checked the same way, its run text against its `run-key`,
and reported `cached`, without installing the toolchain or starting HOL, if
the remote cache holds the run's entry with every output. Otherwise the
worker fetches the context and ancestry scripts, library sources and the
script with its support files, restores the dependencies, and a project
context theory like one of them (a HOL context's objects and script come
with the toolchain), and runs, in the script's directory,

```sh
hol run --noconfig --holstate <toolchain>/bin/hol.state <prelude> <script>
```

where the prelude puts the action root's object directories on `loadPath`
and loads the `run-load` libraries in order (a project or `hol` package
library compiles from source as it loads). The script loads the context
theory itself, and is given:

| Variable | Value |
|---|---|
| `HOLBUILD_RUN_ROOT` | the action root, holding the restored context under `.holbuild/` |
| `HOLBUILD_RUN_CONTEXT` | `<package>:<logical>`, or `HOL:<logical>` |
| `HOLBUILD_RUN_CONTEXT_KEY` | the context theory's input key; for a HOL context, the semantic toolchain key |
| `HOLBUILD_RUN_SOURCE` | the context theory's script: under the root, or for a HOL context in the toolchain's source tree (empty if it has none) |
| `HOLBUILD_RUN_OUTPUT_DIR` | the directory to write each declared output in |
| `HOLBUILD_RUN_SCRATCH` | an empty directory of its own, removed with the root |

Its support files are beside it, under the names they were exported with.
If HOL exits 0 having written every declared output as a file, the worker
uploads the outputs to `/cas/` and puts the run's entry at its key:

```text
holbuild-cache-action-v4
input_key=<run_key>
kind=run
parent <input_key>              (a project context's; none for a HOL context)
blob output:<name> <sha256>     (one per output, sorted by name)
```

and checks that the remote cache then holds an entry with these outputs, as
for a theory. A script that fails, or leaves a declared output unwritten,
fails as `script`; one still running when its `option timeout` elapses is
killed with its process group and fails as `timeout`. Neither publishes
anything, and both are final: rerunning the same script on the same
context does the same.

It writes this record to `--result FILE`, or to stdout:

```text
holbuild-action-result-v1
spec=<sha256>
input-key=<input_key>
status=built|cached|failed
failure=proof|tactic-timeout|script|timeout|memory|input-missing|publish|toolchain|disk|spec-rejected|internal|unavailable
missing=theory <input_key> | blob <sha256>
missing-more=theory <input_key>,...
memory-cause=poly-out-of-store|kernel-oom|both
detail=<message>
peak-rss-mb=<n>
wall-ms=<n>
phase-ms=<phase>:<n>,...
log=<sha256> <size>
log-inline=<lowercase hex of the log>
```

`failure` appears on failure, and `missing` with `input-missing`: the first
input found missing, and in `missing-more` any others, since the worker tries
every dependency before it fails. A failure
with no `log` (a spec rejected before any HOL ran, say) gives its message in
`detail`, on one line of printable ASCII of at most 500 characters.
`log-inline`, only with `--inline-log`, is the log of a final `proof`,
`tactic-timeout`, `script` or `timeout` failure of at most 64 KiB, after its
upload, when the bytes read back still hash to `log`.
For a run, `input-key` is its run key and `built` means it ran.
`phase-ms` gives the wall time of each phase that ran, in order: `cap` (the
cache cap sweep), `spec`, `toolchain`, `hydrate` (sources, libraries and
dependencies; its steps follow it, and are part of it: `hydclaim` checking
that no two items of the spec write the same file, `hydsetup` starting the
action root's records and placing scratch inputs, `hydconflict` (light
hydrate) removing kept entries in the way of files it writes, `hydfiles` the
sources and libraries, `hyddeps` restoring the dependencies, which
includes `hydcheck` checking the dependencies already in the action root
(with loading the record of their cache manifests' stats), and on a light
hydrate `hydforget` dropping the stale ones' records and `hydlight`
recording the stale ones from the cache, `hydsave` saving the action root's
records, `hydstatsave` saving the stat record, `hydinst` removing and
installing the ones that fail the check, `hydstale` probing the remote cache
for stale dependency copies, `hydmisfit` checking the dependencies against
their parents; two of them are counts, not times: `hydstatn` the cache
manifests trusted on their recorded stat, `hydinstn` the dependencies the
check sent to `hydinst`), `cutoff` (whether an earlier build stands; its steps: `cutofflocal`
computing the dependency context key, `cutoffremote` the remote lookups, of
which `cutoffdone` (whether the action is already done) and `cutoffpair`
(the earlier build's entry, when there is a key to look up) run in parallel, so they overlap rather than add
up to it, and `cutoffreuse` taking the earlier build), `analyse`
(the script's proof steps and checkpoints; when the spec takes both, the scan
starts with the `cutoff` lookups and `analyse` is the wait for it after them
plus the checkpoint plan built from it, while `analyserun` is the scan's own
time), `restore` (shared
checkpoints), `toolrestore` (the tool cache), `scratch` (staging the
`--scratch-input` files, followed by the count `scratchcopyn` of those fetched,
0 when the worker's cache held each), `hol`, `publish` (shared
checkpoints), `toolpublish` (the tool cache), `check` (the publication
checks) and `log`; stderr ends with the same times and `wall`.
`fallback:1` counts a pipelined build retried with proofs in place.
`fallbackmemory:1` identifies such a retry after Poly/ML ran out of heap.
Both counts appear even if the retry fails.
The result also includes numbers from the worker's last tool-cache restore.
`toolcachekey` is the first 12 hex
digits of the tool-cache key as a decimal number. `toolcachefallback` is
1 for the spec's dependency key and 0 for the built dependency outputs digest.
`toolcachefiles` counts the files actually restored, including 0 on an empty
restore. When cutoff computed a context, `toolcachecontextkey` reports the
key the worker would get with the shared heap's dependency context, which
includes effective preloads. It uses the same encoding as `toolcachekey`.
The result also reports what the shared deps heap's key hashes, in the same
encoding: `heapdepskey` the dependency key it hashed, `heapdepsout` the
dependency outputs digest that key came from (when cutoff computed a
context), `heaploads` the digest of the preloads the heap runs, `heapskipn`
how many of the spec's preloads cutoff skipped, and `heaprest` a digest of the
key's other inputs (toolchain, HOL directory, action root, platform and
runtime), so two actions on different heaps show which input differs.
The fleet carries these fields in the action's `timings`.
Under `--cooperate-dir`, `holadmit` is the time the theory's HOL children
waited for their machine memory reservations, which their start-up time
(`holload`, and a load ahead's `aheadload`) leaves out.
`peak-rss-mb` is the final attempt's HOL process peak resident memory.
The child records it after export or at the end of a check-only run.
`log` is the build log, or the run's HOL output, uploaded to `/cas/`. `memory` means Poly/ML ran out
of heap or the container's cgroup `memory.events` counted an OOM kill during
a failed run, whether the OOM killer took the HOL process or a process it
started (a nested HOL whose failure it caught, say); `disk` means the disk
filled. `memory-cause` says which evidence a `memory` failure had: Poly/ML
ran out of store, the OOM killer's count rose, or both (a worker reporting an
`exec-action` killed without a record says `sigkill-unknown`). When the HOL
process dies by a signal or the OOM killer's count
rose, the log's last lines say which, and the largest resident set of any
child process of the action so far. The exit status summarizes the record:

| Exit | Meaning |
|---|---|
| 0 | built or cached |
| 1 | `proof`, `tactic-timeout`, `script` or `timeout`: final, retrying won't help |
| 2 | `memory`: retry with more memory |
| 3 | `input-missing`, `publish`, `toolchain`, `disk`, `internal` or `unavailable`: retry or resubmit |
| 4 | `spec-rejected` |

The required `--cache-limit-gb N` caps what the worker keeps between actions: its
checkpoints, its HOL toolchains with their analysers, and its local cache.
Before each action, it evicts the least recently used toolchains,
checkpoints and saved theory states until they fit in `N` GB minus a reserve
for the action itself (`--cache-reserve-gb`, by default a tenth of `N`). A
theory's checkpoints go together, a toolchain goes with its analysers, and a
toolchain another holbuild process is using is kept. Local cache entries go
only when that can't reach the target, or once they pass 5% of `N`, which
prunes them to 2.5%; entries a recent cone record depends on go last.

Workers sharing a host coordinate sweeps through `<cache root>/locks/gc.lock`
and publish each action under its lock in `<cache root>/action-locks/`; share
`locks/` and `action-locks/` along with the cache directories. Private checkpoints and theory modules are sized
on every action. With a positive reserve and a target of at least 64 GiB,
shared sizes can be reused for up to 60 seconds when the last measurement plus
current private sizes fit under the target. Smaller targets and zero-reserve
runs are scanned live. This is a housekeeping limit: shared growth during
that interval is accounted for at the next scan, rather than reserved on each
write. Each cached root's device and inode must match the measurement; roots
that differ are sized live, so partial directory sharing remains safe without
repeatedly replacing a sibling's measurement.
Unreferenced blobs younger than five minutes are evicted after other families,
and are still removable if needed to reach the target.

With `--share-heaps`, workers share dependency heaps and checkpoints through
the remote cache. For an unmarked build, the worker restores the latest checkpoint
another worker published for the theory's source, the way a local build
picks one: the last theorem or definition context whose source prefix is
unchanged, or a failed proof's prefix, with a timeout at least as strict as
the spec's. If there's no compatible checkpoint with that heap, it uses the
dependency heap alone. If it restores neither a checkpoint nor a usable
heap, it tries the theory's standalone failed prefix before loading
dependencies cold. After the build, successful or not, it publishes
its heap if no other worker's is, and
then, when the heap under them is the published one, the checkpoints it
saved. A passing action publishes them after reporting its result. A failed
one publishes them after uploading its log but before its result, so the next
build, which often follows at once, finds them. An interrupted one publishes
them before its log. The entries that are replaced in place as the theory
changes (its checkpoint index, a failed prefix) go to every cache node, since
a node answers from its own disk and one holding the old entry would serve
it. A theory that saves no checkpoints as it runs (not a target) and has no
heap publishes only a failed prefix, its chain down to the toolchain's base
state, as the theory's one failed prefix. A heap is shared
only between workers with the same toolchain bytes, cache root, action root,
platform and holbuild runtime sources compiled into the heap, which is why
every worker should use the same cache root.

With `--probes-may-follow`, the worker can restore a shared dependency heap
and replays the script without restoring shared script checkpoints. A marked
check-only run keeps its verified preload and contexts on its worker. Its
only shared publication is a standalone failed prefix with `--share-heaps`.

The worker's output names the heap it looked up and what became of it, in
`holbuild shared-heap lookup theory=<package>:<theory> heap=<key>
result=<result>` lines: `hit`, `miss`, `wait-hit` or `wait-miss` (another
worker's claim held the heap, which it then published or released without
it), `wait-timeout`, `stale` (the entry named lost blobs, failed validation or
modules the host couldn't get), `declined` (the run preloads afresh rather than
load a short heap), `unavailable` or `error`. A `publish` line says
`published`, `present` (another worker's was there), `restored` (the run
loaded the published one), `skipped-claimed` (another worker was publishing
it), `refused` (the heap wasn't one this run may publish), `failed`, `none`
(the run saved none), `non-target`, `no-checkpoint-saves` or `unvalidated`
(the outputs failed their checks), then `checkpoints=<n>`, the shared
checkpoint entries the cache took from the run. `heap` is the key the heap's
entry has in the remote cache. A theory loaded ahead of its parents probes the
heap too, unless it found a build to reuse, and prints a `hit` or `miss`
lookup line for the heap's entry; on a hit, the plain build that follows
prints its own.

A worker publishes a heap of its own only as the preload saved it: the
preload waits while the worker hashes it, before the theory script runs, and
the worker publishes those bytes or nothing. Script checkpoints have no such
check, so share them only between users who trust each other; a worker
serving users who don't runs `exec-action --share-deps-heap`, which shares
dependency heaps and nothing else. It restores whatever heap the remote cache
holds under the key, and a release before 0.14.99 published a heap whatever
the script had left in its place: give such workers a remote cache that only
0.14.99 or later has published heaps to, such as a new one.

The checkpoint tree is then the action's own, emptied before and after it;
the host store `<cache root>/checkpoint-store` keeps the shared files, one
directory per heap, which the cache cap and `holbuild gc` evict as a unit,
unless an action on the host is using it. Worker containers on one host can share
`checkpoint-store/` and `hol-toolchains/`, mounted from host directories, and
keep the rest of the cache root to themselves. Restored Poly/ML states are
linked into the private checkpoint tree (symbolically, where the store is on
another mount), and their records copied; HOL may only read the directories
that hold a link and the store directories the links point into, so
submitted HOL code cannot change the shared files. A restored failed proof's
prefix, which the run replaces in place, is copied. Files published back to
the store are also copied, after cleanup and output validation.

### Building on remote workers

Before exporting a batch, remote-cache existence checks run concurrently using
`--prefetch-concurrency` (the same limit as restore prefetch). Progress on stderr
reports `checking remote cache: N/M theories`, unless `--quiet` is given.
The batch keeps the plan's theory order and includes entries with missing blobs.
Its specs and sources are then uploaded the same way, `--prefetch-concurrency`
at a time, reporting `uploading to remote cache: N/M files`; after the first
upload that fails, the rest are skipped and the build falls back (below).
A file the remote ledger (below) lists is skipped; every other one is
uploaded whether or not the cache already holds it, since a cache node can
answer for a blob from its own disk after its backing store has dropped it,
and an upload writes it there again.

`build --batch-deadline SECONDS` requests a lifetime for each new remote
batch the client follows, including time spent waiting for workers. Supply
a positive integer. The flag overrides `HOLBUILD_BATCH_DEADLINE_SECONDS`,
which also applies to remote prebuilds. Detached builds ignore the variable
and reject the flag. The coordinator defaults to its ordinary batch lifetime,
caps requests at that limit, and controls whether shorter deadlines are
logged or enforced.

`build --remote-exec URL --priority N` assigns a batch scheduling priority
between 0 and 2147483647 (default 0). Higher values are claimed before lower
values within the same action class and worker memory tier; equal priorities
share workers fairly. Priority does not preempt running actions or change cache
keys. Use it for a limited number of finite builds: continuously ready higher
priority work can delay lower priority batches. `--priority` requires
`--remote-exec`. With `--attach`, it applies to any replacement batch needed
for missing inputs; it does not change the batch being followed. Retain the
same priority when reattaching; the recovery hint includes it.

`build --probe` marks remote submissions as eligible for check routing.
`build --no-probe` opts out. By default, holbuild marks the first wave of
a followed build with checkpoints enabled. Batches submitted after
generated sources are rebuilt or after early cutoff settles deferred work
default to `probe=false`. Retries within a build keep the mark for their
wave. A replacement batch submitted by `--attach` defaults to
`probe=false` and uses an explicit override from the attaching command.
A coordinator that supports check routing also requires a single action in the batch.
Both options are accepted on local builds and have no effect there.

Fleet operators can add [check workers](remote-exec/README.md#check-workers)
to resume eligible checks on the host that saved their checkpoint.

`build --remote-exec URL --speculative-loading[=N]` lets a theory load ahead
of its parents. A worker with nothing ready to build at the batch's priority or
higher (in the same tier or an earlier one) may take a theory whose
unbuilt parents are all running on other workers, themselves at most as many
generations ahead of built parents as the coordinator allows (by default,
none). It loads everything else the theory needs, waits for those unbuilt
ancestors, and then builds (`exec-action --ahead-parent`). At most N theories of
the batch wait like this at a time (1 to 64, default 16). Only workers started
with `--load-ahead` take such theories, and only when they have nothing ready
of the batch's priority or higher, so the batch never adds workers for them.
A theory whose load ahead can't go on is built normally once its parents are
built. That covers a parent that fails, a predicted parent manifest that
doesn't match, or a parent that is late. The option costs worker time when a
parent fails, and changes no cache keys. Like `--priority`, it applies to
replacement batches with `--attach`, and the recovery hint includes it.

Workers also build such a batch's theories pipelined, the way a local build
does (unless `HOLBUILD_PIPELINE=off` or the coordinator turns it off): a
theory the build doesn't name as a target publishes its outline before
proving, and a theory waiting ahead of it starts on that outline. It keeps
nothing built on an outline until the parent's own outputs pass the gate
against the outline it loaded; otherwise it is built normally again. A
theory that itself builds pipelined, within the coordinator's generation
limit (`REMOTE_EXEC_AHEAD_DEPTH`), and whose unbuilt parents have all
published their outlines can start at once, so it no longer waits behind
shallower theories ready to build. Neither an outlined parent nor a theory
whose unbuilt parents have all published their outlines counts against N, and
the latter is taken even when N others wait. The coordinator doesn't know
whether such a theory can build pipelined; one that can't (a build target
that saves theorem checkpoints, or one with extra outputs) waits for its
parents' final outputs without counting against N.
When a pipelined parent falls back to building with proofs in place, its
worker withdraws the outline. The coordinator releases the speculative
leases below it and returns that work to the ordinary speculative limit.

`build --remote-exec URL` hands the theories the remote cache lacks, and
that aren't already built here, to a remote-execution coordinator, which runs them on its workers with
`exec-action`, then restores them as an ordinary build would:

```sh
holbuild --remote-cache https://cache.example.org build --remote-exec https://exec.example.org MyTheory
```

`--force`, `--force=theory`, `--force=project` and `--force=full` also run
on the workers, including with `--remote-only`. Forced theories go into the
batch even when their outputs are already built locally or cached remotely.
`--force=theory` forces only the requested targets; their ancestors reuse the
cache as usual. Valid proof checkpoints remain reusable.

`--trace-steps` (also the deprecated `--goalfrag-trace`) sends every theory
whose proof policy enables tracing to the workers even if it is cached.
The worker executes its proof steps without theorem-checkpoint replay.

Completed actions' build logs are fetched into
`.holbuild/logs/current/<package>/<theory>/build.log`. A worker cache hit can
restore an earlier execution log. Its cone journal stays in the batch record.
A restored log with proof trace records also writes `proof-trace.log` there
and prints a trace summary and its log path.
Completed execution logs remain available when early cutoff defers theories
to a later batch. Partial logs from stopped attempts do not require a probe block.
A forced or traced build falls back locally if its required log cannot be
returned; with `--remote-only` it fails with status 75. It never reports
success with an old or absent log. The client restores the
finished outputs without forcing a second build locally. Detached builds
return their logs when attached.

Each planned build also leaves a command record in
`.holbuild/commands/<start>-<pid>.json`. It contains the command's timestamps
and exit status, local build/restore counts, source changes since this
worktree's previous attempted build, when the coordinator accepted each
batch (`fleet_submissions`) and when the build followed it (`fleet_follows`),
and fleet batch events with worker timings. Source comparisons survive changes of target; newly observed
sources are reported separately. `source_hashes_complete` reports whether the
planner supplied every selected source hash; recording never prepares or
generates an extra source. A changed source's affected-theory count
includes itself and covers only the requested plan, not the full project.
Observed worker results are retained once per action/execution start,
independently of bare running-attempt markers. A result may first appear in
a retry snapshot; its attempt is not inferred. Attempt markers keep coverage
incomplete rather than claiming an exact retry history.
`fleet_history_complete` is false whenever a remote batch or action was
observed: polling cannot certify that no execution happened between snapshots.
Untimed failure payloads are retained too, deduplicated by their failure fields
without assigning an execution identity.
These diagnostic snapshots do not participate in build or cache keys.

A `--remote-exec` build of one named theory also keeps a re-submit record in
`.holbuild/resubmit/` after a batch that held that theory alone, once the
build restored the batch's outputs: the stats
and hashes of the files and directories its plan read, the script's
dependency facts, and the parts of its action that the script's text doesn't
decide. Records are kept per command line and toolchain, keyed on the
build's inputs and its identity. For unmarked builds, the parsed `--json`, `--priority`,
`--speculative-loading`, `--probe` and `--no-probe` flags don't change
which record a build uses. The batch uses the current priority,
speculative-loading cap and probe mark.
The next such build first computes from the record alone the action
it would send, checking the record's files and directories with `stat` as the
plan record does, hashing the script, and analysing it again when its hash
moved. When it can, this fast path uploads the action's spec, script and
scratch inputs and sends its batch before planning. It follows the batch
at once unless failure scanning is enabled, when it first checks the full plan
against the submitted inputs before streaming scan events.
Up to four of those files of at most 64 KiB each also ride inline in the
batch, and the worker takes them from the coordinator instead of the remote
cache. A coordinator that refuses the batch with a client error, as an older
one does, gets the batch sent again without them, once. A coordinator too busy
to take it (429) gets no second send: the build takes the full path.
For an unmarked build without failure scanning, when the theory's proof fails
there and the batch built nothing else, the
build reports the failure from the record alone, as a local build would,
without planning or restoring anything; it plans as usual when
`.holbuild/command-sources` doesn't know the theory yet. The plan, and the
check of what the restore will find up to date, run while the batch does, and
such a failure drops them. Otherwise the build takes the plan once the batch
ended, then restores its outputs and reports a failure as any other. A plan whose input key for the theory differs from the fast path's
sends its own batch, cancelling the fast path's if it still runs. The
fast path's batch carries no dependencies, so when it comes back for a
missing input the full path's export sends the next batch, publishing the
local entries it needs, before anything is rebuilt.
The summary's `resubmit_shadow` says how it went. `state` is `submitted`
when the fast path's batch decided the build, and `declined` with a `reason`
when the full path did (no record, a changed toolchain, action toolchain
key, runtime, command line or scratch inputs, a changed file, directory or
file mode, changed dependency facts, an action the local or remote cache
already holds or whose outputs are current here, a batch that came back for
missing inputs, a plan whose input key differs, or an edit that landed
before the plan was made). An interrupt or a failure before the build
follows the batch cancels it. `fast_ms` is the time spent preparing the
fast path's action, in milliseconds.

Supervisors can set `HOLBUILD_COMMAND_RECORD` to a destination file and
`HOLBUILD_COMMAND_RECORD_PID` to the process ID which will exec holbuild.
The PID check keeps inherited settings from overwriting a parent's record.
Marked worker results also report `keptfilebytes` for the checkout's
referenced checkpoint files, `kepthostbytes` for the worker's checked-state
store, and `checkpointsaves` for fresh saves made by the action. A worker
cache hit with a verified dependency cutoff advances the checkout to the
accepted text and carries compatible states and timings. It reports zero
fresh saves. Checked indexes live under `checkpoint-store/checked-index.lease`
so older workers sharing the store skip them during eviction. Index eviction
leaves at most one 24-byte generation record per evicted checkout and theory
identity for the lifetime of the checkpoint store. It prevents an older action
from recreating the evicted index. When the HOL child is stopped and the worker
still returns a result, it reports completed saves and the bytes retained by
the surviving index.
Worker phase sums overlap across actions and within nested phases; they
are not command wall time or CPU time. Worker timestamp spans permit a
wall-time analysis when clocks are synchronized. Deferred checkpoint
uploads continue after the action result and are outside its client wait.
The `rebuilt` counter describes theory-build actions only. Remote run actions
carry execution, HOL, publication and log spans without claiming a source rebuild.
The `local_hol_starts` count records HOL launches made by the client, including
local sessions, theory builds, heap exports, toolchain builds and toolchain
heap checks.

It exports and uploads the batch as `action-spec --upload` does, submits it
with `POST URL/v1/batches`, and follows `GET URL/v1/batches/<id>/events`,
printing each theory's state as it changes. While it follows the batch, it
copies into the local cache the remote cache entry of each theory as the batch
finishes it, and those of the theories outside a submitted batch that the
remote cache already holds, `--prefetch-concurrency` at a time. When the batch is done,
the build restores those theories from the local cache, or from the remote cache
whatever is not there yet. The coordinator's credentials go
in a curl config file named by `HOLBUILD_REMOTE_EXEC_CURL_CONFIG`, such as
`header = "Authorization: Bearer <token>"`, so they stay off the command line.
holbuild submits, follows and cancels the batch through libcurl when the
remote cache uses libcurl and the config contains only inline `header` lines.
Other configurations use the `curl` command, which reads the whole file.
Cancellation also uses the `curl` command if all libcurl request slots are busy.

If a local cache entry has a weaker tactic-timeout contract than requested,
restore refreshes it from the remote cache once. This picks up a stronger
contract published by a worker, also one whose `.dat` differs, without
discarding the older entry when the remote has no usable replacement.

When the batch ends, one line says how many of its theories the remote
workers finished, built or found cached (`holbuild: remote execution: remote
workers finished 3 of 3 theories`), or, when the build falls back, why and
how many they finished.

A theory built here for its current inputs (the worktree's `.holbuild/dep`
metadata holds its current input key, under a timeout contract at least as
strict as the one requested), or with a valid entry and intact blobs in the
local cache, needs no worker, so it isn't checked
against the remote cache and stays out of the batch, even when the remote
cache lacks it, as when its publish after a local build failed. The workers
restore from the remote cache what the batch's theories depend on, so when a
theory in the batch depends on one, holbuild publishes its local cache entry
there first; it goes in the batch only when it has no usable local entry or
the publish fails. `--detach` follows no local build, so it checks and
submits such theories like any other. What these checks and the source
uploads find the remote cache to hold is kept in the cache root's
`remote-ledger/`, shared by every project and worktree using that cache root,
so a later build doesn't ask again. A build that would take it past 100000
entries keeps only the entries it used or learned, so it grows past that only
as far as one build's own entries. A remote cache may drop what it holds a
while after it was written, however often it is read, so the ledger's first
line, `#started <seconds>`, says when it was started, and a ledger started 12
hours ago or more, or without that line, counts as empty.

The build never waits on remote execution alone. If the closure can't run
remotely (see `action-spec`), the coordinator can't be reached or refuses the
batch, or the batch fails other than by a failed proof (below), it warns and
builds locally. A theory the remote cache holds may not fit the parents it
holds, as when a nondeterministic theory was built twice; the workers can't
use it, and the coordinator fails the batch for resubmission naming it
(`resubmit: ... theory <input_key>`), and any other input that action or the
batch's other unfinished actions found missing
(`; also missing theory <input_key>, ...`). Such a batch is resubmitted
with those theories and every theory that depends on them, for the workers to
rebuild or recheck against the cached parents. The remote cache may also have
lost a theory or source the remote ledger says it holds: on a resubmission
for either, the build forgets the ledger, and a batch missing a blob
(`resubmit: ... blob <sha256>`) is resubmitted too, uploading its blobs again.
A build resubmits again while a failed batch names a theory missing that no earlier
resubmission was for, or the first missing blob, up to 32 times.
Under `--remote-only`, a theory left out of the batch because the remote cache
seemed to hold it, but whose entry then doesn't restore (the cache lost one of
its blobs, or the entry doesn't fit the restored parents), is resubmitted the
same way after the batch ends or with an empty batch, with every theory that
depends on it when its entry doesn't fit. A theory of any batch the build
submitted that doesn't restore still fails the build, as does any miss after a
batch followed with `--attach`. A submission
answered 5xx, as a proxy in front of the coordinator answers while it
restarts or the coordinator itself answers while it's overloaded, or 429,
is retried, and an event stream that breaks is reattached; either is given up on once the coordinator stays unavailable for
almost six minutes (retries back off to 8 seconds apart). With
`--remote-only` or `--detach`, which have no local build to fall back to, a
submission that can't reach the coordinator at all is retried the same way;
otherwise it builds locally at once. A
reattached stream that breaks again before any action changes state counts
as unavailable too, since it only repeats what the build already knows. When the build stops following
a batch that may still run (the stream was given up on, or the coordinator
won't stream it), it cancels the batch before building locally; one
interrupted (SIGINT or SIGTERM) while it follows a batch cancels it too,
unless `HOLBUILD_KEEP_BATCH_ON_INTERRUPT=1` is set: then it leaves the batch
running and prints how to reattach, so a caller that stops a build at a time
limit finds what the workers finished in the remote cache next time. With
`--remote-only` it cancels a batch the coordinator won't stream, or an
interrupted build's, the same way but then fails instead of building locally,
and never builds a theory locally. It requires a ready local HOL toolchain.
A theory that cannot be restored from a cache is an error unless it can be
resubmitted, as above. Such a `--remote-only` build exits with status 75 (`EX_TEMPFAIL`),
whenever it stops where a build without `--remote-only` would go on locally,
so that a caller can tell this from an error and build locally itself. An
error on the command line or in the project, a batch someone cancelled, or an
interrupt exits with status 1. An unready toolchain can be detected before all
command arguments have been checked. With nothing to build remotely it says so and goes straight to the
local build, which under `--remote-only` only restores. A build that includes a theory writing SML sources (see
`holbuild_extra_outputs`) builds locally too, since those theories have to
run before the rest of the build can be planned; with `--remote-only` it
only restores from the cache, and with `--detach` it fails.

A batch that fails because a theory's proof failed on a worker (failure
`proof` or `tactic-timeout`) isn't built locally, since a local build would
fail the same way. Independent theories finish first, and dependents of failed
theories are reported as skipped. The build restores successful branches from
the cache, as `--remote-only` does, fetches each failed worker's build log into
`.holbuild/logs/current/<package>/<theory>/build.log`, prints the diagnostic a
local build would, and exits with status 1, with or without `--remote-only`.
The logs of the theories the batch finished are fetched to the same place
last; one that can't be fetched is skipped.
If a log can't be fetched, the build builds just that failed theory locally,
for its diagnostic; with `--remote-only` it fails with status 75 instead.
The event stream reports each failure when it occurs and repeats the full list
of failures and skips when following ends. `--fail-fast` asks the coordinator
to stop the batch on its first final failure. Older coordinators retain their
fail-fast behavior until upgraded; older clients can follow new coordinators
using the existing event format, without the new client's full diagnostics.

For other action failures, including `publish`, a failed batch also saves the
worker's log at the same local path and prints its tail. If the log cannot be
fetched, holbuild warns and preserves the batch's normal failure or fallback
behavior. A batch being resubmitted does not fetch failure logs first.

`--detach` submits the batch, prints its id (`holbuild: remote batch <id>`)
and exits; if the batch can't be submitted, it fails rather than building
locally. `--attach <id>` follows that batch and then builds as above. When
the plan has a theory that writes files planning reads, which no batch can take
over, it follows the batch to its end, prints its failed or stopped theories' logs
(saved under `.holbuild/logs/remote/<sha>.log`), and then restores from the
cache under `--remote-only`, or builds locally without it, submitting nothing;
under `--remote-only` a batch that failed or was cancelled fails the build
instead. A
`--remote-only` build that loses the event stream says how to reattach.

Use `holbuild cancel-batch --remote-exec URL BATCH-ID` to cancel a remote batch
by its id from any directory. Pass the coordinator URL used for the build
and supply auth through `HOLBUILD_REMOTE_EXEC_CURL_CONFIG`. The command sends
one cancellation request with a five-second timeout.

- Exit 0 reports a cancelled batch, an already ended batch and its end state,
  or an unknown batch id. The coordinator reports `cancelled` both for a new
  cancellation and for a batch that was already cancelled.
- Exit 75 reports a missing coordinator or an unconfirmed cancellation.
- Exit 1 reports a command-line usage error.

`run` and `repl` take `--remote-exec URL` and `--remote-only` too, before the
arguments passed to HOL, and build their `[run].loads` targets, and any
`--from` or inferred theory, this way (without proof steps) before they start
HOL locally (they don't take `--detach` or `--attach`):

```sh
holbuild --remote-cache https://cache.example.org run --remote-exec https://exec.example.org script.sml
```

[`remote-exec/`](remote-exec/README.md) has a coordinator and a worker loop
that speak this protocol, and a container image with both.

The coordinator's protocol, in what holbuild uses of it:

- `POST /v1/batches` with the batch text as the body answers 201 and
  `{"batch_id": "<id>"}`; any other status refuses the batch.
  The optional query parameter `fail_fast=true` stops independent actions after
  a final build failure. It defaults to false and does not change run batches.
- `GET /v1/batches/<id>/events` streams one JSON object per line: an
  `{"type": "action", "input_key", "theory", "state", "last_failure",
  "log_sha256", "failure_detail", ...}` when an action changes, and last
  `{"type": "batch", "state": "done"|"failed"|"cancelled", "failure"}`. A
  failed action's log is at `/cas/<log_sha256>` in the remote cache. The log
  includes the action's failure diagnostic even when it failed before starting
  HOL, provided the worker can write and upload the log; a failure with no
  log, such as a spec the worker rejects, says why in `failure_detail`, which
  holbuild prints with the failure. A failure without a log, such as an
  interrupted attempt, keeps the log an earlier attempt uploaded. A failed
  action can also carry `log_inline`, its log as lowercase hex: holbuild keeps
  it in its local cache under its SHA-256, where it looks for a log before the
  remote cache. An action
  retried after a failure is printed as
  `waiting (<failure>), attempts <n>, tier <tier>, log /cas/<sha>`, and
  likewise when ready and running. A ready build that another batch's build of
  the same input key and spec holds back carries `held_by` and `held_since`;
  holbuild prints `held by batch <held_by> since <held_since>` once per hold. A stream may start over: it
  sends every action's current state first.
  A skipped dependent uses the existing action state `cancelled` with
  `last_failure` beginning `skipped because of `; its reason names the failed
  ancestor. A build batch stays `running` while independent actions remain,
  then ends `failed` with the failed actions listed in `failure`. Batch-wide
  cancellation, deadlines and input-cache resubmission errors still abort the
  batch immediately.
- `POST /v1/batches/<id>/cancel` cancels a running batch and answers
  `{"state": "<state>"}`: `cancelled`, or the end a batch that already
  ended reached.

Builds collect old project and cache state themselves. After a successful
`build` (including `export --build`, and `build --remote-exec` unless
`--detach`ed), `heap`, `executable` or `import`, holbuild runs the same
collection as `holbuild gc` in the foreground when a threshold is passed:

- project GC, once 1000 theories were built, restored from a cache or exported
  as heaps in the project since its last GC;
- cache GC, once 10 GiB were written into the cache since its last GC (a new
  action entry counts as 1 MiB, so entries that reuse cached files still
  count).

Every GC, automatic or `holbuild gc`, restarts its count from zero, so a
collection that cannot free much (entries used within the retention period
stay) does not run again until a threshold's worth of new work arrives. The
counts are kept in `.holbuild/gc.state` and `<cache>/locks/gc-growth.journal`.
Automatic GC keeps the default 7-day retention, skips a GC another process is
running (or a project another holbuild is modifying), prints one line on
stderr only when it removed something, prints nothing under `--quiet` or
`--json`, and turns a failure into a warning without changing the command's
exit status. Automatic project GC keeps the per-theory logs under
`.holbuild/logs/current` so they remain available after the build.
`build --dry-run`, `--watch`, `check`, `run`,
`repl` and fleet workers never run it. Change the thresholds or turn it off in
`.holconfig.toml`'s `[gc]` (see Local configuration), or set
`HOLBUILD_AUTO_GC=0`.

Run `holbuild gc` by hand for a different retention period
(`--retention-days`), to remove only stale toolchains (`--toolchains-only`), or
for a one-off cleanup now:

```sh
holbuild gc
holbuild gc --clean-only
holbuild --cache-dir /path/to/cache gc --cache-only
holbuild gc --toolchains-only
```

Long cache GC stages report scanned and removed counts on stderr while they
run, unless `--quiet` is given. Progress never goes to stdout, which keeps the
`project clean: removed ...` and `cache gc: removed ...` summaries.

`gc --clean-only` skips the global cache. `gc --cache-only` skips project
locking/discovery and does not require a HOL toolchain. Project checkpoint GC
uses `.holconfig.toml`'s `[build].checkpoint_limit_gb` unless overridden with
`--max-checkpoints-gb`.

Project GC also removes the spec files in `.holbuild/action-specs`,
`.holbuild/action-deps` and `.holbuild/run-specs` written before the retention period, such as those
`action-spec` and `run-action --export-only` keep.

Cache GC removes the dependency analyses under `analysis/` that no build has
read or written within the retention period. A build that finds its analyses
in `.holbuild/obj` doesn't count as a use, so such an entry can go while a
checkout still uses the project's copy; the next fresh checkout analyses that
source again.

Cache GC also removes installed HOL toolchains under `hol-toolchains/` that no
holbuild command has used within the retention period; a removed toolchain is
rebuilt, or restored from a remote cache, the next time a project needs it.
Toolchains being built, restored, or used by a running holbuild process
(including `build --watch`) are skipped. Project checkpoints saved against a
removed toolchain are discarded and rebuilt automatically, but heaps exported
with `holbuild heap` or `holbuild executable` must be re-exported before they
are used outside holbuild.

Cache GC also removes the read-only dependency source checkouts under
`git/checkouts/` that no holbuild command has used within the retention period,
skipping those a running holbuild process uses. A project whose
`.holbuild/src/<package>` links to a removed checkout gets it checked out
again from the cache's git mirror on its next build. The mirrors under
`git/remotes/` are kept.

`gc --toolchains-only` removes only such stale toolchains, skipping project
cleanup and the action/blob scan, which can take minutes on a large cache. Like
`--cache-only`, it needs no project or HOL toolchain. `--clean-only`,
`--cache-only`, and `--toolchains-only` are mutually exclusive.
`--max-checkpoints-gb` applies only to project cleanup and is ignored with
`--cache-only` or `--toolchains-only`.

`gc --cache-only --cache-limit-gb N [--cache-min-free-gb M]` sweeps the cache
to an N GiB size cap, and optionally to M GiB of free disk space, instead of
applying the retention period, so it takes no `--retention-days`. The size
counts the checkpoint store, HOL toolchains and retired ones awaiting removal,
cache entries and blobs, theory modules, and an unlinked `checkpoints`
directory. Git mirrors and checkouts, analysis results and temporary files
don't count. It first evicts retired and unused toolchains,
checkpoints, checkpoint stores and theory modules, oldest first. Only if a
bound is still unmet does it evict local cache entries: blobs no entry names
that are over five minutes old, then entries oldest first, keeping those a live
build depends on for last, then younger unnamed blobs, which may still be
arriving. It
skips anything with a busy lease and stops once both bounds hold. It fails if it cannot
measure the cache, an eviction fails, or a bound stays unmet. A symlinked
`checkpoints` directory is left out, since it can belong to a worker holding
another cache's action lock.

### Running scripts on remote workers

`run-action --remote-exec URL` runs a script in the context of each target on
a coordinator's workers, once per set of inputs, and fetches what the script
writes:

```sh
holbuild --remote-cache https://cache.example.org run-action \
  --remote-exec https://exec.example.org [--remote-only] --outputs-dir out \
  [--profile P] --script run.sml [--support F]... [--load L]... [--stage T]... \
  [--input SHA256|RUN_KEY:OUTPUT]... [--prefer-host HOST] \
  [--toolchain-exact SHA256] (--output N... | --streams) [--option timeout=SECONDS] [--closure] \
  [--held FILE] [--priority N] TARGET...
```

The project write lock covers planning, cache checks, and spec export. It
is released before submitting or following the batch and fetching outputs,
so another command can build the same project while the remote run is in flight.

Use `--input SHA256` for a cached blob or `--input RUN_KEY:OUTPUT` for a
named output from an earlier run. The run key includes the references in
argument order and can be computed before the outputs exist. The script
reads them as files `1`, `2`, and so on in `HOLBUILD_RUN_INPUT_DIR`.
The coordinator waits for named producers and joins concurrent submissions
of the same output-producing run. Both waits happen before taking a worker
slot. `--prefer-host` gives the named worker host a short head start to
claim the run. Another host fetches its inputs by hash.

For outputs tied to the installed HOL runtime, such as a Poly/ML
dependent module, pass `--toolchain-exact SHA256` with the digest of
the toolchain that will load the output. Use `toolchain.exact_key` from
`holbuild plan --json` for a local toolchain or `toolchain_exact` from
a fleet marked-build action receipt. The digest enters the run key in
all modes, including `--export-only` and `--fetch-only`. A cache miss
requires a worker with that exact toolchain. With a fleet receipt,
`--prefer-host` can give the originating host a head start.

Without a coordinator, `run-action` uses the same keys and script runner
with the local cache. Concurrent local submissions sharing that cache
join through a per-key lock. Local inputs must already be cached or have
a producer holding the lock.

Contexts reuse artifacts built with any proof-step timeout, including
`build --skip-proof-steps`, in remote, fetch-only and export-only modes.
`run-action` consumes these artifacts without rechecking proof-step timing;
ordinary `build` still checks its requested timeout contract.

The targets, the script, its support files, `--load` libraries, outputs,
timeout and `--closure` are those of `run-action --export-only` (see
"Exporting script runs for remote execution"), as is the run key: the
SHA-256 of the run text, which names the toolchain, the context theory and
its input key, the script's and support files' hashes, the loads and the
output names, so the same run is done once. The command:

1. Plans the targets and computes each run's key; it reads no build output
   and builds nothing.
2. Checks the remote cache for each run's entry (`/ac/<ac-key>`, `kind=run`,
   with every declared output in `/cas/`); a run that has one is `cached`.
3. Exports the others' specs, publishing first the theories they need that
   only the local cache holds, and refusing a run that needs one neither
   cache holds with `build it first`.
4. Submits them as one batch with `POST URL/v1/batches?class=run` (and
   `&profile=P` with `--profile`, the coordinator's memory profile), and
   follows its events, printing each run's state as it changes, as
   `build --remote-exec` does. A run batch has no intra-batch edges, and an action that
   fails fails only itself.
5. Fetches each `done` or `cached` run's entry and outputs into
   `D/<package>/<theory>/` (`D/HOL/<theory>/` for a toolchain theory),
   replacing what was there: `KEY` holds the run key, `CONTEXT` the run
   text's context (`<package>:<theory>@<input_key>` or `HOL:<theory>`), and
   each declared output its file. For a `failed` run, replaces the same
   directory with `KEY`, `CONTEXT` and, when available, `LOG` containing the
   worker's diagnostic. If a reported log cannot be fetched, warns on stderr
   and leaves `LOG` absent; the run stays `failed` and still counts toward
   exit status 0. Successful and cached runs have no `LOG`.
6. Prints one line per run on stdout, in the targets' order:

   ```text
   <context> <run_key> done|cached|failed <class>|missing|held
   ```

   `failed` gives the run's failure class: `script` (the script raised or
   left a declared output unwritten), `timeout` (it outlived
   `--option timeout`) or another of `exec-action`'s classes. `missing` is a
   run that didn't end (refused, or left in a batch that stopped), or whose
   entry or outputs couldn't be fetched.

What the script gets on the worker is in "Running one theory action as a
remote worker": the `HOLBUILD_RUN_*` variables, among them
`HOLBUILD_RUN_OUTPUT_DIR`, where it writes each declared output. Only a
script that exits normally with every output written caches a result; a
failed run caches nothing, so it runs again next time.

`--streams` runs the script every time and fetches `STDOUT`, `STDERR` and
`STATUS` beside `KEY` and `CONTEXT`. `STATUS` is `exit N`, `timeout` or
`queued-timeout`. A script timeout returns any output already written. A
queued timeout has empty streams. The script's exit code is in `STATUS`,
so an exit of 75 from the script is independent of the command's transport
status. Use `--streams` in place of `--output` and omit `--fetch-only` and
`--held`.

With the single target `hol:bool`, each `--stage T` makes a cached project or
toolchain theory and its ancestors available for the script to load. A staged
theory whose closure is unavailable is omitted and reported on stderr. If a
staged input disappears after planning, the command exits 75. `--priority N`
sets the batch's coordinator priority.

`--fetch-only` fetches what the configured remote cache already holds or
copies results from the local cache. It prints
`cached` or `missing` for each run, without exporting, publishing or
submitting anything, so it needs no `--remote-exec`.

`--held FILE` names run keys, one per line, whose outputs the caller already
has, such as a cache of earlier fetches: those runs print `held` and are
neither checked in the remote cache, submitted nor fetched, so `D` gets no
directory for them.

Exit status:

- 0 when every run ended `done`, `cached`, `failed` (a failed script is a
  result) or `held`; with `--fetch-only`, also when some are `missing`.
- 75 (`EX_TEMPFAIL`) when the coordinator can't take or finish the batch:
  the export or upload fails, the submission is refused or the coordinator
  unreachable, the event stream is lost (the batch is left running, so its
  results reach the cache for the next try), the coordinator won't stream it
  (it's cancelled), the batch fails as a whole, a theory a run needs that
  only the local cache holds fails to publish, or a run that ended can't be
  fetched; and with `--remote-only` when no `--remote-exec` is given.
- 1 for errors on the command line or in the project, a batch someone
  cancelled, an interrupt (which cancels the batch), or a target refused
  with `build it first` (after the others ran).

Once the runs are planned, the per-run lines are printed whatever the exit
status, except on an interrupt, so a caller can keep what did end.

## Local configuration

Local machine settings may go in `.holconfig.toml`:

```toml
[build]
jobs = 16
checkpoint_limit_gb = 20
exclude = ["worktrees"]
exclude_globs = ["scratch/*"]
tactic_timeout = 10.0

[remote_cache]
url = "https://cache.example.org"
curl_config = "/path/to/holbuild-remote-cache.curl"

[gc]
auto = true
cache_gb = 10
project_builds = 1000

[overrides.foo]
path = "../foo"

[overrides.bar]
git = "$BAR_REPO"
```

`build.jobs` sets local default parallelism, and `build.checkpoint_limit_gb`
sets the local checkpoint storage budget in GiB; the built-in checkpoint budget
default is 5. `[gc]` configures automatic GC (described with `holbuild gc`): `auto =
false` turns it off, `cache_gb` is the GiB written into the cache that trigger
a cache GC, `project_builds` the theories built, restored or exported that
trigger a project GC; the values shown are the defaults. The cache thresholds
come from the configuration of the project the command runs in, or the
defaults outside a project. Local `exclude` and `exclude_globs` apply only to the root package.
Dependency discovery is controlled by each dependency's committed manifest.

`[overrides.NAME]` maps a declared dependency to local workstation source. Use
`path` to read an existing checkout directly, or `git` to replace the dependency
git source while still checking out the manifest's exact `rev`. Override values
may use environment variables. Local relative paths are resolved from the project
root; URL-like git remotes are left unchanged. Overrides apply during recursive
dependency resolution too, so a dependency declared by another dependency can be
supplied from disk. Overridden dependencies still need a matching `project.name`
in their manifest; `dependencies.hol` cannot be overridden this way.
A `from/path/manifest` shim cannot be overridden directly; override the direct
source dependency named by `from` instead.
Git dependencies usually link to a read-only shared checkout from
`.holbuild/src/NAME`. A dependency with generators uses a writable private
checkout there. To build against your own edits, point a `path` override at
your checkout.

Unknown fields in recognised manifest and `.holconfig.toml` tables are
errors.

## CI guidance

A project CI job should normally install or build `holbuild`, then run:

```sh
holbuild buildhol   # optional warm-up
holbuild build
```

Do not pass `HOLDIR` to choose the project HOL. The project HOL is selected by
`[dependencies.hol]`.

If CI builds `holbuild` from source, no separate HOL source checkout is needed;
run `make`. The pinned HOL revision is recorded in `vendor/hol/REV`.

Useful caches:

- `$HOLBUILD_CACHE/hol-toolchains`, keyed by the project HOL revision, HOL build
  arguments, Poly/ML runtime and resolved `poly` path.

## Running holbuild's own tests

With Bash and [uv](https://docs.astral.sh/uv/) installed, run
`.githooks/pre-commit --check-shell` to run the same shell checks as CI.
Run `git config core.hooksPath .githooks` to enable the repository hooks
for commits in your clone. The shell hooks check staged scripts and
pre-commit installs the pinned ShellCheck on first use. The explicit
legacy list in `.pre-commit-shell.yaml` applies only to ShellCheck.

Repository tests resolve the schema 2 HOL toolchain cache automatically:

```sh
make test
```

On Linux the suite needs `strace`. The `bounded-writes` case checks file write
sizes, and `exec-action-share-heaps` checks that restored states are linked
from the checkpoint store. The large-cache checks run in `verified-module-record`
and `gc`. The `deps-heap-modules` case also checks large-cache behavior when
`HOLBUILD_TEST_REQUIRE_THEORY_MODULES=1`.
The `exec-action-pipeline` and `exec-action-probe-points` cases run a
remote-exec worker and need Python 3.12 or newer as `python3`.
The `bounded-writes` case needs OpenSSL 3's `libcrypto` to exercise the
in-memory copy path for its test blob.

The runner sets `HOLBUILD_PLAN_RECORD=check` unless it is already set, so
every build in the suite that plans from a plan record is also checked
against full planning.

To reuse an explicit checkout instead, pass `HOLDIR=/path/to/built/HOL`. By
default the checkout must be at the revision recorded in `vendor/hol/REV`.

To test against another immutable HOL commit without changing the vendor pin,
leave `HOLDIR` unset and override the test revision. The runner provisions and
reuses the corresponding revision-keyed toolchain through `holbuild buildhol`,
and generated test manifests use the same revision:

```sh
env -u HOLDIR -u HOLBUILD_HOLDIR \
  HOLBUILD_TEST_HOL_REV=<full-40-character-commit> make test
```

The focused `theory-modules` CI job tests the HOL commit in
`tests/HOL_THEORY_MODULES_REV`.
It sets `HOLBUILD_TEST_REQUIRE_THEORY_MODULES=1` so an unsupported toolchain
fails this job instead of checking only the `.dat` fallback. The ordinary
suite also runs the same case on its default HOL revision, where the `.dat`
fallback remains valid.

## Release process

Publishing a GitHub release is what makes it live: installs and deployments
that follow the latest release pick it up, while a pushed tag or a draft
release changes nothing for them. Every tag release is created as a draft
and published only after the candidate passes validation against its
consumers.

### Breaking releases

A release is breaking if, compared with the latest published release:

- the golden key dump (`tests/golden/key-dumps`) changed, so cache keys
  changed and consumers on the old release share no cache entries with it;
- a commit in it carries a `Breaking-change:` trailer, which a pull request
  that changes a default, a command-line option or the `holproject.toml`
  schema in a way consumers must adapt to adds to one of its commits:

  ```text
  Breaking-change: switch scripts that export source snapshots to a source archive tool
  ```

  The value says what consumers must change; it goes in the release notes.

`tools/release-breaking.sh BASE TAG` applies these two checks and prints the
reasons. Because it compares with the latest published release rather than
the previous tag, every candidate tagged while a breaking draft is pending
still reports the outstanding breaking changes.

The golden key dump covers one small fixture project. Before tagging, run
`tools/release-key-inventory.sh` against your consumers to catch key changes
it misses. In a scratch checkout of each consumer's default branch, with its
remote cache configured as for its builds:

```sh
tools/release-key-inventory.sh /path/to/published/holbuild \
  /path/to/candidate/bin/holbuild [action-spec arguments...]
```

It plans the project with `action-spec` under both binaries and lists the
theories the published release can restore from the
remote cache but the candidate can't. Pass the consumer's own build flags
and targets (`--skip-proof-steps`, say), since they select the cache entries.
Pass `--remote-only` to require a ready local HOL toolchain. The inventory
exits 1 only for lost restorable
theories; command errors exit at least 2, preserving exit 75.
If it lists any theory, the release is breaking: record that with a
`Breaking-change:` trailer on a commit of the release before tagging (the
version bump, or an empty commit), so the release notes record the break.

### Steps

1. Bump `HolbuildVersion.version` in `sml/version.sml` if needed and merge
   the change to `master`.
2. Run the key inventory above against your consumers, with holbuild built
   at the commit to be tagged.
3. Ensure **CI** has passed on the exact `master` commit to be tagged.
4. Create and push an annotated tag on that checked commit:

   ```sh
   version=X.Y.Z
   commit=FULL_CHECKED_MASTER_COMMIT_SHA
   git tag -a "v$version" "$commit" -m "holbuild v$version"
   git push origin "v$version"
   ```

5. The **Release binaries** workflow builds Linux x86_64 and macOS arm64
   archives, then tests downloaded copies on fresh runners without Poly/ML.
   Only after both platforms pass does it attach the archives and
   `SHA256SUMS`, plus the shared Poly/ML source archive, to the release. If
   no release exists for the tag, it creates a draft with generated notes,
   with the reasons first in its notes if the release is breaking. An
   existing release (including a draft) retains its notes and publication
   state.
6. Validate the draft candidate against its consumers before publishing it:
   compare cache-key inventories before warming the cache, run consumer
   builds with their usual flags, and check any affected runtime tools.
   Publish only once these checks and packaging pass. For a non-breaking
   candidate, publish the draft with `gh release edit vX.Y.Z --draft=false
   --latest`; breaking candidates also need the coordinated steps below.

The workflow also checks packaging on relevant pull requests without
publishing anything. To rebuild assets, rerun the tag's
workflow; uploads replace assets with the same names. A manual workflow run
only builds and tests; publication requires a version-tag push.

### Publishing a breaking release

While the release is a draft, its tag already exists, so consumers can test
against it:

1. Warm the remote cache with the new release's keys: build each consumer's
   default branch with it, with the flags its CI uses.
2. In each consumer, open a pull request that moves its pinned holbuild to
   the new tag, with whatever else the breaking change needs (a workflow
   edit for a changed option, say), and wait for its CI to pass.
3. Then, in one go: publish the newest draft, adding a line that starts
   with `Consumers ready:` to its notes (`gh release edit vX.Y.Z
   --draft=false --latest --notes-file notes.md`; publish older pending
   drafts first the same way with `--latest=false`, or delete them), merge
   every consumer's pull request, and update the installs and deployments
   that follow the latest release.

Publishing a release by hand runs a check of its own: a breaking release
whose notes have no `Consumers ready:` line is turned back into a draft,
with the reasons added to its notes, and the **Release binaries** run
fails. It compares against the newest earlier release that was published
more than an hour before it or carries that line, not one published
moments ago whose own check may not have run yet. This covers drafts made
before the tag was pushed, which the tag's run leaves as they are.

If a breaking release was published by mistake anyway, turn it back into a
draft (`gh release edit vX.Y.Z --draft=true`) so that nothing else adopts
it, then roll back whatever already did, or finish the steps above at once.

## More detail

See `DESIGN.md` for design notes on project layout, dependency resolution,
action-key invalidation, analyser separation, and cache semantics.
