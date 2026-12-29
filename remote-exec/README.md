# holbuild remote-exec coordinator and worker

Remote execution lets `holbuild` build a project's HOL theories on a fleet of
worker machines instead of the machine that asked for the build. The client
still plans the build; it uploads each uncached theory's inputs to the remote
cache (bazel-remote) and hands the coordinator a *batch*: the theories to build
and which of them depend on which. Workers ask the coordinator for work, build
one theory at a time with `holbuild exec-action`, and publish the result to the
same cache, where the client's normal cache restore picks it up. The client
side is `holbuild build --remote-exec` (see
[Building on remote workers](../docs/remote-builds.md)).

This directory holds the coordinator, its Postgres schema, the worker loop and
a container image with both.

## Overview

- **Coordinator** (`remote_exec/app.py`, `remote_exec/coordinator.py`): a
  stateless FastAPI service over Postgres. Any number of replicas can run
  behind a load balancer; all shared state is in the database. A claim
  waiting for work is woken at once by its own process and rechecks every
  5 s for work another process made ready.
- **Postgres**: batches, their dependency edges, leases, failures, peak-memory
  hints and recent worker demand. It never holds a pointer to a result. An
  action is done when its key is in the cache's `/ac/`, so losing the database
  loses batch status and costs rebuilds, never a wrong build.
- **Worker loop** (`remote_exec/worker/`): claims an action, runs `holbuild
  exec-action` on it with the holbuild release that exported it, heartbeats
  while it runs, and reports the result record. It hands `exec-action` the
  spec it fetched, once it has checked its digest (`--spec-file`, from
  0.15.27), and waits for the record by inotify and the process's pidfd, so
  it reports as soon as the record is written or `exec-action` exits; where
  either is unavailable it polls. It runs one action at a time,
  under a name no other worker shares (`--name`, by default
  `<boot8>/<host>:<pid>`), so a
  lease of that name it isn't running, one whose claim's answer never reached
  it, ends as soon as it claims or heartbeats again, without counting as an
  attempt.

## Running

The image (`docker build -t holbuild-remote-exec remote-exec`, on amd64 or
arm64) has Python with the coordinator's pinned dependencies, Poly/ML, and
what building holbuild and HOL takes. Its entrypoint takes `migrate`,
`coordinator` or `worker`:

```bash
docker run -e REMOTE_EXEC_DATABASE_URL=postgresql+asyncpg://user:pass@host/remote_exec holbuild-remote-exec migrate
docker run -p 8090:8090 -e REMOTE_EXEC_DATABASE_URL=... -e REMOTE_EXEC_CLIENT_TOKEN=... \
  -e REMOTE_EXEC_WORKER_TOKEN=... -e REMOTE_EXEC_CACHE_URL=https://user:pass@cache.example.org \
  holbuild-remote-exec coordinator [uvicorn options, default --host 0.0.0.0 --port 8090 --timeout-graceful-shutdown 2]
```

Besides uvicorn's access log, which deployment health checks may read for answered claims, the coordinator logs a
line once a minute, and once more at shutdown, that counts its responses by method, route and status, with the CPU
seconds the process used and the CPU time per response:

```text
2203 responses in 60 s, 25.9 CPU-s, 11.8 ms each: GET /v1/cache/members 200 950, POST /v1/work/claim 200 330, ...
```

It also logs a `claim contention` line for a build claim from the shared ranking that is `slow` (a build with
dependents claimed over 15 s after its parents' latest result, or its batch's submission if it has none, when that
time is known; this includes the release's cache check before it was marked ready), `passed` (the best candidate of
another batch the claim could have taken is deeper than the build it took; once per batch and tier every 15 s) or a 1%
`sample` of claims another batch contested. It names the claiming host (`boot8`) and worker, the tier and wait, the
build and its competitor as `batch8,theory,p<priority>,r<running>,a<waiting ahead>,d<critical depth>` (`a?` when that
count wasn't read), the ranking's running priority builds, cap and whether it was capped when the claim chose, and
each kept host's `boot8:memory_short:cpu_idle_pct:workers`. The waiting-ahead counts are read after the claim commits,
on a connection of their own (at most 4 at a time); nothing in the line changes how claims are made.

For each attempt that failed for `memory` it logs a `memory attempt` line: the batch, theory, input key, attempt of how
many, whether it is retried, the action's tier and the worker's tiers, the record's `memory-cause` and `max-heap-mb`,
the host (`boot8`) and worker, the age of the host's last report and its available and total memory, lease count
(`leases`), reserved memory in MiB (`reserved_mb`) and `memory_short`, the other leases on the host, the checkpoint
the attempt resumed from (its `resdepsn`, `resctxn`,
`resfpn`, `resboundary` and `resstepn` phases) and the shared checkpoints it published (`pubckptn`). A retry's result,
built or failed, memory included, logs a `memory retry outcome` line, as does a lease of it that expires and costs the
attempt (`failure=lease-expired`). Claims that cost no attempt leave the outcome for the next charged attempt.
After two consecutive Poly/ML out-of-store results at the same cap and resume point, with no checkpoint published
by the second attempt, the action fails with `memory` and the coordinator logs `memory retry withheld`. The
previous retry's facts are stored on the action and survive a coordinator restart. To restore shadow-only mode,
set `REMOTE_EXEC_WITHHOLD_MEMORY_RETRIES=false` and restart the coordinator. A matching retry then runs and logs
`memory shadow would-withhold`.

Without the image, from this directory: `uv sync`, then `uv run alembic
upgrade head` and `uv run uvicorn --factory remote_exec.app:app --port 8090`.

Alembic upgrades and downgrades serialize on a PostgreSQL session lock.
A second migrator fails if it cannot acquire the lock within 900 seconds.
Set `REMOTE_EXEC_MIGRATION_LOCK_TIMEOUT_SECONDS` to a positive integer to
override this wait. Older migrators without the lock must not overlap.

Migration `0005` adds the action class and its indexes; run migrations with
the coordinator stopped. To roll back to an image predating `0005`, first
pause run admission (`REMOTE_EXEC_RUN_SLOTS=0`, then restart), let running
runs finish and cancel queued run batches. Use the current image to run
`alembic downgrade 0004` before starting the older image, whose migration
code does not know revision `0005`.

Migration `0007` adds a nullable `batches.max_heap_mb` column. Old clients
leave it null; new workers use their default when an old coordinator omits
it from a claim. Before rolling back to an older image, use the current image
to run `alembic downgrade 0006`.

Migration `0006` adds a nullable column for each action's phase timings.
To roll back to an image predating `0006`, use the current image to run
`alembic downgrade 0005` first, then run the older image's `migrate` and
`coordinator`; that image's migration code does not know revision `0006`.

Migration `0009` adds `actions.interruptions` (default 0), which the
coordinator reads when an action completes, so run it before the new image
serves. To roll back to an image predating `0009`, use the current image to
run `alembic downgrade 0008` first.

Migration `0011` adds `batches.fail_fast` (default false). New build batches
finish independent actions after a final failure, cancelling only its blocked
descendants. Their action events retain the `cancelled` state with a
`skipped because of ...` reason, so existing clients and workers remain
compatible. No action-spec or minimum client version changes are needed.
Clients can request `?fail_fast=true` on submission to retain early stopping.
Run batches still finish `done` with independent per-action failures.

Apply the migration before serving with the new coordinator. An image whose
migration code predates `0011` cannot run `alembic upgrade head` against a
database already at `0011`, even though the added columns are compatible with
its queries. Deployments that migrate on every service start must account for
this before pinning an older image.

Migration `0012` adds the index `actions_ready_order` over each batch's ready
actions in claim order; it changes no table. A coordinator before it keeps
working on a database at `0012`, but its migration code does not know the
revision, so roll back by deploying a forward patch release that restores the
older coordinator code and keeps `0012`, or use the current image to run
`alembic downgrade 0011` before starting an older image.

Migration `0013` adds the index `actions_batch_unfinished` over each batch's
unfinished actions, which the check after every completion reads; it changes
no table. Roll back the same way: a forward patch release that keeps `0013`,
or `alembic downgrade 0012` with the current image.

For a rollback that preserves the schema, deploy a reviewed forward patch
release restoring fail-fast dispatch while retaining migrations `0010` and
`0011` and terminal-state aggregation for already-running keep-going batches.
Clients can use `--fail-fast` for immediate early stopping
on new submissions. To deploy a pre-`0011` image instead, first drain or cancel
running batches, since an older coordinator does not implement their
keep-going completion rules, then use the current image to downgrade to the
older image's migration head. Existing action states need no conversion.

The coordinator reads its settings from the environment:

| Variable | Meaning | Default |
|---|---|---|
| `REMOTE_EXEC_DATABASE_URL` | the coordinator's database (`postgresql+asyncpg://…`) | required |
| `REMOTE_EXEC_CLIENT_TOKEN` | bearer token clients send | required |
| `REMOTE_EXEC_WORKER_TOKEN` | bearer token workers send | required |
| `REMOTE_EXEC_CACHE_URL` | remote cache base URL, for the readiness check of parents' entries; credentials go in its userinfo | required |
| `REMOTE_EXEC_LEASE_SECONDS` | lease length; a heartbeat renews it | 120 |
| `REMOTE_EXEC_MAX_ATTEMPTS` | claims of one action before a retryable failure becomes final | 3 |
| `REMOTE_EXEC_WITHHOLD_MEMORY_RETRIES` | stop identical out-of-store retries after the second failure | true |
| `REMOTE_EXEC_MAX_INTERRUPTIONS` | `unavailable` results of one action retried without counting the claim; later ones count | 5 |
| `REMOTE_EXEC_STANDARD_TIER_MB` | peak memory from which a theory goes to the high-memory tier | 16000 |
| `REMOTE_EXEC_RETENTION_HOURS` | age after which a finished batch is deleted | 168 |
| `REMOTE_EXEC_BATCH_DEADLINE_HOURS` | age at which a batch still running fails | 12 |
| `REMOTE_EXEC_ENFORCE_BATCH_DEADLINES` | enforce a shorter caller-supplied batch deadline | false |
| `REMOTE_EXEC_HINT_TTL_DAYS` | days since a peak hint was last written before it can be deleted | 30 |
| `REMOTE_EXEC_DATABASE_POOL_SIZE` | database connections the coordinator holds at most | 50 |
| `REMOTE_EXEC_DATABASE_POOL_TIMEOUT_S` | how long a request waits for a free connection before it fails | 10 |
| `REMOTE_EXEC_EVENTS_KEEPALIVE_SECONDS` | how long an event stream stays quiet before it sends an empty line | 15 |
| `REMOTE_EXEC_EVENTS_POLL_SECONDS` | least time between an event stream's reads of its batch, which a write to it by the same coordinator process starts | 1 |
| `REMOTE_EXEC_EVENTS_FALLBACK_SECONDS` | most time between an event stream's reads, for other coordinator processes' writes | 10 |
| `REMOTE_EXEC_SWEEP_SECONDS` | period of the sweep (lease expiry, releases, retention, scaling) | 5 |
| `REMOTE_EXEC_AHEAD_DEPTH` | how many generations of running ancestors an action may be claimed ahead of, 0 for no limit (see "Loading ahead") | 1 |
| `REMOTE_EXEC_PIPELINE` | 0 to stop asking workers to build pipelined: claims of new build actions of batches that load ahead then carry `"pipeline": false` (see "Loading ahead") | 1 |
| `REMOTE_EXEC_RUN_SLOTS` | fleet-wide running run-action cap; 0 pauses new run claims | 30 |
| `REMOTE_EXEC_RUN_FLOOR` | running run actions allowed ahead of ready builds, clamped to `REMOTE_EXEC_RUN_SLOTS` | 0 |
| `REMOTE_EXEC_PRIORITY_CAP` | running builds of positive-priority batches past which their builds rank like priority-0 ones (see Claims); at least the fleet's worker count for strict priority | 128 |
| `REMOTE_EXEC_WARM_WORKERS` | always-on standard-tier workers | 0 |
| `REMOTE_EXEC_ON_DEMAND_BURST_HOSTS` | burst hosts of `--host-rank 0` that pack at rank 0, the fullest first; the others pack at rank 2, behind rank 1, so On-Demand hosts that took a Spot pool's (rank 1) workers while it was short empty once it is back (see Claims) | 1 |
| `REMOTE_EXEC_LOCALITY` | steer builds to the hosts below the scale-in line that hold their checkpoints or dependency context (see Claims); `false` for the plain order | true |
| `REMOTE_EXEC_MAX_BURST_WORKERS` | most burst workers to ask for | 0 |
| `REMOTE_EXEC_SCALE_DOWN_HOLD_S` | how long a higher burst worker count is kept after demand drops | 900 |
| `REMOTE_EXEC_SCALE_UP_HOLD_S` | how long higher burst demand must persist before raising the target beyond the immediate allowance or the held count, whichever is greater. Set to 0 to disable the scale-up hold | 0 |
| `REMOTE_EXEC_SCALE_UP_FREE_WORKERS` | burst workers that can be requested as soon as demand calls for them | 0 |
| `REMOTE_EXEC_SCALE_CMD` | command run as `<command> <burst workers>` when that count changes | none |

The database URL is read once, at start. When the database refuses the
coordinator's credentials, for instance after a password rotation, the
coordinator exits so that its supervisor restarts it with the current ones.

A worker:

```bash
docker run -e REMOTE_EXEC_WORKER_TOKEN=... -e HOLBUILD_REMOTE_CACHE_CURL_CONFIG_CONTENT='user = "user:pass"' \
  holbuild-remote-exec worker --coordinator https://exec.example.org --remote-cache https://cache.example.org \
  --cache-limit-gb 200 [--cache-min-free-gb 16] [--tier standard|high] [--also-claim standard] [--max-heap MB] [--cooperate-dir DIR] \
  [--share-heaps | --share-deps-heap] [--holbuild-releases-dir DIR] [--protection-cmd COMMAND] [--protection-minutes 180] [--claim-wait-seconds 20] \
  [--drain-seconds 20] [--host-rank 0]
```

`--host-rank` (0 to 1000, 0 by default) orders hosts for packing: claims go
to hosts of lower rank first, so hosts of higher rank (an interruptible spot
pool, say) empty first and scale in.

A worker's name in its leases is `--name`, by default
`<boot8>/<host>:<pid>[@<img12>]`. `<boot8>` is the first 8 characters of the
host's boot id (`/proc/sys/kernel/random/boot_id`), the id the worker reports
its host by, so an action's worker names the host it ran on; when the boot id
can't be read, the name is `<host>:<pid>[@<img12>]`. When `REMOTE_EXEC_IMAGE`
names the image the worker runs as `<repository>@sha256:<digest>`, the default
name ends in `@` and the digest's first 12 hex digits (`<img12>`), so a lease
says which image ran the action.

On `SIGTERM`, a worker stops claiming and gives its running action up to
`--drain-seconds` (20 by default) to finish and report its result. At the
deadline it stops HOL and reports `unavailable`, so
the coordinator retries immediately without counting the interrupted attempt.
Waiting for work or preparing a release stops immediately. Repeated `SIGTERM`
does not extend the deadline; interactive Ctrl-C retains its usual behavior.
The driver gets up to 8 additional seconds after the natural-finish drain
window to upload the build log so far and publish completed checkpoints (with
`--share-heaps`). Lease loss gives it up to 15 seconds, also bounded by the
drain deadline plus 8 seconds if a drain starts meanwhile. Only the driver
receives the initial termination signal: it stops HOL, uploads the log,
writes its result, then publishes
committed checkpoints. The worker reads the result once the driver exits or is
killed, so a publication that outlasts the window loses only the checkpoints
left. Repeated signals do not interrupt publication. The worker
then terminates the remaining process group, escalating to SIGKILL after 2 seconds.
Interrupted actions never report `built`. A drained action reports `unavailable`
with the log the driver uploaded; after a lost lease the worker reports the
driver's result, whose log the coordinator keeps if its batch revoked the lease.
Leave at least 20 seconds between the drain window and the container's stop
timeout, for publication, process cleanup, result reporting and release of task
protection. For example, a 120-second container stop timeout allows
`--drain-seconds 100`. An unreachable coordinator
can still prevent reporting before the container is forcibly killed; its lease
then expires normally. ECS protection is best effort, and a rejection in an
HTTP-success response is logged along with transport failures.

The coordinator's `REMOTE_EXEC_CACHE_URL` (or `HOLBUILD_REMOTE_CACHE_URL` as a
fallback) and the worker's `--remote-cache` (or `HOLBUILD_REMOTE_CACHE_URL`)
accept comma-separated cache nodes. Whitespace separators also work; trailing
slashes and duplicate nodes are removed. Inline credentials are excluded from
node identity, so they agree with curl-config authentication. Use the same
node hostnames and paths as the clients:
coordinator reads and worker bootstrap spec downloads use holbuild's digest
ranking and second-node fallback, including a read's 404 during handoff; both
look up entries that must exist, so a 404 beside a node's failure is
unavailable rather than missing. See
[How a server is chosen](../docs/caches.md#how-a-server-is-chosen) for the routing
contract.

Before enabling multiple cache nodes, upgrade the coordinator, workers and
submitting clients to a release that supports cache rings, and drain batches
whose specs name older holbuild releases. Workers run the release named in
each spec; an older release treats the entire list as one URL.

The remote cache's credentials are a curl config, as holbuild reads it from
the file `HOLBUILD_REMOTE_CACHE_CURL_CONFIG` names; the entrypoint writes
`HOLBUILD_REMOTE_CACHE_CURL_CONFIG_CONTENT` to such a file, readable only by
its user, so the credentials can come from the environment. `HOLBUILD_CACHE`
is `/var/cache/holbuild` in the image. It must be the worker's own cache root:
`exec-action --cache-limit-gb` sweeps the whole root before each action, so a
root shared with ordinary builds would lose their cache. Containers on one host
may share a writable cache when they run under the same user ID and share
`locks/` and `action-locks/`. Manifest publication refreshes the timestamps of
referenced blobs. Workers with different user IDs need separate writable caches.
Cap sweeps and explicit cache GC use `locks/gc.lock`, and
publishers of one action exclude each other through its lock in
`action-locks/`. With a positive reserve, actions
reuse shared byte measurements for up to 60 seconds while shared and private
sizes stay within the limit, while sizing private checkpoints on each call;
the theory-modules store is a shared root like the others. Eviction still goes
down to the target, after an action's result or once the measurement expires,
so the reserve holds what arrives in between. For holbuild 0.14.57 and later
the worker also passes `--cache-min-free-gb` (its own `--cache-min-free-gb`,
16 by default), to actions and idle sweeps alike. Edit checks with a positive
reserve defer the cap check until after the verdict and required publication
when live free space and inodes meet the configured floor. The check still
measures differing roots before reusing a shared stamp and runs before the
action root is released. While the disk has less free
than that, a sweep evicts below the target until the bytes it evicted cover
the floor plus 8 GB and statvfs says the disk is back over the floor (a heap a
checkpoint tree still links, or a sparse file, frees fewer blocks than its
size), and when files outside the
cache keep the disk short after it evicted all it could, its measurement says
so, and actions skip further sweeps until it expires. A sweep publishes its walk before evicting, so actions keep
reusing a fresh measurement while eviction runs. A cached directory must match the recorded device
and inode; other directories are sized live. Zero-reserve runs always scan live. Shared writes
during the reuse interval are accounted for at the next scan. `exec-action` runs
with the worker's `HOLBUILD_*` build settings, `PATH`, `HOME`, `TMPDIR`, the
locale, curl's certificate and proxy settings, and the solver locations HOL's
libraries read (`HOL4_Z3_EXECUTABLE`, `HOL4_CVC_EXECUTABLE`,
`HOL4_CSDP_EXECUTABLE`, `HOL4_EPROVER_EXECUTABLE`, `HOL4_VAMPIRE_EXECUTABLE`,
`HOL4_ZIPPERPOSITION_EXECUTABLE`, `HOL4_JAVA_EXECUTABLE`, and HolRefute's
`HOL4_KODKODI` and `MINISAT_HOME`). It excludes
`HOLBUILD_REMOTE_EXEC_*`, `HOLBUILD_REMOTE_CACHE_DISCOVERY_TOKEN` and inherited
discovery curl configs; with discovery enabled it receives only the worker's
generated read-only discovery config (see below). The worker token stays out
of the builds' environment and discovery files. Action isolation, below, says
what submitted HOL code can reach. Outside the image,
`python3 -m remote_exec.worker` runs the worker; it uses only the standard
library and `curl`. A batch can override the worker's `--max-heap` default
(12000 MB); `--also-claim standard` lets them take standard-tier work too,
ranked together with high-tier work (see Claims). With `--cooperate-dir`, a worker claims only while
holbuild's memory admission in that directory would start one more child
there, so an action a busy host couldn't start yet stays at the coordinator
for a worker on another host. Likewise a worker claims only while its temp
dir and its `HOLBUILD_CACHE` root each have 4 GiB free, so a host whose disk
is full doesn't take actions it would only fail. A worker short of disk first
stops the `exec-action` it runs in the background after a result (below),
deletes the `module-writer-<pid>` roots module writers it stopped left, and
empties the `action`, `parked`, `action-parked` and `tmp` directories of its
`HOLBUILD_CACHE` root, which its own finished actions left behind (releases
0.14.79 to 0.14.83 parked theories in `parked` and `action-parked`), and drops
`action-resident`, `parked-records` and `parked-stats`, the records of what
`action` and `parked` held. While it still waits, each poll it runs the cache sweep an
action would start with, `exec-action --sweep-only` with its cap and the 16 GB
floor, using the newest release it has that takes it (0.14.60 and later), and
reports its host to the coordinator with `POST /v1/work/report`.

Each claim and heartbeat also reports the worker's host: its id (the kernel's
`boot_id`, the same in every container on the host), the share of CPU time
idle since the worker's previous CPU sample (iowait counts as busy), its
memory as holbuild's admission sees it, whether that admission would
hold a child back now or held the worker back since its last report, and
its `--host-rank`, and the bytes free and in all on whichever of the temp
dir, `TMPDIR` and the `HOLBUILD_CACHE` root has the least free. When the
host can't be read at once, as while an admission holds the cooperate dir's
lock, the report has only the id and rank, and the coordinator keeps the
host's previous readings and their age. `GET /v1/queue` lists them, so a
reader can tell whether hosts have CPU to spare or are short of memory.

