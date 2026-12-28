#!/usr/bin/env bash

trace_action() {
  local name=$1 cache=$2 spec=$3 status=0 primer_status=0 missing_spec
  shift 3
  if [[ ${trace_resident:-0} != 1 ]]; then
    # A missing spec stops the primer after its sweep, before running HOL.
    missing_spec=$(printf 'scaling sweep primer' | sha256sum | cut -d' ' -f1)
    rm -f "$cache/locks/worker-cache-cap-v3.state"
    mkdir -p "$cache/checkpoint-store"
    touch "$cache/checkpoint-store/orphan.lease"
    HOLBUILD_CACHE=$cache "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$missing_spec" \
      --cache-limit-gb 1000 --result "$tmpdir/$name.primer.result" > "$tmpdir/$name.primer" 2>&1 ||
      primer_status=$?
    if [[ $primer_status != 4 ]] || ! grep -qx 'failure=spec-rejected' "$tmpdir/$name.primer.result"; then
      cat "$tmpdir/$name.primer" >&2
      return 2
    fi
    require_no_file "$cache/checkpoint-store/orphan.lease"
  fi
  HOLBUILD_CACHE=$cache strace -f -ff -qq -ttt -s 0 -y \
    -e trace=%%stat,open,openat,openat2,read,write,getdents64,rename,renameat,renameat2,link,linkat,execve -o "$tmpdir/$name.trace" \
    "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" exec-action "$spec" \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" "$@" > "$tmpdir/$name.log" 2>&1 || status=$?
  if grep -Fq 'holbuild: worker cache sweep (ms):' "$tmpdir/$name.log"; then
    echo "$name swept the cache during tracing (cache cap stamp aged past 30 s)" >&2
    return 2
  fi
  return "$status"
}

seed_scaling_store() {
  python3 - "$@" <<'PY'
from pathlib import Path
import sys

store, checkpoints = map(Path, sys.argv[1:3])
for n in range(int(sys.argv[3])):
    (store / f"ba5e-Seed{n}-{n:040x}.pmo").touch()
    family = checkpoints / f"seed-{n}"
    family.mkdir()
    family.with_suffix(".lease").touch()
PY
}

clear_scaling_store() {
  find "$1" -maxdepth 1 -name 'ba5e-Seed*.pmo' -delete
  find "$2" -maxdepth 1 -name 'seed-*' -delete
}

seed_manifest_stats() {
  python3 - "$@" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys

cache = Path(sys.argv[1])
data = b"unrelated manifest\n"
digest = sha256(data).hexdigest()
with (cache / "action-manifest-stats").open("w") as legacy:
    legacy.write("holbuild-stat-cache-v4\n")
    for n in range(int(sys.argv[2])):
        directory = cache / "actions" / f"{n:064x}"
        directory.mkdir(exist_ok=True)
        manifest = directory / "manifest"
        manifest.write_bytes(data)
        st = manifest.stat()
        stamp = f"{st.st_dev:X}\t{st.st_ino:X}\t{st.st_size}\t{st.st_mtime_ns}\t{st.st_ctime_ns}\t{digest}\n"
        (directory / "manifest.stat-v1").write_text(stamp)
        legacy.write(f"{manifest}\t{stamp}")
PY
}

trace_store_only_sweep() {
  local size=$1 cache=$tmpdir/sweep-cache-$1 prefix=$tmpdir/sweep-$1
  python3 - "$cache" "$size" <<'PY'
from pathlib import Path
import sys

cache = Path(sys.argv[1])
for n in range(int(sys.argv[2])):
    key = f"{n:064x}"
    entry = cache / "actions" / key
    entry.mkdir(parents=True)
    (entry / "manifest").write_text(f"blob dat {key}\n")
    blob = cache / "blobs" / key
    blob.parent.mkdir(exist_ok=True)
    blob.write_bytes(b"data")
family = cache / "checkpoint-store" / "family"
family.mkdir(parents=True)
with (family / "heap").open("wb") as heap:
    heap.truncate(2 * 1024**3)
PY
  local limit name
  for limit in 4 1; do
    name=$prefix-$limit
    HOLBUILD_CACHE=$cache strace -f -ff -qq -ttt -s 0 -y -e trace=getdents64 -o "$name.trace" \
      "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" exec-action --sweep-only --cache-limit-gb "$limit" \
      --cache-reserve-gb 0 --cache-min-free-gb 0 > "$name.log" 2>&1
  done
  require_no_file "$cache/checkpoint-store/family"
  python3 "$SCRIPT_DIR/check-trace.py" "$prefix-1" store-only "$prefix-4" "$cache"
}

