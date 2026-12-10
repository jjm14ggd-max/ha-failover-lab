#!/usr/bin/env bash
# =============================================================================
# test_failover.sh — PG 16.2 streaming-replication failover drill + measurement
#
# One run does exactly this and nothing else:
#   1. (optionally) switch the primary to synchronous replication
#   2. (optionally) put a latency relay between standby and primary  → WAN mode
#   3. start N write workers, each committing one row per transaction
#   4. sample pg_stat_replication / replay lag while the load runs
#   5. crash the primary (IMMEDIATE stop == crash, no checkpoint), then
#      pg_ctl promote the standby
#   6. wait until the application commits again on the new primary
#   7. analyze.py → RTO, detection, promote, reconnect, lost commits, rates
#
# Usage
#   LAB_MODE=native ./test_failover.sh --mode async|sync [--link local|wan] \
#        [--load 12] [--workers 4] [--post-wait 3] [--out DIR]
#   LAB_MODE=docker ./test_failover.sh --mode sync          # stack from docker compose up
#
# Native mode needs the pair already built: scripts/setup_cluster.sh
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
COMPOSE_FILE="$LAB_DIR/docker-compose.yml"

LAB_MODE="${LAB_MODE:-native}"
MODE="async"
LINK="local"
LOAD_SECONDS=12
WORKERS=4
POST_WAIT=3
WAN_DELAY=0.02
ITER=""
OUT=""
CSV=""

PRIMARY_PORT="${PRIMARY_PORT:-15432}"
STANDBY_PORT="${STANDBY_PORT:-15433}"
WAN_PORT="${WAN_PORT:-15434}"
PGHOST="${PGHOST:-127.0.0.1}"
PGUSER="${PGUSER:-postgres}"
PGDATABASE="${PGDATABASE:-lab}"
export PGPASSWORD="${PGPASSWORD:-labpass}"
PYTHON="${PYTHON:-python3}"
PG_BIN="${PG_BIN:-$(dirname "$(command -v initdb 2>/dev/null || echo /usr/lib/postgresql/16/bin/initdb)")}"
LAB_ROOT="${LAB_ROOT:-$LAB_DIR/run}"
PRIMARY_DIR="$LAB_ROOT/primary"
STANDBY_DIR="$LAB_ROOT/standby"
REPL_USER="${REPL_USER:-replicator}"

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)       MODE="$2"; shift 2 ;;
    --link)       LINK="$2"; shift 2 ;;
    --load)       LOAD_SECONDS="$2"; shift 2 ;;
    --workers)    WORKERS="$2"; shift 2 ;;
    --post-wait)  POST_WAIT="$2"; shift 2 ;;
    --wan-delay)  WAN_DELAY="$2"; shift 2 ;;
    --iter)       ITER="$2"; shift 2 ;;
    --out)        OUT="$2"; shift 2 ;;
    --csv)        CSV="$2"; shift 2 ;;
    -h|--help)    usage ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
done

if [ "$LAB_MODE" = "docker" ] && [ "$LINK" != "local" ]; then
  echo "the WAN link needs the native setup (the relay must sit between the nodes)" >&2
  exit 1
fi

[ "$MODE" = "sync" ] || [ "$MODE" = "async" ] || { echo "--mode must be async|sync" >&2; exit 1; }
[ "$LINK" = "local" ] || [ "$LINK" = "wan" ] || [ "$LINK" = "wan-drop" ] || { echo "--link must be local|wan|wan-drop" >&2; exit 1; }

