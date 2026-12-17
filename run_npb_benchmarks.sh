#!/usr/bin/env bash
#
# Runs the NPB benchmarks on the VP for every combination of:
#   cores (= OpenMP threads): 2, 4, 8
#   mode:                     sequential (async=false), then parallel (async=true)
#   quantum:                  10us, 100us, 1ms
#
# The 2-core and 4-core simulations run at the same time, each one pinned to
# its own host CPUs so that they do not disturb each other. The 8-core
# simulations run afterwards, alone.
#
# Usage (from the vcml-pydrofoil folder):  sudo ./run_npb_benchmarks.sh

set -euo pipefail

IMAGES_DIR="../Pydrofoil-RISCV-benchmarks/sw/images/buildroot"
CFG_FILE="$IMAGES_DIR/pydrofoil.cfg"

RESULTS_DIR="results"
LOGS_DIR="$RESULTS_DIR/logs"
RESULTS_CSV="$RESULTS_DIR/results.csv"

BENCHMARKS="bt cg ep ft is lu mg sp"
BENCH_CLASS="A"
QUANTA="10us 100us 1ms"

# Host CPUs for each configuration (see the CPU numbering with: lscpu -e).
# The 2-core and 4-core lists must not overlap, because they run at the same time.
CPUS_FOR_2_CORES="8-15"
CPUS_FOR_4_CORES="16-27"
CPUS_FOR_8_CORES="8-27"

# Runs one simulation and appends its results to the CSV file.
# Arguments: benchmark, number of cores, mode (sequential|parallel), quantum, host CPUs
run_simulation() {
    local bench="$1"
    local cores="$2"
    local mode="$3"
    local quantum="$4"
    local host_cpus="$5"

    local name="${bench}.${BENCH_CLASS}_${cores}cores_${mode}_${quantum}"
    local log="$LOGS_DIR/$name.log"
    local job_file="$LOGS_DIR/$name.job"

    # Each core configuration has its own copy of the disk, because the
    # 2-core and 4-core simulations run at the same time.
    local disk="rootfs-${cores}cores.ext4"

    echo "[$(date +%H:%M:%S)] start $name"

    # 1. Fresh disk containing the job for this run
    cp "$IMAGES_DIR/rootfs.ext4.origin" "$IMAGES_DIR/$disk"
    printf 'NPB_BENCH=%s.%s\nOMP_NUM_THREADS=%s\n' "$bench" "$BENCH_CLASS" "$cores" > "$job_file"
    debugfs -w -R "write $job_file /etc/npb_job" "$IMAGES_DIR/$disk"

    # 2. VP parameters that override the values in the .cfg file
    local async="false"
    if [[ "$mode" == "parallel" ]]; then
        async="true"
    fi

    local vp_args=(-c "system.ncores=$cores" -c "system.quantum=$quantum")
    # The container mounts the .cfg folder at /configs
    vp_args+=(-c "system.virtio_blk.image=/configs/$disk")
    for (( i = 0; i < cores; i++ )); do
        vp_args+=(-c "system.core$i.async=$async")
    done

    # 3. Run the simulation. stdin comes from /dev/null so that the container
    #    does not try to use the terminal (this runs in the background).
    if ! VP_HOST_CPUS="$host_cpus" ./container_run_simulator.sh podman "$CFG_FILE" "${vp_args[@]}" > "$log" 2>&1 < /dev/null; then
        echo "WARNING: $name ended with an error, see $log"
    fi

    # 4. Statistics
    echo "$bench,$cores,$cores,$mode,$quantum,$(python3 npb_stats.py "$log")" >> "$RESULTS_CSV"
    echo "[$(date +%H:%M:%S)] done  $name"
}

# Runs all benchmarks for one core configuration:
# for each benchmark, first sequential and then parallel, each with every quantum.
# Arguments: number of cores, host CPUs
run_all_for_cores() {
    local cores="$1"
    local host_cpus="$2"
    local bench mode quantum

    for bench in $BENCHMARKS; do
        for mode in sequential parallel; do
            for quantum in $QUANTA; do
                run_simulation "$bench" "$cores" "$mode" "$quantum" "$host_cpus"
            done
        done
    done
}

mkdir -p "$LOGS_DIR"
if [[ ! -f "$RESULTS_CSV" ]]; then
    echo "benchmark,cores,threads,mode,quantum,runs,successful,mean_s,median_s,mad_s,peak_rss_kb" > "$RESULTS_CSV"
fi

# 2 and 4 cores at the same time, on different host CPUs
run_all_for_cores 2 "$CPUS_FOR_2_CORES" &
run_all_for_cores 4 "$CPUS_FOR_4_CORES" &
wait

# 8 cores alone
run_all_for_cores 8 "$CPUS_FOR_8_CORES"

echo "All done. Results in $RESULTS_CSV"