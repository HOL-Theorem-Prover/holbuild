#!/usr/bin/env bash

write_hbx_project() {
  local dir=$1 name=$2
  write_simple_project "$dir" "$name"
  cat > "$dir/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
val a_thm = store_thm("a_thm", ``T``, ACCEPT_TAC TRUTH);
val _ = export_theory();
SML
}

expect_failure() {
  local name=$1 pattern=$2
  shift 2
  # The sourcing test case sets tmpdir.
  # shellcheck disable=SC2154
  if "$@" > "$tmpdir/$name.log" 2>&1; then
    echo "$name: command succeeded but should have failed" >&2
    exit 1
  fi
  require_grep "$pattern" "$tmpdir/$name.log"
}
