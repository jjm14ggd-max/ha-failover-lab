#!/usr/bin/env python3
"""
summary.py — collapse results/runs.csv into the tables used in README / the blog note.

    python3 summary.py results/runs.csv
"""
import csv
import statistics
import sys
from collections import OrderedDict

ORDER = ["async-local", "async-wan-drop", "async-wan", "sync-local", "sync-wan"]


def pct(vals, q):
    if not vals:
        return None
    s = sorted(vals)
    k = (len(s) - 1) * q
    lo, hi = int(k), min(int(k) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (k - lo)


def f(v, nd=1):
    if v is None or v == "":
        return "-"
    return f"{float(v):.{nd}f}"


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "results/runs.csv"
    rows = list(csv.DictReader(open(path)))
    groups = OrderedDict()
    for r in rows:
        groups.setdefault(r["scenario"], []).append(r)
    keys = [k for k in ORDER if k in groups] + [k for k in groups if k not in ORDER]

    print("| 시나리오 | n | RTO p50 (min~max) ms | 검지 p50 | promote p50 | 재연결 p50 "
          "| 유실 커밋 p50 (min~max) | 유실률 | flush gap p50 (bytes) | 커밋 p50 / p95 ms | TPS p50 |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for k in keys:
        g = groups[k]
        rto = [float(r["rto_ms"]) for r in g if r["rto_ms"]]
        det = [float(r["detect_ms"]) for r in g if r["detect_ms"]]
        pro = [float(r["promote_ms"]) for r in g if r["promote_ms"]]
        rec = [float(r["reconnect_ms"]) for r in g if r["reconnect_ms"]]
        lost = [int(r["lost_rows"]) for r in g if r["lost_rows"] != ""]
        lag = [int(float(r["flush_gap_bytes_at_kill"])) for r in g if r["flush_gap_bytes_at_kill"] not in ("", None)]
        p50 = [float(r["p50_ms"]) for r in g if r["p50_ms"]]
        p95 = [float(r["p95_ms"]) for r in g if r["p95_ms"]]
        tps = [float(r["tps"]) for r in g if r["tps"]]
        committed = sum(int(r["committed_rows"]) for r in g if r["committed_rows"])
        lost_sum = sum(lost)
        print(
            f"| {k} | {len(g)} | {f(pct(rto, .5))} ({f(min(rto))}~{f(max(rto))}) "
            f"| {f(pct(det, .5))} | {f(pct(pro, .5))} | {f(pct(rec, .5))} "
            f"| {f(pct(lost, .5), 0)} ({min(lost) if lost else '-'}~{max(lost) if lost else '-'}) "
            f"| {(100.0 * lost_sum / committed if committed else 0):.2f}% "
            f"| {f(pct(lag, .5), 0)} | {f(pct(p50, .5), 2)} / {f(pct(p95, .5), 2)} | {f(pct(tps, .5), 0)} |"
        )


if __name__ == "__main__":
    main()
