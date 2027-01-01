# Proof calls over HTTP

A call runs a solver at a point in a proof. The coordinator grants a
worker a lease and stores the worker's results as they arrive. A client can
follow the call before the worker finishes and can reconnect to any coordinator
that serves the same database.

The call protocol uses `/v1/calls` with the usual client bearer token and
`/v1/call-work` with the usual worker bearer token. The reference client is
`holbuild call --remote-exec URL`. Use `--build-record FILE` to read the
coordinator URL and curl header file path from the marked build that
provided the handle.
Clients that make many calls can keep an HTTP connection and speak the protocol
directly.

## Submit

`POST /v1/calls` takes the UTF-8 `holbuild-call-request-v1` request used by
`holbuild call`. Its first line is the version, followed by one `key=value`
per line.

- `invocation` is a client-generated ID. Resend the same request to retry. Reusing the ID with a different request returns 409.
  A retry joins the original submission and returns the same call ID.
- `handle` is the complete `holbuild probe-point` line from a marked check.
  The handle includes `lease`, the fleet attempt UUID used for routing.
  Supply `file` and `deps` separately with the checked source digest and
  dependency identity the caller expects. For a handle from a failed edit
  verdict, supply `checkout`, the caller's checkout digest as used in the edit
  request. This also applies to a location call anchored on that verdict.
- A handle with a generation opens that exact state or returns `unavailable`,
  except a `before` handle with a `replay` field, described below.
  A solver opening a handle cannot rely on reading the script's own source
  by path. The temporary replay directory may have been removed.
  An unsaved handle with an empty generation requests a replay at its visit.
- To address a location directly, supply `location` as
  `hole DECL_START PATH SPAN VISIT`, `step DECL_START PATH SPAN VISIT`,
  `before DECL_START`, or `end`. Declaration starts are byte offsets in
  the source and visits start at one. A span uses byte offsets relative to
  the tactic text, in the same `START-END` format as a handle. To replay from
  source without a dynamic proof path, use `PATH=-` with an explicit span.
  It matches the first executed step at that start byte that ends within
  the span, counting visits across dynamic paths. A selector's point sees
  the goals it selected. A span inside an unsplit tactic is unavailable.
  With an exact path, a span of `-` matches any span.
  Supply `action` (the marked build action's `input_key`), `attempt` (its
  `proof_lease`), and `checked-file` and `checked-deps` (its `proof_source`
  digests). Supply the caller's expected `file` and `deps` as with a handle.
- A before-declaration request may repeat `location` in increasing byte
  order. Each solver runs in its own process at the boundary. An optional
  `statement` is the SHA-256 of a HOL term in a cache blob, parsed at each
  boundary. `placeholders=true` skips earlier proofs and disables state saves.
- `entry` names the qualified SML function. `arguments` is the SHA-256 of
  its arguments blob. Each `module`, `read-only` and `data` line contains
  `SHA256 NAME`. Use `producer-module`, `producer-read-only` or
  `producer-data` with `KEY OUTPUT NAME` to supply the SHA-256 producer key,
  its output name, and the file name.
  The coordinator waits for an in-flight producer and reads its cached
  manifest before admitting the call. It sends the worker the output hash.
  For compiled modules, produce the output with `run-action --toolchain-exact`
  using the marked build action's `toolchain_exact`. The producer key then
  selects output compiled for that HOL executable and base state.
  Workers that support explicit loads can receive repeated `load=MODULE`
  lines in load order. The coordinator forwards these lines unchanged.
- `cores` defaults to one. `limits` is the solver's limit text. `wall`
  is an optional overall solver time limit in positive integer seconds.

