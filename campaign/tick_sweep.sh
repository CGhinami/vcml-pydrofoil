#!/usr/bin/env bash
#
# quantum_sweep.sh: layer 1, the cost of interrupting Pydrofoil's JIT every
# quantum, measured with Pydrofoil alone (no SystemC), set up like the VP.
#
# Usage:
#   ./quantum_sweep.sh <path to Pydrofoil-RISCV-benchmarks/baremetal> [benchmark ...]
# Default benchmark: crc32. Needs tick_sweep.py next to this script.
#
# Two series, each compared with the whole program in one run() call at the same tick:
#   A  fixed tick (1000): only the number of interruptions changes
#   B  tick = quantum / 10, as in run_crc32_tick.sh: interruptions plus the
#      need_step_no code at the end of every quantum
# Quantum in instructions: 10000 = 10us, 100000 = 100us, 1000000 = 1ms at 1 GHz.
#
# Results in results/quantum_sweep_<date>/: raw.csv, logs/

set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "$0")")"
BAREMETAL_DIR="$(realpath "${1:?usage: $0 <baremetal dir> [benchmark ...]}")"
shift
BENCHMARKS_DIR="$BAREMETAL_DIR/build/embench_iot/64/src"

if [[ ! -d "$BENCHMARKS_DIR" ]]; then
    echo "ERROR: $BENCHMARKS_DIR not found, build Embench first"
    exit 1
fi

if [[ $# -gt 0 ]]; then
    BENCHES="$*"
else
    BENCHES=""
    for bench_dir in "$BENCHMARKS_DIR"/*; do
        bench=$(basename "$bench_dir")
        if [[ -f "$bench_dir/$bench" ]]; then
            BENCHES="$BENCHES $bench"
        else
            echo "WARNING: $bench was not built, it is skipped"
        fi
    done
fi

IMAGE="vcml-pydrofoil:latest"
PYPY=/vcml-pydrofoil/pypy-pydrofoil-scripting-experimental/bin/pypy3
RUNS=1
CPU="2"

# quantum,tick (quantum 0 = whole program in one call)
CONFIGS="
0,100,
0,1000
0,10000
0,100000
"

RESULTS_DIR="results/quantum_sweep_$(date +%Y-%m-%d_%H-%M)"
LOGS_DIR="$RESULTS_DIR/logs"
RAW_CSV="$RESULTS_DIR/raw.csv"

# Runs one configuration once and appends it to RAW_CSV.
# Arguments: benchmark, quantum, tick, run number
run_one() {
    local bench="$1" quantum="$2" tick="$3" run="$4"
    local log="$LOGS_DIR/${bench}_q${quantum}_t${tick}_run${run}.log"

    if ! podman run --rm \
            --network none \
            --cpuset-cpus "$CPU" \
            --security-opt label=disable \
            --entrypoint "$PYPY" \
            -v "$BENCHMARKS_DIR:/bench:ro" \
            -v "$SCRIPT_DIR:/work:ro" \
            "$IMAGE" \
            /work/tick_sweep.py "/bench/$bench/$bench" "$quantum" "$tick" > "$log" 2>&1 < /dev/null; then
        echo "WARNING: run ended with an error, see $log"
        return
    fi
    if grep -q '^WARNING' "$log"; then
        echo "$(grep '^WARNING' "$log") ($log)"
    fi

    # RESULT quantum tick calls instructions total in_run
    awk -v b="$bench" -v r="$run" '/^RESULT/ {print b","$2","$3","r","$4","$5","$6","$7}' "$log" >> "$RAW_CSV"
}

# Prints the median of one column (7 = total s, 8 = time in run() s) for one configuration.
# Arguments: benchmark, quantum, tick, column
median() {
    awk -F, -v b="$1" -v q="$2" -v t="$3" -v c="$4" '$1==b && $2==q && $3==t {print $c}' "$RAW_CSV" \
        | sort -g | awk '{a[NR]=$1} END{if (NR) print (NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2; else print ""}'
}

# Prints the number of run() calls of one configuration
calls() {
    awk -F, -v b="$1" -v q="$2" -v t="$3" '$1==b && $2==q && $3==t {print $5; exit}' "$RAW_CSV"
}

if ! podman image exists "$IMAGE"; then
    echo "ERROR: image $IMAGE not found"
    exit 1
fi
for bench in $BENCHES; do
    if [[ ! -f "$BENCHMARKS_DIR/$bench/$bench" ]]; then
        echo "ERROR: $BENCHMARKS_DIR/$bench/$bench not found"
        exit 1
    fi
done

mkdir -p "$LOGS_DIR"
echo "benchmark,quantum,tick,run,calls,instructions,total_s,in_run_s" > "$RAW_CSV"

for (( run = 1; run <= RUNS; run++ )); do
    for bench in $BENCHES; do
        for config in $CONFIGS; do
            IFS=, read -r quantum tick <<< "$config"
            echo "[$(date +%H:%M:%S)] $bench  quantum $quantum  tick $tick  run $run"
            run_one "$bench" "$quantum" "$tick" "$run"
        done
    done
done

# For each row: time, slowdown vs the whole program at the same tick,
# and the extra cost per interruption = (T - T_whole) / (calls - 1).
# outside_s = time between run() calls (the Python loop and get_htif_done()).
ROWS="
A,10000,1000
A,100000,1000
A,1000000,1000
B,10000,1000
B,100000,10000
B,1000000,100000
"
for bench in $BENCHES; do
    echo
    echo "$bench, median of $RUNS runs"
    printf "%-6s %9s %7s %9s %9s %9s %8s %13s\n" \
        series quantum tick calls total_s outside_s vs_whole "us/interrupt"
    for row in $ROWS; do
        IFS=, read -r series quantum tick <<< "$row"
        t=$(median "$bench" "$quantum" "$tick" 7)
        tr=$(median "$bench" "$quantum" "$tick" 8)
        tw=$(median "$bench" 0 "$tick" 7)
        n=$(calls "$bench" "$quantum" "$tick")
        if [[ -z "$t" || -z "$tw" || -z "$n" ]]; then
            echo "$series  quantum $quantum tick $tick: missing results"
            continue
        fi
        LC_ALL=C awk -v s="$series" -v q="$quantum" -v k="$tick" -v n="$n" -v t="$t" -v tr="$tr" -v tw="$tw" 'BEGIN{
            printf "%-6s %9d %7d %9d %9.3f %9.3f %+7.1f%% %13.2f\n",
                s, q, k, n, t, t - tr, 100 * (t - tw) / tw, (n > 1) ? 1e6 * (t - tw) / (n - 1) : 0 }'
    done
    for tick in 1000 10000 100000; do
        echo "whole program in one call, tick $tick: $(median "$bench" 0 "$tick" 7) s"
    done
done
echo
echo "Raw results in $RAW_CSV"