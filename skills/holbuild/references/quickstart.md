# holbuild quickstart

## Prerequisites

Projects must declare the project HOL toolchain as `[dependencies.hol]` with an
exact git revision. `[holbuild].minimum_version` is an optional exact
`MAJOR.MINOR.PATCH` floor; when omitted, holbuild performs no minimum-version
check. The legacy `schema = 2` marker is optional. Commands that need HOL build
or reuse the declared HOL under `$HOLBUILD_CACHE/hol-toolchains/<key>/hol`.

Building the current external `holbuild` executable requires Poly/ML; the small set of HOL source files needed at compile time is vendored under `vendor/hol`:

```sh
make
make HOLDIR=/path/to/built/HOL test
```

If `polyc` is outside `PATH`, build with
`make POLYC=/custom/polyml/bin/polyc`. `POLYC` is the build-time compiler; it is
separate from `HOLBUILD_POLY`, which selects the `poly` executable used for
project HOL toolchains.

That `HOLDIR` is only a test input for holbuild's own test suite; it is not a project/runtime configuration mechanism. `holbuild` commands no longer support `--holdir`, `HOLDIR`, or `HOLBUILD_HOLDIR`.

## Minimal project

```toml
# holproject.toml
[holbuild]
schema = 2
minimum_version = "0.10.0"  # optional version floor

[project]
name = "myproject"

[dependencies.hol]
git = "https://github.com/HOL-Theorem-Prover/HOL.git"
rev = "<exact-40-character-commit>"

[build]
members = ["src"]
```

With `src/FooScript.sml` containing a standard theory script, build with:

```sh
holbuild build FooTheory
```

Use `holbuild buildhol` to warm the declared project-HOL cache explicitly, for example in CI. Normal HOL-using commands do this automatically.

## Core workflow

```sh
holbuild build FooTheory                 # build one target
holbuild build Foo BarTheory             # build multiple targets
holbuild build src/FooScript.sml         # source paths (relative to cwd) also work
holbuild build                           # build all, or roots if configured
holbuild build --dry-run FooTheory       # show plan
holbuild context                         # show manifest info/cache paths
holbuild buildhol                        # prebuild/reuse dependencies.hol
holbuild execution-plan FooTheory:thm    # static proof-step plan
holbuild check FooTheory[:thm] [BarTheory ...] # report oracles (cheat, ...), non-HOL axioms and kernel-bypass calls; exit 1 if any
holbuild check --fingerprint FooTheory [BarTheory ...] # statement fingerprints and oracles of the whole ancestry, for before/after diffs
holbuild build --force --trace-steps FooTheory
holbuild --json build FooTheory          # bounded JSON events/errors for build output
holbuild --json build --retain-debug-artifacts FooTheory  # also retain/report failure logs
```

## Global flags