linked_checkpoint_blob() {
  local restored inode links
  restored=$(find "$1/checkpoints" -name deps_loaded.save -print)
  read -r links inode < <(stat -c '%h %i' "$restored")
  (( links >= 2 )) || { echo "$restored is not linked to the checkpoint store" >&2; return 1; }
  find "$1/checkpoint-store" -mindepth 2 -maxdepth 2 -inum "$inode" -print
}

trace_short_and_prefetch() (
  export HOLBUILD_TEST_MODULE_MIN_MISSING=1
  local original_project=$project backup=$tmpdir/worker-before-scaling server_pid= size store resident_key
  # The worker action root is part of the shared heap key.
  mv "$worker" "$backup"
  trap 'cleanup_pids TERM ${server_pid:+"$server_pid"}; rm -rf "$worker"; mv "$backup" "$worker"' EXIT
  project=$tmpdir/scaling-project
  mkdir "$project" "$tmpdir/scaling-remote"
  cp -a "$original_project/holproject.toml" "$original_project/src" "$project/"
  cp -a --reflink=auto "$tmpdir"/remote/{ac,cas} "$tmpdir/scaling-remote/"
  start_remote_cache_server "$tmpdir/scaling-remote" "$tmpdir/scaling-server"
  local entries=$tmpdir/scaling-remote/ac checkpoint_store=$worker/checkpoint-store
  mkdir -p "$checkpoint_store" "$worker/actions"
  cp -a "$backup/theory-modules" "$worker/"
  mkdir "$checkpoint_store/$short_heap"
  cp "$tmpdir/scaling-remote/cas/$short_heap" "$checkpoint_store/$short_heap/$short_heap"
  store=${modules%/*}

  for size in 20 2000; do
    trace_store_only_sweep "$size"
    seed_scaling_store "$store" "$checkpoint_store" "$size"
    cp -p "$backup/${modules#"$worker"/}" "$modules"
    cp "$tmpdir/short.entry" "$entries/${short_entry##*/}"
    cp "$tmpdir/short.index" "$entries/${short_index##*/}"
    cp "$tmpdir"/short-checkpoints/* "$entries/"
    rm -rf "$worker/action" "$worker/checkpoints"
    write_action_theorem "$project" B A b "FAIL_TAC \"scaling fixture $size\""
    trace_worker=1 proof_fails=1 exec_theory B "short-$size"
    phase "short-$size-B" 'hydlightn:1'
    phase "short-$size-B" 'rsthitn:[1-9][0-9]*'
    phase "short-$size-B" 'resdepsn:1'
    require_grep 'modules_writer=none:unscheduled' "$tmpdir/short-$size-B.log"
    python3 "$SCRIPT_DIR/check-trace.py" "$tmpdir/short-$size-B" short "$store" "$checkpoint_store"

    rm -f "$modules" "$store/.probed-missing"
    seed_manifest_stats "$worker" "$size"
    write_action_theorem "$project" B A b "simp[] (* scaling fixture $size *)"
    trace_worker=1 exec_theory B "prefetch-$size" unshared
    phase "prefetch-$size-B" 'holmodhitn:1'
    require_grep '^status=built$' "$tmpdir/prefetch-$size-B.result"
    require_grep 'modules_writer=none:covered' "$tmpdir/prefetch-$size-B.log"
    python3 "$SCRIPT_DIR/check-trace.py" "$tmpdir/prefetch-$size-B" prefetch "$store" "$checkpoint_store"

    resident_key=$(awk -F '\t' '$1 == "theory" && $3 == "deps-modules:ATheory" { print $4 }' "$worker/action-resident")
    [[ -n $resident_key && -f $worker/actions/$resident_key/manifest ]]
    printf 'invalid\n' > "$worker/actions/$resident_key/manifest.stat-v1"
    write_action_theorem "$project" B A b "simp[] (* refresh manifest stat $size *)"
    # Ctime as well as mtime must be more than a second old to save a stamp.
    sleep 1.1
    # Reuse the prefetch primer's stamp. A new primer would clear the resident root.
    trace_worker=1 trace_resident=1 exec_theory B "manifest-stats-$size" unshared
    python3 "$SCRIPT_DIR/check-trace.py" "$tmpdir/manifest-stats-$size-B" manifest-stats "$store" "$checkpoint_store"
    clear_scaling_store "$store" "$checkpoint_store"
  done
)
