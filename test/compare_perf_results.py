#!/usr/bin/env python3
"""Compare IIIF performance-test result CSVs side by side.

Reads one or more CSV files produced by run_perf_requests.sh (columns:
format,http_code,ttfb_s,total_s,bytes,url), groups the rows by their `format`
column, and prints a per-format table of latency percentiles, error rate and
transfer size — so you can see which storage format serves tiles fastest.

Latency stats are computed over successful (HTTP 200) requests only; errors are
reported separately so a pile of fast 404s can't flatter a format.

Usage:
  compare_perf_results.py <results1.csv> [results2.csv ...]
  compare_perf_results.py --sort p95 test/perf-results-*.csv

Note: throughput/wall-time is not derivable from the CSV (it depends on the
concurrency used at run time and isn't stored per request), so it's not shown.
Per-request latency (p50/p95) is the fairer intrinsic comparison anyway.
"""

import argparse
import csv
import glob
import sys


def nearest_rank(sorted_vals, p):
    """Nearest-rank percentile (p in 0..100) of a pre-sorted list."""
    if not sorted_vals:
        return 0.0
    k = int(round((p / 100.0) * (len(sorted_vals) - 1)))
    k = max(0, min(len(sorted_vals) - 1, k))
    return sorted_vals[k]


def main():
    ap = argparse.ArgumentParser(description="Compare IIIF perf result CSVs by format.")
    ap.add_argument("files", nargs="+", help="Result CSV files (globs allowed).")
    ap.add_argument("--sort", choices=["p50", "p95", "p99", "mean", "label", "format"],
                    default="p50", help="Sort rows by this column (default: p50).")
    args = ap.parse_args()

    # Expand globs (and dedupe while preserving order).
    paths, seen = [], set()
    for pat in args.files:
        for p in (glob.glob(pat) or [pat]):
            if p not in seen:
                seen.add(p); paths.append(p)

    # fmt -> accumulator
    stats = {}
    for path in paths:
        try:
            with open(path, newline="") as fh:
                reader = csv.DictReader(fh)
                fields = reader.fieldnames or []
                key = "label" if "label" in fields else ("format" if "format" in fields else None)
                if key is None:
                    print(f"  [skip] {path}: not a results CSV", file=sys.stderr)
                    continue
                for row in reader:
                    fmt = row.get(key, "?")
                    s = stats.setdefault(fmt, {"n": 0, "err": 0, "bytes": 0, "t": [],
                                              "ttfb": [], "hit": 0, "cached": 0})
                    s["n"] += 1
                    if row.get("http_code") != "200":
                        s["err"] += 1
                        continue
                    cache = (row.get("cache") or "").strip()
                    if cache:
                        s["cached"] += 1
                        if cache.upper() == "HIT":
                            s["hit"] += 1
                    try:
                        s["t"].append(float(row["total_s"]))
                        s["ttfb"].append(float(row["ttfb_s"]))
                        s["bytes"] += int(row["bytes"])
                    except (KeyError, ValueError):
                        pass
        except OSError as e:
            print(f"  [skip] {path}: {e}", file=sys.stderr)

    if not stats:
        sys.exit("No usable result rows found.")

    # Build rows (times shown in milliseconds).
    rows = []
    for fmt, s in stats.items():
        t = sorted(s["t"])
        ok = len(t)
        mean = (sum(t) / ok * 1000) if ok else 0.0
        rows.append({
            "format": fmt,
            "n": s["n"],
            "err": s["err"],
            "p50": nearest_rank(t, 50) * 1000,
            "p95": nearest_rank(t, 95) * 1000,
            "p99": nearest_rank(t, 99) * 1000,
            "max": (t[-1] * 1000) if ok else 0.0,
            "mean": mean,
            "ttfb50": nearest_rank(sorted(s["ttfb"]), 50) * 1000,
            "mb": s["bytes"] / 1048576.0,
            "avgkb": (s["bytes"] / ok / 1024.0) if ok else 0.0,
            "hitpct": (100.0 * s["hit"] / s["cached"]) if s["cached"] else None,
        })

    if args.sort in ("format", "label"):
        rows.sort(key=lambda r: r["format"])
    else:
        rows.sort(key=lambda r: r[args.sort])

    # Print aligned table.
    hdr = ["LABEL", "N", "ERR", "p50", "p95", "p99", "max", "mean", "ttfb50", "avgKB", "cacheHIT"]
    widths = [max(9, max((len(r["format"]) for r in rows), default=6)),
              6, 5, 8, 8, 8, 8, 8, 8, 8, 9]
    units = ["", "", "", "(ms)", "(ms)", "(ms)", "(ms)", "(ms)", "(ms)", "", ""]

    def fmt_row(cells):
        return "  ".join(str(c).rjust(w) if i else str(c).ljust(w)
                         for i, (c, w) in enumerate(zip(cells, widths)))

    print(fmt_row(hdr))
    print(fmt_row(units))
    print("  ".join("-" * w for w in widths))
    for r in rows:
        hit = "n/a" if r["hitpct"] is None else f"{r['hitpct']:.0f}%"
        print(fmt_row([
            r["format"], r["n"], r["err"],
            f"{r['p50']:.1f}", f"{r['p95']:.1f}", f"{r['p99']:.1f}",
            f"{r['max']:.1f}", f"{r['mean']:.1f}", f"{r['ttfb50']:.1f}",
            f"{r['avgkb']:.1f}", hit,
        ]))


if __name__ == "__main__":
    main()
