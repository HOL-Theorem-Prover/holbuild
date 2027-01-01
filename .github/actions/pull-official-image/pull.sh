#!/usr/bin/env bash
set -euo pipefail

image=$1
ref="public.ecr.aws/docker/library/$image"
if ! docker pull "$ref"; then
    ref="docker.io/library/$image"
    echo "ECR Public pull failed. Trying $ref."
    docker pull "$ref"
fi

printf 'image=%s\n' "$ref" >> "$GITHUB_OUTPUT"
