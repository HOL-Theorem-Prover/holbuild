# Proofs

How holbuild runs proofs, what it does when one fails, and what it keeps so that
the next build is faster.

- [Proof steps](#proof-steps)
- [Time limits](#time-limits)
- [When a proof fails](#when-a-proof-fails)
- [Finding slow steps](#finding-slow-steps)
- [Checkpoints](#checkpoints)
- [Pipelined builds](#pipelined-builds)

## Proof steps

holbuild splits the proof of each `Theorem`, `Resume` and `Termination` into
steps, roughly one for each tactic between `>>`, `\\` and `>-`, and runs them one by
one. That is how it can name the tactic that failed, limit the time of each and
resume in the middle of a proof. To see the steps of a proof:

```sh
holbuild execution-plan MyTheory:my_theorem
```

If a theorem and a termination proof have the same name, write
`MyTheory:theorem:NAME` or `MyTheory:termination:NAME`.

This applies to the theories of your project. Those of its dependencies run as in
Holmake. `--proof-scope=all` includes them, for example to check every proof
under a time limit:

```sh
holbuild build --force=full --no-cache --proof-scope=all --tactic-timeout 5 MyTheory
```

Without `--force=full --no-cache`, theories that are up to date or in a cache
aren't checked, and holbuild says so. `--skip-proof-steps` turns steps off.

None of these options changes a theory's cache key.

## Time limits

A step may take 2.5 seconds. `--tactic-timeout SECONDS` changes that for one build
and [`tactic_timeout`](manifest.md#local-configuration) for a project; `0` removes
the limit. Some steps are treated differently, by the names that appear in them:

| Step contains | Limit |
|---|---|
| `metis_tac`, `METIS_TAC`, `BV_DECIDE_TAC`, `AUTO_TAC`, `FORCE_TAC`, `AESOP_TAC` or `BLAST_TAC` | twice the usual one, or `--heavy-tactic-timeout` |
| a tactic of `HolSmtLib`, such as `Z3_TAC`, `CVC_TAC` or `z3_tac` | none |

A step that runs out of time is tried once more with half the limit, because a slow
moment of the machine is a common cause. If that works, the proof goes on and the
log says `holbuild tactic timeout retry passed`. If not, the build fails, even
inside `TRY` or `ORELSE`. There is no second try if the first changed the theory, or
during a [failure scan](#finding-more-than-one-failure).

## When a proof fails

The report names the theorem, the step and its place in the source, and shows the
goal the step was given. The theory's directory under
`.holbuild/logs/current/<package>/` has more:

| File | Contents |
|---|---|
| `build.log` | everything HOL printed; follow a running build with `tail -f` |
| `instrumented-failure.log` | the failed step with all its goals, until the theory next builds |

A theory that was up to date or came from a cache has no new log. Add
`--force --no-cache` to get one.

These options help to find out more:

- `--repl-on-failure` opens HOL at the failed proof, with the remaining goals in
  the proof manager. For a `Termination` proof, finishing it there defines the
  function in that session. The script itself needs the same edit.
- `--trace-steps` prints every step as it runs, and runs the proofs of theories
  that are up to date too.
- `--goal-differences` prints the first goal in full and, for each later one, only
  what differs from it.

Long goals are cut at 4096 bytes. `HOLBUILD_GOAL_STATE_LIMIT` changes that for the
goal in the report, and `HOLBUILD_FAILED_GOALS_LIMIT` for the list in
`instrumented-failure.log`. `0` or `unlimited` removes the limit, up to 1 MiB and
4 MiB. holbuild stops printing goals after five seconds.

Local text builds add a `note:` line when terms in a failed goal print alike
but differ in type or constant, or when a type variable is hidden. The scan
uses the displayed goal and spends up to half a second per HOL process.
Notes from later failures appear below their own failure rows.

### Finding more than one failure

A build normally stops at a theory's first failed proof. With
`--scan-failures SECONDS`, holbuild assumes the failed theorem and goes on, for
that long after the first failure:

```sh
holbuild build --scan-failures 60 MyTheory
```

It lists each further failure with the failed theorems it assumed. To save time, a
scan also assumes proofs that passed in an earlier scan and haven't changed. The
build still fails and nothing is exported. This doesn't work together with
`--tool-cache`, `--trknl`, `--repl-on-failure` or `--skip-proof-steps`.

## Finding slow steps

Every build notes in `build.log` the steps that took more than half their limit.
`tools/slow-proof-steps.py`, in holbuild's source, lists them, slowest first:

```sh
python3 tools/slow-proof-steps.py .holbuild/logs/current/mypackage/MyTheory/build.log
```

For a build on remote workers, it finds the logs through the batch's status and the
remote cache:

```sh
curl --fail https://exec.example.org/v1/batches/BATCH_ID > batch.json
python3 tools/slow-proof-steps.py --batch batch.json --cache-url https://cache.example.org
```

Repeat `--batch` for a build that sent several batches, in the order it sent them.
`--curl-config` names a file with credentials for the cache.

The columns are the theory, theorem, number of the step from 0, kind, status, time
and limit in milliseconds, and the tactic. Only what ran is listed, so theories
from a cache and the part of a proof restored from a checkpoint are missing. The
tool says which logs it couldn't find.

## Checkpoints

A checkpoint is a saved state of HOL. There are three kinds:

| State | Saves you |
|---|---|
| all dependencies of a theory loaded | loading them again after an edit |
| after a theorem or definition | the part of the script before your edit |
| after the last good step of a failed proof | the part of the proof that worked |

The theories you name, or the default targets if you name none, save all three as
they run. Any other theory of the project saves only the last kind, so a theory
that passes isn't slowed down. `--all-checkpoints` saves all kinds for all of them.

The last kind isn't available for proofs with attributes, such as
`Proof[exclude_simps = foo_def]`, and for `Termination` proofs it needs a HOL that
can define a function in stages. Actions marked `impure` never resume from a
checkpoint.

- `--skip-checkpoints` neither uses nor saves any.
- `--no-checkpoint-saves` uses them but saves none and removes none. It is for
  trying something without losing the states you have.

Checkpoints never change what a theory exports, or its cache key.

### Sharing between checkouts

The first kind is also kept in `checkpoint-store` in the
[cache directory](caches.md#where-things-are), so a new checkout or worktree with
the same dependencies starts from it. Builds with `--no-cache` and theories with
`cache = false` don't use it. A build removes a stored state that no project links
to and no build used for a day, and the oldest such states while they take more
than 5 GB. `holbuild gc` removes the others by age.

A state remembers the directories its files were loaded from. After resuming from
another checkout's state, `Meta.fileDirMap()` names that checkout. Loading isn't
affected, but TacticToe's recording reads this map. Record in a clean checkout,
built with `--no-cache`.

## Pipelined builds

A theory's children need its statements, not its proofs. So when a local build has
free job slots, holbuild can run a script with its proofs set aside, let the children
start on the resulting theory, and check the proofs meanwhile. Every proof is still
checked by HOL. If one fails, the theory is built again in the ordinary way, and
what was built on it is thrown away. A child is kept only once its parent's
finished theory proves to be the one it started from.

It happens only with `-j` above 1, and never to targets you name or to the
manifest's roots. A pipelined theory saves no checkpoints, so the first build after an edit loads its
dependencies again.

The terminal status shows active speculative attempts. With `--verbose`, each
attempt has a generation and separate times for loading, script execution,
export, deferred proofs and publication. A completed child can wait for its
parents to commit. If its result is discarded, the next execution has its own
report. The ordinary build total counts installed theories.

Three kinds of script can go wrong, because a proof runs later than the code after
it. holbuild can't detect them:

- a tactic changes an ML reference that later code in the script reads
- code at the top level reads `Thm.tag` of a theorem of the same script, and
  prints or saves something that depends on it
- code in a library or structure finds a theorem that is still suspended, and
  acts on its hypotheses

Build such a project with `HOLBUILD_PIPELINE=off`.

The theorems are the same as in an ordinary build, but the dependencies recorded
for them can differ, since a search such as `metis_tac` may take another path. For
a tool that needs the ordinary ones, such as HolyHammer's exports:

```sh
HOLBUILD_PIPELINE=off holbuild build --force=full --no-cache
```

| Variable | Meaning |
|---|---|
| `HOLBUILD_PIPELINE=off` | don't pipeline |
| `HOLBUILD_PROOF_THREADS` | threads that check a theory's proofs, by default `-j` but at most 4 |
| `HOLBUILD_DEFERRED_PROOF_TIMEOUT` | seconds before a proof that was set aside is given up and the theory built in the ordinary way, 600 by default |
| `HOLBUILD_CACHE_TRACE=1` | print what was pipelined and why it failed |

Remote workers pipeline too, in builds sent with `--speculative-loading`, unless the
coordinator's operator turned it off. `HOLBUILD_PIPELINE=off` turns it off for the
builds you send.
