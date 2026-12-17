#!/usr/bin/env bash
#
# Usage, from any folder:
#   <path to vcml-pydrofoil>/<this folder>/run_embench.sh [<path to vcml-pydrofoil> <path to Pydrofoil-RISCV-benchmarks/baremetal>]
#
# The results folder is created in the folder the script is started from:
#   raw.csv      one line per run: instructions and run time
#   summary.csv  median and MAD of run time and MIPS (made by embench_stats.py)
#   params.txt   quanta, ticks and JIT settings of this campaign
#   logs/        the full output of every run
#
# Tick: Pydrofoil advances the guest timer and polls interrupts every TICK
# instructions. Its default (100) is expensive and distorts VP-vs-ISS
# comparisons

set -euo pipefail

# Folder of this script, where embench_stats.py is
SCRIPT_DIR="$(dirname "$(realpath "$0")")"
DEFAULT_BENCH_DIR="$SCRIPT_DIR/../../Pydrofoil-RISCV-benchmarks/baremetal"
DEFAULT_VP_DIR="$SCRIPT_DIR/.."

if [[ $# -ne 2 ]]; then
    echo "Benchmark and VP paths not set, using the default folder for benchmarks: $DEFAULT_BENCH_DIR"
    echo "and for the VP directory: $DEFAULT_VP_DIR"
fi

VP_DIR="$(realpath "${1:-$DEFAULT_VP_DIR}")"
BAREMETAL_DIR="$(realpath "${2:-$DEFAULT_BENCH_DIR}")"
BENCHMARKS_DIR="$BAREMETAL_DIR/build/embench_iot/64/src"

if [[ ! -d "$BENCHMARKS_DIR" ]]; then
    echo "ERROR: $BENCHMARKS_DIR not found, build Embench first (scripts/run_container embench_iot 64 <gsf>)"
    exit 1
fi

# The VP container mounts the folder of its .cfg file at /configs.
# The .cfg is placed in BAREMETAL_DIR so that the benchmarks are inside that folder.
VP_CFG_FILE="$BAREMETAL_DIR/embench_vp.cfg"

# Image with the standalone ISS, built with pydrofoil/scripts/docker_build.sh
ISS_IMAGE="localhost/pydrofoil:latest"

VP_IMAGE="vcml-pydrofoil:latest"

RUNS=10
QUANTA="10us 100us 1ms"

# Instructions per tick for each quantum: a tenth of the quantum at 1 GHz
declare -A TICK=( [10us]=1000 [100us]=10000 [1ms]=100000 )

# VP CPU clock, 1 instruction per cycle. The VP derives its tick from
# clk_cpu / clk_clint, so clk_clint = CPU_HZ / tick.
CPU_HZ=1000000000

ISS_JIT="threshold=1039,trace_limit=6000"

# A run that takes longer is stopped and reported as an error.
# (matmult-int becomes ~300x slower with a tick of 10,000 or more, see the notes.)
RUN_TIMEOUT=600

CPU="2"
PROFILE="${PROFILE:-0}"

RESULTS_DIR="results/embench_$(date +%Y-%m-%d_%H-%M)"
LOGS_DIR="$RESULTS_DIR/logs"
RAW_CSV="$RESULTS_DIR/raw.csv"
SUMMARY_CSV="$RESULTS_DIR/summary.csv"

# Appends one run to RAW_CSV, unless its numbers could not be found in the log.
# Arguments: simulator, quantum, benchmark, run number, instructions, time in seconds, log file
record_result() {
    local simulator="$1"
    local quantum="$2"
    local bench="$3"
    local run="$4"
    local instructions="$5"
    local time_s="$6"
    local log="$7"

    if [[ -z "$instructions" || -z "$time_s" ]]; then
        echo "WARNING: no results found in $log"
        return
    fi
    echo "$simulator,$quantum,$bench,$run,$instructions,$time_s" >> "$RAW_CSV"
}

# Runs one benchmark once on the ISS, with the tick that belongs to a quantum.
# Arguments: benchmark, run number, quantum, host CPU
run_iss() {
    local bench="$1"
    local run="$2"
    local quantum="$3"
    local host_cpu="$4"
    local tick="${TICK[$quantum]}"
    local log="$LOGS_DIR/pydrofoil_tick${tick}_${bench}_run${run}.log"

    if ! timeout "$RUN_TIMEOUT" podman run --rm \
            --network none \
            --cpuset-cpus "$host_cpu" \
            --security-opt label=disable \
            -v "$BENCHMARKS_DIR:/bench:ro" \
            "$ISS_IMAGE" \
            pydrofoil-riscv --print-stats --no-boot-rom --jit "$ISS_JIT" \
                --instructions-per-tick "$tick" \
                "/bench/$bench/$bench" > "$log" 2>&1 < /dev/null; then
        echo "WARNING: pydrofoil tick $tick $bench run $run ended with an error or timed out, see $log"
        return
    fi

    # The ISS prints e.g. "Instructions: 1532607300" and "Total time (s): 0.628201".
    # awk prints the last word of the matching line.
    local instructions=$(awk '/^Instructions:/ {print $NF}' "$log")
    local time_s=$(awk '/^Total time/ {print $NF}' "$log")
    record_result pydrofoil "$quantum" "$bench" "$run" "$instructions" "$time_s" "$log"
}

# Runs one benchmark once on the VP.
# Arguments: benchmark, run number, quantum, host CPU
run_vp() {
    local bench="$1"
    local run="$2"
    local quantum="$3"
    local host_cpu="$4"
    local clint_hz=$(( CPU_HZ / TICK[$quantum] ))
    local log="$LOGS_DIR/vp_${quantum}_${bench}_run${run}.log"

    # Path of the benchmark inside the container (BAREMETAL_DIR is mounted at /configs)
    local elf="/configs/build/embench_iot/64/src/$bench/$bench"

    if ! VP_HOST_CPUS="$host_cpu" VP_NO_NETWORK=1 timeout "$RUN_TIMEOUT" \
            "$VP_DIR/container_run_simulator.sh" podman "$VP_CFG_FILE" \
            -c "system.ncores=1" \
            -c "system.quantum=$quantum" \
            -c "system.clk_cpu.hz=$CPU_HZ" \
            -c "system.clk_clint.hz=$clint_hz" \
            -c "system.core0.elf=$elf" \
            -c system.core0.profile=$PROFILE \
            -c "system.loader.images=$elf" > "$log" 2>&1 < /dev/null; then
        echo "WARNING: vp $quantum $bench run $run ended with an error or timed out, see $log"
        return
    fi

    # Pydrofoil's ExitNow error loses (or, with the gluecode fix, recovers)
    # the instructions of one quantum: make it visible.
    if grep -q "ExitNow" "$log"; then
        echo "WARNING: ExitNow in vp $quantum $bench run $run, see $log"
    fi

    # The VP prints e.g. "instructions   : 1532607300" and "runtime        : 0.6282s".
    # awk prints the last word of the matching line, tail keeps the last match.
    local instructions=$(awk '/instructions *:/ {print $NF}' "$log" | tail -n 1)
    local runtime=$(awk '/runtime *:/ {print $NF}' "$log" | tail -n 1)
    local time_s="${runtime%s}"   # removes the trailing "s"
    record_result vp "$quantum" "$bench" "$run" "$instructions" "$time_s" "$log"
}

run_all() {
    local host_cpu="$1"
    local run bench quantum

    for (( run = 1; run <= RUNS; run++ )); do
        for bench in $BENCHMARKS; do
            for quantum in $QUANTA; do
                if [[ ! $PROFILE ]]; then # run pydrofoil only when we are not profiling the vp
                    echo "[$(date +%H:%M:%S)] pydrofoil tick ${TICK[$quantum]}  $bench run $run"
                    run_iss "$bench" "$run" "$quantum" "$host_cpu"
                fi
                echo "[$(date +%H:%M:%S)] vp $quantum  $bench run $run"
                run_vp "$bench" "$run" "$quantum" "$host_cpu"
            done
        done
    done
}

# Every quantum needs a tick, and the VP needs clk_cpu to be a multiple of clk_clint
for quantum in $QUANTA; do
    if [[ -z "${TICK[$quantum]:-}" ]]; then
        echo "ERROR: no tick set for quantum $quantum in TICK"
        exit 1
    fi
    if (( CPU_HZ % TICK[$quantum] != 0 )); then
        echo "ERROR: tick ${TICK[$quantum]} does not divide CPU_HZ $CPU_HZ"
        exit 1
    fi
done

for image in "$ISS_IMAGE" "$VP_IMAGE"; do
    if ! podman image exists "$image"; then
        echo "ERROR: image $image not found, build it first"
        exit 1
    fi
done

# The benchmarks that were built (a failed build leaves a folder without binary)
BENCHMARKS=""
for bench_dir in "$BENCHMARKS_DIR"/*; do
    bench=$(basename "$bench_dir")
    if [[ -f "$bench_dir/$bench" ]]; then
        BENCHMARKS="$BENCHMARKS $bench"
    else
        echo "WARNING: $bench was not built, it is skipped"
    fi
done

# VP configuration. The benchmark and quantum given to gen_config.sh do not
# matter: both are overridden for every run.
"$BAREMETAL_DIR/vp_config/gen_config.sh" embench_iot crc32 64
cp "$BAREMETAL_DIR/vp_config/crc32_64.cfg" "$VP_CFG_FILE"

mkdir -p "$LOGS_DIR"
echo "simulator,quantum,benchmark,run,instructions,time_s" > "$RAW_CSV"

{
    echo "runs: $RUNS"
    echo "host cpu: $CPU"
    echo "cpu clock: $CPU_HZ Hz"
    echo "VP profile: $PROFILE"
    for quantum in $QUANTA; do
        echo "quantum $quantum: tick ${TICK[$quantum]} instructions (VP clk_clint $(( CPU_HZ / TICK[$quantum] )) Hz, ISS --instructions-per-tick ${TICK[$quantum]})"
    done
    echo "ISS JIT: $ISS_JIT"
    echo "ISS rows: quantum = the VP quantum whose tick the ISS used"
} > "$RESULTS_DIR/params.txt"

run_all "$CPU"

python3 "$SCRIPT_DIR/embench_stats.py" "$RAW_CSV" "$SUMMARY_CSV"
echo "All done. Results in $SUMMARY_CSV"