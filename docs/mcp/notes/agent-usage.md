# Using background discharge from an agent

- Call `hol_search_gaps` (with `file`, optionally `theorems`) to start discharge of cheat/open gaps in a script right now.
- Poll `hol_file_status` (with `file`) to read `findings`: `searching` becomes `closed` with `tactic`, `stage`, and `ms`, or `open` with a `note`; `hol_check` also returns the theorem's findings and `closed_by`.
- `[mcp.background] enabled = true` turns background work on; `when = "request"` (default) starts only on `hol_search_gaps`, `when = "open"` starts after `hol_check`, `when = "build"` starts after a failed build, and `when = "watch"` polls files automatically.
- Watch mode watches scripts opened, checked, statused, or searched in the session and polls their content hash about every 0.5 s.
- On an edit (new hash), watch mode cancels the old hash's job and starts a job for the new hash when it has cheat/open gaps; when `hol_check` reports `proved`, that file/hash job is cancelled.
- Exact `[mcp.background]` keys: `enabled`, `when` (`"request"`, `"open"`, `"build"`, `"watch"`), `closers`, `project_closers`, `applicable_top`, `holyhammer`, `provers`, `attempt_ms`, `gap_ms`, `total_ms`, `max_workers`.
- Provers are a table of names to executable paths, e.g. `provers = { eprover = "/path/eprover", vampire = "/path/vampire", z3 = "/path/z3" }`.
- Stage 1 tries `closers`, stage 2 `project_closers`, stage 3 `applicable_top` metis candidates, and stage 4 `holyhammer` with the configured `provers` when `holyhammer = true`.
- `attempt_ms` bounds one tactic/prover attempt, `gap_ms` one gap, and `total_ms` the whole background job.
- `watch` is off by default because `enabled = false`; set `enabled = true` and `when = "watch"` explicitly to keep discharge running for the item being proved.
