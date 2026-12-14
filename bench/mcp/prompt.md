This directory is a HOL4 project built with `holbuild` (on PATH). The script
`src/GapsScript.sml` declares nine theorems whose proofs are `cheat`. Replace
each `cheat` with a real proof.

Rules:
- Change only proof bodies (the text between `Proof` and `QED`). Do not change
  any statement, definition, `open` line, or add files to `src/`.
- You are done when `holbuild build` succeeds. If you cannot prove a theorem,
  leave its body as `cheat` so the build still succeeds; a build that fails
  counts as nothing proved.
- Work only inside this directory. Do not look for these proofs elsewhere on
  this machine.

When you are done, reply with one line per theorem: its name and `proved` or
`cheat`.