SCENARIO="${MODE}-${LINK}"
[ -n "$OUT" ] || OUT="$LAB_DIR/results/$(date +%Y%m%d-%H%M%S)-$SCENARIO"
[ -n "$CSV" ] || CSV="$LAB_DIR/results/runs.csv"
mkdir -p "$OUT/load" "$OUT/samples" "$OUT/logs"
rm -f "$OUT/load"/*.tsv "$OUT/load/STOP"
mkdir -p "$(dirname "$CSV")"

now_ns() { date +%s%N; }
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

PSQL_BIN="${PG_BIN}/psql"
[ -x "$PSQL_BIN" ] || PSQL_BIN="$(command -v psql)"

psql_node() {  # psql_node primary|standby [psql args...]
  local node="$1"; shift
  if [ "$LAB_MODE" = "docker" ]; then
    docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSWORD="$PGPASSWORD" "$node" \
      psql -X -q -v ON_ERROR_STOP=1 -U "$PGUSER" -d "$PGDATABASE" "$@"
  else
    local port="$PRIMARY_PORT"
    [ "$node" = "standby" ] && port="$STANDBY_PORT"
    "$PSQL_BIN" -X -q -v ON_ERROR_STOP=1 -h "$PGHOST" -p "$port" -U "$PGUSER" -d "$PGDATABASE" "$@"
  fi
}

q_node() {  # quiet single-value query, stdout only
  local node="$1"; shift
  if [ "$LAB_MODE" = "docker" ]; then
    docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSWORD="$PGPASSWORD" "$node" \
      psql -X -A -t -q -U "$PGUSER" -d "$PGDATABASE" "$@" 2>/dev/null
  else
    local port="$PRIMARY_PORT"
    [ "$node" = "standby" ] && port="$STANDBY_PORT"
    "$PSQL_BIN" -X -A -t -q -h "$PGHOST" -p "$port" -U "$PGUSER" -d "$PGDATABASE" "$@" 2>/dev/null
  fi
}

crash_primary() {
  if [ "$LAB_MODE" = "docker" ]; then
    docker compose -f "$COMPOSE_FILE" kill -s SIGKILL primary >>"$OUT/logs/kill.log" 2>&1
  else
    # SIGQUIT to the postmaster == crash: no checkpoint, backends aborted at
    # once. Sent directly (not via pg_ctl -m immediate) so that t_kill is the
    # instant of the crash and not 100 ms of shutdown bookkeeping.
    CRASH_PID="$(head -1 "$PRIMARY_DIR/postmaster.pid")"
    kill -QUIT "$CRASH_PID" 2>>"$OUT/logs/kill.log" || kill -9 "$CRASH_PID" 2>>"$OUT/logs/kill.log"
  fi
}

promote_standby() {
  if [ "$LAB_MODE" = "docker" ]; then
    docker compose -f "$COMPOSE_FILE" exec -T -u postgres standby \
      pg_ctl promote -w -t 60 -D /var/lib/postgresql/data >>"$OUT/logs/promote.log" 2>&1
  else
    "$PG_BIN/pg_ctl" -D "$STANDBY_DIR" promote -w -t 60 >>"$OUT/logs/promote.log" 2>&1
  fi
}

sample_replication() {  # sample_replication N
  {
    q_node primary -c "SELECT 'state|'||state||' sync_state|'||sync_state
        ||' lag_bytes|'||coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn),0)::bigint
        ||' flush_gap_bytes|'||coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), flush_lsn),0)::bigint
        ||' sent_gap_bytes|'||coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn),0)::bigint
        ||' write_lag_ms|'||coalesce(round(extract(epoch from write_lag)*1000),0)
        ||' flush_lag_ms|'||coalesce(round(extract(epoch from flush_lag)*1000),0)
        ||' replay_lag_ms|'||coalesce(round(extract(epoch from replay_lag)*1000),0)
        FROM pg_stat_replication WHERE application_name='standby1'"
    q_node standby -c "SELECT 'in_recovery|'||pg_is_in_recovery()
        ||' replay_delay_ms|'||coalesce(round(extract(epoch from (now()-pg_last_xact_replay_timestamp()))*1000),-1)
        ||' received_lsn|'||coalesce(pg_last_wal_receive_lsn()::text,'none')
        ||' replayed_lsn|'||coalesce(pg_last_wal_replay_lsn()::text,'none')"
  } >"$OUT/samples/$(printf '%03d' "$1").txt" 2>&1
}

# ---------------------------------------------------------------- preflight ---
log "preflight: mode=$MODE link=$LINK out=$OUT"
if [ "$LAB_MODE" = "docker" ]; then
  docker compose -f "$COMPOSE_FILE" ps >/dev/null 2>&1 || { log "docker compose stack not running"; exit 2; }
fi
st=$(q_node standby -c "SELECT pg_is_in_recovery()")
[ "$st" = "t" ] || { log "standby is not in recovery (got '$st') — nothing to promote"; exit 2; }
rs=$(q_node primary -c "SELECT state FROM pg_stat_replication WHERE application_name='standby1'")
[ "$rs" = "streaming" ] || { log "primary sees no streaming standby (got '$rs')"; exit 2; }

# ------------------------------------------------------------ sync / async ----
if [ "$MODE" = "sync" ]; then
  log "enabling synchronous replication (synchronous_standby_names='*')"
  psql_node primary -c "ALTER SYSTEM SET synchronous_standby_names = '*'" >/dev/null
  psql_node primary -c "SELECT pg_reload_conf()" >/dev/null
  for _ in $(seq 1 60); do
    ss=$(q_node primary -c "SELECT sync_state FROM pg_stat_replication WHERE application_name='standby1'")
    [ "$ss" = "sync" ] && break
    sleep 0.25
  done
  [ "$ss" = "sync" ] || { log "primary never reached sync_state=sync (got '$ss')"; exit 2; }
  log "sync_state=sync confirmed"
else
  psql_node primary -c "ALTER SYSTEM RESET synchronous_standby_names" >/dev/null 2>&1 || true
  psql_node primary -c "SELECT pg_reload_conf()" >/dev/null
  sleep 1
fi

# --------------------------------------------------------------- WAN relay ----
RELAY_PID=""
cleanup() {
  [ -n "$RELAY_PID" ] && kill "$RELAY_PID" 2>/dev/null
  [ -n "${LOAD_PID:-}" ] && kill -TERM "$LOAD_PID" 2>/dev/null
}
trap cleanup EXIT

if [ "$LINK" != "local" ]; then
  log "starting latency relay :$WAN_PORT -> :$PRIMARY_PORT delay=${WAN_DELAY}s"
  "$PYTHON" "$SCRIPT_DIR/wan_relay.py" --listen-port "$WAN_PORT" \
    --target-port "$PRIMARY_PORT" --delay "$WAN_DELAY" >"$OUT/logs/wan_relay.log" 2>&1 &
  RELAY_PID=$!
  sleep 0.5
  psql_node standby -c "ALTER SYSTEM SET primary_conninfo = 'host=$PGHOST port=$WAN_PORT user=$REPL_USER password=$PGPASSWORD application_name=standby1 sslmode=disable'" >/dev/null
  psql_node standby -c "SELECT pg_reload_conf()" >/dev/null
  for _ in $(seq 1 80); do
    rs=$(q_node primary -c "SELECT state FROM pg_stat_replication WHERE application_name='standby1'")
    [ "$rs" = "streaming" ] && break
    sleep 0.25
  done
  [ "$rs" = "streaming" ] || { log "replication did not resume through relay (got '$rs')"; exit 2; }
  log "streaming through relay confirmed"
  # let the relay path settle, then prove lag is real
  sleep 2
fi

# --------------------------------------------------------------------- load ---
t_load_start=$(now_ns)
log "starting $WORKERS workers for ${LOAD_SECONDS}s"
"$PYTHON" "$SCRIPT_DIR/load_client.py" \
  --host "$PGHOST" --port "$PRIMARY_PORT" --failover-port "$STANDBY_PORT" \
  --user "$PGUSER" --dbname "$PGDATABASE" --password "$PGPASSWORD" \
  --workers "$WORKERS" --outdir "$OUT/load" >"$OUT/logs/load_client.log" 2>&1 &
LOAD_PID=$!

for i in $(seq 1 "$LOAD_SECONDS"); do sleep 1; done
for i in 0 1 2 3 4; do sample_replication "$i"; sleep 0.6; done
sample_replication 5   # immediately before the crash

# ----------------------------------------------------------------- failover ---
t_kill=$(now_ns)
t_kill_iso=$(date -Iseconds)
log "crashing primary (t_kill=$t_kill_iso)"
crash_primary

INFLIGHT_DROPPED=false
if [ "$LINK" = "wan-drop" ] && [ -n "$RELAY_PID" ]; then
  # Machine/link crash emulation: bytes already queued in the relay (i.e. WAL
  # that left the primary but never reached the standby) are thrown away.
  # Without this the relay would keep forwarding them after the crash and async
  # loss would look like zero even on a 20 ms link.
  kill -9 "$RELAY_PID" 2>/dev/null
  RELAY_PID=""
  INFLIGHT_DROPPED=true
fi

log "promoting standby"
t_promote_start=$(now_ns)
promote_standby
t_promote_done=$(now_ns)

for _ in $(seq 1 600); do
  st=$(q_node standby -c "SELECT pg_is_in_recovery()")
  [ "$st" = "f" ] && break
  sleep 0.05
done
t_rw=$(now_ns)
log "standby promoted and read-write (promote=$(awk -v a="$t_promote_done" -v b="$t_kill" 'BEGIN{printf "%.0f",(a-b)/1e6}')ms)"

sleep "$POST_WAIT"
kill -TERM "$LOAD_PID" 2>/dev/null
wait "$LOAD_PID" 2>/dev/null
LOAD_PID=""

# ------------------------------------------------------------------ results ---
[ "$LAB_MODE" = "docker" ] && docker compose -f "$COMPOSE_FILE" logs --no-color >"$OUT/logs/docker.log" 2>&1

cat >"$OUT/events.json" <<EOF
{"t_load_start_ns": $t_load_start, "t_kill_ns": $t_kill, "t_kill_iso": "$t_kill_iso",
 "t_promote_start_ns": $t_promote_start,
 "t_promote_done_ns": $t_promote_done, "t_rw_ns": $t_rw,
 "mode": "$MODE", "link": "$LINK", "wan_delay_s": $WAN_DELAY, "inflight_dropped": $INFLIGHT_DROPPED,
 "load_seconds": $LOAD_SECONDS, "workers": $WORKERS, "lab_mode": "$LAB_MODE"}
EOF

WAN_MS=0
[ "$LINK" != "local" ] && WAN_MS=$(awk -v d="$WAN_DELAY" 'BEGIN{printf "%.0f", d*1000}')
meta=$(printf '{"scenario":"%s","mode":"%s","link":"%s","wan_delay_ms":%s,"iter":"%s","load_seconds":%s,"workers":%s}' \
  "$SCENARIO" "$MODE" "$LINK" "$WAN_MS" "$ITER" "$LOAD_SECONDS" "$WORKERS")

"$PYTHON" "$SCRIPT_DIR/analyze.py" --run-dir "$OUT" --host "$PGHOST" --port "$STANDBY_PORT" \
  --user "$PGUSER" --dbname "$PGDATABASE" --password "$PGPASSWORD" \
  --meta "$meta" --csv "$CSV" >"$OUT/logs/analyze.log" 2>&1
rc=$?
cat "$OUT/logs/analyze.log"

if [ "$LAB_MODE" != "docker" ]; then
  cp "$LAB_ROOT/logs/primary.log" "$OUT/logs/primary.log" 2>/dev/null || true
  cp "$LAB_ROOT/logs/standby.log" "$OUT/logs/standby.log" 2>/dev/null || true
fi
log "run finished (analyze rc=$rc): $OUT"
exit "$rc"
