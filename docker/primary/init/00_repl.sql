-- Runs once, on first start of the primary (docker-entrypoint-initdb.d).
-- The replication role must exist before the standby can pg_basebackup.

CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD 'labpass';

CREATE TABLE lab_orders (
    id         bigserial PRIMARY KEY,
    worker     int           NOT NULL,
    amount     numeric(12,2) NOT NULL,
    payload    text          NOT NULL,
    created_at timestamptz   NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX lab_orders_created_at_idx ON lab_orders (created_at);
