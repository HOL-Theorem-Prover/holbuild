#!/usr/bin/env bash
set -euo pipefail

"$2/bin/hol" run --noconfig "$HOLBUILD_ROOT/tests/cases/term-mismatch-hints/hints.sml"
