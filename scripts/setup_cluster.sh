#!/usr/bin/env bash
# setup_cluster.sh — build a two-node PostgreSQL streaming replication pair on
# one host (primary + standby, different ports) from scratch, for LAB_MODE=native.
#
#   PG_BIN=/path/to/pg16/bin ./setup_cluster.sh
#
# What it does:
#   1. initdb primary (scram-sha-256 auth for both app and replication)
#   2. start primary, create replication role + lab schema
#   3. pg_basebackup -R (physical replication slot, streaming) into standby
#   4. start standby on another port, wait for state=streaming
#
# Idempotent only by way of teardown_cluster.sh --purge first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PG_BIN="${PG_BIN:-$(dirname "$(command -v initdb 2>/dev/null || echo /usr/lib/postgresql/16/bin/initdb)")}"
LAB_ROOT="${LAB_ROOT:-$LAB_DIR/run}"
PRIMARY_DIR="$LAB_ROOT/primary"
STANDBY_DIR="$LAB_ROOT/standby"
SOCK_DIR="$LAB_ROOT/sock"
LOG_DIR="$LAB_ROOT/logs"

PRIMARY_PORT="${PRIMARY_PORT:-15432}"
STANDBY_PORT="${STANDBY_PORT:-15433}"
PGHOST="${PGHOST:-127.0.0.1}"
PGUSER="${PGUSER:-postgres}"
PGDATABASE="${PGDATABASE:-lab}"
PGPASSWORD="${PGPASSWORD:-labpass}"
REPL_USER="${REPL_USER:-replicator}"
REPL_SLOT="${REPL_SLOT:-standby1}"

mkdir -p "$LAB_ROOT" "$SOCK_DIR" "$LOG_DIR"

echo "[setup] pg_bin=$PG_BIN lab_root=$LAB_ROOT"
"$PG_BIN/postgres" --version

if [ -e "$PRIMARY_DIR/PG_VERSION" ] || [ -e "$STANDBY_DIR/PG_VERSION" ]; then
  echo "[setup] $LAB_ROOT already holds a cluster — run teardown_cluster.sh --purge first" >&2
  exit 1
fi

echo "[setup] initdb"
"$PG_BIN/initdb" -D "$PRIMARY_DIR" -U "$PGUSER" -E UTF8 --locale=C \
  --auth-local=trust --auth-host=scram-sha-256 >"$LOG_DIR/initdb.log" 2>&1

cat >>"$PRIMARY_DIR/postgresql.conf" <<EOF

# ---- HA failover lab (primary) ----
listen_addresses = '127.0.0.1'
port = $PRIMARY_PORT
unix_socket_directories = '$SOCK_DIR'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
wal_keep_size = '512MB'
hot_standby = on
synchronous_commit = on
fsync = on
shared_buffers = '256MB'
log_line_prefix = '%m [%p] %q%u@%d %r '
log_min_messages = warning
EOF

cat >>"$PRIMARY_DIR/pg_hba.conf" <<EOF
host all all 127.0.0.1/32 scram-sha-256
host replication $REPL_USER 127.0.0.1/32 scram-sha-256
EOF

echo "[setup] start primary :$PRIMARY_PORT"
"$PG_BIN/pg_ctl" -D "$PRIMARY_DIR" -l "$LOG_DIR/primary.log" -w -t 60 \
  -o "-p $PRIMARY_PORT" start

export PGPASSWORD
# bootstrap over the local socket (initdb --auth-local=trust): the superuser has
# no password yet, and pg_hba requires scram for TCP from this point on.
PSQL=("$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -h "$SOCK_DIR" -p "$PRIMARY_PORT" -U "$PGUSER")

echo "[setup] schema + replication role"
"${PSQL[@]}" -d postgres -c "ALTER USER $PGUSER PASSWORD '$PGPASSWORD'" \
  -c "CREATE ROLE $REPL_USER WITH REPLICATION LOGIN PASSWORD '$PGPASSWORD'" \
  -c "CREATE DATABASE $PGDATABASE"

"${PSQL[@]}" -d "$PGDATABASE" <<'SQL'
CREATE TABLE lab_orders (
    id         bigserial PRIMARY KEY,
    worker     int           NOT NULL,
    amount     numeric(12,2) NOT NULL,
    payload    text          NOT NULL,
    created_at timestamptz   NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX lab_orders_created_at_idx ON lab_orders (created_at);
SQL

echo "[setup] pg_basebackup -> standby (streaming, slot $REPL_SLOT)"
"$PG_BIN/pg_basebackup" -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$REPL_USER" -D "$STANDBY_DIR" \
  -X stream -R -c fast -C -S "$REPL_SLOT" -w >"$LOG_DIR/basebackup.log" 2>&1
chmod 700 "$STANDBY_DIR"

# pg_basebackup -R writes primary_conninfo from its own connection (usually
# without a password and with application_name=walreceiver). Rewrite it so the
# standby is identifiable in pg_stat_replication and can authenticate.
sed -i "s|^primary_conninfo = .*|primary_conninfo = 'host=$PGHOST port=$PRIMARY_PORT user=$REPL_USER password=$PGPASSWORD application_name=standby1 sslmode=disable'|" \
  "$STANDBY_DIR/postgresql.auto.conf"
grep -q "^primary_conninfo" "$STANDBY_DIR/postgresql.auto.conf" || \
  echo "primary_conninfo = 'host=$PGHOST port=$PRIMARY_PORT user=$REPL_USER password=$PGPASSWORD application_name=standby1 sslmode=disable'" \
    >>"$STANDBY_DIR/postgresql.auto.conf"

cat >>"$STANDBY_DIR/postgresql.conf" <<EOF

# ---- HA failover lab (standby) ----
listen_addresses = '127.0.0.1'
port = $STANDBY_PORT
unix_socket_directories = '$SOCK_DIR'
hot_standby = on
hot_standby_feedback = on
log_line_prefix = '%m [%p] %q%u@%d %r '
log_min_messages = warning
EOF

echo "[setup] start standby :$STANDBY_PORT"
"$PG_BIN/pg_ctl" -D "$STANDBY_DIR" -l "$LOG_DIR/standby.log" -w -t 60 \
  -o "-p $STANDBY_PORT" start

echo -n "[setup] waiting for streaming replication "
for _ in $(seq 1 120); do
  st=$("$PG_BIN/psql" -X -tA -h 127.0.0.1 -p "$PRIMARY_PORT" -U "$PGUSER" -d postgres \
        -c "SELECT state FROM pg_stat_replication WHERE application_name='standby1'" 2>/dev/null || true)
  st2=$("$PG_BIN/psql" -X -tA -h 127.0.0.1 -p "$STANDBY_PORT" -U "$PGUSER" -d postgres \
        -c "SELECT pg_is_in_recovery()" 2>/dev/null || true)
  if [ "$st" = "streaming" ] && [ "$st2" = "t" ]; then
    echo " OK"
    exit 0
  fi
  echo -n "."
  sleep 0.25
done
echo " FAILED"
tail -20 "$LOG_DIR/standby.log" || true
exit 1
