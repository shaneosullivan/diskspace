#!/usr/bin/env python3
"""Compares benchmark runs of the base branch and the working tree.

Reads base-*.json and head-*.json from a run directory (written by
the app itself under --perf-report, or by scripts/perf/probe.m for a base
too old to have that flag; one file per scan) and prints, metric by metric, where
the working tree won, lost or stayed within noise. Exits 1 if anything lost.

Every metric is lower-is-better. A difference only counts as a win or a loss
when all three hold:
  - the medians differ by at least the metric's relative threshold,
  - and by at least its absolute threshold (so 0.1 ms -> 0.2 ms is not "+100%"),
  - and the two sets of runs do not overlap at all: the worst run of the better
    side still beats the best run of the other,
  - and the medians are further apart than either side's own runs are spread,
    so a metric that wanders by 200 ms run to run is not judged on 100 ms,
  - and there are at least two runs of each to judge by.
Anything short of that is reported as within noise, with the numbers shown.
"""
import glob
import json
import os
import statistics
import sys

# (key, label, unit, relative threshold, absolute threshold)
SECTIONS = [
    ("Getting to the results", [
        ("window_shown_ms", "Window appears", "ms", 0.25, 100.0),
        ("first_results_s", "First results on screen", "s", 0.10, 0.2),
        ("scan_complete_s", "Status says 'Scan complete'", "s", 0.03, 0.1),
        ("final_treemap_s", "Final treemap drawn", "s", 0.03, 0.1),
        ("category_totals_s", "Category totals shown", "s", 0.03, 0.1),
        ("results_ready_s", "Everything finished, app idle", "s", 0.03, 0.1),
        ("finish_after_complete_ms", "Of which: still working after 'Scan complete'", "ms", 0.25, 100.0),
    ]),
    ("Window responsiveness during the scan", [
        ("scan_stall_max_ms", "Longest freeze", "ms", 0.25, 30.0),
        ("scan_frozen_ms", "Total time frozen (freezes over 100 ms)", "ms", 0.25, 100.0),
        ("scan_stalls_over_100ms", "Number of freezes over 100 ms", "", 0.25, 2.0),
    ]),
    ("Cost of the whole job", [
        ("cpu_total_s", "CPU time", "s", 0.05, 0.5),
        ("peak_memory_mb", "Peak memory", "MB", 0.05, 16.0),
    ]),
    ("Using the finished scan (action until the app is idle again)", [
        ("resize_redraw_ms", "Resize the window", "ms", 0.10, 30.0),
        ("expand_folder_ms", "Open the biggest folder", "ms", 0.10, 30.0),
        ("select_row_ms", "Select a row in the file list", "ms", 0.10, 30.0),
        ("zoom_in_ms", "Zoom the treemap into a folder", "ms", 0.10, 30.0),
        ("zoom_out_ms", "Zoom the treemap back out", "ms", 0.10, 30.0),
        ("select_left_row_ms", "Select a row in the left pane", "ms", 0.10, 30.0),
        ("interaction_stall_max_ms", "Longest freeze during these", "ms", 0.25, 30.0),
    ]),
]

# A click that does nothing on the base side (under this many ms) cannot be
# compared with one that does something: that is a new feature, not a slower
# one. It is shown, unjudged, until the base side does the work too.
NOOP_MS = {"select_left_row_ms": 20.0}


def load(run_dir, side):
    runs = []
    for path in sorted(glob.glob(os.path.join(run_dir, f"{side}-*.json"))):
        with open(path) as f:
            runs.append(json.load(f))
    return runs


def fmt(value, unit):
    if unit == "s":
        return f"{value:.2f} s"
    if unit == "ns":
        return f"{value:,.0f} ns"
    if unit == "MB":
        return f"{value:,.0f} MB"
    if unit == "":
        return f"{value:,.0f}"
    return f"{value:,.1f} ms" if value < 100 else f"{value:,.0f} ms"


