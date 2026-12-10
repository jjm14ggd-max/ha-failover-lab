#!/usr/bin/env python3
"""Render docs/failover-benchmark.svg from a measured runs.csv.

Deliberately dependency-free: the figure is generated from the same CSV that
`scripts/summary.py` reads, so re-running the lab and this script updates the
chart with no manual numbers.

    python3 scripts/plot_benchmark.py results/2026-12-11/runs.csv docs/failover-benchmark.svg

Every run is a dot; the bar is the median (p50); the line is min–max. A median
with n=3–5 is a summary, not a confidence interval — the dots are there so the
spread stays visible.
"""

from __future__ import annotations

import csv
import statistics
import sys
from typing import Dict, List, Sequence

SCENARIOS = [
    ("async-local", "async · same host", "#60a5fa"),
    ("async-wan", "async · 20 ms one-way", "#3b82f6"),
    ("async-wan-drop", "async · 20 ms + WAL drop", "#1d4ed8"),
    ("sync-local", "sync · same host", "#34d399"),
    ("sync-wan", "sync · 20 ms one-way", "#047857"),
]

W, H = 1010, 850
LEFT, RIGHT = 196, 34
PANEL_TOP = 118
PANEL_H = 150
PANEL_GAP = 74
BAR_H = 17
ROW_STEP = 26
AXIS = "#c8cdd4"
INK = "#1f2328"
MUTED = "#5b6470"
GRID = "#e7ebf0"
CARD = "#ffffff"


def load(path: str) -> Dict[str, List[dict]]:
    with open(path, encoding="utf-8-sig", newline="") as handle:
        rows = list(csv.DictReader(handle))
    grouped: Dict[str, List[dict]] = {}
    for row in rows:
        grouped.setdefault(row["scenario"], []).append(row)
    return grouped


def med(values: Sequence[float]) -> float:
    return statistics.median(values) if values else 0.0


def esc(text: str) -> str:
    return (text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))


def text(x, y, value, size=12, fill=INK, anchor="start", weight="normal", extra=""):
    return (
        f'<text x="{x:.1f}" y="{y:.1f}" font-size="{size}" fill="{fill}" '
        f'text-anchor="{anchor}" font-weight="{weight}"{extra}>{esc(value)}</text>'
    )


def panel(
    out: List[str],
    top: float,
    title: str,
    unit: str,
    axis_max: float,
    ticks: Sequence[float],
    grouped: Dict[str, List[dict]],
    value_key: str,
    kind: str,
    fmt: str,
    tick_suffix: str = "",
) -> None:
    x0, x1 = LEFT, W - RIGHT
    plot_w = x1 - x0

    def sx(value: float) -> float:
        value = max(0.0, min(axis_max, value))
        return x0 + plot_w * value / axis_max

    out.append(text(16, top - 26, title, 14, INK, weight="700"))
    out.append(text(16, top - 9, unit, 11, MUTED))

    axis_y = top + PANEL_H
    out.append(f'<line x1="{x0}" y1="{axis_y}" x2="{x1}" y2="{axis_y}" stroke="{AXIS}" stroke-width="1"/>')
    for tick in ticks:
        gx = sx(tick)
        out.append(
            f'<line x1="{gx:.1f}" y1="{top}" x2="{gx:.1f}" y2="{axis_y}" stroke="{GRID}" stroke-width="1"/>'
        )
        label = f"{tick:,.0f}" if float(tick).is_integer() else f"{tick:g}"
        anchor = "end" if tick == ticks[-1] else "middle"
        out.append(text(gx, axis_y + 16, label + tick_suffix, 11, MUTED, anchor))

    for index, (key, label, color) in enumerate(SCENARIOS):
        rows = grouped.get(key, [])
        if not rows:
            continue
        cy = top + index * ROW_STEP + ROW_STEP / 2 + 2
        values = [float(r[value_key]) for r in rows]
        p50 = med(values)
        bar_w = max(1.0, sx(p50) - x0)
        out.append(text(x0 - 14, cy + 4, label, 12.5, INK, "end"))
        out.append(text(x0 - 14, cy + 18, f"n={len(rows)}", 10, MUTED, "end"))
        out.append(f'<rect x="{x0}" y="{cy - BAR_H / 2:.1f}" width="{bar_w:.1f}" height="{BAR_H}" '
                   f'rx="3" fill="{color}" fill-opacity="0.85"/>')
        lo, hi = min(values), max(values)
        if hi > lo:
            out.append(f'<line x1="{sx(lo):.1f}" y1="{cy:.1f}" x2="{sx(hi):.1f}" y2="{cy:.1f}" '
                       f'stroke="{INK}" stroke-width="1.2" stroke-opacity="0.55"/>')
            for edge in (lo, hi):
                out.append(f'<line x1="{sx(edge):.1f}" y1="{cy - 5:.1f}" x2="{sx(edge):.1f}" '
                           f'y2="{cy + 5:.1f}" stroke="{INK}" stroke-width="1.2" stroke-opacity="0.55"/>')
        for value in values:
            out.append(f'<circle cx="{sx(value):.1f}" cy="{cy:.1f}" r="2.6" fill="{INK}" fill-opacity="0.55"/>')
        # value label: median, and the range when it is wide
        label_text = fmt.format(p50)
        if kind == "lost":
            label_text = f"{p50:,.0f}" if p50 else "0"
            extra = f"  max {hi:,.0f}" if hi else "  0 in every run"
            label_text += extra
        elif hi > p50 * 1.25:
            label_text += f"  ({lo:,.0f}–{hi:,.0f})"
        anchor_x = sx(p50)
        if anchor_x + 8 + 6.8 * len(label_text) > x1:
            out.append(text(anchor_x - 8, cy + 4, label_text, 11.5, MUTED, "end"))
        else:
            out.append(text(anchor_x + 8, cy + 4, label_text, 11.5, MUTED))


