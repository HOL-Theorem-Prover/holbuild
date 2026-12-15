# Working on holbuild

Group modules in `sml/holbuild-script.sml` into contiguous layers in this order.

Primitives/core/protocol → cache → project → plan → execution/resubmission → CLI/commands

Use the public interfaces of modules in the same or earlier layers.
Complete the grouping as the module migration proceeds.

Declare a narrow inline signature on each local SML structure. Expose only
what production callers need. Keep mutable state inside its owning structure
and give callers operations on that state.

Exercise multi-module behavior through `bin/holbuild` and its public output,
including `--json`, using the helpers in `tests/lib.sh`. Use
`poly -q --error-exit` for unit tests of a single module's declared interface.
Load that module and its prerequisites directly. The driver loader
`sml/holbuild-script.sml` is the entry point for building the CLI.
