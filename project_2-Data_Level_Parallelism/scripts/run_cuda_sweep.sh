#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
benchmark="${1:-$project_dir/build-cuda/ray_tracing/rt_benchmark}"
results_dir="${2:-$project_dir/results/cuda_sweep}"
runs="${3:-200}"
warmups="${4:-10}"

if [[ ! -x "$benchmark" ]]; then
    printf 'Benchmark executable not found or not executable: %s\n' "$benchmark" >&2
    exit 2
fi
if [[ ! "$runs" =~ ^[1-9][0-9]*$ || ! "$warmups" =~ ^[0-9]+$ ]]; then
    printf 'Usage: %s [benchmark] [results-dir] [runs>0] [warmups>=0]\n' "$0" >&2
    exit 2
fi

mkdir -p "$results_dir"
{
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader
    nvcc --version
} > "$results_dir/hardware.txt"

for resolution in 256 512 1024 2048; do
    run_dir="$results_dir/${resolution}x${resolution}"
    mkdir -p "$run_dir"
    printf 'Running %s x %s (%s rays), warmups=%s, repetitions=%s\n' \
        "$resolution" "$resolution" "$((resolution * resolution))" "$warmups" "$runs"
    "$benchmark" --model all \
        --width "$resolution" --height "$resolution" \
        --warmup "$warmups" --runs "$runs" \
        --output "$run_dir/benchmark.csv"
done