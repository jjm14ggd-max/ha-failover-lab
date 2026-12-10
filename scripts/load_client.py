#!/usr/bin/env python3
"""
load_client.py — write load generator for the PG streaming-replication failover lab.

Each worker owns one autocommit connection and inserts one row per transaction.
After the commit is acknowledged it appends `id  worker  commit_ts_ns  dur_ns`
to its own TSV file. That client-side log is the ground truth used to count
"committed on the old primary but missing after promotion" rows.

Retry behaviour models an application that knows a failover endpoint:
  - it keeps the primary port until the first connection error after a
    successful connection, then permanently switches to --failover-port
    (stand-in for a VIP / DNS switch, see README "What is not measured").

Stop conditions: SIGTERM/SIGINT on the parent, or the file <outdir>/STOP.
Stop is graceful, so every committed id is already flushed (line buffered).
"""
import argparse
import os
import random
import signal
import sys
import time
import multiprocessing as mp

PAYLOAD = "x" * 200


def _fmt_exc(e):
    return type(e).__name__


def worker(idx, args):
    path = os.path.join(args.outdir, f"worker{idx}.tsv")
    out = open(path, "w", buffering=1)  # line buffered: one write() per commit
    port = args.port
    ok_once = False
    failed_over = False
    stop_file = os.path.join(args.outdir, "STOP")
    conn = None
    stop = False

    while not stop:
        if os.path.exists(stop_file):
            break
        if conn is None:
            try:
                conn = psycopg_connect(args, port)
                out.write(f"CONN\t{time.time_ns()}\t{port}\n")
                ok_once = True
            except Exception as e:  # noqa: BLE001
                out.write(f"ERR\t{time.time_ns()}\t{_fmt_exc(e)}\n")
                if ok_once and not failed_over and args.failover_port:
                    port = args.failover_port
                    failed_over = True
                    out.write(f"SWITCH\t{time.time_ns()}\t{port}\n")
                time.sleep(args.retry_interval)
                continue
        # ---- insert loop on a live connection ----
        while not stop:
            if os.path.exists(stop_file):
                stop = True
                break
            t0 = time.time_ns()
            try:
                cur = conn.execute(
                    "INSERT INTO lab_orders (worker, amount, payload) VALUES (%s, %s, %s) RETURNING id",
                    (idx, round(random.uniform(1, 1000), 2), PAYLOAD),
                )
                rid = cur.fetchone()[0]
                t1 = time.time_ns()
                out.write(f"{rid}\t{idx}\t{t1}\t{t1 - t0}\n")
            except Exception as e:  # noqa: BLE001
                out.write(f"ERR\t{time.time_ns()}\t{_fmt_exc(e)}\n")
                try:
                    conn.close()
                except Exception:  # noqa: BLE001
                    pass
                conn = None
                if ok_once and not failed_over and args.failover_port:
                    port = args.failover_port
                    failed_over = True
                    out.write(f"SWITCH\t{time.time_ns()}\t{port}\n")
                time.sleep(args.retry_interval)
                break

    if conn is not None:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass
    out.close()


def psycopg_connect(args, port):
    import psycopg

    return psycopg.connect(
        host=args.host,
        port=port,
        user=args.user,
        dbname=args.dbname,
        password=args.password,
        connect_timeout=args.connect_timeout,
        autocommit=True,
        application_name=f"loadgen{os.getpid()}",
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=15432)
    ap.add_argument("--failover-port", type=int, default=0)
    ap.add_argument("--user", default="postgres")
    ap.add_argument("--dbname", default="lab")
    ap.add_argument("--password", default=os.environ.get("PGPASSWORD", "labpass"))
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--duration", type=float, default=0.0, help="0 = run until STOP/SIGTERM")
    ap.add_argument("--retry-interval", type=float, default=0.05)
    ap.add_argument("--connect-timeout", type=int, default=2)
    args = ap.parse_args()
    os.makedirs(args.outdir, exist_ok=True)

    stop = {"v": False}

    def _sig(_sig, _frm):
        stop["v"] = True
        open(os.path.join(args.outdir, "STOP"), "w").close()

    signal.signal(signal.SIGTERM, _sig)
    signal.signal(signal.SIGINT, _sig)

    ctx = mp.get_context("fork")
    procs = [ctx.Process(target=worker, args=(i, args), daemon=False) for i in range(args.workers)]
    for p in procs:
        p.start()

    t_start = time.time()
    while any(p.is_alive() for p in procs):
        if args.duration and time.time() - t_start >= args.duration:
            _sig(None, None)
        if stop["v"] and not os.path.exists(os.path.join(args.outdir, "STOP")):
            open(os.path.join(args.outdir, "STOP"), "w").close()
        time.sleep(0.1)
        if stop["v"]:
            # give children a moment to notice the stop file
            for p in procs:
                p.join(timeout=5)
            break

    for p in procs:
        p.join(timeout=10)
        if p.is_alive():
            p.terminate()
    return 0


if __name__ == "__main__":
    sys.exit(main())