- `--source-dir PATH` — source tree for manifest discovery; `.holbuild/` artifacts are written under the shell cwd
- `--cache-dir PATH` — override the global cache directory for this command
- `--max-heap MB` — pass Poly/ML max heap to child HOL processes (not `--maxheap`, which holbuild's own Poly/ML runtime consumes)
- `--cooperate-dir DIR` / `--machine-max-mem MB` / `--child-charge MB` — share a machine memory budget (`DIR/budget`) with other holbuild processes; each child reserves `--child-charge` (default `--max-heap`, at most 3072, or 3072 without `--max-heap`) and, while others hold reservations, starts only while `MemAvailable` also covers the charge plus a margin of a quarter of `MemTotal`, at most 30 GiB, or less when the budget is set above its default (see `docs/building.md`)
- `-jN` / `--jobs N` — parallel workers. Default: `.holconfig.toml [build].jobs` or `max(1, nproc/2)`
- `--prefetch-concurrency N` — remote cache entries copied ahead of the build at once (default 50 or twice `-j`, whichever is larger)
- `--json` — newline-delimited streaming JSON `message`, `node_started`, `node_finished`, `node_failed`, `waiting_for_memory`, `build_finished`, and `error` events on stdout (build only; no retained log paths by default; not dry-run/plan/trace/repl-on-failure)
- normal non-TTY output suppresses unchanged node lines
- `--quiet` / `--verbosity quiet` — suppress per-node success lines
- `--verbose` / `--verbosity verbose` — node starts plus all finishes, including unchanged nodes, with per-node elapsed times when the live TTY status line is disabled

## Build flags

- `--force=theory` / `--force-theory` — rebuild only requested/default target nodes from source; deps still use up-to-date/cache
- `--force=project` / `--force-project` — rebuild root-project nodes in the requested plan; dependency packages still use up-to-date/cache
- `--force=full` / `--force-full` / `--force` — rebuild the whole requested plan from source; forced nodes still publish cache unless `--no-cache`
- `--no-cache` — skip global cache restore/publish; local `.holbuild/` up-to-date checks still work
- `--skip-checkpoints` — no `.save`/`.ok` checkpoint files; theorem instrumentation still runs
- `--all-checkpoints` — every root-package theory saves checkpoints as it runs; by default only the targets do, and other theories save only a failed proof's prefix
- `--checkpoint-seconds N` — least time between two theorem/definition context saves (default 2; 0 saves every one); remote workers use the same value
- `--skip-proof-steps` — no proof-step execution, hence no tactic timeout/trace-step/repl-on-failure support
- `--trknl` — tracing kernel; root theories default to `--skip-checkpoints --skip-proof-steps`; `--trace-steps`/`--tactic-timeout` turn proof steps back on, `--repl-on-failure` proof steps and checkpoints
- `--trace-steps` — record detailed proof-step execution logs; use with `--force` to inspect up-to-date targets
- `--tactic-timeout SECONDS` — per-step timeout for root package (default 2.5s, `0` disables)
- `--repl-on-failure` — serial build; on theory failure, start `hol repl` from failed-prefix or replay/deps checkpoint (requires checkpoints; no JSON)
- `--retain-debug-artifacts` — with `--json build`, retain durable failure logs and report `debug_artifacts.log`; logs may contain full goals/output, stage dirs are still cleaned

**Incompatible**: `--skip-proof-steps` + `--tactic-timeout`/`--trace-steps`/`--repl-on-failure`; `--json` + dry-run/trace-steps/repl-on-failure.

Parser recovery policy: HOL source parse errors are build failures. holbuild may still use HOLSourceParser recovery internally to record warnings and keep the boundaries of the theorem/resume blocks that parsed cleanly; a block with a parse error is never instrumented or resumed, so HOL reports its error as written.

## Maintenance

```sh
holbuild gc                                      # project clean + global cache GC; default 7-day retention
holbuild gc --retention-days 30                 # custom retention
holbuild gc --max-checkpoints-gb 10             # size cap for project checkpoints
holbuild gc --clean-only                        # project .holbuild residue only
holbuild --cache-dir /path gc --cache-only      # global cache only; no project HOL needed
holbuild gc --toolchains-only                   # installed HOL toolchains only; no project needed
holbuild cache gc                               # legacy cache-only form still exists
```

## Build output layout

```
.holbuild/
  obj/          local ML/theory artifacts, including adjacent Theory.sig/.sml/.dat bundles
  dep/          action metadata (.key files with input_key)
  checkpoints/  local PolyML replay/debug checkpoints, budgeted by gc
  heap/         exported heaps
  logs/         retained failure/trace logs
  stage/        temporary build staging
  locks/        project write/gc lock
  src/          materialized dependency sources
  packages/     dependency package artifacts
```

The declared project HOL is shared under `$HOLBUILD_CACHE/hol-toolchains/<key>/hol`.

Never request `.uo`/`.ui`/`.dat` as build targets — use logical names like `FooTheory`.

## Theory naming convention

`src/FooScript.sml` → logical target `FooTheory`

The `Script.sml` suffix is mandatory for theory scripts. Source discovery automatically ignores existing `*Theory.sml` / `*Theory.sig` in the tree and skips symlinked directories.
