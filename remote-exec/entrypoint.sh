#!/bin/sh
# entrypoint.sh coordinator [uvicorn options] | migrate | export-attempts | worker [options] | COMMAND...
set -eu

# A remote cache credential given as the curl config's text goes to a file only this user can read.
if [ -n "${HOLBUILD_REMOTE_CACHE_CURL_CONFIG_CONTENT:-}" ]; then
  config=$(umask 077 && mktemp)
  printf '%s\n' "$HOLBUILD_REMOTE_CACHE_CURL_CONFIG_CONTENT" > "$config"
  unset HOLBUILD_REMOTE_CACHE_CURL_CONFIG_CONTENT
  export HOLBUILD_REMOTE_CACHE_CURL_CONFIG="$config"
fi

case "${1:-}" in
  coordinator)
    shift
    # Open event streams and claim long-polls would otherwise hold shutdown until the supervisor kills the process.
    # The access log stays on: deployment health checks read answered claims from it.
    exec uvicorn --factory remote_exec.app:app --host 0.0.0.0 --port 8090 --timeout-graceful-shutdown 2 "$@" ;;
  migrate)
    exec alembic upgrade head ;;
  export-attempts)
    shift
    exec python3 -m remote_exec.coordinator "$@" ;;
  check-workers)
    shift
    count=$1
    shift
    root=${HOLBUILD_CACHE:-/var/cache/holbuild}
    cooperate=$root/cooperate-check
    mkdir -p "$cooperate"
    awk '/^MemTotal:/ { printf "%.0f\n", $2 * 1024 - 3221225472; exit }' /proc/meminfo > "$cooperate/budget"
    children=
    draining=
    drain_workers() {
      draining=1
      if [ -n "$children" ]; then
        kill -TERM $children 2>/dev/null || true
      fi
    }
    trap drain_workers TERM
    worker=0
    while [ "$worker" -lt "$count" ] && [ -z "$draining" ]; do
      cache=$root/check-$worker
      mkdir -p "$cache"
      for dir do
        case "$dir" in
          --*) break ;;
          cooperate) continue ;;
        esac
        ln -sfn "$root/$dir" "$cache/$dir"
      done
      worker=$((worker+1))
    done
    while [ "$#" -gt 0 ] && [ "${1#--}" = "$1" ]; do shift; done
    worker=0
    while [ "$worker" -lt "$count" ] && [ -z "$draining" ]; do
      HOLBUILD_CACHE=$root/check-$worker python3 -m remote_exec.worker "$@" --checks-only --cooperate-dir "$cooperate" &
      children="$children $!"
      worker=$((worker+1))
    done
    [ -z "$draining" ] || drain_workers
    status=0
    for pid in $children; do
      wait "$pid" || status=$?
      if [ -n "$draining" ]; then
        wait "$pid" || true
      fi
    done
    [ -n "$draining" ] || exit "$status" ;;
  worker)
    shift
    exec python3 -m remote_exec.worker "$@" ;;
  *)
    exec "$@" ;;
esac
