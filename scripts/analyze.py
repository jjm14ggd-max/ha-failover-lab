#!/usr/bin/env python3
"""
analyze.py — turn one failover run into numbers.

Inputs
  <run-dir>/events.json       timestamps written by test_failover.sh (ns epoch)
  <run-dir>/load/worker*.tsv  client-side commit log (ground truth)
  <run-dir>/samples/*.txt     pg_stat_replication snapshots taken during load
  the promoted node itself    (row count / id set after failover)

Outputs
  <run-dir>/run.json          all metrics
  runs.csv                    one row per run (append, header created once)

RTO is measured the way an application feels it:
    kill  ->  first INSERT..RETURNING that comes back committed on the new primary
"""
import argparse
import csv
import glob
import json
import os
import re
import statistics
import sys

import psycopg

FIELDS = [
    "scenario", "mode", "link", "wan_delay_ms", "iter",
    "load_seconds", "workers",
    "committed_rows", "present_rows", "lost_rows", "lost_pct",
    "rto_ms", "detect_ms", "promote_ms", "rw_ms", "reconnect_ms",
    "lag_bytes_at_kill", "flush_gap_bytes_at_kill", "sent_gap_bytes_at_kill",
    "replay_lag_ms_at_kill", "sync_state",
    "tps", "p50_ms", "p95_ms", "p99_ms",
    "lost_oldest_age_ms", "row_count_after", "t_kill_iso",
]