The coordinator quarantines a host while its latest report has less than 4 GiB
free, or while its last five results were all infrastructure failures
(`internal`, `disk`, `toolchain`, `publish` or `unavailable`) of more than one
batch, since a broken batch fails on healthy hosts too. A quarantined host's
claims get no work and don't wait among the other claims, so they neither take
wakes nor hold back worse-ranked hosts; the autoscaler doesn't count its idle
workers as capacity. One quarantined for its failures gets one probe claim a
minute, and a result showing the host ran the action (a success, or a `proof`,
`timeout`, `tactic-timeout` or `memory` failure) ends the quarantine; any
other failed probe keeps it. Both rules live in each coordinator process's
memory, as host reports do: a replica goes by the reports, claims and results
that reach it, and starts empty on a restart.

Each claim also reports where the worker's time went since its previous
claim, in seconds per phase, so a reader of `GET /v1/queue` can tell what
workers do when they aren't running HOL:

- `memory_wait`: waiting for the host's memory before claiming;
- `claim`: in claim requests, waiting ones included;
- `idle`: waiting for disk space before claiming, or sleeping after a claim
  that got nothing or failed, or after an action failed in the worker;
- `lease`: taking and giving up a claimed action's lease: setting and
  clearing scale-in protection, and stopping the heartbeat;
- `release`: finding and, on first use, building the action's holbuild release;
- `before_hol`, `hol`, `after_hol`: running `exec-action`, split at the start
  of its first HOL child and the end of its last (fetching and restoring
  inputs before, publishing outputs, uploading the log and, for a passing
  action, publishing its tool cache after, until its result). A HOL child is a
  descendant of `exec-action` holding a `--cooperate-dir` lease, which the
  worker looks for every second;
- `exec`: all of `exec-action` until its result, for a worker without
  `--cooperate-dir`;
- `complete`: reporting the result;
- `after_result`: `exec-action` after its result is reported, publishing
  shared checkpoints for later actions (a failed action's checkpoints and
  tool cache go before its result, except an interrupted action's, a
  passing action's whose required log upload failed, and the checkpoints of
  one whose result says `publication=pending`, which upload here) and emptying the
  action's directory, until it releases the action-root lock (`action.lock` in the
  worker's cache). It then refreshes the cache-cap measurement and writes
  theory modules in the background while the worker claims its next action;
  releases before 0.14.94 keep the lock, and the worker waits, until they
  exit. The background process keeps its 120 s deadline from the result
  and its memory cap. The worker also stops it on drain or disk shortfall.
  `post-result.lock` allows one sweep and writer at a time per worker.
  If the next action releases the action root while the previous background
  process is still running, the worker drops the next action's remaining
  post-result work and reaps it in the background. The new result is already
  reported, and the worker can claim again as soon as the action root is free.

## Action isolation

Workers require Linux on x86_64 or aarch64. `holbuild sandbox-check` runs
before a release's first action, and workers reject a release whose check
fails. Releases before 0.13.58 are rejected. Releases before 0.15.16 run HOL
under their own Landlock and seccomp confinement, which needs Landlock ABI 1
or newer, Python 3, pidfds, `/proc` child lists and `libseccomp.so.2` with
notification support; the supplied image includes the userspace dependencies.
Upgrade submitting clients before replacing workers with this version.
`--min-release VERSION` (or `REMOTE_EXEC_MIN_RELEASE`) raises that floor for
one deployment.

The worker and `exec-action` are trusted: they fetch inputs, manage memory
leases and publish results. HOL and the programs it runs are not confined:
they run as the worker's user and can reach whatever it can. Each action's
child gets a home and temporary directory of its own, `HOME` and `TMPDIR`
(also `TMP` and `TEMP`) under `.holbuild/sandbox-home` in the action root,
emptied with the root before the next action; `HOLBUILD_ACTION_ROOT` names
the root. Its environment has no `HOLBUILD_REMOTE_*` or `REMOTE_EXEC_*`
variable, so no cache credential or worker token. Staged scratch inputs are
read-only. Nothing else confines an action's child: it can change any file
the worker's user can, the worker's caches (theory modules, checkpoint heaps,
toolchains, the objects linked into the
action root) included, and a process it leaves running outlives the action.
These guards prevent mistakes, not a hostile submitter: run workers only for
submitters who trust each other. Actions on one worker see each
other's files in `/tmp`, where Poly/ML creates temporary files whatever
`TMPDIR` says; the image sets `TMPDIR` to `/var/tmp` so that the worker keeps
its credential, result and temporary files elsewhere.

