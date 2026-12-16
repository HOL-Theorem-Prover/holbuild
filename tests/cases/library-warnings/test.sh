#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" library-warnings
cat >> "$project/holproject.toml" <<'TOML'

[[generate]]
name = "generated-lib"
command = ["cp", "GeneratedLib.template", "src/GeneratedLib.sml"]
inputs = ["GeneratedLib.template"]
outputs = ["src/GeneratedLib.sml"]
TOML

cat > "$project/GeneratedLib.template" <<'SML'
structure GeneratedLib = struct
local val generatedUnused = 0
in val value = (Int.toString 0; 1)
end
end
SML
mkdir -p "$project/src/a" "$project/src/z"
cat > "$project/src/a/ZLib.sml" <<'SML'
structure ZLib = struct
val value = (print "loaded ZLib\n"; 1)
end
SML
cat > "$project/src/z/ALib.sml" <<'SML'
structure ALib = struct
val value = (print "loaded ALib\n"; 2)
end
SML
cat > "$project/src/WarnLib.sml" <<'SML'
structure WarnLib = struct
local val libraryUnused = 0
in val value = (Int.toString 0; ALib.value + ZLib.value + GeneratedLib.value)
end
val reset = quotient.reset_cache
end
SML
cat > "$project/src/SkipScript.sml" <<'SML'
Theory Skip

val () =
  let val scriptUnused = 0
  in Int.toString 0; () end;
SML

# This installed HOL library emits a discard warning with global warning flags.
cat > "$tmpdir/hol-warning.sml" <<'SML'
val () = PolyML.Compiler.reportDiscardNonUnit := true;
val () = Meta.load "quotient";
SML
"$HOLDIR/bin/hol" --gcthreads=1 run --holstate "$HOLDIR/bin/hol.state" "$tmpdir/hol-warning.sml" > "$tmpdir/hol-warning.log" 2>&1
require_grep 'quotient.sml:.*warning: A non unit value is being discarded' "$tmpdir/hol-warning.log"

(cd "$project" && "$HOLBUILD_BIN" build) > "$tmpdir/ordinary.log" 2>&1
require_no_grep 'libraryUnused' "$tmpdir/ordinary.log"
require_file "$project/.holbuild/obj/src/SkipTheory.dat"
require_file "$project/.holbuild/obj/src/WarnLib.uo"

snapshot() {
  for dir in "$project/.holbuild/obj" "$HOLBUILD_CACHE"/{actions,analysis,blobs}; do
    if [[ -d "$dir" ]]; then
      find "$dir" -type f -exec cksum {} +
    fi
  done | LC_ALL=C sort
}

snapshot > "$tmpdir/before"
for pass in first second; do
  log=$tmpdir/$pass.log
  (cd "$project" && "$HOLBUILD_BIN" build --library-warnings) > "$log" 2>&1
  require_grep 'WarnLib.sml:.*warning: Value identifier (libraryUnused) has not been referenced' "$log"
  require_grep 'WarnLib.sml:.*warning: A non unit value is being discarded' "$log"
  require_no_grep '\(GeneratedLib\|SkipScript\|quotient\).sml:.*warning:' "$log"
done
snapshot > "$tmpdir/after"
diff -u "$tmpdir/before" "$tmpdir/after"

(cd "$project" && "$HOLBUILD_BIN" build --library-warnings WarnLib) > "$tmpdir/order.log" 2>&1
diff -u <(printf '%s\n' 'loaded ZLib' 'loaded ALib') \
        <(grep -E '^loaded [AZ]Lib$' "$tmpdir/order.log")

(cd "$project" && "$HOLBUILD_BIN" --json build --library-warnings WarnLib) \
  > "$tmpdir/warnings.json" 2> "$tmpdir/warnings.stderr"

printf '\nval broken : int = "text";\n' >> "$project/src/WarnLib.sml"
if (cd "$project" && "$HOLBUILD_BIN" --json build --library-warnings WarnLib) \
     > "$tmpdir/broken.json" 2> "$tmpdir/broken.stderr"; then
  echo "warning pass unexpectedly succeeded on a compile error" >&2
  exit 1
fi
python3 - "$tmpdir" <<'PY'
import json
import sys
from pathlib import Path

tmpdir = Path(sys.argv[1])
for run, expected in (("warnings", "Value identifier (libraryUnused) has not been referenced"),
                      ("broken", "error:")):
    stderr = (tmpdir / f"{run}.stderr").read_text()
    assert not stderr, stderr
    events = [json.loads(line) for line in (tmpdir / f"{run}.json").read_text().splitlines()]
    messages = [event["message"] for event in events
                if event["event"] == "message" and event["stream"] == "stderr"]
    assert any("WarnLib.sml:" in message and expected in message for message in messages), events
PY
