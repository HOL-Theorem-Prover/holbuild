#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmp=$(make_temp_dir)
trap 'cleanup_test_server "$tmp" "${server_pid:-}" "$?"' EXIT
write_simple_project "$tmp/project" local-script-commands
link_hol_toolchain_cache "$tmp/cold"
cd "$tmp/project"
write_action_theorem "$PWD" A bool a_thm 'simp[]'
"$HOLBUILD_BIN" build -j1 --skip-proof-steps ATheory > "$tmp/build.log"

cat > run.sml <<'SML'
val _ =
  if OS.Process.getEnv "RUN_SCRIPT_TEST_SKIP" = SOME "1" then raise Fail "unexpected execution" else ();
val input = TextIO.openIn "support.txt";
val text = TextIO.inputAll input;
val _ = TextIO.closeIn input;
val output = TextIO.openOut
  (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "result"));
val _ = TextIO.output (output, text);
val _ = TextIO.closeOut output;
SML
printf 'staged bytes\n' > support.txt
cat > inputs.sml <<'SML'
val dir = valOf (OS.Process.getEnv "HOLBUILD_RUN_INPUT_DIR");
fun numbered n =
  let val path = OS.Path.concat (dir, Int.toString n)
  in
    if not (OS.FileSys.access (path, [])) then ""
    else
      let val input = TextIO.openIn path
          val text = TextIO.inputAll input
      in TextIO.closeIn input; Int.toString n ^ " " ^ text ^ numbered (n + 1) end
  end;
val output = TextIO.openOut
  (OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "result"));
val _ = TextIO.output (output, numbered 1);
val _ = TextIO.closeOut output;
SML
cat > streams.sml <<'SML'
val _ =
  case OS.Process.getEnv "RUN_SCRIPT_TEST_NOTICE" of
      NONE => ()
    | SOME path =>
        let val notice = TextIO.openOut path
        in TextIO.output (notice, "ready"); TextIO.closeOut notice; OS.Process.sleep (Time.fromSeconds 60) end;
val _ = print "script stdout\n";
val _ = TextIO.output (TextIO.stdErr, "script stderr\n");
val _ = if OS.Process.getEnv "RUN_SCRIPT_TEST_FAIL" = SOME "1"
        then OS.Process.exit OS.Process.failure else ();
SML
printf 'val _ = raise Fail "broken script";\n' > broken.sml
printf 'val _ = OS.Process.sleep (Time.fromSeconds 60);\n' > slow.sml
cat > project.sml <<'SML'
val _ = load "ATheory";
val _ = print (if null (Thm.hyp (DB.fetch "A" "a_thm")) then "loaded context\n" else "bad context\n");
SML

write_action_theorem "$PWD" Probe bool probe 'FAIL_TAC "probe"'
status=0
"$HOLBUILD_BIN" build -j1 --probes-may-follow ProbeTheory > "$tmp/probe.log" 2>&1 || status=$?
if [[ $status != 1 ]]; then
  cat "$tmp/probe.log" >&2
  exit 1
fi
cat > point.sml <<'SML'
val _ = print ("saved theory " ^ Theory.current_theory () ^ "\n");
SML

start_remote_cache_server "$tmp/remote" "$tmp/server" "$tmp/control" 2> "$tmp/server.err"
"$HOLBUILD_BIN" run-action --remote-cache "$remote_url" --export-only hol:bool \
  --script run.sml --support support.txt --load boolLib --stage hol:list --output result > "$tmp/export"
read -r _ producer _ < "$tmp/export"
toolchain_exact=$("$HOLBUILD_BIN" plan --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["toolchain"]["exact_key"])')
"$HOLBUILD_BIN" run-action --remote-cache "$remote_url" --export-only hol:bool \
  --script inputs.sml --input "$producer:result" --toolchain-exact "$toolchain_exact" --output result > "$tmp/export-inputs"
python3 "$SCRIPT_DIR/test_commands.py" "$HOLBUILD_BIN" "$tmp" "$toolchain_exact"