The child inherits `exec-action`'s environment less those variables: the
worker passes `exec-action` only executable lookup, locale, certificate and
proxy settings, the solver locations and `HOLBUILD_*` settings.
Cancellation kills the child's process group, so buffered log tails may be
lost.

`--share-heaps` publishes heaps by dependency context and checkpoints by script
prefix in the remote cache. Dependency heaps are shared even for older action
specs that disable theorem checkpoints; `skip-checkpoints` disables both. Only
completed saves with valid metadata are published, including after interruption.
A heap an action saved is published only with the bytes its preload saved,
hashed before the theory script ran, so a script can't replace it. Script
checkpoints carry no such guarantee: a failed prefix's state, for one, holds
what its failing step did, which its key doesn't cover. A worker that wants
only the dependency heaps shared passes `--share-deps-heap` instead (actions
of releases before 0.14.99 then share nothing). It restores whatever heap the
remote cache holds under the key, and releases before 0.14.99 published
whatever the script left: so such workers need a remote cache that no release
before 0.14.99 has published heaps to, such as a new one, and no worker that
passes `--share-heaps` to older releases may publish there. Neither mode makes
a worker safe for submitters who don't trust each other, neither provides
tenant authorization for shared cache entries, and `build --tool-cache` directories
are shared by name, dependency key and toolchain whatever the mode.

The worker builds the selected HOL toolchain itself: it clones the exact
commit without user or system Git configuration, hooks, submodules or
credential prompts, checks that the checkout is that commit, and keeps the
repository's `.git` directory out of the build's tree while it builds.

Workers accept a toolchain only from a trusted repository. The default
approves commits on `develop` and `master` in the canonical HOL repository.
Administrators may replace these defaults with whitespace-separated
`HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES` entries of the form
`https://example.org/HOL.git=develop,master` for trusted mirrors or forks.
Only these branch refs are fetched, never pull-request refs or arbitrary
revision objects. Proven ancestry is reused from a worker-owned Git graph;
a branch history rewrite takes effect when the next unknown revision triggers
a refresh. Use protected branches for these trust roots. The entry `*`
accepts any `https://` repository at a full commit hash, with no branch
check; such toolchains still cost worker time to build.
The worker enables `*` only for clients from 0.14.0 onward. For older clients
it removes `*`, preserving any explicit repository entries. If only `*` was configured, older clients use their
canonical HOL defaults. Empty values remain invalid.
Trust is worker configuration, not an action spec option.

None of this restricts network egress or replaces authorization on the
remote cache.

## Batches and actions

A batch is the text `holbuild action-spec --upload` prints:

```text
holbuild-action-batch-v1
action <input_key> <ac-key> <spec-sha256> <package>:<theory>
edge <input_key> <parent input_key>
inline <sha256> <hex>
```

A batch of exactly one action may carry up to 4 `inline` lines: a file the
action needs (its spec, script or a scratch input) of at most 64 KiB, as the
lowercase hex of its bytes, after their SHA-256. The coordinator checks each
digest and refuses (400) a bad one, a repeated file, a fifth file, and inline
files in a run batch or a batch of more than one action. It stores the files with the batch,
deleted with it, and hands them to the worker in every claim, so the worker
doesn't fetch them from the remote cache; an older worker ignores them.
holbuild sends them only on its
[fast path](../docs/remote-builds.md#checking-one-theory-quickly), after uploading them to the remote cache as well.

The client sends its `--max-heap MB` as the optional positive integer query
parameter `max_heap_mb` on `POST /v1/batches`. The coordinator stores it with
the batch and returns it on `/v1/work/claim`; workers pass it to `exec-action`.
When absent or null, the worker uses its own `--max-heap` setting. This limit
is execution policy and does not change action keys.

A batch has one class: `build` (the default) or `run`, selected with
`POST /v1/batches?class=run`. Run actions execute submitted scripts in cached
HOL contexts through the same worker protocol. The coordinator stores the
class on every action and treats its `input_key` as opaque.
Run batches accept no intra-batch dependency edges. A `run-input KEY OUTPUT`
line names a cached producer output that every action in the batch needs.
The coordinator waits for an in-flight producer before it makes dependent
actions ready. With `join=true`, actions sharing a key with an in-flight
run join its result without taking a lease. With `preferred_host=HOST`,
the coordinator gives that host a short window to claim a ready run.
These options preserve the run class and slot limits.

Each `action` line is one theory to build or one script to run; each `edge`
says a theory needs another theory of the same batch first. Parents that were already cached at
export have no edge.

An action moves through these states:

| State | Meaning |
|---|---|
| `waiting` | a parent isn't done, or its parents' keys haven't been checked in the cache yet |
| `ready` | claimable by a worker of its tier |
| `running` | leased to a worker |
| `done` | built, or found already cached |
| `failed` | failed finally; a build batch fails with it, while other actions of a run batch continue |
| `cancelled` | its batch was cancelled or failed |

A batch is `running` until every action is `done` (then `done`), one fails
finally (`failed`, with a `failure` message), or the client cancels it
(`cancelled`). A run batch instead finishes `done` once every action is
`done` or `failed`; each failed action retains its `last_failure` and log (or,
without a log, its `failure_detail`) in status and events. A build batch that
fails with an action whose result has a `detail` gives it in its `failure`:
`<package>:<theory>: <failure class>: <detail>`. A batch-level `deadline` or `resubmit` failure still ends
a run batch and cancels its unfinished actions.

A worker-local action manifest can outlive one of its payload blobs. During
restoration, workers fetch a missing or corrupt local payload from the remote
cache by the hash already named in the validated manifest, then verify and
store those bytes locally. If the remote also lacks the blob, the unchanged
local manifest is discarded and the dependency is reported as `input-missing`
with its theory key. A later attempt can then hydrate a replacement entry.
This recovery preserves manifest, timeout, parent-hash and load-order checks.

## Scheduling rules

- **Release.** When all of an action's parents are done, the coordinator
  fetches each parent's entry, `GET /ac/<ac-key>`, and makes the action ready
  when every one answers 200. A parent whose entry the cache doesn't hold
  (404) is built again. When the cache can't be reached, the action waits for
  the next sweep. This is only a readiness hint; `exec-action` validates its
  inputs itself. The entry's blobs aren't asked about: holbuild uploads them
  before the entry, and one that expires before it makes the child that
  restores the parent report `input-missing` for that parent, which is then
  built again (see Retries); the child spends one attempt on it. An entry
  found is trusted for 60 s without asking again, so a child released on it
  after the cache evicted it reports `input-missing` the same way; any
  `input-missing` result makes the coordinator process that gets it forget
  every entry it found, so its next release asks again.
- **Claims** take builds before runs across all tiers the worker accepts
  by default. To prevent runs from starving behind a continuously ready
  build queue, set `REMOTE_EXEC_RUN_FLOOR` above 0: while fewer than that
  many runs are running fleet-wide, a ready run in the worker's accepted
  tiers takes priority. The floor is clamped to `REMOTE_EXEC_RUN_SLOTS`;
  above it, builds take priority and runs use idle capacity up to the cap.
  Within the selected class, a worker's tiers only say which builds it may
  take: builds of all its tiers rank together, by the batch order below, so
  a burst worker takes a standard edit check that heads the ranking before a
  busier batch's high-tier builds. A batch with builds of both tiers ranks
  once for both: each claim from it counts for both of its entries, and its
  high builds go before its standard ones.
  Within each coordinator process, waiting claims prefer standard-primary
  workers for standard work, then hosts in ascending `--host-rank` (a burst
  host of rank 0 beyond the `REMOTE_EXEC_ON_DEMAND_BURST_HOSTS` with the most
  live workers ranks 2), then
  burst hosts with more live workers, then host-id order, with FIFO ties,
  so a burst host that scale-in partly drained loses work to full ones and
  empties. Claims without a host report follow known hosts of the same
  primary tier. Polling claims defer each tier to better-ranked waiters
  while those are at least as many as the builds of that tier a claim
  could take (ready, and not held back by single-flight); a claim that
  leases a build wakes the next waiting claim while builds may remain, so
  claims that deferred, or that wait for work another coordinator process
  made ready, don't sleep out their recheck. A burst host above the
  scale-in line (below) takes no build: its claims defer whether or not a
  better-ranked claim waits, and no build wake goes to it; the line takes
  it in once the hosts below can't run the builds. Claims ahead (see
  Pipelining) have a line of their own, the same over burst workers only,
  as standard-only workers never claim ahead: a burst host above it claims
  nothing ahead and gets no ahead wake, except one for a change since the
  last read of claims ahead, which that read can't count: such a wake goes
  to the best-ranked waiting claim, which reads afresh and checks the line
  before it claims. A waiting
  standard-only worker still leaves high work available to burst
  workers. This packs work so excess tail hosts can drain for scale-in.
  Each process also remembers, per host, its last 2048 keys, the theories
  its actions ran and their dependency contexts (the `deps-key` its workers
  report) together, for 30 minutes after the host's last worker went quiet;
  a host loses those of an action that failed for an infrastructure reason.
  A host holds a theory's checkpoints if the theory ran there, its newest
  ones if the theory's latest finished action that saved checkpoints (a
  checkpoint target, or a failure with a prefix to save; not a run, a cache
  hit, a passing non-target, nor one under `no-checkpoint-saves` or
  `skip-checkpoints`, as its worker reports) ran there,
  else possibly its context, whose heap a cold host fetches from the cache. Only hosts
  below the scale-in line count as holders: where the hosts, in packing
  order and counting each host's leases and its other workers that take
  the work's tier and are claiming or were seen in the last 15 s, as one is
  between a result and its next claim, but at least its leases and waiting
  claims (only those, or the host's reported leases, on a host short of
  memory), can run the live leases and the ready
  builds, and at least `REMOTE_EXEC_WARM_WORKERS`; for high work, where the
  hosts with a burst worker can run their leases and the ready high work;
  for claims ahead, where they can run their leases plus the ready builds
  and the actions the last read of claims ahead found they could take,
  together.
  Hosts above it get no preference, so they still empty when demand falls.
  With `REMOTE_EXEC_LOCALITY` on, a claim from a kept host that holds less
  of the head batch's next build takes, of the next 8 batches with the same
  priority and running count, of any tier it takes, the first it holds the most of
  (newest checkpoints, then checkpoints, then context) where no other kept host taking its tier
  holds more; each batch is passed over that way at most 8 times in a row. A claim from any host that holds less
  of the head's build than a kept host taking its tier leaves it to such
  hosts for 0.5 s from the first time a claim did, waking a claim waiting on
  one each time a claim leaves it, and takes the next batch instead; with
  only such builds left, it waits until the first hold ends, claiming
  nothing ahead meanwhile. A claim from a host a build is held for takes
  it even if not woken for it, ahead of better-ranked waiting claims, but
  takes nothing else ahead of them; a claim ahead of its batch that ranks
  before it (see Pipelining) still goes first. When
  the hold ends, the best-ranked waiting claim is woken for the build, and
  no claim passes it over again. A build whose theory's newest
  checkpoints are still uploading from its last host (its result said
  `publication=pending`) is held for that host, if kept, until the upload
  ends, for at most 11 s from its first hold instead of 0.5 s; one held
  when the result comes gets it from the next claim that leaves it, even
  after its usual end; a hold that had already ended then isn't renewed. The upload ends when the worker posts
  `published`, a later build of the theory (and checkout) saves checkpoints,
  the host fails the theory's action for its own reasons or runs out of
  memory for it, quarantines or goes quiet, the coordinator restarts or the
  11 s pass; then the builds held for it go as at a hold's end. When
  `publication-scope=deps` marks a fresh dependency heap, the coordinator
  can also hold known siblings with its `deps-key` across checkouts for up
  to 28 s. It uses that hold while the uploader is a kept host with the
  best available locality, giving an eligible theory-prefix upload
  precedence. Each dependency upload's report ends only its own holds.
  A host whose
  fresh report says `memory_short` holds no build, and its report ends the
  holds waiting for its uploads; one that ran out of memory for a theory's
  action (`memory`, except when Poly/ML's own heap ran out) forgets the
  theory and its context, as for a failure of its own, so the retry doesn't
  wait for it. A wake
  for newly ready work goes to a waiting claim on a kept host holding the
  most of it, if more than the first in line, and a woken claim takes that
  build while it is still in the head's band and no other kept host holds
  more of it, or while it is left for this host. `GET /v1/queue`'s
  `locality` counts what it did.
  Packing is best effort among that process's waiting claims; it neither
  moves running actions nor coordinates host preference across replicas.
  Run admission is serialized across coordinator replicas and permits at
  most `REMOTE_EXEC_RUN_SLOTS` running run actions fleet-wide; 0 pauses new
  runs without stopping actions already running. An unlocked precheck
  bypasses run admission when its floor or cap is full or no compatible run
  is ready. Each process reuses a precheck's "none" for the same tiers and
  slot count for `REMOTE_EXEC_CLAIM_RANKING_SECONDS`; it drops it when it
  makes a run ready or ends a run lease, so a run made ready or freed
  another way (another replica, a cancel, a batch's end) can wait that
  long. Within one process, run claims queue before taking a database
  connection, so at most one connection waits for the cross-replica
  admission lock. Capacity is checked again under that lock before ranking
  run candidates. Build claims share a ranking read per accepted tier list;
  empty rankings remain valid for `REMOTE_EXEC_CLAIM_RANKING_SECONDS`
  (0.5 s), and releases invalidate rankings that miss newly ready work.
  Refreshing an exhausted ranking waits outside the claim transaction.
  Shared reads publish their result and clear their slot before completing:
  a stale completed task must not keep callers spinning while its cleanup waits.
  When an ordinary slot opens, only workers on that host recheck for room.
  Pending grants count when choosing who to wake. The packing cutoff uses
  committed room. A worker that cannot use a wake at poll entry passes it on.
  A build poll opens a transaction only if the ranking offers eligible work
  and selects again after checking out a connection.
  Ahead-only notifications wake capable claims without making ordinary idle
  workers retry, and peer batches invalidate ahead reads only when they opted in.
  Claims select with `FOR UPDATE SKIP LOCKED`,
  write a lease with an expiry and commit; no transaction stays open while
  the worker builds. Among running batches of the selected class and tier,
  the claim picks the highest scheduling priority first, then the fewest running actions among
  equal priorities, then the one that least recently had an action
  claimed (one that never had goes first), then the oldest: a new batch gets
  the next free worker among equal-priority batches even while a wide one holds
  the rest, and those batches take turns when there are more of them than workers. Priority is capped:
  once batches of a positive priority run `REMOTE_EXEC_PRIORITY_CAP` builds together, their builds
  rank like priority-0 ones (fewest running first) and their claims ahead no longer go before ready
  builds of other batches (a claim ahead still ranks among its own batch's ready
  builds by its chain of dependents; see "Pipelining"): priority work loses its precedence, though it still takes workers no other build is ready for.
  Each shared ranking counts its own claims until its next read, so claims from different tier lists
  may pass the cap by a few builds briefly. A cap at least the fleet's worker count, and a
  coordinator restart, restores strict priority. Within the batch, it
  picks the action with the longest chain of dependents in the batch, then
  the one with the most dependents, then by theory name, so the critical
  path starts first and the ready frontier widens fastest. An expired lease returns the
  action to waiting (see Retries), or fails it once it has been claimed `MAX_ATTEMPTS` times.
  A build action whose input key and spec another batch's live lease is
  building is not claimed (single-flight across batches). A copy with another
  spec (a forced, traced or untimed copy of a plain build) is not held: that
  build can't finish it. When that build succeeds, the coordinator marks the
  waiting and ready copies of the action with its spec in other running
  batches done, with its execution log if it has one, and releases their children. Build completions
  carry `timings.rebuilt=1` for an execution and `timings.rebuilt=0` for a cache hit.
  The coordinator supplies the marker from the result status when a worker omits it.
  Cache-hit diagnostics stay on the reporting action until requeue or terminal eviction clears them.
  If the build fails or its lease expires, the copies become claimable and waiting claims are woken. A
  build claim locks its key and spec until it commits and rechecks for a live
  lease, so two batches claiming one key and spec at the same moment lease it
  once.
  A heartbeat or completion with an expired token is refused, and the
  completion is dropped. A batch that ends (cancelled, or failed for good)
  revokes its leases: their heartbeats are refused at once, and for a lease's
  length a completion still records the stopped action's execution log and any checked
  file and dependency digests supplied for its proof point. The action keeps
  its terminal status. Since a worker may run an action twice after a network
  partition, nothing depends on exactly-once execution: a second run finds the
  result cached.
- **Loading ahead**, for a batch submitted with `speculative_loading=<cap>`:
  a worker that says it can (`"ahead": true`) and finds nothing ready of the
  batch's priority or higher (of any of its tiers), or a
  candidate of the batch that ranks before them (see "Pipelining"), may
  claim a waiting build action of the batch whose parents that
  aren't done are all running, at most `REMOTE_EXEC_AHEAD_DEPTH` generations
  ahead (with 0, any number): a running action that waits for no parent, or that published its
  outline (see "Pipelining"), is generation 0, and one
  claimed ahead is a generation after its latest running parent. Its worker
  loads the action's ancestors that exist and waits for the outputs of the
  running ones, which the claim names in `ahead_parents`, ancestors first. At most `<cap>` of a batch's actions wait ahead at once;
  one whose unfinished parents have all posted `outlined` (see "Pipelining")
  doesn't wait, so it doesn't count and may be claimed even when `<cap>` others
  wait; this is checked again under the batch's lock. Among the candidates of
  the batches below their cap, and those of a batch at its cap that don't
  wait, the claim takes the highest batch priority, then the longest chain
  of dependents. Claims can share a candidate read that began after they asked
  for it, or one younger than `REMOTE_EXEC_CLAIM_RANKING_SECONDS`. On the first
  poll they can use that read to compare ahead candidates with ready builds
  even if the candidates have changed. After waiting, they use a read that
  covers the latest candidate change. If the ready scan finds neither a claim
  nor a build held for its worker, the coordinator refreshes a changed read
  before trying to claim ahead. A plain claim's waiting children become
  candidates from the next read. A parent
  finishing recounts its running children's unfinished parents; a parent that
  fails for good cancels them as it does every descendant. A parent that goes
  back to waiting (a retry, an expired lease, a done parent built again)
  revokes the leases of the actions claimed ahead of it, and of those claimed
  ahead of them, also across ancestors claimed ahead that have finished since,
  and sends them back to waiting without counting the claim, to be claimed
  ahead again once their unfinished parents run again. A lease that expires
  while its action waits ahead sends it back to waiting without counting the
  claim too, but it is then claimed only once its parents are done. A worker started with
  `--ahead-wait-seconds N` gives each action it claims ahead N seconds from its start to load and
  wait for its parents (`exec-action --ahead-wait-seconds`; 4 h by default); past that it fails as
  `ahead-abandoned`, which frees the key for another batch's copy and builds the action plainly once
  its parents are done. Batches without the
  parameter are never claimed ahead. An action runs the `exec-action` of the
  holbuild release that exported it, and only 0.14.36 and later serve claims
  more than one generation ahead: raise `REMOTE_EXEC_AHEAD_DEPTH` above 1 only
  once the clients that submit `speculative_loading` batches run such a
  release. An older one may abandon such a claim (`ahead-abandoned`), which is
  then built plain.
- **Pipelining**: a claim of a build action of a batch that loads ahead
  carries `"pipeline": true` unless `REMOTE_EXEC_PIPELINE=0`, it is a plain
  claim of an action nothing in its batch depends on, or the serving
  coordinator recorded a withdrawal by an unfinished ancestor. The worker
  runs it with `exec-action --pipeline` (releases 0.14.75 and later). Such an
  action, when its spec allows it, publishes its theory's outline (its
  statements, with the proofs still to check) under a key of its own before
  proving, and a child claimed ahead of it may start on that outline; the
  child commits nothing until the parent's own entry passes its gate. Once the
  outline is out, the worker posts `outlined` (below). Until the outline is
  withdrawn or its lease ends, the action no longer counts against its batch's `<cap>` or as a
  generation against `REMOTE_EXEC_AHEAD_DEPTH`, and nor does a child claimed
  ahead whose unfinished parents all have a current outline count against `<cap>`, or
  as waiting in burst demand. The coordinator doesn't know which children's
  specs allow pipelining: a child whose spec doesn't (a build target that
  saves theorem checkpoints, a theory with extra outputs, a forced one)
  waits on its worker for its parents' final outputs all the same, without
  taking a slot of `<cap>`. A batch built with pipelining off throughout
  posts no `outlined`, so all its children claimed ahead count. A parent that
  falls back to building plain withdraws its outline. Claims ahead of it are
  revoked without counting against the retry limit. The coordinator process
  that received the withdrawal makes new claims ahead of the parent wait
  for its final entry. That in-memory record is lost on restart. Revocations
  committed to the database survive. A retry while the parent lease is live
  also retries any peer wake that failed after the revocation committed.
  A candidate ranks among its
  batch's ready builds by its chain of dependents (`critical_depth`, then
  `descendant_count`, a ready build first on a tie), whether or not its
  parents have posted `outlined`: one on a longer chain than every ready build
  loads its ancestors while its parents finish their outlines, rather than
  after. So it does before a ready build held for the claiming host (see
  Claims), which waits out its hold. Among candidates with the same `critical_depth` and
  `descendant_count`, those whose unfinished parents all have a current
  outline go first, since they start at once. Candidates of
  other batches come after the ready builds of their priority. The record is kept in
  memory, by attempt token, and names an action only while that lease is
  live; each replica keeps the reports it received, as it does host reports,
  and a restarted coordinator counts such actions against the cap again
  until they end. `REMOTE_EXEC_PIPELINE=0` stops new pipelined claims;
  actions already running finish as they started. It doesn't change the
  claim order: a candidate deeper than its batch's ready builds still goes
  first, and its worker then waits for its parents' outputs instead of their
  outlines. Restoring the earlier order takes the earlier coordinator.
