# Building on remote workers

holbuild can send theories to a coordinator, which has them built by workers on
other machines. This page is about using one. To run your own, see
[`remote-exec/`](../remote-exec/README.md).

- [Building](#building)
- [When something fails](#when-something-fails)
- [Leaving and coming back](#leaving-and-coming-back)
- [Which work goes first](#which-work-goes-first)
- [Checking one theory quickly](#checking-one-theory-quickly)
- [Running a script on workers](#running-a-script-on-workers)

## Building

Files travel through a [remote cache](caches.md#the-remote-cache), so you need one
that the workers use too:

```sh
holbuild --remote-cache https://cache.example.org \
  build --remote-exec https://exec.example.org MyTheory
```

holbuild plans the build here and works out which theories are neither built here
nor in the cache. It uploads their sources, and submits them together as a batch.
Until then it shows its progress on standard error:

```text
checking remote cache: 120/300 theories
uploading to remote cache: 40/85 files
```

Then it prints each theory's state as it changes. Finished theories are restored from the
cache. The workers' logs go where a local build puts them,
`.holbuild/logs/current/<package>/<theory>/build.log`. At the end it says

```text
holbuild: remote execution: remote workers finished 3 of 3 theories
```

A theory with `--force` or `--trace-steps` goes to the workers even if it is in the
cache. `--max-heap` applies on the workers; without it they use their own limit.

If the coordinator needs a token, put it in a file in curl's configuration syntax,
and name the file in `HOLBUILD_REMOTE_EXEC_CURL_CONFIG`:

```text
header = "Authorization: Bearer <token>"
```

`run`, `repl`, `heap`, `executable`, `check` and `export --build` also take
`--remote-exec` for the theories they need. HOL itself, for `run` and `repl`, still
starts on your machine.

What holbuild uploaded or saw in the cache is noted in `remote-ledger` in the cache
directory for up to 12 hours, so that it needn't ask again.

## When something fails

If a proof fails on a worker, it would fail here too. holbuild prints the failure as
for a local build, restores the theories that succeeded and exits with status 1. As
in a local build, theories that don't depend on the failed one are still built,
unless you give `--fail-fast`. If the log of the failed proof can't be fetched,
holbuild builds that theory locally to show you the failure.

If anything else goes wrong, holbuild builds locally instead. The coordinator may
be unreachable or refuse the batch, someone may cancel it, or a worker may break
down. Only a build [marked for probing](machine-interface.md#probe-points) fails
instead, if the workers ran it but its logs can't be fetched. If the coordinator
answers with status 429 or 5xx, or the connection breaks while holbuild follows the
batch, it first tries again for about six minutes. With `--remote-only` and
`--detach` it does so for an unreachable coordinator too.

`--remote-only` forbids local builds. Where one would be needed, holbuild exits with
status 75 instead, so that a script can tell this from a failed proof:

| Status | Meaning |
|---|---|
| 0 | everything was built or restored |
| 1 | a proof failed, the command or project is wrong, someone cancelled the batch, or you interrupted the build |
| 75 | the build would have had to continue locally, if only to show why a proof failed |

HOL itself isn't built on workers. With `--remote-only` it must already be on your
machine. `holbuild buildhol --restore-only --remote-only` gets it from the remote
cache without starting it. holbuild then starts no HOL on your machine, but the
[generators](manifest.md#generated-sources) in your manifest are commands of your
project and still run there.

If you interrupt holbuild, it cancels the batch. Set
`HOLBUILD_KEEP_BATCH_ON_INTERRUPT=1` to leave it running. holbuild then prints how to
come back to it.

## Leaving and coming back

`--detach` submits the batch, prints its number and exits. `--attach` follows that
batch and then restores the results as usual, and builds what the batch didn't
cover. Give it the same targets and options:

```sh
holbuild --remote-cache URL build --remote-exec URL --detach MyTheory
# holbuild: remote batch 7d0c…
holbuild --remote-cache URL build --remote-exec URL --attach 7d0c… MyTheory
```

If the batch can't be submitted, `--detach` fails rather than build locally. It
also fails if a theory of the project
[writes SML sources](manifest.md#generated-sources), because the rest can't be
planned until that theory is built. Without `--detach`, holbuild sends such theories
to the workers first and then plans the rest.

To cancel a batch from any directory:

```sh
holbuild cancel-batch --remote-exec URL 7d0c…
```

The status is 0 if the batch is cancelled, had already ended or is unknown, and 75
if the coordinator didn't confirm it within five seconds.

## Which work goes first

- `--priority N` (0 by default) puts a batch ahead of those with a lower number.
  It doesn't interrupt work that is running. Use it for a few short builds, since the
  others wait. The coordinator limits how much work can go ahead this way.
- `--speculative-loading` lets an idle worker load a theory's other ancestors while
  its parents are still being built. It can shorten a long chain of theories, and
  wastes a worker's time if a parent fails. `--speculative-loading=N` allows N
  theories at a time (1 to 64, by default 16). The coordinator's operator must
  [allow it](../remote-exec/README.md#scheduling-rules).
- `--batch-deadline SECONDS`, or `HOLBUILD_BATCH_DEADLINE_SECONDS`, asks the
  coordinator to give up a batch after that time, waiting included. It may only
  log this.
- `--probe` and `--no-probe` say whether a batch may go to
  [check workers](../remote-exec/README.md#check-workers), which keep the states of
  proofs you are working on. holbuild chooses by itself.

None of these changes a cache key. With `--attach`, give the same options again: they
apply if holbuild has to submit another batch.

## Checking one theory quickly

When you edit one theory and build it again and again, planning takes longer than
sending it. So after a build of one named theory, holbuild keeps what it learned in
`.holbuild/resubmit`. If only that theory's script has changed since, the next build
sends it at once and plans while the worker runs. If the proof fails, you get the
failure without waiting for the plan, unless the build is marked for probing or
uses `--scan-failures`. If the plan shows that something else had
changed, holbuild cancels that batch and builds the ordinary way.

Such a batch has a single action. holbuild includes up to four of its files, each at
most 64 KiB, in the request itself, so the worker needn't fetch them from the cache.
A coordinator that is too old to accept that gets the batch again without them.

The [command record](machine-interface.md#command-records) says whether this was used.

## Running a script on workers

`run-action` runs a script for each target, a theory that the script can load,
and fetches the files that the script writes. It is meant for tools that extract
something from many theories.

```sh
holbuild --remote-cache https://cache.example.org run-action \
  --remote-exec https://exec.example.org --outputs-dir out \
  --script run.sml --output facts.txt MyTheory OtherTheory
```

A target is a theory of the project, `hol:bool` for one of HOL's, or `hol:*` for all
of HOL's. A project theory must have been built first. Without `--remote-exec` the
scripts run on your machine, with the same results and keys.

The script writes each `--output` to the directory in `HOLBUILD_RUN_OUTPUT_DIR`. The
name can have letters, digits, `.`, `_` and `-`, and can't start with `.`. The
[other variables](worker-formats.md#the-scripts-environment) tell it which theory it
runs for, and it loads that theory itself. If it ends normally and wrote every
output, the result is cached and reused on the same inputs while the outputs are
available. A run can execute again under the same key to recover an evicted or
expired output. A script that fails is tried again next time.

The client downloads and verifies cache hits in temporary directories during
planning. It releases the project lock before submitting or following the batch,
and installs the verified outputs when collecting results. Interrupted clients
discard their temporary downloads.

### Results

Each target gets a directory, `out/<package>/<theory>/` or `out/HOL/<theory>/`:

| File | Contents |
|---|---|
| each `--output` | what the script wrote |
| `KEY` | the key of the run |
| `CONTEXT` | the theory it ran for: `<package>:<theory>@<input_key>`, or `HOL:<theory>` for one of HOL's |
| `LOG` | if it failed, the worker's log |

There is also one line per target on standard output, in the order you gave them.
Its `<context>` is the same without `@<input_key>`:

```text
<context> <run key> done
<context> <run key> failed script
```

| State | Meaning |
|---|---|
| `done`, `cached` | the outputs are there |
| `failed CLASS` | the script failed (`script`), took too long (`timeout`), or [another class](worker-formats.md#exit-statuses) |
| `held` | you said with `--held` that you have it |
| `missing` | it didn't finish, or its outputs can't be fetched |

The exit status is 0 if every run ended, **even if scripts failed**, so read the
lines. It is 75 if the coordinator couldn't take or finish the batch, or an output
couldn't be fetched. It is 1 for a wrong command, a cancelled batch, or a target that
isn't built.

### Options

- `--support FILE` sends a file that the script reads, and `--load LIB` loads a
  library first.
- `--input` gives the script a file from the cache, or `RUN_KEY:OUTPUT`, an output of
  another run. It finds them as `1`, `2` and so on in `HOLBUILD_RUN_INPUT_DIR`. The
  other run may still be going, since its key is known beforehand. Remote workers
  revalidate the producer's entry before staging its inputs and use one entry
  for all named outputs it takes from that producer.
- `--stage THEORY`, with the target `hol:bool`, makes a theory available for the
  script to load by itself.
- `--streams` replaces `--output`. The script always runs, and you get `STDOUT`,
  `STDERR` and `STATUS`, which is `exit N`, `timeout` or `queued-timeout`.
- `--option timeout=SECONDS` limits the time of a run. It isn't part of the key.
- `--toolchain-exact SHA256` ties the run to one exact build of HOL. Use it for
  outputs that only that HOL can load, such as compiled modules. The digest is
  `toolchain.exact_key` in `holbuild plan --json`.
- `--fetch-only` only fetches what is cached. It needs no coordinator, and
  `missing` doesn't make it fail.
- `--held FILE` lists keys you already have, so those runs are skipped.

`man holbuild` lists the rest. `run-action --export-only` prepares the runs for a
program that submits them itself; see [Worker formats](worker-formats.md).
