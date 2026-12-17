#!/usr/bin/env python3
#
# Summarises the raw results written by run_embench.sh.
# For every simulator, quantum and benchmark it computes the median and the
# median absolute deviation (MAD) of the run time and of the speed in MIPS.
#
# Usage: python3 embench_stats.py <raw.csv> <summary.csv>

import csv
import sys
from statistics import median


def mad(values):
    """Median absolute deviation: the median distance from the median."""
    middle = median(values)
    return median([abs(value - middle) for value in values])


raw_csv = sys.argv[1]
summary_csv = sys.argv[2]

# Groups the runs: (simulator, quantum, benchmark) -> list of rows
groups = {}
with open(raw_csv) as f:
    for row in csv.DictReader(f):
        key = (row["simulator"], row["quantum"], row["benchmark"])
        if key not in groups:
            groups[key] = []
        groups[key].append(row)

with open(summary_csv, "w", newline="") as f:
    writer = csv.writer(f)
    writer.writerow(["simulator", "quantum", "benchmark", "runs", "instructions",
                     "median_time_s", "mad_time_s", "median_mips", "mad_mips"])

    for (simulator, quantum, benchmark), rows in sorted(groups.items()):
        instructions = [int(row["instructions"]) for row in rows]
        times = [float(row["time_s"]) for row in rows]
        mips = [n / t / 1e6 for n, t in zip(instructions, times)]

        writer.writerow([simulator, quantum, benchmark, len(rows),
                         int(median(instructions)),
                         f"{median(times):.4f}", f"{mad(times):.4f}",
                         f"{median(mips):.1f}", f"{mad(mips):.1f}"])