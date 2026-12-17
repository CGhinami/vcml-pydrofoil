#!/usr/bin/env python3
"""Reads the VP output of one simulation and prints, comma separated:
runs, successful runs, mean time, median time, MAD, peak RSS (kB).

A run's time is NPB_HCLK_END - NPB_HCLK_START (host microseconds), shown in seconds.
MAD is the median absolute deviation: median(|time - median|).

Usage: python3 npb_stats.py <log file>
"""
import re
import statistics
import sys

with open(sys.argv[1], errors="replace") as f:
    log = f.read()

starts = [int(x) for x in re.findall(r"NPB_HCLK_START=(\d+)", log)]
ends = [int(x) for x in re.findall(r"NPB_HCLK_END=(\d+)", log)]
times = [(end - start) / 1e6 for start, end in zip(starts, ends)]

successful = len(re.findall(r"Verification\s*=\s*SUCCESSFUL", log))

peak_rss = re.search(r"VP_PEAK_RSS_KB=(\d+)", log)
peak_rss_kb = peak_rss.group(1) if peak_rss else ""

if times:
    mean = statistics.mean(times)
    median = statistics.median(times)
    mad = statistics.median([abs(t - median) for t in times])
    print(f"{len(times)},{successful},{mean:.3f},{median:.3f},{mad:.3f},{peak_rss_kb}")
else:
    print(f"0,{successful},,,,{peak_rss_kb}")