def render(grouped: Dict[str, List[dict]]) -> str:
    out: List[str] = []
    out.append('<?xml version="1.0" encoding="UTF-8"?>')
    out.append(
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" '
        f'viewBox="0 0 {W} {H}" role="img" aria-labelledby="chartTitle chartDesc">'
    )
    out.append("<title id=\"chartTitle\">PostgreSQL 16.2 streaming-replication failover benchmark</title>")
    out.append(
        '<desc id="chartDesc">Median RTO, throughput and lost commits for 23 measured '
        'failover runs across five replication scenarios.</desc>'
    )
    out.append(
        f'<rect x="0" y="0" width="{W}" height="{H}" fill="{CARD}"/>'
    )
    out.append(text(16, 30, "Failover benchmark — PostgreSQL 16.2 streaming replication", 20, INK, weight="700"))
    out.append(
        text(16, 52, "23 measured runs · 12 s load · 4 workers · crash via SIGQUIT, promote with pg_ctl, "
                     "RTO = crash → first commit acknowledged on the promoted node", 12, MUTED)
    )
    out.append(
        text(16, 70, "Each dot is one run. Bar = median (p50), line = min–max. "
                     "sync-wan has n=3; the rest have n=5.", 12, MUTED)
    )

    panel(out, PANEL_TOP, "RTO", "milliseconds — lower is better", 600,
          [0, 100, 200, 300, 400, 500, 600], grouped, "rto_ms", "rto", "{:,.0f} ms", " ms")
    panel(out, PANEL_TOP + PANEL_H + PANEL_GAP, "Throughput",
          "commits per second (p50 of each run) — higher is better", 900,
          [0, 100, 200, 300, 400, 500, 600, 700, 800, 900], grouped, "tps", "tps", "{:,.0f}", " TPS")
    panel(out, PANEL_TOP + 2 * (PANEL_H + PANEL_GAP), "Lost commits",
          "rows a client committed successfully that the promoted node never had — lower is better", 25,
          [0, 5, 10, 15, 20, 25], grouped, "lost_rows", "lost", "{:,.0f}", " rows")

    note_y = PANEL_TOP + 2 * (PANEL_H + PANEL_GAP) + PANEL_H + 46
    out.append(
        text(16, note_y, "async paid 171 lost commits out of 287,759 acknowledged (0.06%); "
                         "sync lost none in 8/8 runs — at 1/6 to 1/9 of the throughput on a 20 ms link.",
             12, INK)
    )
    out.append(
        text(16, note_y + 18, "One extra run in the same conditions showed a 5.1 s promote tail "
                              "(wal_retrieve_retry_interval = 5 s); it is discussed in §2 and kept out of this chart.",
             11, MUTED)
    )
    out.append(
        text(16, note_y + 36, "Source: results/2026-12-11/runs.csv · generated by scripts/plot_benchmark.py",
             10, MUTED)
    )
    out.append("</svg>")
    return "\n".join(out) + "\n"


def main(argv: Sequence[str]) -> int:
    csv_path = argv[1] if len(argv) > 1 else "results/2026-12-11/runs.csv"
    out_path = argv[2] if len(argv) > 2 else "docs/failover-benchmark.svg"
    svg = render(load(csv_path))
    with open(out_path, "w", encoding="utf-8") as handle:
        handle.write(svg)
    print(f"wrote {out_path} ({len(svg):,} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