def main():
    run_dir, base_name, head_name = sys.argv[1], sys.argv[2], sys.argv[3]
    base, head = load(run_dir, "base"), load(run_dir, "head")
    if not base or not head:
        print("No results to compare.")
        return 2

    print(f"Performance: {head_name}  vs  {base_name}")
    print(f"{len(head)} scans of each in the real app, alternating. Median shown, with the range of runs.")
    if any(r.get("timed_out") for r in base + head):
        print("  WARNING: at least one run timed out before the app finished; its figures are partial.")
    entries_base = statistics.median(r.get("entries", 0) for r in base)
    entries_head = statistics.median(r.get("entries", 0) for r in head)
    print(f"Entries scanned: {entries_base:,.0f} ({base_name}), {entries_head:,.0f} ({head_name})")
    if entries_base and abs(entries_head - entries_base) / entries_base > 0.01:
        print("  WARNING: the two sides scanned trees more than 1% apart in size;")
        print("  the folder changed during the run, so treat small differences with care.")

    wins, losses, noise, new = [], [], [], []
    for title, metrics in SECTIONS:
        rows = []
        for key, label, unit, rel_thr, abs_thr in metrics:
            b = [r[key] for r in base if key in r]
            h = [r[key] for r in head if key in r]
            if not h:
                continue
            hm = statistics.median(h)
            if not b:
                rows.append((label, "-", fmt(hm, unit), "", f"new in {head_name}"))
                new.append(f"{label}: {fmt(hm, unit)}")
                continue
            bm = statistics.median(b)
            if key in NOOP_MS and bm < NOOP_MS[key]:
                rows.append((label, fmt(bm, unit), fmt(hm, unit), "",
                             f"not judged: does nothing on {base_name}"))
                new.append(f"{label}: {fmt(hm, unit)} (on {base_name} this click does nothing)")
                continue
            delta = hm - bm
            rel = delta / bm if bm else 0.0
            spread = max(max(b) - min(b), max(h) - min(h))
            big_enough = (abs(rel) >= rel_thr and abs(delta) >= abs_thr
                          and abs(delta) > spread and len(b) >= 2 and len(h) >= 2)
            if big_enough and min(h) > max(b):
                verdict = "LOSS"
                losses.append(f"{label}: {fmt(bm, unit)} -> {fmt(hm, unit)} ({rel:+.1%})")
            elif big_enough and max(h) < min(b):
                verdict = "WIN"
                wins.append(f"{label}: {fmt(bm, unit)} -> {fmt(hm, unit)} ({rel:+.1%})")
            else:
                moved = abs(rel) >= rel_thr and abs(delta) >= abs_thr
                verdict = "within noise" if moved else "same"
                if moved:
                    noise.append(
                        f"{label}: {fmt(bm, unit)} -> {fmt(hm, unit)} ({rel:+.1%}), "
                        f"but the runs vary as much as that ({fmt(min(b), unit)}-{fmt(max(b), unit)} vs "
                        f"{fmt(min(h), unit)}-{fmt(max(h), unit)})")
            rows.append((
                label,
                f"{fmt(bm, unit)}  [{fmt(min(b), unit)} - {fmt(max(b), unit)}]",
                f"{fmt(hm, unit)}  [{fmt(min(h), unit)} - {fmt(max(h), unit)}]",
                f"{rel:+.1%}", verdict))
        if not rows:
            continue
        print(f"\n{title}")
        widths = [max(len(r[i]) for r in rows) for i in range(5)]
        widths[1] = max(widths[1], len(base_name))
        widths[2] = max(widths[2], len(head_name))
        print("  " + "  ".join([
            "".ljust(widths[0]), base_name.ljust(widths[1]), head_name.ljust(widths[2]),
            "change".rjust(max(widths[3], 6)), "verdict"]))
        for r in rows:
            print("  " + "  ".join([
                r[0].ljust(widths[0]), r[1].ljust(widths[1]), r[2].ljust(widths[2]),
                r[3].rjust(max(widths[3], 6)), r[4]]))

    print("\nSummary")
    for name, items in (("Losses", losses), ("Wins", wins)):
        if items:
            print(f"  {name}:")
            for item in items:
                print(f"    - {item}")
        else:
            print(f"  {name}: none")
    if noise:
        print("  Moved, but within run-to-run noise:")
        for item in noise:
            print(f"    - {item}")
    if new:
        print(f"  New in {head_name} (nothing on {base_name} to compare with):")
        for item in new:
            print(f"    - {item}")
    print("\nVerdict: " + (
        f"REGRESSION - {len(losses)} metric(s) worse than {base_name}" if losses
        else f"no regression against {base_name}"))
    return 1 if losses else 0


if __name__ == "__main__":
    sys.exit(main())