def pct(values, q):
    if not values:
        return None
    s = sorted(values)
    k = (len(s) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (k - lo)


def ms(a, b):
    return None if a is None or b is None else round((a - b) / 1e6, 1)


def parse_samples(sample_dir):
    """Last pg_stat_replication snapshot before the kill."""
    out = {"lag_bytes_at_kill": None, "flush_gap_bytes_at_kill": None,
           "sent_gap_bytes_at_kill": None, "replay_lag_ms_at_kill": None, "sync_state": None}
    files = sorted(glob.glob(os.path.join(sample_dir, "*.txt")))
    for f in reversed(files):
        txt = open(f).read()
        m = re.search(r"lag_bytes\s*\|\s*(\d+)", txt) or re.search(r"^lag_bytes:?\s*(\d+)", txt, re.M)
        if m:
            out["lag_bytes_at_kill"] = int(m.group(1))
        m = re.search(r"flush_gap_bytes\s*\|\s*(\d+)", txt)
        if m:
            out["flush_gap_bytes_at_kill"] = int(m.group(1))
        m = re.search(r"sent_gap_bytes\s*\|\s*(\d+)", txt)
        if m:
            out["sent_gap_bytes_at_kill"] = int(m.group(1))
        m = re.search(r"sync_state\s*\|\s*(\w+)", txt)
        if m:
            out["sync_state"] = m.group(1)
        m = re.search(r"replay_delay_ms\s*\|\s*([\d.]+)", txt)
        if m:
            out["replay_lag_ms_at_kill"] = float(m.group(1))
        if out["lag_bytes_at_kill"] is not None:
            break
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run-dir", required=True)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--user", default="postgres")
    ap.add_argument("--dbname", default="lab")
    ap.add_argument("--password", default=os.environ.get("PGPASSWORD", "labpass"))
    ap.add_argument("--meta", default="{}")
    ap.add_argument("--csv", default="")
    ap.add_argument("--table", default="lab_orders")
    args = ap.parse_args()

    meta = json.loads(args.meta)
    ev = json.load(open(os.path.join(args.run_dir, "events.json")))
    t_kill = ev["t_kill_ns"]

    committed = []  # (ts_ns, dur_ns, id, worker)
    errors = []     # (ts_ns, kind)
    for f in sorted(glob.glob(os.path.join(args.run_dir, "load", "worker*.tsv"))):
        for line in open(f):
            p = line.rstrip("\n").split("\t")
            if p[0] == "ERR":
                errors.append((int(p[1]), p[2]))
            elif p[0] in ("CONN", "SWITCH"):
                errors.append((int(p[1]), p[0]))
            elif p[0].isdigit():
                committed.append((int(p[2]), int(p[3]), int(p[0]), int(p[1])))

    with psycopg.connect(host=args.host, port=args.port, user=args.user,
                         dbname=args.dbname, password=args.password) as conn:
        ids = {r[0] for r in conn.execute(f"SELECT id FROM {args.table}")}
        row_count = conn.execute(f"SELECT count(*) FROM {args.table}").fetchone()[0]
        in_recovery = conn.execute("SELECT pg_is_in_recovery()").fetchone()[0]

    committed_ids = {c[2] for c in committed}
    lost = committed_ids - ids
    lost_ts = [c[0] for c in committed if c[2] in lost]

    pre = [c for c in committed if c[0] < t_kill]
    post = [c for c in committed if c[0] >= t_kill]
    lat = [c[1] / 1e6 for c in pre]

    t_load_start = ev.get("t_load_start_ns")
    t_rw = ev.get("t_rw_ns")
    # A commit that returned between t_kill and promotion landed on the dying
    # primary, not on the new one. RTO only counts commits that (a) happened
    # after the standby was read-write and (b) actually exist on that node.
    first_new = min((c[0] for c in post if c[0] > t_rw and c[2] in ids), default=None)
    errs_after = [e[0] for e in errors if e[0] >= t_kill]
    first_err = min(errs_after, default=None)

    samples = parse_samples(os.path.join(args.run_dir, "samples"))

    res = {
        "scenario": meta.get("scenario", "unnamed"),
        "mode": meta.get("mode"),
        "link": meta.get("link"),
        "wan_delay_ms": meta.get("wan_delay_ms", 0),
        "iter": meta.get("iter"),
        "load_seconds": meta.get("load_seconds"),
        "workers": meta.get("workers"),
        "committed_rows": len(committed_ids),
        "present_rows": len(committed_ids & ids),
        "table_rows_after": row_count,
        "lost_rows": len(lost),
        "lost_pct": round(100 * len(lost) / len(committed_ids), 2) if committed_ids else None,
        "rto_ms": ms(first_new, t_kill),
        "detect_ms": ms(first_err, t_kill),
        "promote_ms": ms(ev.get("t_promote_done_ns"), t_kill),
        "rw_ms": ms(t_rw, t_kill),
        "reconnect_ms": ms(first_new, t_rw),
        "lag_bytes_at_kill": samples["lag_bytes_at_kill"],
        "flush_gap_bytes_at_kill": samples["flush_gap_bytes_at_kill"],
        "sent_gap_bytes_at_kill": samples["sent_gap_bytes_at_kill"],
        "replay_lag_ms_at_kill": samples["replay_lag_ms_at_kill"],
        "sync_state": samples["sync_state"],
        "tps": round(len(pre) / ((t_kill - t_load_start) / 1e9), 1) if t_load_start and len(pre) else None,
        "p50_ms": round(pct(lat, 0.50), 2) if lat else None,
        "p95_ms": round(pct(lat, 0.95), 2) if lat else None,
        "p99_ms": round(pct(lat, 0.99), 2) if lat else None,
        "lost_oldest_age_ms": ms(t_kill, max(lost_ts)) if lost_ts else None,
        "lost_window_ms": ms(max(lost_ts), min(lost_ts)) if lost_ts else None,
        "row_count_after": row_count,
        "in_recovery_after": in_recovery,
        "t_kill_iso": ev.get("t_kill_iso"),
        "errors_after_kill": len(errs_after),
    }

    with open(os.path.join(args.run_dir, "run.json"), "w") as f:
        json.dump(res, f, indent=2, ensure_ascii=False)

    if args.csv:
        write_header = not os.path.exists(args.csv)
        if not write_header:
            with open(args.csv) as f:
                existing = f.readline().strip().split(",")
            if existing != FIELDS:  # stale header from an older metric set
                os.replace(args.csv, args.csv + ".old")
                write_header = True
        with open(args.csv, "a", newline="") as f:
            w = csv.DictWriter(f, fieldnames=FIELDS)
            if write_header:
                w.writeheader()
            w.writerow({k: res.get(k) for k in FIELDS})

    print(json.dumps(res, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
