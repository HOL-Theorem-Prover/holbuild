#!/usr/bin/env bash
set -euo pipefail

container=$(docker run --detach --pull=never --publish 127.0.0.1:5432:5432 \
    --env POSTGRES_PASSWORD=postgres "$1")

for _ in {1..30}; do
    if [[ $(docker inspect --format '{{.State.Running}}' "$container") != true ]]; then
        echo "PostgreSQL exited during startup." >&2
        docker logs "$container"
        exit 1
    fi
    # The initialization server only listens on its Unix socket.
    if docker exec "$container" pg_isready -q -h 127.0.0.1 -U postgres; then
        exit 0
    fi
    sleep 2
done

echo "PostgreSQL did not become ready." >&2
docker logs "$container"
exit 1
