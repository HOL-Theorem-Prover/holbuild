#!/usr/bin/env bash
set -euo pipefail

if [[ ! -d /proc/self/fd ]]; then
  echo "skipping checkpoint lease race: /proc/self/fd unavailable"
  exit 0
fi
python3 "$(dirname "${BASH_SOURCE[0]}")/race.py"
