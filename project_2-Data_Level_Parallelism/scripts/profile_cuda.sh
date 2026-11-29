#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
benchmark="${1:-$project_dir/build-cuda/ray_tracing/rt_benchmark}"
results_dir="${2:-$project_dir/results/cuda_profile}"
profiler="${3:-all}"
width=1024
height=1024
runs=3
warmups=2

if [[ ! -x "$benchmark" ]]; then
    printf 'Benchmark executable not found or not executable: %s\n' "$benchmark" >&2
    exit 2
fi
if [[ "$profiler" != "all" && "$profiler" != "systems" && "$profiler" != "compute" ]]; then
    printf 'Profiler must be all, systems, or compute.\n' >&2
    exit 2
fi
mkdir -p "$results_dir"

profiled=0
if [[ "$profiler" == "all" || "$profiler" == "systems" ]]; then
    if command -v nsys >/dev/null 2>&1 && nsys --version >/dev/null 2>&1; then
        nsys profile --trace=cuda,osrt --force-overwrite=true \
            --output "$results_dir/cuda_nsys" \
            "$benchmark" --model cuda --width "$width" --height "$height" \
            --warmup "$warmups" --runs "$runs" \
            --output "$results_dir/nsys_benchmark.csv"
        profiled=1
    elif [[ "$profiler" == "systems" ]]; then
        printf 'Nsight Systems is missing or incompatible with the installed CUDA toolkit.\n' >&2
        exit 2
    else
        printf 'Skipping Nsight Systems: unavailable or incompatible with this CUDA toolkit.\n' >&2
    fi
fi

if [[ "$profiler" == "all" || "$profiler" == "compute" ]]; then
    if command -v ncu >/dev/null 2>&1 && ncu --version >/dev/null 2>&1; then
        ncu --set basic \
            --section LaunchStats --section Occupancy \
            --section MemoryWorkloadAnalysis \
            --launch-skip "$warmups" --launch-count 1 \
            --force-overwrite --export "$results_dir/cuda_ncu" \
            "$benchmark" --model cuda --width "$width" --height "$height" \
            --warmup "$warmups" --runs "$runs" \
            --output "$results_dir/ncu_benchmark.csv"
        profiled=1
    elif [[ "$profiler" == "compute" ]]; then
        printf 'Nsight Compute is not installed or is incompatible with the CUDA toolkit.\n' >&2
        exit 2
    else
        printf 'Skipping Nsight Compute: unavailable or incompatible with this CUDA toolkit.\n' >&2
    fi
fi

if [[ "$profiled" -eq 0 ]]; then
    printf 'No usable Nsight profiler was found; no profiling data was fabricated.\n' >&2
    exit 2
fi