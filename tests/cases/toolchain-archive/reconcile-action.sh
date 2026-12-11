# Called by the archive case after its mixed-release republish assertion.
reconcile_with_worker() (
  # shellcheck source=../../lib/exec_action.sh
  source "$SCRIPT_DIR/../../lib/exec_action.sh"
  local spec_file=$tmpdir/reconcile-action-spec
  (
    unset HOLBUILD_POLY HOLBUILD_POLYC
    use_case_cache "$tmpdir/reconcile-client-cache"
    project=$tmpdir/reconcile-client
    write_simple_project "$project" archive-reconcile
    write_action_theorem "$project" A bool a_thm 'simp[]'
    exec_action_client action-spec --upload ATheory
  ) > "$spec_file"
  local spec
  spec=$(action_field "$spec_file" archive-reconcile:ATheory 4)
  [[ -n "$spec" ]]
  sed "s|^toolchain git=[^ ]* rev=[^ ]* |toolchain git=$hol rev=$hol_rev |" \
    "$remote_root/cas/$spec" > "$tmpdir/retargeted-spec"
  spec=$(sha256sum "$tmpdir/retargeted-spec" | cut -d' ' -f1)
  cp "$tmpdir/retargeted-spec" "$remote_root/cas/$spec"
  local lock=$cache/hol-toolchains/.locks/hol-toolchain-$(basename "$reconcile_entry").lock
  local stamp=$lock.published-check
  local marker=$reconcile_entry/old-entry
  local output=$tmpdir/reconcile-action.log
  local held_pid= worker_pid=
  trap 'cleanup_pids TERM "$worker_pid" "$held_pid"' EXIT

  exec_worker() {
    export HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES="$hol=master"
    export HOLBUILD_COOPERATE_DIR=
    exec "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" exec-action "$spec" \
      --cache-limit-gb 1000 --result "$output.result"
  }
  expect_reconciled() {
    require_grep "the toolchain's identity does not match the action text" "$output"
  }
  reconcile() {
    (exec_worker) > "$output" 2>&1 || true
    expect_reconciled
  }

  rm -f "$stamp"
  touch "$marker"
  hold_exec_action_lock "$lock.usage" shared "$tmpdir/worker-lease"
  held_pid=$lock_pid
  reconcile
  [[ -e "$marker" && ! -e "$stamp" ]]
  printf 'continue\n' > "$tmpdir/worker-lease-release"
  wait "$held_pid"
  held_pid=

  local staged=$tmpdir/worker-staged
  local gate=$tmpdir/worker-staged-gate
  mkfifo "$gate"
  (
    export HOLBUILD_TEST_TOOLCHAIN_STAGED="$staged" HOLBUILD_TEST_TOOLCHAIN_STAGED_GATE="$gate"
    exec_worker
  ) > "$output" 2>&1 &
  worker_pid=$!
  wait_for_exec_action_marker "$staged" "$worker_pid" || { cat "$output"; exit 1; }
  hold_exec_action_lock "$lock.usage" shared "$tmpdir/late-worker-lease"
  held_pid=$lock_pid
  printf 'continue\n' > "$gate"
  wait "$worker_pid" || true
  worker_pid=
  expect_reconciled
  [[ -e "$marker" && ! -e "$stamp" ]]
  [[ $(< "$reconcile_entry/archive-blob") = "$original_blob" ]]
  printf 'continue\n' > "$tmpdir/late-worker-lease-release"
  wait "$held_pid"
  held_pid=

  reconcile
  [[ ! -e "$marker" && -e "$reconcile_entry/republished" && -e "$stamp" ]]
  [[ -f "$reconcile_entry/build.ok" && -n $(find "$reconcile_entry/analysers" -name build.ok) ]]
  [[ $(< "$reconcile_entry/archive-blob") = "$republished_blob" ]]

  cp "$original_action" "${action_files[0]}"
  reconcile
  [[ -e "$reconcile_entry/republished" ]]
  rm "$stamp"
  python3 "$tmpdir/mutate_archive.py" "$original_archive" "$tmpdir/bad-worker.tar" \
    "${action_files[0]}" "$remote_root/cas" corrupt-heap
  reconcile
  require_grep "could not compare the HOL toolchain" "$output"
  [[ -e "$reconcile_entry/republished" && -e "$reconcile_entry/build.ok" ]]
  [[ $(< "$reconcile_entry/archive-blob") = "$republished_blob" ]]

  cp "$original_action" "${action_files[0]}"
  rm "$stamp"
  touch "$marker"
  local replaced=$tmpdir/worker-replaced
  local replace_gate=$tmpdir/worker-replaced-gate
  mkfifo "$replace_gate"
  (
    export HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED="$replaced"
    export HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED_GATE="$replace_gate"
    exec_worker
  ) > "$output" 2>&1 &
  worker_pid=$!
  wait_for_exec_action_marker "$replaced" "$worker_pid" || { cat "$output"; exit 1; }
  kill -KILL "$worker_pid"
  wait "$worker_pid" 2>/dev/null || true
  worker_pid=
  local aside
  aside=$(dirname "$reconcile_entry")/.$(basename "$reconcile_entry").restore-replaced
  [[ -e "$aside/old-entry" && ! -e "$reconcile_entry/build.ok" ]]
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol) > "$output" 2>&1 ||
    { cat "$output"; exit 1; }
  [[ -e "$marker" && -e "$reconcile_entry/build.ok" && ! -e "$aside" ]]
)