- **Retries** by the result's failure class:

  | `failure` | What happens |
  |---|---|
  | `memory` | retried up to `MAX_ATTEMPTS`, subject to the identical out-of-store cutoff above. A standard-tier action retries on the high tier unless a worker that also takes high-tier work reports `kernel-oom` or `sigkill-unknown`. Those failures retry on the standard tier. High-tier actions retry there. |
  | `publish`, `toolchain`, `internal` | retried, until the action has been claimed `MAX_ATTEMPTS` times |
  | `disk` | retried once; a second `disk` in a row, or `MAX_ATTEMPTS` claims, is final |
  | `input-missing` naming a theory of the batch other than the action itself or one that depends on it | that theory is built again and the action waits for it, until the action has been claimed `MAX_ATTEMPTS` times |
  | any other `input-missing` (a blob, a theory cached at export, or one that can't be the action's input) | retried, since a restore that fails on a network error reports its input missing too; after `MAX_ATTEMPTS` claims the batch fails with `resubmit: …`, naming the theory as `theory <input_key>` or the blob as `blob <sha256>`; after a theory (`; also missing …`) it names, deduplicated, every other input the result names in `missing-more` and those the batch's unfinished actions last reported missing that the batch doesn't rebuild itself (kept in the coordinator process's memory, so after a restart or on another replica it names fewer; a blob named first stays alone, for older clients); the client resubmits, for theories with them rebuilt (and every theory that depends on them, when an action of the batch reported in `failure_detail` that a theory `does not match its parents`), for a blob after uploading the batch's sources again, while the batch names a theory no earlier resubmission was for or the first blob, up to 32 times, and otherwise the next build exports a new batch |
  | `unavailable` | retried without counting the claim, `MAX_INTERRUPTIONS` times; after that like `internal` |
  | `ahead-abandoned` | from an action claimed ahead: back to waiting without counting the claim, and claimed only once its parents are done from then on; from any other, like `internal` |
  | `declined` | given back unstarted by a worker that ECS refused scale-in protection: retried without counting the claim or an interruption, and not counted towards the host's quarantine. Coordinators before it reject the result, so the action waits for its lease to expire: upgrade the coordinator before workers, and roll a coordinator back only once no worker sending `declined` is left |
  | `proof`, `tactic-timeout`, `spec-rejected`, `script`, `timeout` | final; `script` means the script failed or omitted an output, `timeout` means it exceeded its time limit |

  A worker that gets no answer from the cache for the action's spec, 429,
  5xx or a transfer cut short, as while the cache restarts, reports
  `unavailable`, as `exec-action` does when the cache fails it so while
  fetching the action's inputs or publishing its result. An `exec-action`
  that ends without a result record while the worker drains, or killed by
  SIGTERM or SIGINT (a host shutting down), is reported `unavailable` too;
  one killed by SIGKILL otherwise, as the kernel's OOM killer does, is
  reported `memory`. An action that fails in the worker for want of disk (the
  error is ENOSPC, or the worker's disk is below its free-space floor, as when
  `exec-action` couldn't write its result record) is reported `unavailable`
  too, and the worker claims nothing more until space returns. Any other error
  in the worker (`exec-action` crashed without a record, the release didn't
  build, the cache doesn't have the spec) is reported as `internal`, so the
  action is retried at once rather
  than when its lease expires. After either, the worker waits before it
  claims again, so a cache outage doesn't run it through the ready actions.

  A retried action waits again like a child, so it runs only once the cache
  holds its parents again, or held them within the 60 s above (one may have
  been rebuilt meanwhile); an expired lease is retried the same way. A final failure fails
  a build batch and cancels its unfinished actions; a final run-action
  failure affects only that action. Exhausted leases record `internal` on
  the failed run action.
- **Placement.** Each built result's `peak-rss-mb` raises the hint for
  `(package, theory, profile)`, and a memory failure on the standard tier
  that moves the action to the high tier raises it to `STANDARD_TIER_MB`; a
  run that takes less never lowers it, since on a host without hard
  per-container memory limits a quiet run says little, with one exception: a
  high-tier build that ran the whole theory (built, not cached, and resumed
  from no checkpoint inside it) under no batch heap cap or one of at least
  `STANDARD_TIER_MB`, and peaked below three quarters of `STANDARD_TIER_MB`, lowers the hint
  to its peak, so its next batches place it on the standard tier. A memory
  failure on the high tier is retried, so one caused by a neighbour doesn't
  fail the batch. A theory whose hint reaches `STANDARD_TIER_MB` starts on
  the high-memory tier. A theory with no hint starts on the standard tier.
  A hint becomes eligible for refresh after half of `HINT_TTL_DAYS`.
  See **Retention** below for the submission and expiry rules.
  `profile` is the client's name for the run options it submitted the batch
  with, since they change how much memory a build takes.
- **Deadline.** A batch still running `BATCH_DEADLINE_HOURS` after its
  submission fails with `deadline: …`, so one that can't finish (a high-tier
  action with no high-tier worker, a parent check the cache keeps refusing,
  a client that went away) neither runs nor keeps workers busy forever. One
  with running actions first takes the failure, cancels its actions (the
  running ones with `last_failure` `deadline`) and revokes their leases; it
  stays running until its workers have reported their logs or the leases
  ran out, so a client following it gets the logs.

  A client can send `deadline_s` on batch submission. The coordinator stores
  the resulting expiry from submission time, capped at the global limit.
  By default a shorter deadline logs `would-fail` with the batch id, action
  counts, elapsed time and whether the first claim missed the deadline.
  Enable `REMOTE_EXEC_ENFORCE_BATCH_DEADLINES=true` to apply cancellation
  on the coordinator sweep. The first overdue pass also runs before an
  enforcing coordinator accepts worker requests after startup. A cancellation
  already recorded finishes after its leases drain even if enforcement is
  disabled in the meantime.

- **Starvation.** The coordinator logs `ready_starved` while it sees claimable
  builds for at least 600 seconds with no successful worker grants in the
  last 600 seconds. Single-flight copies already covered by a live lease do
  not count as claimable.

- **Retention.** The sweep deletes finished batches older than
  `RETENTION_HOURS`, at most 100 per statement. Running batches stay intact.
  The sweep also deletes peak hints last written more than `HINT_TTL_DAYS`
  ago. A matching batch submission refreshes the timestamp after commit if
  the hint is older than half that interval and the row is unlocked. With
  the default setting, a hint can be refreshed by a submission after 15
  days and deleted by the sweep after 30 days. A result whose peak is
  already covered leaves the timestamp alone unless it qualifies to lower
  the hint as described above.

## Scaling

Workers come in two kinds: `REMOTE_EXEC_WARM_WORKERS` warm workers, always
running on the standard tier so a build starts at once, and burst workers,
which an external scaler starts and stops. On batch intake and every sweep,
the coordinator works out how many burst workers the queue needs: every ready or running
action beyond the warm workers, but at least one per ready or running
high-tier action, since warm workers take only standard-tier work, and at
most `REMOTE_EXEC_MAX_BURST_WORKERS`. Runs contribute only up to
`REMOTE_EXEC_RUN_SLOTS` in both the total and high-tier demand terms;
high-tier builds remain uncapped except by `MAX_BURST_WORKERS`. Actions
claimed ahead and still waiting for a parent count apart, one burst worker
each. Only burst workers load ahead, so those leases continue to count
toward burst demand while a narrow point of the graph leaves no ready work.

```text
active = ready_build + running_build - waiting_ahead + min(RUN_SLOTS, ready_run + running_run)
high = ready_high_build + running_high_build - waiting_ahead_high + min(RUN_SLOTS, ready_high_run + running_high_run)
demand = min(MAX_BURST_WORKERS, max(0, active - WARM_WORKERS, high) + waiting_ahead)
```

A build's dependency graph narrows and widens: a few theories everything else
waits on run alone, then many become ready together. Following the queue
exactly would stop burst workers at every narrow point and start them again
seconds later. The target holds the highest admitted worker count over the
last `REMOTE_EXEC_SCALE_DOWN_HOLD_S` seconds. By default, all burst demand is
admitted immediately.

With a positive `REMOTE_EXEC_SCALE_UP_HOLD_S`, demand can raise the target
immediately up to the greatest of `REMOTE_EXEC_SCALE_UP_FREE_WORKERS`, the
held worker count and the slots of the burst hosts still live. Demand beyond
that count, which needs new hosts, must persist for the full scale-up hold
before raising the target. A live burst host is one not quarantined with a
burst worker seen in the last two minutes; its slots are the most burst
workers it ran at once (holding a lease or claiming) while live, so a host a
dip partly drained is refilled at once when the next wave comes. Each check
records the slots it found, and the replay admits each sample with those of
its time, so a host leaving or quarantined doesn't take back a target already
admitted for it before the scale-down hold ends. Brief dips
can keep a higher count while sustained waves keep renewing it. If demand
stays choppy, an earlier qualifying wave eventually ages out of the replay
window, which spans twice the sum of the two holds.

Each scale check records raw demand in the database. A restarted coordinator
replays those samples to compute the same target, except that until the
workers running show it the live burst hosts' slots again, a target above the
other limits waits for the scale-up hold.

Nonempty batch submissions request a background scale check immediately after
making root actions ready. Concurrent requests are coalesced, and intake and
sweep checks share a lock so scale commands never overlap within a coordinator.

`GET /v1/queue` reports the counts and the target. With `REMOTE_EXEC_SCALE_CMD`
set, the coordinator also runs `<command> <target>` after a start and whenever
the target changes; a command that fails or runs over 60 seconds is logged
and run again on the next sweep, and never stops the sweep's other work.
`GET /v1/queue`'s `scaler` shows the command's last run in that process. With
several coordinator replicas, give the command to one of them.

## Workers

### Local memory admission

Ordinary workers with `--cooperate-dir` give back a plain or load-ahead
claim after 120 seconds of observed memory shortage before its first
local HOL lease. The worker logs `admission-wait-expired` with the action,
time since spawn and reason for the shortage. A healthy memory sample
resets the timer, a busy admission lock pauses it, and an unavailable
lease watch disables the bound for that action.

The worker stops the action and reports `memory_refused`. If a completed
result arrives during shutdown, the worker reports that result. The
coordinator refunds a memory refusal. Before claiming again, the worker
checks local memory and drops scale-in protection while it waits for
memory to recover.

Workers that share the cooperation directory must use the same PID
namespace to match leases to actions. With separate containers, use the
host PID namespace (`--pid=host` with Docker or `pid_mode = "host"` in
an ECS task definition).

### Check workers

Use one serving coordinator replica while check workers are enabled. That
process counts host room and tracks holds in memory. Upgrade all
coordinators before starting check workers. Older coordinators treat their
claims as ordinary worker claims. Stop check workers before rolling the
coordinator back. Before a host reports a check-worker count, recorded
room observations keep the historical limit of one overlapping re-check per
16 ordinary workers. The check workers' host count activates room admission
on that host.

Use one worker container per check worker. Every container that shares the
check cooperation directory must use the host PID namespace
(`--pid=host` with Docker or `pid_mode = "host"` in an ECS task definition
managed by Terraform). Workers use the host PID to match a child's lease
to its pending start. The pending start and its matching lease count as one
startup charge in the shared memory budget.
Each container keeps its own `action`, `action.lock` and `checkpoints`
under the same `HOLBUILD_CACHE` path as the ordinary workers. Mount the
host's shared `actions`, `action-locks`, `blobs`, `checkpoint-store`,
`hol-toolchains`, `locks` and `theory-modules` directories at their usual
paths, along with the shared release cache. Give check workers a separate
shared `cooperate-check` directory.

Add these options to the image's worker command in each check worker container.

```sh
worker --coordinator "$COORDINATOR_URL" --remote-cache "$CACHE_URL" \
  --cache-limit-gb "$CACHE_LIMIT_GB" --tier high --also-claim standard \
  --checks-only --host-workers-by-vcpu 16:16,32:32,48:48,64:65 \
  --cooperate-dir /var/cache/holbuild/cooperate-check --cooperate-margin-gib 3
```

`--host-workers-by-vcpu` maps each host's logical CPU count to its number
of ordinary workers. Use `--host-workers B` when setting that count directly.
`--cooperate-margin-gib 3` sets the shared budget to the host's total memory
minus 3 GiB. Check workers take eligible re-checks saved on their host.
Ordinary workers take first checks. With `B` ordinary workers, the coordinator
admits checks up to `B + max(M, floor(N * B / 32))` total actions.
`REMOTE_EXEC_CHECKS_ABOVE_BASE_MIN` sets `M` (default 0) and
`REMOTE_EXEC_CHECKS_ABOVE_BASE_PER_32` sets `N` (default 3).
Ordinary workers need room below `B`. Check workers stay up while idle and
do not request scale-in protection. Repeated infrastructure failures quarantine
check workers separately from ordinary workers. One check worker may probe
recovery each minute by taking an otherwise eligible re-check on its host.
Disk quarantine blocks both kinds of workers.

After sending a result, a worker can still save or publish a checkpoint
with its action root locked. Its action uses a place until the worker
reports idle or claims again after releasing that lock. The sweeper and
module writer can continue afterward under their cache locks. The coordinator
keeps this room charge for up to 122 seconds if the worker goes silent.
After a restart, it can recover a recent charge until that worker next reports.

### holbuild releases

`exec-action` accepts only actions exported by its own holbuild version and
runtime sources, and clients move to new releases on their own schedule, so a
worker can't run one fixed holbuild. Before each action it reads the
`holbuild-version` line of the action's spec and runs that release. The spec
is in the remote cache at `/cas/<spec_sha256>`, which supports zstd content
encoding. The worker reads the uncompressed spec from that route. It first checks
`/opt/holbuild-baked/v<version>/bin/holbuild` for an executable file; override
the root with `--baked-releases DIR` or `REMOTE_EXEC_BAKED_RELEASES`. The
image bakes one release there when built with
`--build-arg HOLBUILD_VERSION=<version>` (the release it is built from, say);
derived images can preinstall more, to avoid downloading and compiling them on
first use. Keep each release's runtime sources with its executable: use
an installed tree (`bin/holbuild` plus `share/holbuild`) or a source tree built
at that exact path. A hit needs no writable release cache or lock.

If the baked executable is absent or not executable, the worker automatically
uses the existing on-demand path, from
`<--holbuild-releases-dir>/v<version>/bin/holbuild` (by default
`REMOTE_EXEC_HOLBUILD_RELEASES`, else `/opt/holbuild-releases`). The image
sets it to `/opt/holbuild-releases/polyml-<POLYML_TAG>`: a release links the
Poly/ML runtime library of the image that built it, and a host keeps the
directory across image changes, so each Poly/ML gets its own. A release the directory doesn't have yet is built
there on first use: the worker downloads its source tarball
(`--holbuild-source-url`, by default the GitHub archive of tag `v<version>`),
runs `make bin/holbuild` in place, since holbuild finds its runtime sources
where it was built, and marks the directory complete. Workers on one host can
share the directory: they build a release under an `flock` on its
`v<version>.lock`, so it is built once and the others wait for it, while
other versions build alongside.

An action from a version with no release (a development build, or a tarball
that doesn't exist) is refused: the worker reports a `spec-rejected` result
whose `detail` says why, which fails the batch, and the client builds locally. A development build that
reuses a release's version number is refused by `exec-action` itself, since
its runtime sources differ.

Releases 0.15.53 and later can keep a per-cone record of a light check's
dependency cutoff in the shared cache (`exec-action --cone-records`), checked
against a manifest generation that their manifest replacements and evictions
change. The worker passes the flag only with `REMOTE_EXEC_CONE_RECORDS=1`
(or `--cone-records`), off by default: a worker image without the guard below
changes manifests unseen through older releases, so set the variable only once
every worker sharing a host's cache runs a guarded image, and unset it before
rolling back to one without the guard. Coming back from such a rollback, start
the guarded workers with the variable unset first, and set it only once every
worker sharing a host's cache logged `cone records: generation bumped as a
worker without cone records started`. Use the
variable rather than the flag, which an older image would refuse.

The guard is always on. While a release older than 0.15.53 runs (an action,
or the cache sweep), the worker holds
`<HOLBUILD_CACHE>/action-locks/legacy-manifests.lock` shared, so no record
is read or written meanwhile, and changes the generation as the first one
starts and after the last one exits. A worker started without cone records also changes the generation as it
starts, since one without this guard may have run older releases on the cache; one started with them doesn't,
so a host's records outlive worker restarts. Each change logs `cone records: generation bumped` and its cause.
A change that fails, say
on a full disk, keeps the lock held and records off until a retry before a
later action succeeds; with no space for a new token it removes the old one
instead, which leaves records off until a check starts a fresh one. An older
release isn't started while the lock can't be held or the generation can't be
changed: its action fails, and its sweep is skipped. The lock is held until
the older release's whole session has exited. The worker, not the older
release, holds the lock, so the guard relies on the worker's children dying
with it, as they do in the image, whose init exits with the worker.

### Scale-in protection

A scaler that removes idle workers mustn't stop one in the middle of an
action. With `--protection-cmd COMMAND`, the worker runs `COMMAND on` when it
takes an action and on each heartbeat, and `COMMAND off` once it is idle.
Without it, when `ECS_AGENT_URI` is set (as on Amazon ECS), it sets the task's
scale-in protection through the agent's `task-protection/v1/state` endpoint,
for `--protection-minutes` at a time (5 to 2880, else
`$REMOTE_EXEC_PROTECTION_MINUTES`, else 180). Heartbeats renew it, so keep it
longer than the coordinator's lease (`REMOTE_EXEC_LEASE_SECONDS`): a shorter
window can lapse while a heartbeat is late and the action still runs. ECS refuses protection with
`DEPLOYMENT_BLOCKED` while the service has more protected tasks than it wants,
as in a scale-in or a rolling deployment, so the window set when the action
is claimed has to outlast the longest action that such a stop shouldn't
interrupt. A shorter window suits a service whose count only changes in a
deployment: once a deployment refuses renewals, a busy task's protection
lapses within that window of its last accepted renewal, and ECS stops it. The
task drains, and an action that doesn't finish in the drain time comes back
`unavailable`. A deployment that accepts renewals takes the task at the gap
described below. Protection stays on from one action into the next
claim, so a worker going straight from one action to the next is never
unprotected; the worker clears it once a claim finds nothing (or fails),
before it waits for disk or memory, after an `unavailable` result or an error
in the worker (also when an earlier request's outcome is unknown), and when
it exits (once a SIGTERM drains it, each clear waits at most 2 seconds, so a
stalled agent or `--protection-cmd` can't hold it past the container's stop),
and a worker that dies takes its task down with it. An idle worker
claims unprotected, so a scale-in can take idle workers. A worker asks for
protection for an action it just claimed while it reads the action's spec, and
starts the action only once the answer is in. When ECS refuses to
protect an unprotected worker for an action it just claimed, the task is
about to be stopped: the worker gives the action back as `declined` without
starting it, even one it would have refused or given up for another reason, so
another worker takes it at once, and claims again only once
ECS protects it; past the last window ECS applied, the
worker takes protection for lapsed. With ECS protection, a worker that has gone from action to
action for an hour clears protection at its next action's end, waits a minute
and likewise claims again only once ECS protects it anew, so a scale-in or
rolling deployment that wants its task gone takes it between actions rather
than once the queue runs dry (a rolling deployment doesn't refuse the new
protection, so only the gap lets it stop the task; a clear there that failed
is tried again, with another gap, at the next action's end). That costs a busy
worker about 1/60 of its time.
Other failures are logged and the action carries on.

A worker under ECS protection that claims high work first (a burst worker)
exits once it has run an action and its claims have then found no work for 10
minutes (the last one waiting its full `--claim-wait-seconds`), after any work
exec-action does after its last result. A pause between waves is shorter, so
the task that would serve the next wave stays; it still drops protection at
its first empty claim, so a scale-in can stop it at once. On an On-Demand
burst host that claims fill after Spot (one started while Spot was short; the
coordinator says so on a claim that finds no work), it exits at that first
empty claim instead, since a task waiting out its idle time there keeps
catching stray work and holds the host up. Once it exits, its
task goes at once in a scale-in; otherwise ECS starts
it again where the service's placement puts it (with `binpack`, on the
fullest host with room), so the workers of partly drained hosts move onto
full ones and the empty hosts scale in. A started task runs an action before
it may exit, so idle workers don't restart in a loop.

## Wire format

Every request carries `Authorization: Bearer <token>`: the client token for
`/v1/batches…` and `/v1/queue`, the worker token for `/v1/work…`. A wrong or missing token
gets 401. The client token can follow or cancel any batch by its id, and a held
action's `held_by` names another client's batch: clients that share the token
are trusted alike. Errors are JSON `{"detail": "<message>"}`. Any route answers 503
`{"detail": "database busy"}`, with `Retry-After`, when no database connection
came free within `REMOTE_EXEC_DATABASE_POOL_TIMEOUT_S` (3 s). Keep it under the
workers' 15 s wait for a heartbeat or completion answer: past that a worker
retries, and a request still queued for a connection would be done twice.

### Client

`POST /v1/batches?profile=<name>&class=build|run&priority=<integer>&speculative_loading=<cap>&deadline_s=<seconds>` with the batch
text as the body (`text/plain`). `profile` defaults to `default`; `class` defaults to `build`.
An unknown class returns 422. `priority` defaults to 0 and accepts integers
from 0 to 2147483647; invalid values return 422. Existing batches retain priority 0.
`speculative_loading`, from 1 to 64, lets that many of the batch's actions
at once be claimed ahead of their parents (see "Loading ahead"); without it
none is. A run batch with it returns 400.
`deadline_s`, when present, must be finite and greater than zero. An invalid
value returns 422.

A `Holbuild-Batch-Id: <uuid>` header names the id to store the batch under;
without it the coordinator picks one. A batch already stored under that id is
kept as it is and its id returned, so a client that retries a submission whose
answer it never got (it timed out, or a proxy failed) under the same id makes
no second copy. A retry that comes while the first is still being stored waits
for it. holbuild sends one random id with every attempt of a submission.

A `Holbuild-Checkout: <sha256>` header names the client checkout the batch
comes from, as an opaque id (holbuild sends the SHA-256 of its host name and
project root; any other value returns 422). The coordinator then keeps its theories'
locality per checkout: the host that ran a theory's latest action that saved
checkpoints, and the hosts that ran it, are those of this checkout's actions,
so checkouts building the same theory at once each follow their own. A
theory's dependency context is shared by every checkout. The coordinator
stores the checkout on the batch.

A single-action build with `probe=true` is marked as a client check. With
no `probe` parameter, a single-action build is marked as a check by shape.
`probe=false` leaves it unmarked. Multi-action builds and run batches
remain unmarked regardless of the parameter.

- 201 `{"batch_id": "<uuid>"}`
- 400 when the batch is malformed (bad header or line, duplicate action, an
  edge to a theory outside the batch), or is a run batch with edges,
  `speculative_loading` or inline files

`GET /v1/batches/<batch_id>`

- 200
  ```json
  {
    "batch_id": "<uuid>",
    "state": "running|done|failed|cancelled",
    "failure": "<message>|null",
    "actions": [
      {
        "input_key": "<sha256>",
        "spec_sha256": "<sha256 of the stored action spec>",
        "theory": "<package>:<theory>",
        "state": "waiting|ready|running|done|failed|cancelled",
        "tier": "standard|high",
        "attempts": 1,
        "interruptions": 0,
        "last_failure": "<failure class>|null",
        "log_sha256": "<sha256 of the current build log or cache-hit diagnostic, in /cas/; requeue and terminal eviction clear a completed action's digest; a logless failure may retain the digest of an earlier failed attempt>|null",
        "previous_execution_log_sha256": "<sha256 of the last execution log retained after requeue or terminal eviction, in /cas/>|null",
        "previous_execution_log_missing": "<true when the last retained execution reported no log, false otherwise>",
        "failure_detail": "<the last result's detail: why it failed without a log, or why one that didn't fail has no log or built plain after its pipelined attempt failed; after lease expiries in a row (last_failure \"lease expired\", or \"lease expired N times\" once it fails), the workers that held it>|null",
        "last_claimed_at": "<ISO 8601 timestamp>|null",
        "finished_at": "<ISO 8601 timestamp>|null",
        "worker": "<worker name>|null",
        "timings": {"<phase>": <ms>, ..., "wall": <ms>, "rebuilt": <0 or 1>, "peak-rss-mb": <MiB>, "anon-cap-mb": <MiB>, "peak-anon-mb": <MiB>}|null,
        "log_inline": "<lowercase hex of the log>|null",
        "deps_heap": "remote|staged|local|cold|unknown|null",
        "heap_key": "<sha256>|null",
        "held_by": "<batch_id>|null",
        "held_since": "<ISO 8601 timestamp>|null"
      }
    ]
  }
  ```
- 404 when there is no such batch (or it was deleted by retention)

`last_claimed_at` and `worker` describe the latest claim; a new claim clears
`finished_at`. An accepted worker result sets `finished_at`, including a
failure that will be retried; a `declined` one sets nothing, so the failure,
log and timings it leaves are the last run attempt's, not the latest claim's.
Times come from the coordinator database.
Lease expiry and cancellation set no finish time, even when the stopped
worker's log is kept, so an action cancelled after an accepted failure keeps
that failure's finish time, unless a later claim cleared it (a `declined` one
included). Unclaimed actions have null fields; claims an older
coordinator made have a timestamp without a worker or finish time. Worker
names are supplied by the worker, defaulting to its hostname and process ID.
These fields retain only the latest attempt, not its retry history.
`log_inline` is the log `log_sha256` names, when the worker's result
carried it (`log-inline`, below), else null.
`deps_heap` and `heap_key` are the latest accepted result's `deps-heap` and
`heap-key` lines (below), else null; a new lease clears them.
`held_by` and `held_since` are set while a ready build waits behind another
batch's live lease of the same input key and spec (single-flight): that
batch, and when it last claimed the key. Each status read and each event
stream poll reports the hold as that read finds it: a later hold, a hold's end
or the holder's next claim reaches the stream on its next poll, and a hold
that starts and ends between two polls is never sent.
`interruptions` counts the claims of the action given back without counting
an attempt, up to `REMOTE_EXEC_MAX_INTERRUPTIONS`: those that ended
`unavailable` (a worker drained or scaled in, or the cache was out) and those
whose worker went on without them (the claim's answer or its result was lost).

In `timings`, durations are milliseconds. `started` and `finished`, and
`holstart`/`holend`, `publishstart`/`publishend`, `logstart`/`logend` are
absolute Unix milliseconds, not durations. `rebuilt` is 1 for a successful
source build, 0 for a cache hit or failure. Older workers omit these fields.
A same-host preload that runs the selected checkpoint reports `preloaded=1`
and `preloadoverlap`, the milliseconds of HOL startup before the driver's HOL
phase. An abandoned prediction reports `preloadmiss=1`.
The `-mb` entries are memory in MiB, not phases: `peak-rss-mb` is the HOL
process's peak resident memory as exec-action reports it; `anon-cap-mb` is the
worker's `RssAnon` cap on the action's process tree, and `peak-anon-mb` the
largest of its once-a-second samples of that tree, sampled until the result,
absent when the action ended before the first sample.
Releases before 0.14.72 can repeat a phase name; the coordinator folds the
repeats as exec-action does: the earliest `*start`, the latest `*end`, and
the sum of durations.
Publication here covers the action's result and log. A passing action's
checkpoint uploads happen after its result. A failed action's happen between
its log and its result, and an interrupted one's after its result. A failed
action's are timed as `share`, which encloses their `publish` span. With
`publication=pending`, the checkpoint upload runs in `after_result`. When a
failed-prefix continuation answers as it saves its new prefix, staging and
upload follow the result. The result omits `share` and reports any tool-cache
publish in `toolpublish`. Otherwise the pending result's `share` covers
staging and any tool-cache publish. Parallel action spans
overlap, as do
nested phase durations. Do not add their totals to obtain elapsed wall time.

`POST /v1/batches/<batch_id>/cancel`

- 200 `{"state": "<the batch's state after the call>"}`; cancelling a finished
  batch leaves it as it is
- 404 when there is no such batch

`GET /v1/batches/<batch_id>/events`

- 200, `application/x-ndjson`: one JSON object per line. It starts with every
  action's current state, then sends an action again whenever any of its
  fields changes, and ends with one batch line when the batch finishes. A
  stream with nothing to send for `REMOTE_EXEC_EVENTS_KEEPALIVE_SECONDS` sends
  an empty line, which clients skip, so a proxy doesn't close it as idle:
  ```json
  {"type": "action", "input_key": "…", "spec_sha256": "…", "theory": "…", "state": "…", "tier": "…", "attempts": 1, "interruptions": 0, "last_failure": null, "log_sha256": null, "failure_detail": null, "last_claimed_at": null, "finished_at": null, "worker": null, "timings": null, "log_inline": null, "deps_heap": null, "heap_key": null, "held_by": null, "held_since": null}
  {"type": "batch", "state": "done|failed|cancelled", "failure": "<message>|null"}
  ```
  A client detaches by closing the connection and reattaches by opening the
  stream again with the same `batch_id`. A read of the batch that fails while
  the database is out of reach is retried; the stream stays open.
  An action retrying after a memory failure has a `memory_retry` object in
  its status and event. It gives the failed `attempt`, `max_attempts`,
  `cause` and `max_heap_mb` in MiB. The cause and cap can be null when the
  worker did not report them. Older coordinators omit the object.
- 404 when there is no such batch

`GET /v1/queue`

- 200 `{"waiting": 0, "ready_standard": 0, "ready_high": 0, "running_standard": 0, "running_high": 0, "ready_run": 0, "running_run": 0, "waiting_ahead_standard": 0, "waiting_ahead_high": 0, "claimable_standard": 0, "claimable_high": 0, "ready_calls": 0, "held_checks_standard": 0, "held_checks_high": 0, "run_slots": 30, "run_floor": 0, "desired_burst_workers": 0, "max_burst_workers": 0, "hosts": [<host>, …], "phases": <phases>, "scaler": <scaler>, "locality": <locality>}`:
  the unfinished actions of running batches, the configured run cap (`run_slots`)
  and effective reserved floor (`run_floor`, clamped to that cap), the burst worker target and its cap
  (`max_burst_workers`), the
  hosts whose workers reported to this coordinator process in the last 2
  minutes, by id, the sums of the phase reports it got in the last 10
  minutes (see "Running"), and the last run of `REMOTE_EXEC_SCALE_CMD` in
  this process (`null` before its first), with the burst worker target it
  got and its error (`null` when it exited 0):
  ```json
  {"workers": 8, "at": "2026-01-01T12:00:00+00:00", "error": "scale 8 exited 1"}
  ```
  and, under `locality`, what locality (see Claims) did in this process:
  claims that took another batch than the head, wakes sent to another claim
  than the first in line, and of the hosts forgotten after their workers went
  quiet, their number, the theories and contexts they held, and how many of
  those no host below the scale-in line held; each build claim from a known
  host, also with locality off, by what its host held of the claimed theory
  (`hit_theory`, `hit_deps` for only its context, `missed_held` while a kept
  host held either, `unheld`); builds left for a holder, once claimed
  (`held_waits`, with `held_ms_total` from their first hold to the claim);
  and each such claim again by the host that ran the theory's latest action
  that saved checkpoints: claimed by it (`last_hit`), none known
  (`last_unknown`), known but above the scale-in line (`last_above_line`),
  claimed elsewhere after its hold ended (`last_hold_expired`) or with no hold
  (`last_unheld`), the claims elsewhere while it was kept that found no claim
  of it under way, waiting or woken (`last_not_waiting`), and after an ended
  hold, how often it claimed a build later (`last_reclaims`) and the
  milliseconds from the end of the first such hold until then
  (`last_reclaim_ms_total`); pending uploads (`pending_registered`) by how
  they ended (`pending_finished`, `pending_failed`, `pending_replaced`,
  `pending_lost`, `pending_quarantined`, `pending_expired`), claims by the
  uploading host meanwhile (`pending_hit`), and builds held for an upload,
  once leased (`pending_held`, with `pending_held_ms_total` from the hold's start).
  The phases:
  ```json
  {"window_s": 600, "reports": 4210, "seconds": {"memory_wait": 0.0, "claim": 812.4, "idle": 0.0, "lease": 12.5, "release": 31.0, "before_hol": 40210.7, "hol": 52300.2, "after_hol": 44102.9, "exec": 0.0, "complete": 950.3, "after_result": 3020.4}}
  ```
  Tier counts include both classes. `ready_run` and `running_run` are the
  run subsets across tiers. `ready_standard` and `running_standard` also include
  proof calls, of which `ready_calls` are ready.
  `claimable_standard` and `claimable_high` count
  distinct ready build input-key and spec pairs in each tier, excluding
  pairs with a live lease and actions currently held for their saver.
  `held_checks_standard` and `held_checks_high` count the ready checks
  currently held for their saver in each tier. Ready rows whose key and spec
  match a live lease stay in the tier totals until the lease settles.
  `waiting_ahead_standard` and `waiting_ahead_high`
  count running actions claimed ahead that have no current outline of their
  own and have an unfinished parent with no current outline. A current outline
  is one reported to this coordinator by a live lease and still recorded
  there. A phase's share of the workers' time is its
  seconds over the sum of all. A host is its workers' latest report,
  `age_s` seconds old,
  except that `cpu_idle_pct` is the latest one measured:
  ```json
  {"id": "<boot_id>", "cpu_idle_pct": 31.5, "mem_total": 133680000000, "mem_available": 61200000000, "budget": 120800000000, "reserved": 92300000000, "leases": 29, "memory_short": false, "rank": 0, "disk_free": 81200000000, "age_s": 1.2, "quarantined": null, "workers": 30}
  ```
  Memory is in bytes: `MemTotal` and `MemAvailable`, the `--cooperate-dir`
  budget, the charges of the leases held there and their number;
  `memory_short` is true when admission would hold back a child of the
  worker's `--max-heap` now; a worker that starts waiting for memory before
  claiming reports its host at once, and every 10 s while it waits. `disk_free` is null from workers too old
  to report them. Disk quarantine uses the most recent concrete reading from
  either worker kind for two minutes. `quarantined` is `"disk"` or `"failures"` while the host is
  quarantined, else null. `workers` counts the host's workers that, in the
  last 2 minutes, claimed or reported to this coordinator process, or
  heartbeat a lease it handed out: after a restart, a worker busy with one
  long action counts again only once it claims or reports.

### Worker

`POST /v1/work/claim` with `{"tier": "standard|high", "also_claim": ["standard|high", …], "worker": "<name>", "wait_s": 20, "host": <report>, "phases": {"<phase>": <seconds>, …}, "ahead": true}`
(`also_claim`, `wait_s`, `host`, `phases` and `ahead` are optional; `ahead`
says the worker can run an action claimed ahead of its parents, false by default; `phases` gives the
seconds the worker spent in each phase since its previous claim, each
non-negative, a missing phase 0; `wait_s` is how long the coordinator
holds the request open for an action to become ready, 0 by default and at
most 50, so that a proxy's usual 60 s idle timeout doesn't cut it; `host` is
the worker's report of its host, a host of `GET /v1/queue` without `age_s`, `quarantined` and `workers`,
with `cpu_idle_pct` measured since the worker's previous CPU sample, or null
when that is under a second old)

- 200 `{"attempt_token": "<uuid>", "batch_id": "<uuid>", "spec_sha256": "<sha256>", "input_key": "<sha256>", "theory": "<package>:<theory>", "lease_s": 120, "max_heap_mb": null, "ahead_parents": [{"input_key": "<sha256>", "spec_sha256": "<sha256>"}, …], "pipeline": false, "last_host": false, "checkout": null, "inline": [{"sha256": "<sha256>", "hex": "<lowercase hex of the file>"}, …]}`:
  `batch_id` is the batch the action belongs to, which the worker names in its log; `ahead_parents` lists the ancestors still building when the action was claimed ahead of them, each after its
  own such ancestors, and is empty for any other claim; `pipeline` asks the worker to build the action
  pipelined (see "Pipelining"); `last_host` says the claiming host ran the theory's latest action that saved
  checkpoints, so its worker passes `exec-action --last-host` (releases 0.15.32 and later) to try the failed
  prefix it recorded before the remote cache's checkpoint index and candidate entries; `checkout` is the
  batch's `Holbuild-Checkout`, if any, which the worker passes as `exec-action --checkout` (releases
  0.15.34 and later) so that the host keeps that record per checkout; `inline` lists the batch's inline
  files, empty when it has none
- 204 when nothing became ready for the tier within `wait_s`, with
  `Holbuild-Spilled: 1` when the claim's first tier isn't `standard` and the
  host it reported is an On-Demand burst host that claims fill after Spot

The worker checks each inline file against its digest and drops one that doesn't match, which
`exec-action` then fetches from the remote cache. The file whose digest is
the claim's `spec_sha256` is the spec, read without a fetch. The worker
writes every other inline file into the action's private temporary directory
and, for releases 0.15.55 and later, passes each as `exec-action --blob-file
FILE`, which puts it in the worker's local cache before the action looks for
its inputs, and passes `--inline-log` (see `complete`, below).

`POST /v1/work/<attempt_token>/heartbeat`, with no body or `{"host": <report>}`

- 200 `{"lease_s": 120}`: the lease now runs `lease_s` seconds from now
- 409 when the lease expired or was revoked (the batch was cancelled,
  failed or passed its deadline); the worker stops the action

`POST /v1/work/<attempt_token>/outlined`, once `exec-action
--pipeline` has published the action's outline (it then creates
`<result>.outline` beside its result file)

- 204, also for a token that is no longer live, which records nothing

`POST /v1/work/<attempt_token>/outline-withdrawn`, when an outlined action
falls back to building plain (the driver creates `<result>.outline-withdrawn`)

- 204, including repeated reports and reports for stale tokens. The first
  withdrawal of a live lease revokes its speculative descendants.
- 404 or 405 from an older coordinator. The worker continues the plain build.
- The worker retries other replies and transport failures with backoff until
  acknowledged or the lease ends. Reporting runs in the background while
  the worker monitors the action and its lease.

`POST /v1/work/report` with `{"tier": …, "also_claim": […], "worker": "<name>", "host": <report>}`,
the fields as for a claim, from a worker that isn't claiming, as while it waits for disk

- 204

`POST /v1/work/<attempt_token>/complete` with the `holbuild-action-result-v1`
record `exec-action --result` wrote as the body (`text/plain`), to which the
worker adds a `deps-key=<sha256>` line with the spec's dependency context
when the spec has one, a `checkpoint-saves=false` line when the spec says
`no-checkpoint-saves=true` or `skip-checkpoints=true` (a record without it
counts as allowed to save), a `checkpoint-target=true` line when the spec
says `checkpoint-target=true` (a record without it counts as a non-target,
which saves only a failed prefix), and to a `memory` failure a
`max-heap-mb=<n>` line with the `--max-heap` it ran `exec-action` under.
A `publication=pending` line says a failed action answered before uploading
its saved state. With `publication-scope=deps`, the pending upload covers a
fresh dependency heap and the coordinator can hold builds with a matching
`deps-key` for that host. Without the scope line, it covers a failed prefix
and holds builds of that theory in the same checkout. A failed record without
`publication=pending` uploads first. Passing and interrupted actions publish
after their result either way. The worker posts `published` (below) when the
upload ends. Workers ask for that order
(`exec-action --answer-before-upload`, releases 0.15.41 and later) unless
started with `--upload-before-result` (`REMOTE_EXEC_UPLOAD_BEFORE_RESULT=1`),
which keeps the upload before the result.
A `deps-heap=remote|staged|local|cold|unknown` line says what the HOL child
the action launched last loaded its dependencies from: a saved state restored
from the remote cache, a heap staged on the host, a host-local verified
preload, no saved state, or a state of no known origin; it is absent when the
action launched no HOL child. A `heap-key=<sha256>` line names the shared
dependency heap of the action's dependency context. The coordinator keeps
both with the result, serves them as `deps_heap` and `heap_key` and drops
those a later result lacks. An older coordinator ignores the lines.
A `log-inline=<lowercase hex>` line, which `exec-action --inline-log`
(releases 0.15.55 and later) writes, carries the log `log=` names, of at most
64 KiB, for a final `proof`, `tactic-timeout`, `script` or `timeout` failure
only. The coordinator refuses (400) one with bad hex, bytes that don't hash
to `log=`, or another status or failure, and keeps it as the action's
`log_inline` until the next result.

- 200 `{"accepted": true}`. For a lease its batch revoked, the coordinator
  keeps the record's log and any checked file and dependency digests supplied
  for its proof point, and, when the action is cancelled, its timings,
  `deps-heap` and `heap-key`.
- 400 when the record is malformed or is for another action than the lease's
  (a record with an empty `input-key`, which `exec-action` writes when it
  couldn't read the spec, is matched by its spec alone)
- 409 when the token is stale; the result is dropped

A worker that can't reach the coordinator or gets a 5xx, as while the
coordinator restarts, retries a `complete` until the action's lease would run
out.

`POST /v1/work/<attempt_token>/published` with `{"ok": true|false}`, after a
`complete` whose record said `publication=pending`, once the upload of its
saved state finished (`true`) or failed

- 204, also for a token that isn't a pending publication (late,
  repeated, replaced by a newer one, or from before a restart), which ends
  nothing

Migration `0014` adds `batches.priority`, with default 0. Before rolling back
to a coordinator image predating it, stop the coordinator and use the new image
to run `alembic downgrade 0013`, then start the older image. This removes only
scheduling metadata; action inputs, outputs and leases are unchanged.

`GET /v1/queue` includes `ready_priority` and `running_priority`: subsets of
the tier counts for build actions whose batch has a positive priority, and
`priority_cap`, which `running_priority` is counted against (see Claims). Do not add these subsets to the tier totals. Priority does not change
burst demand. Priority has no aging. Normal work can use workers for which no
priority action is ready, including while a priority batch waits on dependencies.

Migration `0015` adds `batches.ahead_cap` and `actions.ahead`. Before rolling
back to a coordinator image predating it, stop the coordinator and use the new
image to run `alembic downgrade 0014`, then start the older image. Actions
running ahead then look like any running action to the older image.

Migration `0016` adds nullable `actions.finished_at` and `actions.worker`,
which the coordinator writes on each claim and accepted result, and the index
`batches_running`, built concurrently, so that statements that look for the
running batches read only those rather than every finished batch kept for
retention. Deploy and qualify an image carrying only the migration before one
whose coordinator uses the columns, so that its previous-image rollback already
knows revision `0016`. An older
coordinator still serves the upgraded schema, but its `migrate` command does
not know the revision: to start an image predating `0016`, stop the
coordinator and use this image to run `alembic downgrade 0015` first. This
drops only the diagnostic columns and the index; result and scheduling state
are kept.

Migration `0017` builds an index on `leases(worker)` concurrently for idle
claims and heartbeats. To start an older image whose migration command
predates `0017`, run `alembic downgrade 0016` with the new image first.

Migration `0019` adds the table `batch_blobs`, small files a client sends
inline with a batch, deleted with their batch, and nullable
`actions.display_failure`, `actions.display_log` and `actions.display_timings`,
a running action's early failure report. Like `0016`, it ships in an image of
its own, ahead of the coordinator that uses it. To start an image predating
`0019`, run `alembic downgrade 0018` with this image first.

Upgrade in this order: apply `0019`, then deploy the coordinator that uses it,
since it reads and writes those columns. Workers and clients can follow in
either order. An older coordinator refuses a batch with `inline` lines, and
holbuild sends the batch again without them, once; it ignores a result's
`log-inline`, and an older worker ignores a claim's `inline`.

Migration `0020` builds indexes for the check summary concurrently. Deploy
and qualify an image carrying this migration before releasing the coordinator
that uses the indexes. That coordinator can then roll back to the
migration-only image with `0020` still applied. To start an image predating
`0020`, first run `alembic downgrade 0019` with the migration image. The
downgrade removes only the summary indexes.

Migration `0021` adds nullable `batches.deadline_at`. Deploy and qualify
the migration-only image before deploying a coordinator that uses the column.
That coordinator can roll back to the migration-only image with `0021` still
applied. To start an older image that runs migrations at startup, first
downgrade to `0020` using the migration image, after stopping coordinators
that use the column. The schema downgrade discards any stored deadlines.

Migration `0023` adds the table `call_results`, keyed by call (a batch id),
attempt token and sequence number, deleted with its batch. The call protocol
uses it to retain results. Deploy and qualify the migration-only image before any
coordinator that uses the table, so that its rollback image already knows
`0023`. To start an older image that runs migrations at startup, first
downgrade to `0022` using the migration image. The downgrade drops the table
and any rows in it.

Migration `0024` builds a covering index for unfinished actions by batch and a
separate index for ready and running actions. It creates both concurrently
before dropping the indexes they replace. Running coordinators can still
serve requests during the swap. Before starting a coordinator image whose
migration code predates `0024`, run `alembic downgrade 0023` with the new image
to restore the previous indexes.

[Proof calls over HTTP](CALLS.md) documents the versioned call protocol.

Upgrade all coordinator replicas before workers that send diagnostics with
`unavailable` call finishes. Roll back those workers before the coordinator.
Older coordinators reject these finishes with HTTP 422, so a worker retries
until it can finish or reaches its lease or drain deadline.

### Rolling out edit-check goal differences

Upgrade every coordinator replica to a version that accepts the
`goal_differences` and `scan_failures` fields, then upgrade the edit workers
before enabling either field on clients. Use a seed built by holbuild 0.15.90
or later for the opt-ins. Clients using the default format can omit both
fields throughout the rollout.

Before rolling back any coordinator to a version without either field, stop
clients from sending it. Let every unfinished edit carrying an unsupported
field finish or [cancel it](CALLS.md#follow-cancel-and-collect) and wait for a
terminal state. Older coordinators reject stored unsupported fields while
selecting edit work,
which can also prevent them from offering build leases.

### Calling points during an edit scan

With `scan_failures` and probe capture enabled, followers receive
`edit-failure` and `edit-point-ready` frames while the edit runs.
A ready frame with `local_spec: true` opens that exact saved point to
calls from the edit's checkout. The coordinator offers those calls to the
same host immediately. When the point is lost or superseded, its calls
cannot replay from source. The final `edit-result` still carries the edit
verdict. See [edit-check publication](CALLS.md#edit-check-publication).

Upgrade the coordinators and edit workers before depending on early calls.
Before rolling back either component, stop submitting scan edits and let
active scans and their calls finish or cancel them.

### Following a scanning build

An action spec can carry `option scan-failures=SECONDS`. The worker runs
the plain failure scan and posts each report to
`POST /v1/build-work/{batch_id}/{attempt_token}/frames/{seq}` before
posting the action result. The body contains `source` with exact file and
dependency digests and `frame` with the existing call frame encoding.
The coordinator validates the live build lease, retains the frame in the
batch's cursor order and announces it to followers on every replica.
Workers can retry a frame at the same sequence number. The worker stops
sending progress after a permanent frame refusal (a revoked lease still
stops the action), or after a failed post when the driver has written its
result or exited. The terminal result is reported independently of progress.

Opted-in clients use `/v1/batches/{batch_id}/follow?cursor=N` for ordinary
action and batch records plus the retained scan frames. A point-ready
frame allows an exact-generation call from the scanning checkout on the
saving host during the build. See [calls during a scanning build](CALLS.md#calls-during-a-scanning-build)
for the frame and admission rules. The first failed proof remains the
build failure. Later scan state serves only calls and never publishes a
theory or shared checked state.

Upgrade the coordinator replicas, then workers, then clients before
enabling the option on fleet builds. To roll back, stop submitting opted-in
builds and let active scans and their calls finish or cancel them before
reverting to the previous release. The stream uses the existing retained
frame table and needs no database migration.

## Local test fleet

`local-fleet` runs a command against a private fleet built from one holbuild
checkout, to try an unreleased coordinator, worker or `exec-action` on real
builds before it lands:

```bash
make bin/holbuild    # in the checkout to try
remote-exec/local-fleet --workers 8 --toolchain ~/.cache/holbuild/hol-toolchains/KEY ~/holbuild-branch -- \
  sh -c 'cd ~/project && holbuild build FooTheory --remote-exec "$LOCAL_FLEET_URL" --remote-only'
```

It starts a fresh Postgres database (`initdb`, `pg_ctl`, `createdb` and `psql`
on `PATH`; password authentication, since other accounts can reach its port),
that checkout's coordinator, the test suite's cache server
(`tests/fixtures/remote_cache_server.py`, which takes only requests carrying a
generated credential, for the same reason) and N workers, each with its own
cache. With `--shared-worker-store`, the workers also share the common host's
blob and checkpoint store, as needed for calls at running build scan points.
Their baked-releases root holds the checkout under its own version. An
action runs the checkout's holbuild when the client that submitted it is that
checkout's `bin/holbuild`, as `holbuild` on the command's `PATH` is; a client of
another version makes the workers fetch and build that release. The command runs in a process group of its own with `LOCAL_FLEET_URL`,
`HOLBUILD_REMOTE_CACHE_URL`, `HOLBUILD_REMOTE_CACHE_CURL_CONFIG`,
`HOLBUILD_REMOTE_EXEC_CURL_CONFIG` and `HOLBUILD_CACHE` pointing at the fleet,
`HOLBUILD_COOPERATE_DIR` at the memory budget it shares with the workers,
every other `HOLBUILD_REMOTE_CACHE_*` and `HOLBUILD_REMOTE_EXEC_*` variable
unset, and the checkout's `bin/` first on `PATH`; it keeps the rest of the
caller's environment but bash's `SHELLOPTS` and `BASHOPTS`. Don't pass `--remote-cache`
to it: a command-line cache wins over the environment. Theory cache keys don't
include the holbuild version, so a development build's outputs must never
reach a shared cache. A project whose outputs are already up to date builds
nothing, so the fleet sees no work: start from a tree without them.

The fleet starts with no HOL toolchain, and `--remote-only` won't build one.
`--toolchain <cache>/hol-toolchains/<key>` (repeatable) uses one already built
in another holbuild cache: its `hol/` tree is read in place, since HOL bakes in
its absolute paths; its locks, `last-used` marker and analysers stay private to the run, so the run
holds no lease on it: seed from an entry in current use, which that cache's
garbage collection won't retire mid-run. `holbuild buildhol` in the project
prints the path of the one it uses.

The services, the workers and the tools that set them up (`uv`, `alembic`
and the Postgres tools) start from an empty environment, so none of the
caller's settings or config files (a deployed fleet's `REMOTE_EXEC_*`, curl's,
libpq's, uv's) reach them: of the caller's environment, only `PATH` passes, `uv`
also keeps `HOME` and `UV_CACHE_DIR` for its cache, and the workers also get
the `HOL4_*` solver settings, which stand in
for the worker image's. Their `HOME` is a private directory in the run
directory. Inside a Slurm allocation, its memory (`--mem` or `--mem-per-cpu`)
is the workers' admission budget.

The run directory (`--dir`, else a new one in `~/.cache/holbuild-local-fleet`)
must be new or empty, a plain path of at most 89 characters (Postgres's socket
is in it), and is made readable by its owner only; the workers' `TMPDIR`
is inside it. The services and workers run in sessions of
their own, so a terminal's Ctrl-C reaches only the launcher, and `127.0.0.1` is
added to the command's `no_proxy`. On exit, interrupt or termination the command's
process group is stopped (TERM, then KILL after 10 s), then the workers, which drain while the coordinator and cache still
take their results, then the coordinator and cache. The run directory keeps
the logs and CSV copies of the `batches`, `actions` and `leases` tables, and
`--keep` also keeps the database and caches. Master and a branch both report
the next version, so compare them in two runs.

## Attempt export

Run `entrypoint.sh export-attempts --since <timestamp> --until <timestamp>`
with `REMOTE_EXEC_DATABASE_URL` set. The command writes JSON lines from a
read-only database transaction. A batch row with
`"recorded_from_submission": false` has partial history because it was submitted
before recording began. That history cannot reconstruct the batch's queue.

Each `process_epoch` row identifies a coordinator process, its start and
the last time through which it flushed observations. It also says whether
the process stopped cleanly. Worker and host spans name their process.
An open span with `cut` set has an unknown tail after its process's last
flush. A different coordinator starting supplies no evidence about when
that span ended. A `coordinator_coverage` row flags windows without a
single certified coordinator history. A clean stop ends the replica's
overlap. Earlier processes without a clean stop are listed in
`uncertified_prior` because their outline reports cannot be attributed to
a replica. An `observation_gap` row identifies the affected attempt and
why its history is incomplete, including an outline reported during an
earlier overlap while that lease still lives. Withdrawing a live outline
records an `outline_evicted` gap from that time on the recording coordinator
until the attempt lease ends. Exact replay requires a certified interval
and complete records for the affected batches and attempts. Use an
observation window after every serving coordinator has
been confirmed to run a version with attempt recording. Older versions
leave no process epoch during a rolling upgrade or rollback.

Queue events and attempt ends have statement times. Replay uses them to
order transitions. When a transaction writes several transitions, a cut
between those times gives an intermediate replay state. A database
snapshot sees all of that transaction's changes together after commit.

The `saving_seed` gives the newest pre-window save for a theory and
checkout. The `check_seed` supplies the previous check outside the
exported batches. Its source is either a lease handout or a check that
finished by reusing a peer's result.

Replay takes its memory readings from the exported records. A batch
that finished before the window can have a recent reading used by the
live summary but absent from the export. Replay counts a check without
a usable reading as `no_evidence`.

`GET /v1/checks/summary?since=<timestamp>&until=<timestamp>` uses the client
token. It reports aggregate check, locality and shadow counts and wait
times. Room observations with a null worker count have unknown placement
because one or more leases were granted before attempt recording began.

## Tests

The tests need a Postgres role that may create databases:

```bash
REMOTE_EXEC_TEST_DATABASE_URL=postgresql+asyncpg://postgres:postgres@localhost/postgres uv run pytest
```

With `REMOTE_EXEC_LEASE_TRACE=<file>` set, `tests/lease_trace.py` records every
committed change of the `actions`, `leases` and `batches` rows in the
coordinator's test database (the one the `remote_exec_engine` fixture makes),
one JSON line per test, each change tagged with the coordinator code that wrote
it (a worker's request with its attempt token, the lease reaper, the rest of
the coordinator, or the test itself). A write no coordinator method tags is
recorded as `unclassified` with its call site. The records let runs of
`tests/test_coordinator.py`, `tests/test_contention.py` and `tests/test_load_ahead.py`
be checked against a formal model of the lease protocol kept outside this repository.

```sh
REMOTE_EXEC_LEASE_TRACE=trace.jsonl REMOTE_EXEC_TEST_DATABASE_URL=... uv run pytest \
  tests/test_coordinator.py tests/test_contention.py tests/test_load_ahead.py
```

Unset, the recorder isn't loaded.

## Cache membership

`GET /v1/cache/members` accepts the client, worker, or derived read-only
discovery bearer token and returns `text/plain`:

```text
holbuild-cache-members-v1
https://cache-a.example
https://cache-b.example
https://cache-c.example
```

The response lists the configured cache identities in order without credentials.

Clients refresh membership every 30 seconds when the deployment sets
`HOLBUILD_REMOTE_CACHE_DISCOVERY_URL`. Set `HOLBUILD_REMOTE_CACHE_ALLOWED_URLS`
to the comma-separated identities allowed to receive the cache credential,
including every configured cache and any temporary identities served by an
older coordinator. Discovery can only select from that list. A response
containing credentials, an unknown endpoint or an omitted permanent member is
rejected. Existing inline cache credentials and `HOLBUILD_REMOTE_CACHE_CURL_CONFIG`
continue to authenticate cache requests. Discovery uses
`HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG`
(or `HOLBUILD_REMOTE_EXEC_CURL_CONFIG`), a curl config holding the coordinator
bearer header. With credentials, inline or from a cache curl config, every
allowed endpoint must be `https://`: otherwise clients skip discovery and
workers refuse to start.
Workers instead write a derived read-only token to a temporary
curl configuration file for the child: HMAC-SHA256 of `holbuild-cache-members-v1`
keyed by the worker token, encoded as lowercase hex. Only the membership
endpoint accepts this token; it cannot claim work, heartbeat, report results,
submit batches or inspect the queue. The worker bearer is never written to
this file, and `HOLBUILD_REMOTE_EXEC_*` settings are excluded from the child
environment. Cache credentials remain separate and stay in trusted worker and
`exec-action` processes; HOL does not receive them.

Upgrade the coordinator before workers so it accepts derived discovery tokens.
Older coordinators reject them, leaving child discovery on the permanent cache
ring; workers never fall back to exposing their bearer. Existing clients and
workers remain compatible with the upgraded coordinator. Workers keep passing
the permanent ring as `--remote-cache`: it is the child's validation and stale
fallback baseline, while live discovery updates the effective ring throughout
an action. Python independently refreshes the ring for release-spec downloads.
Discovery never follows redirects. A listed temporary member whose name does
not resolve on that host yet is left out until a later refresh finds it (a
resolver may cache the name's earlier NXDOMAIN for minutes). Permanent members
are always kept. If discovery fails, the last complete ring remains usable for
60 seconds, after which requests use the permanent configuration.
GET/HEAD, from clients, workers and the coordinator's completion check alike,
ask every member before reporting a miss, so an object a node has not yet
uploaded to the shared store is still found on that node. Writes keep the
two-node bound unless neither node gave an HTTP response. Then they go on until
one does. Workers pass `HOLBUILD_REMOTE_CACHE_PREFERRED_URLS` (see
[Several servers](../docs/caches.md#several-servers)) to their builds and use it for spec downloads, so a deployment spread
over several data centers can point each worker at its nearest members.
