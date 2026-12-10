#!/usr/bin/env bash
# teardown_cluster.sh — stop both nodes (and optionally delete the data dirs).
#   ./teardown_cluster.sh          # stop only
#   ./teardown_cluster.sh --purge  # stop and delete run/ (fresh cluster next time)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PG_BIN="${PG_BIN:-$(dirname "$(command -v initdb 2>/dev/null || echo /usr/lib/postgresql/16/bin/initdb)")}"
LAB_ROOT="${LAB_ROOT:-$LAB_DIR/run}"

for node in standby primary; do
  d="$LAB_ROOT/$node"
  [ -f "$d/postmaster.pid" ] || continue
  if "$PG_BIN/pg_ctl" -D "$d" status >/dev/null 2>&1; then
    echo "[teardown] stopping $node"
    "$PG_BIN/pg_ctl" -D "$d" -m immediate stop -w -t 30 >/dev/null 2>&1 || true
  fi
done
pkill -f "$SCRIPT_DIR/wan_relay.py" >/dev/null 2>&1 || true

if [ "${1:-}" = "--purge" ]; then
  echo "[teardown] deleting $LAB_ROOT"
  rm -rf "$LAB_ROOT"
fi
