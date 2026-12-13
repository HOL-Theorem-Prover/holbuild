#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# HOL's portable JSON library, as holbuild loads it: a JSON text is decoded
# and printed again in holbuild's compact line form. No HOL process runs.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

probe() { "$HOLBUILD_BIN" mcp probe "$1" 2>&1; }
fail() { echo "mcp-json: $*" >&2; exit 1; }
expect_eq() {
  if [[ "$1" != "$2" ]]; then
    fail "expected '$1', got '$2'"
  fi
}
expect_in() {
  case "$2" in
    *"$1"*) ;;
    *) fail "missing '$1' in: $2" ;;
  esac
}

# The compact line form: no spaces outside strings, object keys in the order
# read, strings escaped with backslash escapes only.
expect='{"a":[1,2,{"b":"x\né"}],"c":null,"d":true,"e":-7}'
got=$(probe '{"a": [1, 2, {"b": "x\né"}], "c": null, "d": true, "e": -7}' || true)
expect_eq "$expect" "$got"

# Escapes survive a round trip: quote, backslash, newline, tab and a control
# character.
expect='{"s":"q\"b\\n\t\u0001"}'
got=$(probe '{"s":"q\"b\\n\t\u0001"}' || true)
expect_eq "$expect" "$got"

# Empty containers, and numbers at the limits of the decimal form.
expect='{"o":{},"l":[],"n":123456789012345678}'
got=$(probe '{"o":{},"l":[],"n":123456789012345678}' || true)
expect_eq "$expect" "$got"

# A text that is not one JSON value is refused with a message that names
# the cause, and a non-zero status.
if out=$(probe '{bad'); then
  fail "mcp-json: malformed JSON accepted: $out"
fi
expect_in 'not JSON' "$out"

if out=$(probe '{"a":1} trailing'); then
  fail "mcp-json: trailing text accepted: $out"
fi

echo "mcp-json: ok"
