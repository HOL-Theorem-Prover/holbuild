# Machine interface

This page is for programs that call holbuild: editors, build services and proof
tools. `man holbuild` lists the options of each command.

- [Exit statuses](#exit-statuses)
- [JSON events of a build](#json-events-of-a-build)
- [Plans](#plans)
- [Running one theory](#running-one-theory)
- [Probe points](#probe-points)
- [Calling a solver](#calling-a-solver)
- [Command records](#command-records)
- [Checking a checkout from Python](#checking-a-checkout-from-python)

`holbuild --version --json` prints the release and the versions of the plan
(`machine_plan`) and of some internal formats. All formats grow: ignore events and
fields you don't know.

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | success |
| 1 | a failure: a proof, the command line, the project, or an interrupt |
| 4 | with [`HOLBUILD_NO_GENERATORS=1`](manifest.md#generated-sources): planning needs a generator that would have to run |
| 75 | with `--remote-only` or `buildhol --restore-only`: something would have to be built here. With `buildhol --restore-only --archive`, only a refused archive: it is damaged, or made for another toolchain or machine |

These commands differ:

| Command | Statuses |
|---|---|
| `check` | 0 if there is nothing to report, 1 if there is |
| `cancel-batch` | 75 if the coordinator didn't confirm it |
| `plan` | 3 if the HOL toolchain isn't ready, 4 if the request is wrong |
| `run-theory`, `run-script` | 1 the proof or script failed, 2 out of memory, 3 try again or interrupted, 4 the request is wrong |
| `run-action` | 0 [even if scripts failed](remote-builds.md#results), 75 if the coordinator couldn't finish |
| `exec-action` | [its own](worker-formats.md#exit-statuses) |
| `call` | 0 only if the solver returned |
| `run`, `repl` | 1 for any failure, whatever HOL's own status was, but 4 for a refused generator as above |

## JSON events of a build

`holbuild --json build` prints one JSON object per line on standard output. `check`
takes `--json` too. Most other commands refuse it, as do `--dry-run`, `--watch`,
`--trace-steps` and `--repl-on-failure`.

| `event` | When | Fields |
|---|---|---|
| `node_started` | a theory or module starts its ordinary build or publication | the node's |
| `build_attempt` | a local speculative theory attempt changes phase | the node's, `generation`, `phase`, `timestamp_ms`, and where applicable `duration_ms` and `detail` |
| `node_finished` | it is done | the node's, `outcome`, `finished`, `total`, and `built_remotely` if true |
| `node_failed` | it failed | the node's, `failure`, and `debug_artifacts` if kept |
| `node_skipped` | something it needs failed | the node's, `reason` |
| `waiting_for_memory` | it waits for [memory](building.md#sharing-a-machines-memory) | the node's, `detail` |
| `message` | other output, including that of remote builds | `stream`, `message` |
| `error` | the command failed | `message`, `failure`, and `debug_artifacts` if kept |
| `build_finished` | the end of the build, even if it failed | `elapsed_ms`, `total`, `built`, `from_cache`, `unchanged`, `from_remote` |
| `check_finished` | the end of `check` | `ok` |

- The node's fields are `key`, `target`, `package`, `source` (relative to the
  package) and `source_path` (absolute). `package` and `source` may be missing.
- `outcome` is `built`, `is up to date` or `restored from cache`.
- `debug_artifacts` has the path of a `log`. It appears only with
  `--retain-debug-artifacts`.
- The exit status says whether the build succeeded.
- `from_cache` counts all theories restored from a cache, and `from_remote` those of
  them that this build copied from the remote cache.

### Local pipelined attempts

`generation` identifies an attempt within the build. `timestamp_ms` is a Unix
timestamp. These events are flushed as they occur. An interrupted build may
have an incomplete attempt.

- `started` marks the HOL child launch. `script_started` measures startup and
  ancestor loading, including any load-ahead waits. A wait can also report
  `waiting_for_parent` and `parent_arrived` with the parent's name in `detail`.
- `script_finished` measures script execution and `export_finished` reports the
  export that precedes deferred proofs. `execution_finished` marks the end of
  the HOL child, including deferred proofs and finalization after export.
  Missing phase boundaries can occur when a child stops early.
- `commit_ready` marks when a finished result can enter the commit queue.
  `commit_started` measures time in that queue. `publishing` and `published`
  bracket installation and cache publication for the staged result.
- `failed`, `abandoned` and `discarded` give the attempt's outcome in the
  respective cases, with a reason in `detail`. A completed speculative
  execution only counts as a built theory when the normal node result is
  emitted. An ordinary build, including a plain retry, uses the node events.

### Failures

`failure` always has a `kind`:

- in local builds `proof_failure`, `tactic_timeout`, `termination_failure`,
  `parse_error`, `type_error`, `child_failure`, `internal` or `unknown`
- from a worker also [its classes](worker-formats.md#exit-statuses)

It may have `theorem`, `source_file`, `source_line`, `plan_position`,
`input_goal_count` and `top_goal_preview_bytes`. `top_goal_truncated` says that the
goal was cut.

With [`--scan-failures`](proofs.md#finding-more-than-one-failure) there is also an
event `proof_failure` for each failure, as soon as it is found:

| Field | Meaning |
|---|---|
| `source_file`, `source_line`, `source_column` | where it failed |
| `theorem`, `declaration_line`, `declaration_start` | in which theorem, and where that starts |
| `tactic`, `tactic_start`, `tactic_end` | the step |
| `error`, `goal_log` | HOL's message, and the goals |
| `exception` | `origin_structure`, `origin_function` and `message`, if HOL gave them |
| `assumed` | failed theorems that were assumed |
| `timestamp_us`, `elapsed_us` | when it was found, and after how long |

Lines count from 1, and `_start` and `_end` are byte offsets. The final `failure` has
the same rows in `additional_failures`, why the scan ended in `scan_stop`, and how many
rows were left out in `additional_failures_omitted`. In a remote build each event also has
`batch_id`, `input_key` and `attempt_token`.

## Plans

```sh
holbuild plan --json MyTheory > plan.json
```

A plan lists the theories a build would involve, with their sources, dependencies
and keys. It builds nothing, and HOL must have been built already (`buildhol`). The
manual page describes its parts. The loads before a theory's script leave out the
modules that `buildhol` found loaded in every HOL session. Planning runs the
[generators in the manifest](manifest.md#generated-sources) whose outputs it needs and
that aren't up to date.

`api_version` is 3. To make a plan smaller, its tables refer to two arrays by
position, counting from 0: `strings`, and `lists`, whose rows are positions in
`strings`. The parts `request`, `config_environment` and `toolchain` have ordinary
values.

| Value | How to read it |
|---|---|
| text in `nodes`, `records`, `entry_sources`, `guards`, `load_index` | a position in `strings` |
| an entry of `roots` or `split_libraries` | a position in `strings` |
| an ordered list of texts there | a position in `lists` |
| an edge of a node | a position in `nodes` |
| the edges of a record | a position in `lists`; the texts are keys of records |
| `facts.dependencies` of a source | an array of positions in `lists` |
| an entry of `action.deps` | a position in `strings` for a dependency from outside, or two for the key and name of a record |

`load_index` is null if `--load-index-out` writes it to a file. `roots` has the keys of
the records you asked for, in order. A positional library target is a source root.
The node array includes its required project theories and can be empty when the
library has none. The library itself has no node. `split_libraries` names the libraries whose `.sml`
and `.sig` are in different directories, and the modules that a built theory generated.

A node with `pipeline` may be [pipelined](proofs.md#pipelined-builds) by whoever runs the
plan. `target` marks the theories you named, or if you named none, the roots in the
manifests of the project and its dependencies, or else every theory of the project. A
target can have both, unless the plan scans for failures. To save its checkpoints, run it
with its descriptor, `--session-checkpoints` or `--checkpoint-target`.
To pipeline it, add `--failed-prefix-only`, which a plan made with `--no-checkpoint-saves`
or `--skip-checkpoints` doesn't need.

A node's `descriptor` is what `run-theory --descriptor` takes. To write it to a file,
go through its rows:

1. Look up the first element in `strings`.
2. In a row that starts with `L`, look up each other element in `lists` and join that
   list's texts with byte `0x02`. In any other row, look them up in `strings`.
3. Join the fields of the row, the first included, with byte `0x01`, and add a
   newline.

### When theories write files that others read

Planning runs no theories, so `plan --json` refuses a target if something in the plan
needs a file that a theory in the plan writes: a module that it loads or names, even if
the file isn't there yet, or an input that it [declares](manifest.md#files-a-script-writes).
It also refuses if a `[[generate]]` command has such an input, used or not. The message
says what needs the file. Without targets the plan has every source of a project that
sets no `roots`, so also a generated one that is there.

With `--generated-inputs` it plans from the generated files that are there, for a
program that runs those theories itself and then plans again. Give the option to
`run-theory` and `run-script` too, so that they leave these files as they are.

The plan then has two more fields:

- `generators` has a row for each theory that writes such files. `outputs` gives the
  `declaration` and `path` of each file, and `waits` names the other generators whose
  files it, or a theory it depends on, may read. Texts are positions in `strings`.
- `complete` is false if a file that a theory declares it reads hasn't been written
  yet. The plan then covers only the generators that don't depend on such a file, and
  their dependencies, and `--base-slice` can't start from it. If there are none,
  planning fails.

Run the generators whose `waits` are all settled, meaning their files won't change any
more, then plan again:

- A generator named in `waits` but missing from the plan isn't settled.
- `waits` goes by the names in a script, so generators can seem to wait for each other.
  When each of them does, run them all.
- Generators can keep changing each other's files, so limit the rounds.
- `complete` doesn't cover SML sources. Check that every file in `outputs` exists.

Read a generated file by its declared name. Once the file is written, planning fails if
it reads it under another name, through a symbolic link for example. Before that, planning
doesn't see it under such a name: it reports a named file as missing, and `generators`
leaves out the theory that writes a file a directory or glob would find. `run-theory`
gives a theory only the files that its plan found, so its result fits its input key.

When `check` builds a theory or takes it from a cache, it replaces a generated file that
differs from what the theory writes. If the theory is up to date, an edited file stays.
`--keep-generated FILE=KEY` keeps an edited one while `KEY` is still the theory's input
key. A fresh `check` can fail when generators read each other's files or a theory names
a file that isn't there yet: build the theories that write them first.

### After an edit

`plan --json --base-slice FILE` plans again from part of an earlier plan and the files
that changed, which is quicker in a large project. The slice has expanded texts
instead of positions, and so does the answer. An answer of type `fallback` means that
a full plan is needed. `man holbuild` says what the slice must contain.

An edit of a file that isn't in the earlier plan can be skipped, if that plan has
`unplanned_edits` set to true. Then add `"planned": false` to the file's entry in
`changes`. The answer is still a `fallback` without it, for a file that was added or
deleted, and for manifests, configuration, files of generators, links and anything
under `.holbuild` or HOLDIR. The field is false when a dependency could read files of
your project, for example one that you replaced with a local path.

A file that couldn't be read for the earlier plan counts as added, and one that can't
be read now as deleted.

If the edit changes dependencies, the `reason` is `dependency_facts_changed`. If the
earlier plan has `generators`, make a full plan. The answer stays the same if a theory in
it writes SML sources. Otherwise run the command again from
the root of the snapshot. Give it the tables that the earlier plan
wrote as `--base-load-index` and `--base-plan-deps`, and add `--plan-deps-delta-out`.
An answer of type `need_sources` has the `paths` of files that the slice lacks: add
them and run it again.
The answer then also has the records and nodes that are new to the plan. To apply it:

1. Replace and add rows by their keys.
2. Put the records in order by walking their edges depth first from `roots`, with
   dependencies first. Drop the rows that the walk doesn't reach.
3. Take the edges of each node from those of its record, looking through libraries.

The guards stay as they are.

## Running one theory

`run-theory` runs a single theory from a plan and reports on a file descriptor of your
choice:

```sh
holbuild run-theory --target MyTheory --input-key KEY --event-fd 3 3> events.jsonl
```

`KEY` is the theory's input key in the current plan. The theories it depends on must be in
the project or the local cache. It never uses the network.

Events have a `type`:

| `type` | Meaning |
|---|---|
| `deps_loaded` | the dependencies are loaded |
| `verdict` | whether the script passes |
| `outputs` | the theory is stored and can be used |
| `failed` | the run ended without storing it |
| `proof_failure`, `point_ready` | from a scan, as in a build |
| `outline_ready` | the theory can be loaded by its children before its proofs are checked |
| `failed_prefix_saved` | with `--failed-prefix-only`, a failed proof's state is ready for the next run |
| `abandoned` | it was cancelled, or was started before its parents were ready and can't go on; `why` says which |
| `incremental_fallback` | a run from saved state isn't possible; run it with everything it needs. In `timings`, `rstmodrejn` counts the saved states refused for a missing or changed theory module |
| `prepared_state` | `--prepare` is about to add a state by renaming the file `pending`; with its `boundary`, `bytes`, `replayed_us` and `save_us` |
| `preparation` | `--prepare` is over; `result` is `finished`, `unused` if nothing was worth saving, or `stale` if the saved states aren't this script's or a newer run replaced them |
| `cone_index` | the index asked for with `--write-cone-index` is ready |
| `modules_need` | [theory modules](#sharing-theory-modules) that the cache lacks |
| `tool_cache_need`, `tool_cache_written` | files that you can keep elsewhere |

**Wait for `outputs` before using the theory.** A passing `verdict` can still be
followed by `failed`.

A script can load a theory that the plan doesn't know, by a name it computes. If HOL
doesn't have that theory either, a run with `--descriptor` and `--plan-deps-key` treats
it like this. A script that fails gets its `verdict`, with no `probe_points` and no
`proof_source`, and the run keeps none of its states. A script that passes gets no
`verdict`: the run ends with `failed` of kind `rejected` and stores nothing.

A `verdict` has:

| Field | Meaning |
|---|---|
| `ok` | whether it passed |
| `failure` | null, `proof`, `tactic_timeout`, `timeout`, `memory`, `rejected`, `disk`, `publish` or `infra` |
| `failure_kind` | only if `failure` is `proof`: `parse_error`, `type_error`, `termination_failure`, `proof_failure`, `child_failure` or `unknown`, as in [Failures](#failures) |
| `detail` | a message |
| `proof_failure` | the failed proof, with the fields above; texts over 256 KiB are cut |
| `probe_points` | [handles](#probe-points) |
| `proof_source` | `file` and `deps`, which name the checked script in a [call](#calls-without-a-saved-state); null without `--probes-may-follow` |
| `resume_kind` | where it started: `deps`, `failed_prefix` or `context` |
| `hol_started_at_ms`, `hol_start_ms`, `replay_ms`, `proof_exec_us`, `required_steps_ms`, `timings` | times; null if HOL didn't run |
| `run_id` | identifier of the recorded proof-executions block in the log, when one exists |
| `execution_rows` | the corresponding step timing rows, with `--session-checkpoints` and a `run_id` |
| `toolchain_exact` | the exact HOL toolchain used for the recorded execution, with `--session-checkpoints` and a `run_id` |

With `HOLBUILD_INTERNAL_MISMATCH_HINTS=1`, `proof_failure` may include a `notes` array.
Each note has `kind` (`lookalike`, `hidden_tyvar` or `match_mismatch`), `text`,
`sibling_index` and `sibling_count` (goals numbered from 1), and `slice_sha256`,
the digest of the displayed goal with CRLF normalized and trailing blank lines
removed. An early verdict precedes the search. The final `failed` event includes
`proof_failure` if notes are available. Scan rows can carry notes in
`additional_failures` once the scan ends.

In a passing pipelined verdict, `timings.loadparentwait` measures time waiting
for parent files during HOL load, in milliseconds. It is included in
`timings.holload`. `timings.finalswait` measures the wait for final parents
after HOL finished, also in milliseconds. Each field appears only when it
measures a positive number of milliseconds.

`outputs` has `input_key`, `manifest_sha256`, `cutoff` with the digests of the outputs,
`wall_ms`, `export_ms` and `peak_rss_mb`. `failed` has `kind`, `detail`, `missing` and
`memory_cause`.

### Editing a theory again and again

- `--session-checkpoints DIR` keeps states in `DIR` for the next run. After a failure,
  wait for `failed` before you start it, because states may still be written after the
  `verdict`.
  A run with `--force=theory` resumes from no states, but keeps its own.
  A run resumes only from states made with the same `--tool-cache-dir` and
  `--scratch-input`. A run with `--no-checkpoint-saves`, and without `--probes-may-follow`
  or `--scan-failures`, resumes only from states made with neither, whatever it has itself.
- `--failed-prefix-only` with `--session-checkpoints DIR` resumes from the states in
  `DIR` but saves only a failed proof, for a theory that you don't expect to edit
  next. A run that passes saves nothing and leaves `DIR` as it was. If a failed proof's
  state was saved, `failed_prefix_saved` comes before `failed`, and its `source_sha256`
  is the `--edit-base-sha` for the next run. Otherwise keep the one you have. A theory that
  takes no checkpoints, like those of a dependency package by default, never saves one.
  Without a directory, a failed proof's state stays in the project, as in a local build.
  Either way a target with `pipeline` in the plan can then be
  [pipelined](proofs.md#pipelined-builds).
- `--probes-may-follow` keeps the states of failed steps and puts their handles in the
  verdict.
- `--edit-base-sha SHA256` names the script you ran last, to resume from its states.
  If they don't fit, the script runs from the start. A proof that already timed out isn't
  started again at the step that failed, but from an earlier state or the start, until
  you change the proof or its time limits.
- `--first-changed-byte N` says where the edit begins. `required_steps_ms` then counts
  the steps after it. An offset beyond the end is refused.
- `--descriptor FILE --cone-index PATH --holdir PATH` runs a script in a directory that
  has only the script and its declared inputs. The index comes from an earlier full
  run with `--write-cone-index`.
- `--confirm-descriptor FILE` on a run with `--deps-output-key` and `--control-fd` loads
  HOL while you still plan the edit. Pass the descriptor of an earlier plan with
  `--descriptor` and put the edited script in place. HOL loads its saved state and waits
  before the script. Write the new descriptor to `FILE` and send
  `{"type":"descriptor_ready","key":"SHA256"}` with the file's digest. The run goes on if
  only the script changed since the earlier plan, and if it's the script that this run
  read. Otherwise it ends with `incremental_fallback` and the reason `plan_not_confirmed`.
  Then it has stored nothing and given no verdict, and you start the run again with the
  new descriptor. To drop it yourself, send `{"type":"cancel"}`. It can't be combined with
  `--late-parent`, `--force=theory`, `--tool-cache-dir`, `--prepare`,
  `--failed-prefix-only` or `--scan-failures`.
- `--call FILE --results-fd N` runs a [solver](#calls-without-a-saved-state) at places
  in the script instead of checking it.
- `--prepare` on a run with `--deps-output-key` and `--session-checkpoints` replays the
  script you ran last instead of checking it, and saves more states where replay takes
  longest. The next edit then resumes closer to its change. It takes no edit options or
  `--failed-prefix-only`, gives no verdict, and refuses a descriptor planned to save no
  checkpoints. You can kill it at any time: a state is added whole or not at all. Kill
  it before you check the theory again in the same directory, or that check waits until
  it ends.

With `--control-fd`, you can also send lines to a run, for example `{"type":"cancel"}`.
`run-script` runs a script in a theory's context and has its own events. `man holbuild`
describes both.

### Sharing theory modules

HOL loads a theory faster from a module, a ready-made file in the cache. `run-theory`
reads modules and writes none. If some are missing when it's about to load the
theory's parents, it sends one `modules_need` event and goes on without them. The event
has the cache's module `store`, the `key` and `name` of each missing module, the run's
`holdir` and a `list` file. It may leave out a theory that is reached only through a
library.

holbuild's own proof code is a module too. Without it, each run that starts from saved
dependencies first compiles that code, which takes about a second. If it's missing, the
event has `"proof_runtime": true`. `modules` is then empty if no theory module is
missing. A run that hasn't sent the event looks for this module again just before its
verdict, because a run from saved dependencies loads no parents.

After the run, write them in the same directory:

```sh
holbuild --holdir PATH write-modules --list FILE --event-fd 3 3> modules.jsonl
```

A `modules_written` event names each new file and its key. One call writes up to a
limit. Keep the directory and HOL until it ends: if a file it needs is gone, it may
write nothing, and the exit status is still 0. A key means the same module on every
machine with exactly the same HOL at the same path, so you can copy the files between
them.

The command also stores the proof code's module if it's missing. `modules_written` doesn't
name that file.

## Probe points

`build --probes-may-follow` marks the targets, for a program that wants to try tactics
where a proof failed or has a gap. For each failed step and each `cheat` it prints a
**handle** on standard output:

```text
holbuild probe-point	theory=My	decl=my_theorem	decl_start=1042	…
```

After those words come `key=value` fields, separated by tabs:

| Field | Meaning |
|---|---|
| `theory`, `decl`, `decl_start` | the theory's name without `Theory`, the declaration, and its byte offset in the script |
| `path`, `span`, `visit` | the step, its range in the tactic's text, and which time it ran, from 1 |
| `each` | how many goals each `each:` step in `path` ran over, outermost first, comma-separated. Only on `failed`, `step` and `hole` handles inside an `each:`, and left out when not known, as on a `note=construction` failure |
| `kind` | `failed`, `hole` (a `cheat`), `continuation`, `step` or `scan-failed` |
| `goals`, `goal` | how many goals the step works on, and the first, with `\n`, `\t`, `\r` and `\\` escaped, up to 64 KiB |
| `file`, `deps`, `runtime`, `family`, `action`, `attempt`, `lease` | which build it belongs to; `lease` only on a fleet |
| `point`, `gen`, `state` | the point, its saved state, and `saved` or `none` |
| `note` | more about where the state is |

Keep the line as it is, since commands take the whole of it. The build's log has the
handles too, between `holbuild probe-points:` and `holbuild probe-points-end`.

- A `cheat` that is a step has a saved state each time it runs. One inside a larger
  tactic has a handle without a state.
- If a step fails inside `TRY` or a choice, there can also be a `continuation` handle for
  the tactic around it.
- `call` doesn't take a `continuation` handle.
- A handle can be printed while its state is still being saved. `call` waits for it.
- There are none for proofs inside `local`, or for `store_thm` and `prove`.
- A local marked build runs every proof. A theory from a cache runs none and has no handles.
- A fleet build can start from a state that an earlier marked build of the same checkout
  saved. Neither of the two may have extra inputs or outputs, a tool cache or scratch
  inputs. It still prints the handles of all holes and failed steps, including holes before the place it
  started from. If it can't bring along a hole's saved state, it replays in full.

Marking is refused with `--no-checkpoint-saves`, `--skip-proof-steps`, `--trknl`,
`--attach` and `--detach`, and for `impure` targets. In a remote build,
holbuild fails if it can't get the handles of a marked target; it doesn't build it
here. States stay in the
[checkpoint store](proofs.md#sharing-between-checkouts) until it is cleaned.

With `--scan-failures` and `--json`, an event `point_ready` gives the `handle` of each
failure as soon as its state can be used, and its `failure_index`, counted from 0. The
handles of failures after the first have the kind `scan-failed` and are only for `call`.

A fleet build's `point_ready` also gives what a caller needs to start a solver
before the build finishes:

- `call_coordinator`, the coordinator URL, and `call_curl_config`, the absolute
  path to the coordinator's curl config file when configured. Both are omitted if
  the URL is unsuitable for a call, for example if it contains embedded
  credentials.
- `toolchain_exact`, the exact HOL toolchain of the worker that saved the point.
  Give it to `run-action --toolchain-exact` to compile the call's modules for
  that worker. It is omitted if the worker didn't report it.

These strings match the build's [command record](#command-records), where
`toolchain_exact` is that of the action in `fleet_actions`. Local builds have none
of these fields.

## Calling a solver

`holbuild call` starts HOL in a saved proof state and runs a compiled SML function
there. Run it in the project that printed the handle:

```sh
holbuild call --request request.txt --results results.txt
```

For a handle from a fleet, add `--build-record FILE` with the build's
[command record](#command-records), which names the coordinator and its credentials, or
`--remote-exec URL`. When calling from a live `point_ready` event, pass
`call_coordinator` as that URL and set `HOLBUILD_REMOTE_EXEC_CURL_CONFIG` to
`call_curl_config` if present. The credentials file may hold only `header` lines.
The fleet takes the files from the remote cache. A program that
makes many calls can use the [HTTP protocol](../remote-exec/CALLS.md) directly.

### Request

The first line is `holbuild-call-request-v1`. Each other line is `KEY=VALUE`:

| Key | Value |
|---|---|
| `invocation` | an identifier of your choice, repeated in the results |
| `handle` | the whole handle |
| `file`, `deps` | the same as in the handle, or as `checked-file` and `checked-deps` below |
| `entry` | the function, as `Structure.function` |
| `arguments` | SHA-256 of the text to pass to it |
| `module`, `read-only`, `data` | `SHA256 NAME`, once for each file. They are put in `files/NAME`, and modules are loaded in this order |
| `producer-module`, `producer-read-only`, `producer-data` | `RUN_KEY OUTPUT NAME`: the same, for an output of `run-action` |
| `cores` | how many cores it may use, 1 by default |
| `limits` | a text of its own |
| `wall` | seconds it may take, waiting included |
| `checkout` | needed on a fleet for points of a scan |

Files are named by content. Put them in the local cache as `blobs/SHA256`, or for a
fleet in the remote cache. Names are single path components, all different.
Each call gets its own writable copy of a `data` file. A module or `read-only` file
can't be written: holbuild links it from the cache, so use `read-only` for a large file
that the function only reads. holbuild never loads a `read-only` file itself, but a
module may open it while it loads. Leave a file that you put in the cache yourself
writable: the first call that names it checks it and makes it read-only. A symlink there
is followed, and its file is copied and checked for each call. If a linked file is
removed from the cache while the call needs it, the call ends as `unavailable`.

A handle without a saved state makes holbuild run the script up to that point first.
So does a fleet's `before` handle with a `replay` field when the fleet can't open or load its state.
Instead of a handle, you can name places in a script that a marked build has run:

| Key | Value |
|---|---|
| `location` | `end`, `before BYTE`, `hole START PATH SPAN VISIT` or `step START PATH SPAN VISIT`, see [the protocol](../remote-exec/CALLS.md#submit) |
| `action`, `attempt` | `input_key` and `proof_lease` from `local_actions[].action` in the build's command record |
| `checked-file`, `checked-deps` | `file` and `deps` from `proof_source` there |
| `statement` | SHA-256 of a term to prove instead |
| `placeholders` | `true` to skip the earlier proofs |

Only `before` can be repeated, in increasing order, and only `before` can be used
with `statement` or `placeholders`. A location needs the build's cache entry, so it
doesn't work after `--no-cache`.

### The function

It has the type `HolbuildCall.input -> unit`, from `sml/call_runtime.sml`:

```sml
type goal = {goal : Abbrev.goal, focused : bool}
type result = {checked : bool, text : string}
type input =
  {goals : goal list, statement : Abbrev.goal, arguments : string,
   emit : result -> unit}
```

- `focused` marks the goals that the step works on.
- `emit` returns once the result is safely stored in the results file. Use
  `checked = true` only for a result that the function has verified.
- `HolbuildCall.cores ()` and `HolbuildCall.limits ()` return what the request said.
- At a point of a scan, `HolbuildCall.scan_provenance ()` returns the theorems that were
  assumed or skipped.

Compile it against the same HOL. With `PolyML.SaveState.saveDependentModule`, list the
base state's identifier from `PolyML.SaveState.showHierarchyWithIds ()` as a dependency
with an empty path, so that its terms have the same type as HOL's.

### Results

The results file is a sequence of frames. Each is a line `TAG LENGTH`, then exactly
`LENGTH` bytes:

| Tag | Contents |
|---|---|
| `invocation` | the request's; always first |
| `candidate`, `checked` | a result. At a point of a scan, it is JSON with `text` and `provenance` |
| `saved` | the handle of a state saved on the way |
| `replay-us` | microseconds spent getting to the point |
| `place` | only from `run-theory`: the step or hole it [stopped at](#calls-without-a-saved-state) |
| `refused` | an earlier theorem whose proof failed on the way |
| `status` | how it ended; always last in a results file |

| Status | Meaning |
|---|---|
| `completed` | the function returned |
| `cancelled`, `interrupted`, `limit` | stopped by SIGTERM, by SIGINT, or after `wall` seconds |
| `memory-refused` | not enough memory |
| `unavailable WHY` | the state or a required input is unavailable |
| `stale` | the theory was checked again since the scan |
| `refused NAME` | a theorem before the point failed |
| `failed WHY` | the function raised an exception, or HOL ended |
| `fallback KIND WHY` | only from `run-theory`: saved states aren't enough, see [below](#calls-without-a-saved-state) |

If you stop a call, it still writes what it has, for up to two seconds, and the status.
A second call that uses the same results file fails.

### From a program that starts calls

These options work only for local calls:

- `--results-fd N`, instead of `--results`, writes the frames to the open descriptor
  `N`, 3 or above, and makes it non-blocking. After `status` comes a frame
  `phases`, a JSON list like `client_phases` in a [command record](#command-records).
  The call writes a command record only if `HOLBUILD_COMMAND_RECORD` asks for one.
- With `--results-fd`, `emit` returns once the result is written whole, so a slow reader
  holds the function up. After a cancel or the `wall` limit, the reader has two seconds
  to take a waiting frame. Then the call ends without its last frames, possibly in the
  middle of one, and its exit status isn't 0.
- The state before a declaration is optional. If there is no room to begin its `saved`
  frame, the call waits until the `wall` limit, or ten seconds after the function's end
  without one, and then goes on without the frame. If the status isn't `completed`, it waits
  at most two seconds. After a cancel or at the `wall` limit, it doesn't wait. A frame that
  has begun is finished like any other.
- `--session-checkpoints DIR` finds the state in the directory where
  `run-theory --session-checkpoints DIR` saved it.
- The global option `--holdir PATH` names a toolchain that is ready in the local cache.
  The call then needs no project. Add `--trknl` if that toolchain traces proofs.

### Calls without a saved state

`run-theory` can run a call at places that a checked script has no saved state for. It
needs no project, build record or cache entry of the build:

```sh
holbuild run-theory --descriptor FILE --holdir PATH --session-checkpoints DIR \
  --cone-index-dir CONES --deps-output-key KEY --call request.txt --results-fd 3
```

The descriptor must come from a plan with `--probes-may-follow`. The request names places
with `location`, and has no `action` or `attempt`. Its `file` and `deps`, and
`checked-file` and `checked-deps`, are those of `proof_source` in the verdict of the run
that checked the script. Give the same `--tool-cache-dir` and `--scratch-input` as in that
run, and the same environment: a saved state keeps what the script has read from it.

For a `step` or `hole`, or a handle without a saved state, a frame `place` before `status`
has the [handle](#probe-points) of the point where the function ran, with `state=none`. It
tells the step's path, visit and goals when you named it by a span. It then also has that
span and visit as `asked_span` and `asked_visit`, and as a `handle` it gets to the same
point. There is none if the call didn't get there, or if it ends as `unavailable`.

After the answer, the call saves the state at that point, or before each `before` place,
in `DIR` for later calls there:

- Its handle comes in a `saved` frame after `phases`. `status` and `phases` don't wait
  for it, so the results are complete once you have read them. The process ends when the
  states are saved, at most ten seconds later, or at the `wall` limit. If the status
  isn't `completed`, saving takes at most two seconds, also past that limit. If a state
  can't be saved, or its frame not written whole, the frame is missing and nothing else
  changes.
- The handle has only `kind`, `decl_start`, `file`, `deps`, `runtime`, `point`, `gen` and
  `state`, so that a pipe takes the frame in one write. Its `kind` is `before` for every
  place. The descriptor must be a pipe, or a file that is written at its end: others get no
  such frame.
- Use it with [`holbuild call`](#from-a-program-that-starts-calls) and
  `--session-checkpoints DIR`. That call replays nothing. Its function can't open the
  script by its absolute path.
- There is no such frame with `placeholders`, or for a script with extra inputs or
  outputs, a tool cache or scratch inputs. There is none either unless `DIR` holds the
  recorded states of a check with `--probes-may-follow` of the same script with the same
  inputs. Such a check of another version takes the place of the last one.

With `--deps-output-key` or `--cone-index`, the run has only the script and its declared
inputs. If that isn't enough, it writes no results, and the status is `fallback` with
what is missing:

| `KIND` | Missing |
|---|---|
| `cone` | the index of the dependencies, or it doesn't fit, or a parent theory has changed |
| `state` | a saved state to start from |
| `replay` | possibly a dependency's file: HOL ended or failed before it reached the place, or a `load` found no file, even if the script handled that |

Then make the same call with `--plan-deps-key KEY` instead, which restores the
dependencies from the cache.

## Command records

Every build leaves a JSON file in `.holbuild/commands/`, and `call --results`
leaves one in `RESULTS.command.json`. To choose the file yourself, set
`HOLBUILD_COMMAND_RECORD`, and set `HOLBUILD_COMMAND_RECORD_PID` to the process ID that
holbuild will have. Commands that holbuild starts don't match that and leave the file
alone.

| Field | Contents |
|---|---|
| `schema`, `version` | `holbuild-command-v1`, and holbuild's version |
| `kind` | `call`, if it isn't a build |
| `started_at_ms`, `ended_at_ms`, `exit_code` | the command |
| `local_outcomes` | how many theories were `built`, `restored_local`, `restored_remote`, `up_to_date` |
| `local_hol_starts` | how often HOL was started here |
| `failures`, `first_failure_at_ms` | up to 20, with `theory`, `kind`, `theorem`, `line`, `error` |
| `plans` | what changed since the last build in this checkout: `changed_sources`, `newly_observed_sources`, and for each changed source the number of `affected_theories_in_plan`; `source_hashes_complete` is false if a source's hash wasn't known |
| `client_phases` | steps of the command, with start and end |
| `local_actions` | marked theories, for `location` requests |
| `fleet_submissions`, `fleet_follows`, `fleet_batches` | batches: when they were accepted, when they were followed, and their numbers |
| `fleet_actions` | what the coordinator said about each action, with the worker's timings |
| `fleet_history_complete` | false after a remote build, since retries can be missing |
| `resubmit_shadow` | whether [the quick way](remote-builds.md#checking-one-theory-quickly) was used: `state` is `submitted`, or `declined` with a `reason`; `fast_ms` is the time it took to prepare |
| `call_coordinator`, `call_curl_config` | for `call --build-record` |
| `call_id`, `call_cursor` | a call on a fleet, to continue with the HTTP protocol |

The times of a worker's phases overlap, so their sum isn't the time that passed.

## Checking a checkout from Python

A marked build of one theory keeps a record of all it depended on. A program can check
in its own process that nothing but the script has changed since, without starting
holbuild:

```sh
pip install ./python
```

```python
from pathlib import Path
from holbuild_checkout import validate_checkout

record = validate_checkout(
    Path("."),
    script=Path("src/MyScript.sml"),
    executable=Path("/usr/local/bin/holbuild"),
    argv=["build", "--probes-may-follow", "MyTheory"],
)
```

Give the exact arguments of that build. The result is `None` if something changed or
can't be verified, for example because `poly` is a wrapper script. Then build as usual.
Otherwise the record can go into an
[edit check](../remote-exec/CALLS.md#edit-check-receipts), for which the module has
`edit_check_request` and `validate_edit_check_result`.

The log from an ordinary marked build can include a named declaration timing block
for its proof attempt. Read it with `DeclarationRun.from_log(log, run_id=attempt)`.
An edit check can include the same block in `declaration_rows`. Pass that field to
`EditCheckResult` and call `declaration_timings(record)` to read it after checkout
validation. Each row gives a kind, name or source label, start and end bytes,
elapsed microseconds and whether the declaration finished. A compound `val`
pattern uses its source text as the label, with whitespace collapsed and long
labels shortened. A restored declaration has no elapsed time. An absent,
malformed or truncated block is unavailable.

Measured declarations can also have `cpu_us` and `gc_us`. Pass the edit's
optional `declaration_cpu_rows` to `EditCheckResult` with `declaration_rows`.
`DeclarationRun.from_log` reads the separate CPU block from an ordinary log.
The process CPU measurement includes garbage collection and any checkpoint
saving inside the declaration. The elapsed measurement excludes checkpoint
saving. When the CPU sample is unavailable, the elapsed row remains readable.

`deducted_script_time_us(run.timings, first_changed_byte)` sums eligible non-proof
declarations starting at or after the change, or returns `None` if a needed duration
is unavailable or a declaration is unfinished. Apply the deduction to passing
checks only.

There is no record after `--no-cache`. As with
[the plan record](caches.md#the-plan-record), files added by hand to a pinned
dependency go unnoticed. The script's own dependencies aren't checked either.
