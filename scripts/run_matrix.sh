#!/usr/bin/env bash
# run_matrix.sh — repeat one scenario N times, fresh cluster every run.
#
#   ./run_matrix.sh async-local 5
#   ./run_matrix.sh async-wan 3         # in-flight WAL preserved (no loss expected)
#   ./run_matrix.sh async-wan-drop 5    # in-flight WAL discarded (real async loss)
#   ./run_matrix.sh sync-local 5
#   ./run_matrix.sh sync-wan 3
#
# Each iteration writes results/<date>/<scenario>_<i>/ and appends results/runs.csv
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

SCEN="${1:?scenario: async-local|async-wan|async-wan-drop|sync-local|sync-wan}"
N="${2:-5}"
LOAD_SECONDS="${LOAD_SECONDS:-12}"
WORKERS="${WORKERS:-4}"
RESULTS="${RESULTS:-$LAB_DIR/results/$(date +%F)}"
mkdir -p "$RESULTS"
export LAB_MODE="${LAB_MODE:-native}"

case "$SCEN" in
  async-local)    ARGS=(--mode async --link local) ;;
  async-wan)      ARGS=(--mode async --link wan) ;;
  async-wan-drop) ARGS=(--mode async --link wan-drop) ;;
  sync-local)     ARGS=(--mode sync --link local) ;;
  sync-wan)       ARGS=(--mode sync --link wan) ;;
  *) echo "unknown scenario: $SCEN" >&2; exit 1 ;;
esac

for i in $(seq 1 "$N"); do
  echo "=== $SCEN #$i/$N ==="
  if [ "$LAB_MODE" = "native" ]; then
    bash "$SCRIPT_DIR/teardown_cluster.sh" --purge >/dev/null 2>&1
    if ! bash "$SCRIPT_DIR/setup_cluster.sh" >"$RESULTS/_setup_${SCEN}_$i.log" 2>&1; then
      echo "setup failed (see $RESULTS/_setup_${SCEN}_$i.log)"; exit 1
    fi
  fi
    bash "$SCRIPT_DIR/test_failover.sh" "${ARGS[@]}" --iter "$i" \
    --load "$LOAD_SECONDS" --workers "$WORKERS" --csv "$RESULTS/runs.csv" \
    --out "$RESULTS/${SCEN}_$i" 2>&1 | grep -E '^\{|promoted|failed|error|unknown' || true
done