A successful submission returns HTTP 201 with `{"call_id":"<uuid>"}`. A new
call also carries `timing`: the coordinator's milliseconds for the submission,
split into `turn_ms` (the wait for the call's turn and a database connection),
`write_ms` (the database work), `commit_ms` and `producers_ms` (looking up the
producer files a call names).
The request's file and dependency digests must match the marked build's
record for the source attempt. A mismatch or missing record returns HTTP 409
with `detail: "stale_handle"`. The coordinator checks the record again before
it grants the work. The worker checks the actual point state before it starts the solver.
Replay requires a worker that implements the replay operation.

## Follow, cancel and collect

`GET /v1/calls/{call_id}/follow?cursor=N` streams newline-delimited JSON.
Start at cursor zero. On reconnect use the last durably accepted cursor.
Blank lines keep a quiet stream open at `REMOTE_EXEC_EVENTS_KEEPALIVE_SECONDS`.
`REMOTE_EXEC_EVENTS_FALLBACK_SECONDS` controls how often the stream rereads
committed results without a notification.

A frame line has `type: "frame"`, `cursor`, `attempt_token`, `seq` and a
`frame` object. Its `content` is Base64-encoded. The `candidate` and
`checked` frames carry solver results. For a replay, `replay-us` gives the
time spent replaying in microseconds, `saved` carries a new point handle
and `refused` names an earlier declaration whose proof failed.
A call at `before DECL_START` may return a saved handle with `kind=before`.
A follow-up opens the state with the same goal and skips replay. Saving is
optional and leaves the solver result intact if the checkpoint cannot be
written or published. Calls with placeholders, scratch inputs, a tool cache,
or extra inputs or outputs continue to use locations.
The handle is sent once the state is saved on the worker's host, before its
shared copy is uploaded. Its `replay` field is the request's `statement`
digest, or `-`. A follow-up on the fleet that cannot open or load the state,
because the upload is unfinished or failed, the state was evicted, its shared
copy can't be read or HOL can't load it, replays to the boundary instead. It
reports `replay-us`, saves nothing and returns no new handle.
Cursors increase in database commit order across all attempts of the call.

For a scan point, each `candidate` or `checked` frame contains a JSON
object with `text` and `provenance`. The provenance has `scan: true`,
`assumed` and `skipped` declaration-name arrays. It comes from the saved
point record. The solver can read the same declaration lists through
`HolbuildCall.scan_provenance ()`, which returns `NONE` at ordinary points.

The terminal line has `type: "tail"`, `cursor`, `state`, `outcome`,
`off_host` and `collected`. The state is `done`, `failed` or `cancelled`.
A successful call that used no replay has a null outcome when its saver host is unknown.
A failed or unavailable proof call can include `detail`, a bounded diagnostic
from its completing worker or a coordinator diagnostic. The client reports
the diagnostic if supplied. Older peers may omit it.
For a proof call, `ready_at` is when the request became claimable after
resolving any producer inputs. Its batch status records the number of grants
in `attempts` and the most recent grant's `worker` and `last_claimed_at`.
On a call that ran once, the interval from `ready_at` to `saver_hold_end_at`
is the saver preference window. It ends at the first observed release,
the preference deadline, or the claim, whichever comes first. The interval
from `saver_hold_end_at` to `last_claimed_at` is the remaining queue time.
With an unknown saver the preference window has zero duration.
When available, `phase_ms` in the tail gives the completing proof call
attempt's worker phase durations in milliseconds. A phase that occurred
several times gives the sum of its durations. Older workers can omit these
timings. The result frames are available before the phase summary.

`call-worker` runs from receiving the claim to sending the finish.
`call-accept` (stopping background edit preparation and refreshing the cache
members), `call-release` (fetching the spec and release, up to starting the
driver) and `call-driver` (the driver from start to exit) are consecutive parts
of it.
Within `call-driver`, a saved-point call records these consecutive phases:
`call-setup`, `call-find-state`, `call-wait-save`, `call-pin`,
`call-toolchain`, `call-inputs`, `call-host-admit`, `call-admit`,
`call-start-hol`, `call-load-state`, `call-load-modules`, `call-enter`,
`call-solve`, `call-exit`, `call-report`, `call-reap` and `call-remove`.
`call-first-result`, `call-last-result` and `call-deliver-result` overlap
them: the last totals the time spent relaying result frames and acknowledging
them to HOL. So does `call-teardown`, from the driver's terminal status to its
exit. From `finished_at` to the command record's `ended_at_ms`, the follow
stream delivers the tail and the client finishes its results. The record is
written after `ended_at_ms` is taken. Those two stamps come from the
coordinator's clock and the client's.
Of the interval from `last_claimed_at` to the action's `finished_at`,
`call-worker` leaves out the coordinator's work after the first stamp and before
the second, the claim's response and the finish's request in transit, and any
retry of the finish, which waits at least a second.
An older attempt can still append a complete frame after the terminal line.
Use collection to learn whether any such frames have committed.

`POST /v1/calls/{call_id}/cancel` requests cancellation. For a running attempt,
its next heartbeat asks it to stop and the call stays open while the worker
drains its frames. A call with no running attempt becomes cancelled immediately.

Once the client has durably accepted the results and verified or dropped each
candidate it will use, it posts `{"cursor":N}` to
`/v1/calls/{call_id}/collect`. The response has `cursor` and `collected`.
If a later frame has committed or the call is still running, collection returns
`collected: false`. Follow from the last accepted cursor and try again. A
successful collection deletes the frame rows and releases the state pin.
The batch status remains. A retry returns `collected: true`, and a frame
posted after collection receives HTTP 410 with `detail: "call_collected"`.

Uncollected results expire with their ordinary batch under
`REMOTE_EXEC_RETENTION_HOURS`. The default is 168 hours.
The periodic sweep fails a pending proof call once it reaches the global batch
deadline, and an unclaimed edit once its claim window expires. A granted attempt
follows its lease and the request's wall limit.
Exceeding the wall limit ends the call as failed. An explicit cancellation
ends it as cancelled. Both drain results already emitted by the child.

## Edit-check receipts

`GET /v1/calls/{call_id}/receipt` uses client authentication and returns
a JSON receipt for a terminal edit call. It uses the call ID returned
by submission. HTTP 404 indicates an unknown or non-edit call. HTTP 409
with `detail: "receipt_not_terminal"` means the call or its attempt evidence
has not finished.

Edit requests use the saved seed attempt's recorded host. The optional
request host is advisory. Only compatible workers on that host may claim
the edit, using either ordinary or check-worker capacity. If the seed has
no recorded host or the coordinator knows that the host cannot take the
request, submission returns the call ID with an immediately terminal
`unavailable` result. Admission checks the fresh memory report for each worker
kind, including the worker's 6,144 MiB memory floor. When another coordinator
is listening, local unavailability observations allow the same 500 ms claim
window as an unknown host because the other replica may have an eligible
worker. An unclaimed edit expires after that window. A worker's
memory refusal also ends the edit with `unavailable`. Clients can use the
ordinary build path in these cases.

A fresh ordinary host report carries the charge of a held preparation
lease separately from measured `mem_available`. An edit may claim below the
memory floor if reclaiming the lease could bring it up to the floor.
The worker checks actual headroom when admitting the edit.

The receipt contains `call_id`, `state` and `outcome` (as in the follow tail),
the accepted edit `verdict`, the registered `input_key` and `spec_sha256`,
the saved-state `target_host` and the `answering_host` of the accepted
verdict. The `outputs` field contains the accepted stored theory's output
identities. An absent verdict, registration, host or stored theory is null.
The `attempts` array lists every lease in grant order, with `attempt_token`,
`host`, `outcome` and `leased_seconds` measured from the grant to its recorded
expiry or end. Receipts remain available after collection until batch retention
expires. The receipt also includes `ready_at`, `saver_hold_end_at`,
`saver_released_at` and optional `detail`. An admission refusal records
the reason and ends the hold without leasing work.

The `preparation` object reports `state`, `worker_seconds`, `reason` and
`retained`. Its state is `none`, `queued`, `running`, `finished` or
`stopped`. The worker offers preparation with holbuild 0.15.92 and later
drivers, which participate in the shared memory handoff. A preparation that
exceeds the worker's process-tree anonymous memory cap stops with reason
`memory_cap`. The worker also stops preparation at the request's wall deadline
or when it cannot deliver running reports before they expire. The report
route returns HTTP 204 only for a stored update. It returns HTTP 409
when the call already has a terminal report or the update is stale.
After a deadline or report expiry, the last queued or running state stays
visible for up to ten seconds while the worker reports final accounting.
If no terminal report arrives in that time, the receipt shows a stop with
the latest available accounting. A later terminal report can update it.
Each retained context has a `file`, `host`, `bytes`
and stable `state` ID.

`used_state` gives the ID of the selected saved state, with `resumed_host`
when known. A declaration-end context uses a digest. A failed-proof state
uses its point and generation digests joined by a dot.
`replay_seconds` counts declaration execution before the edit and unchanged
tactic execution in the edited declaration, excluding saves. It includes
setup for resumed proof prefixes where the declaration timing leaves it out.

New edit leases include `claim_timing` in microseconds. `scan_checkout_us`
and `scan_us` sum connection checkout and candidate scans through connection
return across pages. `non_winning_us` covers other candidates tried in the same
claim. For the winning candidate, `turn_wait_us` is the coordinator's
transaction admission wait. `grant_checkout_us` covers connection checkout
and entering the local transaction context. `begin_and_lock_us` covers
starting the PostgreSQL transaction and acquiring the batch row lock.
`grant_us` runs from locking the row through writing the lease and attempt.

The optional `commit` fields measure the time from writing the lease through
saving the call control (`control_write_us`), building the claim response
before commit (`claim_response_us`), the commit round trip (`commit_us`),
and the whole claim loop through commit (`total_us`). These fields are saved on a
subsequent control write by the coordinator that granted the lease. They
may be absent if it restarts, the timing is evicted, or subsequent writes
go to another replica. These measurements add no database round trips.
Older coordinators may omit the timing fields during a rolling upgrade.

## Edit-check publication

An edit check streams an `edit-result` frame with its verdict. A
`failed` verdict supplies `handles`, the ordinary marked probe-point lines,
and `goal_log`, the ordinary goal report including its header and all rendered
goals. The enclosing follow frame can include `verdict_sent_unix_us`, a
Unix microsecond timestamp taken when encoding that delivery. A delivery
of the same verdict after reconnecting can have a different timestamp.
When resident validation classifies manifest reads, the verdict's
`statistics.manifest_rehashes` counts actual rehashes for a `missing` stamp,
an `invalid` stamp or a `recent` manifest inside the validation race window.

An edit request with `goal_differences=true` shows later goals as
differences from the first, as with `build --goal-differences`. The field
defaults to `false`. Goal differences require a seed from holbuild 0.15.90
or later. An older seed returns `unavailable` for a goal-differences edit
without a failure scan. A requested scan reports its own driver version
error.
Follow the [coordinator rollout and rollback order](README.md#rolling-out-edit-check-goal-differences) before sending this field.
An empty list or string denotes absent handles or goal output. Older drivers
omit these fields. The verdict anchors calls to its revision and
checkout as soon as the frame arrives. The coordinator holds those calls
until the edited spec and probe points are installed in the edit host's
cache, then offers them only on that host. Saved probe states from failed
edits stay on the saving host. If the host evicts a saved generation, a
call to that generation returns `unavailable`. The worker still copies
the edited spec to the remote cache so it can read it after local eviction.
The pending deadline is 60 seconds. A local installation failure
returns HTTP 409 with `probe_publication_failed` on submission, or an
`unavailable` tail with optional `detail` for a queued call. A newer edit
verdict in the same checkout and theory makes the handles stale.

An edit request may set `scan_failures` to a duration in seconds. Its seed
must use a holbuild driver at version 0.15.90 or later. A worker
streams an `edit-failure` JSON frame for each failed proof it finds during
the scan, starting with the original failure. Later frames name the earlier
failed theorems that were assumed and carry elapsed time in microseconds
from the first failure. The final `edit-result` remains the verdict and
includes `additional_failures` and `scan_stop`. When the worker supports
`edit-point-ready` and probe capture is enabled, it sends a ready frame before
`edit-result` for each callable failure state it finishes installing. Its `handle`
matches the proof failure at `failure_index`, counted from zero in this
attempt. The first failure keeps its ordinary handle and state. Later
saves use the remaining scan budget. A save cut off by the deadline
produces no ready frame. Scan states are never published to a remote cache.
Failed edits with this option skip shared checkpoint and tool publication.

A ready frame with `local_spec: true` confirms that the worker also installed
the edited action spec. The coordinator records that handle's point and
generation before streaming the frame. A call with the same checkout,
source and dependencies can run on the saving host as soon as the frame
arrives, while the scan continues.

Later failures have `kind=scan-failed` handles and require a saved
generation. A call against an unregistered generation or another checkout
returns `stale_handle`. A newer edit verdict, build attempt or peer-completed
build for the same checkout and theory also makes the point stale. If the host
loses the saved state, the call returns `unavailable`. These calls use only the
saved state.
Their solver input and results include the scan's assumed and skipped
declarations.

After a `passed` verdict, the same HOL run finishes the ordinary build and the
worker streams an `edit-publication` frame. Its JSON content has an
`action` with the ordinary input key and one of these statuses.

- `ready` means the theory was published. The `outputs` object contains
  the normalized theory data digest, hashes of the four theory interface
  files, and hashes of any declared extra outputs. Marked ordinary builds
  report the same output identities. The optional `toolchain_exact` digest
  identifies the HOL executable and base state. A waiting build completed by
  the publication reports the edit lease, its proof source and the digest.
- `not_stored` carries an `error`. The proof verdict and checked states
  remain available after an export or storage failure.

The tail retains `publication`. If the lease ends after `passed` before
the worker reports publication, the tail reports `not_stored`. Export
and publication times are in `phases_ms`, including `passed_to_ready` on
success. The coordinator exposes their totals through the call metrics.

The worker registers the assembled action under the call's lease before
reporting `passed`. An ordinary build with the same key and spec waits
for the lease and can reuse a successful publication. A different spec
can run independently. If a matching build already holds the lease, the
edit request declines with `build_in_flight`. If the edit lease ends
without publication, a waiting ordinary build can claim the action.

## Calls during a scanning build

An ordinary build submitted with `--scan-failures SECONDS` uses the same
failure scan and point kinds as an edit. Its client follows
`GET /v1/batches/{batch_id}/follow?cursor=N`, beginning at zero. The
ordinary action and terminal batch records retain their existing format.
Call IDs use the call follow endpoint instead.
Each additional `scan-frame` record carries the batch-wide `cursor`,
`input_key`, `attempt_token`, attempt-local `seq` and `progress` object.
`progress.source` contains the worker's exact `file` and `deps` digests.
`progress.frame` has the call frame's `kind` and base64 `content`.
The kinds are `edit-failure` and `edit-point-ready` with the JSON
payloads described above. The build client emits `proof_failure` and
`point_ready` JSON events for input keys in its confirmed plan. It advances
the cursor past unmatched frames without emitting them. Reconnect using
the greatest received cursor. The stream retains frames until the batch is collected
by retention.

A ready frame records the exact point and generation before it is visible
to the follower. Submit the handle with the matching checkout, file and
dependencies in the normal call request. The coordinator can admit both
the first failed point and later scan points before the build completes.
It pins the source attempt and offers the call only to the saving host.
An unrelated checkout or a newer edit verdict, build attempt or peer
completion of the same checkout and theory makes a registered point stale.
A lost or unregistered later scan point cannot be replayed. The solver
receives the same provenance as for a scanned edit.

The terminal failed action and its log still provide the build verdict,
including when an unavailable frame endpoint prevented live delivery.
An attachment without the scan option still reports the retained final
failure and its continuation summary. The worker's result records the
retained primary diagnostic boundary and scan trailer offset, which
the coordinator returns with that log. Only such a receipt authorizes
scan-summary decoding.
Batches without the option use the ordinary `/events` stream and ordinary
call admission.

## Worker operations

Use the call-work endpoints for a call lease. The ordinary heartbeat and
completion endpoints refuse it, and ordinary build hints have no effect.

- Capable workers set `accept_calls: true` on `POST /v1/work/claim` to wait
  for either a build or a proof call and receive at most one lease.
- Only workers that set `accept_goal_differences: true` alongside
  `accept_edits: true` on either claim endpoint can claim an edit that sets
  `goal_differences=true`.
- `POST /v1/call-work/claim` takes a worker report in the same shape as the
  build claim. Check host memory before asking and report a refusal with
  `host.memory_short: true`. The reply is HTTP 204 when no call can be
  granted. A grant supplies `call_id`, `attempt_token`, `lease_s`,
  `source_attempt`, `source_spec_sha256`, the original `request` and
  `off_host`. Optional `max_heap_mb` and `wall_s` set the heap cap in MiB
  and the time limit in seconds.
- `POST /v1/call-work/{call_id}/{attempt_token}/heartbeat` takes the usual
  heartbeat body. A live lease returns `lease_s` and `stop`. A true
  `stop` requests a drain. A revoked lease returns HTTP 409.
- `POST /v1/call-work/{call_id}/{attempt_token}/frames/{seq}` takes a frame
  object as above. Number frames from zero for each attempt. Keep the same
  attempt, sequence and frame when retrying. The acknowledgement
  `{"cursor":N}` is sent after the commit. A repeated frame gets its original
  cursor, including when the attempt's lease is gone.
- `POST /v1/call-work/{call_id}/{attempt_token}/finish` takes `outcome`
  (`done`, `failed`, `cancelled`, `stale_handle`, `unavailable` or `memory_refused`)
  and optional booleans `replayed` and `saved`. A proof call worker can also
  send its `phase_ms` summary. For `failed` or `unavailable`, it may send a
  `detail` string of at most 8192 characters. A save must come from a replay.
  Send finish after draining the child. A completed edit can finish
  earlier when the driver supports handoff, the action root is unlocked, and
  the verdict and required publication or probe readiness frames are committed.
  The worker reaps optional driver cleanup separately. The newest attempt may set the
  call's status while it holds a lease. A finish without that lease returns
  the current tail. `unavailable` reports that the named generation cannot be
  opened, its source spec has expired, a required input was lost or cannot
  be read or validated, or the source build used a release without a call
  driver. `memory_refused` returns a proof call for another worker and ends
  an edit with `unavailable`.
- `POST /v1/call-work/pins` takes `{"call_ids":[...]}` and returns
  `{"release":[...]}` for the collected or expired calls in the list.

For a proof call, the host that ran the source attempt has first access through repeat-check
routing. A refusal, lack of room for the repeat, or expiry of the placement hold
opens the call to ordinary workers elsewhere. A call counts against the same
host room as a check. A check worker's memory sample applies to its own call
claim. Ordinary worker observations continue to drive build admission and packing.

When a build republishes a saved generation, it can reuse the shared cache's
exact theory module blobs after the local copies have been evicted.

Before starting HOL, the worker applies its cache size and free space limits
while holding the saved generation. The sweep counts the call's scratch bytes
toward the size limit and leaves all request inputs in place.

`GET /v1/calls/metrics` reports retained outcomes and frame rows.
`off_host` counts terminal calls whose last grant was away from the state host,
including replays and failures. `stale_handle` includes calls that ended with an
unavailable generation. `stale_submissions` counts rejected requests on the
coordinator process that handled them.
