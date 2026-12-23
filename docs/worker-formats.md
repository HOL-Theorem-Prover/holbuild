# Worker formats

This page is for people who write or operate a coordinator or a worker. It
describes the texts that holbuild writes for a worker, and what
`holbuild exec-action`, which runs one of them, reads and returns.

A theory or script that is to run elsewhere becomes a **spec**: a text that names
everything it needs by content. A list of specs is a **batch**. All of these are
kept in the [remote cache](caches.md#the-remote-cache), so a worker needs nothing
else from the machine that made them.

How a coordinator and its workers talk over HTTP is in
[`remote-exec/README.md`](../remote-exec/README.md#wire-format).

- [Making specs](#making-specs)
- [Batch](#batch)
- [Action spec](#action-spec)
- [Runs](#runs)
- [exec-action](#exec-action)
- [Result record](#result-record)
- [Exit statuses](#exit-statuses)
- [The script's environment](#the-scripts-environment)
- [Sharing heaps between workers](#sharing-heaps-between-workers)

In the formats below, every line ends with a newline. `<sha256>`, `<input_key>` and
`<run_key>` are 64 lowercase hexadecimal digits, `<size>` is in bytes, and
`<theory>` is `<package>:<name>`.

## Making specs

```sh
holbuild --remote-cache https://cache.example.org action-spec --upload MyTheory
```

`action-spec` plans the targets as `build` does, with the same options for proofs
and caches, but builds nothing. It writes a spec for each theory that the remote
cache doesn't have or that you force or trace, and prints the batch. `--upload` also puts the specs and all
files they name in the remote cache. A copy of each spec stays in
`.holbuild/action-specs/<sha256>`.

`build --remote-exec` does the same and submits the batch.

Some theories can't run elsewhere, and `action-spec` then fails and says why:

- one with `cache = false` or `always_reexecute = true`
- one whose script or extra inputs are outside its package
- one that loads a HOL theory or library by its path
- one with white space in a path
- any theory with `--trknl`

## Batch

```text
holbuild-action-batch-v1
action <input_key> <ac-key> <spec-sha256> <theory>
edge <input_key> <parent input_key>
inline <sha256> <hex>
```

- An `action` line is a theory to build. Its result will be the cache's entry
  `/ac/<ac-key>`, where `ac-key` is the SHA-256 of `holbuild-remote-ac-v1`, a
  newline, the input key and a newline.
- An `edge` line says that the first theory needs the second, which is in the same
  batch. A theory can be built once all its parents have their entries.
- `inline` carries a file of a batch with one action, see
  [`remote-exec/README.md`](../remote-exec/README.md#batches-and-actions).

If nothing needs building, there is only the first line.

## Action spec

```text
holbuild-action-spec-v1
holbuild-version=<version>
holbuild-runtime=<sha256>
toolchain git=<url> rev=<commit> kernel=<variant>
input-key=<input_key>
action-text-sha256=<sha256>
deps-key=<sha256>
target <theory>
source <package> <path> <sha256> <size>
file input <path> <sha256> <size>
file library <path> <sha256> <size>
dep theory <theory> <stem> <input_key>
order <theory> <tier> <package or .> <directory or .>
lib <library> <stem> <suffix> <load>...
load theory|library|object <name or stem>
output sig|sml|dat <path>
output extra <declaration>
option <name>=<value>
action-text
<the action text, to the end>
```

| Line | Meaning |
|---|---|
| `holbuild-version`, `holbuild-runtime` | the release that made the spec, and a hash of its files that are loaded into HOL; a worker refuses another's |
| `action-text` | the text whose SHA-256 is the input key; it names the source and the keys of the direct dependencies, so the spec can be checked against the key |
| `source` | the script, by its path in the package |
| `file input` | the theory's extra inputs, relative to the package |
| `file library` | sources of the project's libraries that it loads |
| `dep theory` | every theory it depends on, directly or not, and where its outputs go |
| `order` | the place of a dependency in the load order, see [DESIGN.md](../DESIGN.md) |
| `lib` | the `.ui` or `.uo` file of a library, with what it loads, in order |
| `load` | what to load before the script, in order |
| `deps-key` | names the set of dependencies, to find a saved heap for it |

Other paths are relative to the directory that holds `.holbuild`. In a `lib` line, a
load with a `/` in it is such a path, and any other is a name in HOL. Library
sources go under `.holbuild/action-src/<package>/`.

If the lines from `file library` to `load` take 16 KiB or more, the spec has
`deps-bundle <sha256>` in their place, and they are a file in the cache.

### Options

An option says how to run the theory, which its key doesn't cover. The first three
are always there. The others appear only if they differ from the default.

| Option | Meaning |
|---|---|
| `proof-steps=true\|false` | [proof steps](proofs.md#proof-steps) |
| `tactic-timeout=SECONDS\|none` | their time limit |
| `new-ir=true\|false` | the proof format that checkpoints and pipelining need |
| `heavy-tactic-timeout=SECONDS\|none` | if it isn't twice the time limit |
| `theorem-checkpoints=false` | the theory saves no states as it runs |
| `checkpoint-target=true` | it does |
| `checkpoint-seconds=N` | how often |
| `skip-checkpoints=true` | neither use nor save checkpoints, shared heaps included |
| `no-checkpoint-saves=true` | use them, but save and publish none |
| `force=true` | run even if the result is cached |
| `trace-steps=true` | `force`, and trace the proof steps |
| `check-only=true` | run the theory for its result only, and export nothing; if it is also marked and fails, its state before the failure can be published |
| `probes-may-follow=true` | [mark the build](machine-interface.md#probe-points) |
| `scan-failures=SECONDS` | [go on after a failure](proofs.md#finding-more-than-one-failure) |
| `goal-differences=true` | how to print goals |
| `pipeline=true` | the theory may be [pipelined](proofs.md#pipelined-builds), if the worker is asked to |
| `promote-preload=true` | the theory is built for `check` |
| `install-dependencies-first=true` | put all dependencies in place before looking for a saved state |
| `tool-cache=NAME`, `scratch-input=SHA256` | [files for tools](caches.md#giving-tools-files-and-storage); the second once for each file |
| `source-load-timing=true` | measure the loading of sources |

A worker ignores an option it doesn't know. It refuses any other line it doesn't
know.

## Runs

A run is a script executed for a theory, which the script loads itself, as
[`run-action`](remote-builds.md#running-a-script-on-workers) does.
`run-action --export-only` writes and uploads the specs, and prints a line for each
target:

```text
<context> <run_key> <spec-sha256>
```

If a target is in neither the local nor the remote cache, the message says
`build it first`. The other targets are still exported and the exit status is 1.

### Run key

The key of a run is the SHA-256 of this text:

```text
holbuild-run-v1
toolchain=<sha256>
toolchain-exact=<sha256>
context=<theory>@<input_key>
context-input-layout=package-v1
script=<sha256>
support=<path>@<sha256>
run-input=<sha256, or run_key:output>
load=<library>@<input_key>
output=<name>
stage=<theory>@<input_key>
streams=true
```

- The context or a `stage` is `HOL:<name>` for a theory of HOL, and a library of HOL
  is just `load=<name>`. They need no key, because `toolchain` covers them.
- `toolchain-exact` and `streams` appear only with those options, and
  `context-input-layout` only if the context has extra inputs.
- `support` and `output` lines are sorted. `run-input` and `load` lines are in the
  order given.
- A `stage` that isn't available appears as `stage-omitted=<theory>`, without a key.
- The time limit isn't part of the key.

Runs that holbuild makes for its own fingerprint checks and probes have further
lines.

### Run spec

```text
holbuild-run-spec-v1
holbuild-version=<version>
holbuild-runtime=<sha256>
toolchain git=<url> rev=<commit> kernel=<variant>
run-key=<run_key>
context <theory> <stem> <input_key>
file context-script <path> <sha256> <size>
file input <path> <sha256> <size>
script <sha256> <size>
file support <path> <sha256> <size>
run-load <library, or HOLLIB:name>
output <name>
option streams=true
option timeout=<seconds>
run-text
<the run text, to the end>
```

It also has `file library`, `dep theory`, `order`, `lib` and `load` lines, as in an
action spec, for the context and the libraries.

- For a theory of HOL, the context line is `context HOL:<name>`.
- `file context-script` lines are the scripts of the context and of all theories it
  depends on. The context's own is first.
- `file input` lines are the context's extra inputs. Those of its ancestors aren't
  included.
- `file support` paths are relative to the script's directory.
- An option that the worker doesn't know is refused here.

### Result of a run

A run with `output` lines is stored like a theory, under the `ac-key` made from its
run key:

```text
holbuild-cache-action-v4
input_key=<run_key>
kind=run
parent <input_key>
blob output:<name> <sha256>
```

`parent` is the context, and is absent for a theory of HOL. The `blob` lines are
sorted by name. Only a script that ended normally and wrote all its outputs gets an
entry.

A run with `streams` has no entry. Its result names a file in the cache instead:

```text
holbuild-run-streams-v1
run-key=<run_key>
status=<exit N, or timeout>
stdout=<sha256>
stderr=<sha256>
```

It can also have the worker's paths, as `root=<path>` and `holdir=<path>`. A run that
timed out before it started has no such file; `run-action` then writes
`queued-timeout` to `STATUS` itself.

## exec-action

```sh
HOLBUILD_CACHE=/var/cache/holbuild holbuild --remote-cache https://cache.example.org \
  --max-heap 12000 --cooperate-dir /var/lib/holbuild/memory \
  exec-action SPEC-SHA256 --result result.txt --cache-limit-gb 200
```

This builds the theory, or runs the script, of the spec with that SHA-256. All it
needs comes from the remote cache. It publishes the result there, writes a
[record](#result-record) to `--result` or standard output, and exits.

- It needs the same release of holbuild as the one that made the spec.
- It accepts HOL only from repositories it trusts, by default the `develop` and
  `master` branches of HOL's own. `HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES` replaces
  that list with entries `URL=branch,branch`, separated by white space. `*` trusts
  every `https://` repository.
- It gets the HOL toolchain from the remote cache or builds it. It never builds a
  missing dependency, but reports it.
- If the result exists already, or an earlier build with the same text and the same
  contents of its dependencies does, it reports `cached`.
- If the remote cache doesn't answer, the action fails as `unavailable`. It isn't
  taken for a miss.

**The cache directory belongs to the worker.** Don't use it for other holbuild
commands. The action runs in `action` inside it, one at a time; a second
`exec-action` waits. Use the same path on every worker, because saved heaps contain
absolute paths. Containers on one machine can share `checkpoint-store` and
`hol-toolchains`, and then also `locks` and `action-locks`.

**Submitted code isn't confined.** It runs as the worker's user and can change
anything that user can, shared files included. Run workers only for people who trust
each other. See
[Action isolation](../remote-exec/README.md#action-isolation).

`--cache-limit-gb` is required. Before an action, `exec-action` removes the least
recently used toolchains and saved states until the directory fits in the limit less
a reserve (`--cache-reserve-gb`, a tenth by default). Cached theories go only if that
isn't enough or they take more than 5% of the limit. `--cache-min-free-gb` keeps
space free on the disk as well.

`man holbuild` lists the other options, among them `--ahead-parent`, which starts
loading before all parents are built.

## Result record

```text
holbuild-action-result-v1
spec=<sha256>
input-key=<input_key or run_key>
status=built|cached|failed
failure=<class>
missing=theory <input_key>
missing-more=theory <input_key>,blob <sha256>,...
memory-cause=poly-out-of-store|kernel-oom|both
detail=<message>
peak-rss-mb=<n>
wall-ms=<n>
phase-ms=<phase>:<n>,...
log=<sha256> <size>
log-inline=<hex>
```

Only lines that apply are present. Ignore lines you don't know.

| Line | Meaning |
|---|---|
| `status` | `built` also means that a script ran |
| `failure` | a class from [Exit statuses](#exit-statuses) |
| `missing`, `missing-more` | the first missing input, `theory` or `blob`, and the others |
| `memory-cause` | HOL's heap was full, the system killed a process, or both |
| `detail` | one line of up to 500 printable characters |
| `peak-rss-mb` | the most memory HOL used |
| `phase-ms` | where the time went. The phases can overlap, some values are counts, and the names can change |
| `log` | the log's SHA-256 in the cache, and its size |
| `log-inline` | the log itself, with `--inline-log`, if it has at most 64 KiB and the proof or script failed |
| `input-key` | empty if the spec couldn't be read |

Further lines are for the coordinator in `remote-exec`:

| Line | Meaning |
|---|---|
| `publication=pending`, `publication-scope=deps` | files are still being uploaded |
| `deps-heap`, `heap-key` | where the heap with the dependencies came from, and its key |
| `toolchain-exact` | the exact build of HOL |
| `outputs` | the outputs' digests, as JSON |
| `proof-source`, `proof-attempt` | what [calls](machine-interface.md#calling-a-solver) refer to |
| `scan-log` | where the parts of a failure scan are in the log |

`phase-ms` includes three numbers about a marked build: `checkpointsaves`, the states
it saved, and `keptfilebytes` and `kepthostbytes`, the space they take for this
checkout and on this machine.

## Exit statuses

| Status | Class | What to do |
|---|---|---|
| 0 | none: built or cached | |
| 1 | `proof`, `tactic-timeout`, `script`, `timeout` | nothing, it would fail again |
| 2 | `memory` | try with more memory |
| 3 | `input-missing` | provide the input, then try again |
| 3 | `publish`, `toolchain`, `disk`, `internal`, `unavailable` | try again |
| 3 | `ahead-abandoned` | try again without `--ahead-parent` |
| 4 | `spec-rejected` | nothing, unless the worker's release changes |

There may be no record with status 1 if the command line is wrong, and with status 3
if something fails before or after the action itself.

## The script's environment

A script run by `run-action` starts in its own directory, with its support files
beside it and the libraries of `--load` loaded. It loads the context theory itself.

| Variable | Value |
|---|---|
| `HOLBUILD_RUN_CONTEXT` | the theory, as `<package>:<name>` or `HOL:<name>` |
| `HOLBUILD_RUN_CONTEXT_KEY` | its input key, or the toolchain's key for a theory of HOL |
| `HOLBUILD_RUN_SOURCE` | its script. Extra inputs are where the script expects them. Empty if HOL has no script for it |
| `HOLBUILD_RUN_OUTPUT_DIR` | where to write each `--output` |
| `HOLBUILD_RUN_INPUT_DIR` | the files of `--input`, named `1`, `2` and so on; only set if there are any |
| `HOLBUILD_RUN_SCRATCH` | an empty directory for temporary files |
| `HOLBUILD_RUN_ROOT` | the directory with the context's `.holbuild` |

## Sharing heaps between workers

Loading a theory's dependencies often takes longer than building it. Workers can
share the state after loading them through the remote cache:

| Option | Shares |
|---|---|
| `--share-deps-heap` | states with the dependencies loaded |
| `--share-heaps` | those, and the states after each theorem and of failed proofs, so that an edited theory resumes on any worker |

Both need the same HOL, the same cache directory path, the same platform and the
same release on all workers. A state with dependencies loaded is published exactly as
it was before the script ran, while a script could tamper with the other states.
**Neither option makes a worker safe for people who don't trust each other**, since
submitted code isn't confined.

Before 0.14.99, holbuild published states without that check. Don't let workers use
a cache that such a release has published to.

The worker's output says what happened to each heap:

```text
holbuild shared-heap lookup theory=<theory> heap=<key> result=<result>
holbuild shared-heap publish theory=<theory> heap=<key> result=<result> checkpoints=<n>
```

| Lookup | Meaning |
|---|---|
| `hit`, `miss` | it was there, or not |
| `wait-hit`, `wait-miss`, `wait-timeout` | another worker was making it, and did, gave up, or took too long |
| `claimed` | another worker is making it, seen while loading ahead |
| `stale` | the entry was damaged or incomplete |
| `declined` | loading afresh was better |
| `unavailable`, `error` | the cache didn't answer, or something failed |

| Publish | Meaning |
|---|---|
| `published`, `present`, `restored` | published now, was there, or this action used it |
| `skipped-claimed` | another worker is publishing it |
| `refused`, `failed`, `unvalidated` | not allowed, failed, or the theory's outputs failed their checks |
| `none`, `non-target`, `no-checkpoint-saves` | there was nothing to publish |
