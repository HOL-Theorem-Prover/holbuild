---
name: holbuild-mcp
description: Prove or repair HOL4 theorems in a holbuild project with the holbuild MCP server. Use when the holbuild MCP tools are available and a theorem in a Script.sml file has a gap, a failing proof or a cheat, or when a build reports a broken theory to fix.
---

# holbuild-mcp

The holbuild MCP server exposes its tools in groups (`file`, `search`, `build`,
`session`, `background`, `slow`). `tools/list` lists only the tools of the
groups turned on by the `tools` key of the `[mcp]` configuration; by default
`session` is off. A call to a tool of a group that is off answers
`tool_disabled: <group> is off (<source>)`. Do not retry it: use the tools that
are listed.

## Tools by group

- **file**: `hol_project_status`, `hol_outline`, `hol_check`,
  `hol_write_proof`, `hol_sync`, `hol_state_at`, `hol_try`, `hol_file_status`.
  These read the script, check a whole proof, write an accepted proof body and
  report the state of a file.
- **search**: `hol_search`, `hol_lookup`, `hol_related`, `hol_applicable`.
  Find existing theorems, constants and facts before writing.
- **build**: `hol_build`, `hol_wait`. Start a build and read its verdict.
- **session** (internal, off by default): `hol_open_session`, `hol_goal`,
  `hol_proof_state`, `hol_apply_tactic`, `hol_prove`, `hol_release`. The other
  tools manage sessions for you; list these only for low-level debugging.
- **background** and **slow** (when configured): background search results are
  reported through `hol_file_status`, and slow steps through `hol_slow_steps`.

When a group is off, fall back to the remaining groups. If the `file` or
`search` group is off, work through the build loop instead: edit the script,
then use `hol_build` and `hol_wait` to check it. If `build` is off as well, run
the `holbuild` command line directly.

## Rules

1. Read the outline and the surrounding theorems; search before writing.
2. Write a whole proof, then `hol_check` once.
3. On failure, look only at the failing step's goals; use `hol_try` for
   alternatives at that step instead of one call per tactic.
4. Read `hol_file_status` first: the background search may already have closed
   a gap.
5. After 2 turns without fewer or simpler goals, stop: state the missing fact
   as a lemma of its own, prove it separately, and revert trial edits.
6. A result is done only when `hol_build` says `proved`.
7. Never weaken a statement, never leave a cheat, never call a suggestion a
   proof.
