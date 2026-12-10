#!/usr/bin/env bash
# Standby bootstrap: clone the primary once with pg_basebackup, then run as a
# hot standby. A restart (or a failover promote) does not re-clone.
set -euo pipefail

PGDATA="${PGDATA:-/var/lib/postgresql/data}"
REPL_USER="${REPL_USER:-replicator}"
REPL_PASSWORD="${REPL_PASSWORD:-labpass}"
PRIMARY_HOST="${PRIMARY_HOST:-primary}"

mkdir -p "$PGDATA"
chown -R postgres:postgres "$PGDATA"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  echo "[standby] cloning from $PRIMARY_HOST"
  until PGPASSWORD="$REPL_PASSWORD" pg_basebackup \
        -h "$PRIMARY_HOST" -p 5432 -U "$REPL_USER" -D "$PGDATA" \
        -X stream -R -c fast -C -S standby1 -w; do
    echo "[standby] primary not ready, retrying"
    sleep 1
  done
  chown -R postgres:postgres "$PGDATA"
  # -R writes primary_conninfo from its own session; give it the password and a
  # name we can find in pg_stat_replication.
  sed -i "s|^primary_conninfo = .*|primary_conninfo = 'host=$PRIMARY_HOST port=5432 user=$REPL_USER password=$REPL_PASSWORD application_name=standby1 sslmode=disable'|" \
    "$PGDATA/postgresql.auto.conf"
fi

exec gosu postgres "$@"
