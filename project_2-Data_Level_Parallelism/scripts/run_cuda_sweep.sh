#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
benchmark="${1:-$project_dir/build-cuda/ray_tracing/rt_benchmark}"
results_dir="${2:-$project_dir/results/cuda_sweep}"
runs="${3:-200}"
warmups="${4:-10}"
model="${DLP_SWEEP_MODEL:-all}"
resolutions="${DLP_SWEEP_RESOLUTIONS:-256 512 1024 2048}"
include_fpga="${DLP_SWEEP_INCLUDE_FPGA:-0}"
read -r -a resolution_list <<< "$resolutions"

if [[ ! -x "$benchmark" ]]; then
    printf 'Benchmark executable not found or not executable: %s\n' "$benchmark" >&2
    exit 2
fi
if [[ ! "$runs" =~ ^[1-9][0-9]*$ || ! "$warmups" =~ ^[0-9]+$ ]]; then
    printf 'Usage: %s [benchmark] [results-dir] [runs>0] [warmups>=0]\n' "$0" >&2
    exit 2
fi
if [[ ! "$model" =~ ^(all|sequential|simd|cuda|fpga)$ || "${#resolution_list[@]}" -eq 0 ]]; then
    printf 'DLP_SWEEP_MODEL must be all, sequential, simd, cuda, or fpga; DLP_SWEEP_RESOLUTIONS must not be empty\n' >&2
    exit 2
fi
if [[ ! "$include_fpga" =~ ^(0|1)$ || ( "$include_fpga" == "1" && "$model" != "all" ) ]]; then
    printf 'DLP_SWEEP_INCLUDE_FPGA must be 0 or 1, and requires DLP_SWEEP_MODEL=all\n' >&2
    exit 2
fi
for resolution in "${resolution_list[@]}"; do
    if [[ ! "$resolution" =~ ^[1-9][0-9]*$ ]] || (( resolution > 46340 )); then
        printf 'Invalid square resolution: %s (expected integer 1..46340)\n' "$resolution" >&2
        exit 2
    fi
done

mkdir -p "$results_dir"
{
    printf 'benchmark_model=%s\ninclude_fpga=%s\nresolutions=%s\nruns=%s\nwarmups=%s\n' \
        "$model" "$include_fpga" "${resolution_list[*]}" "$runs" "$warmups"
    if command -v nvidia-smi >/dev/null 2>&1; then
        nvidia-smi --query-gpu=name,driver_version --format=csv,noheader
    fi
    if command -v nvcc >/dev/null 2>&1; then
        nvcc --version
    fi
} > "$results_dir/hardware.txt"

for resolution in "${resolution_list[@]}"; do
    run_dir="$results_dir/${resolution}x${resolution}"
    mkdir -p "$run_dir"
    printf 'Running %s x %s (%s rays), warmups=%s, repetitions=%s\n' \
        "$resolution" "$resolution" "$((resolution * resolution))" "$warmups" "$runs"
    model_args=(--model "$model")
    if [[ "$include_fpga" == "1" ]]; then
        model_args+=(--include-fpga)
    fi
    "$benchmark" "${model_args[@]}" \
        --width "$resolution" --height "$resolution" \
        --warmup "$warmups" --runs "$runs" \
        --output "$run_dir/benchmark.csv"
done