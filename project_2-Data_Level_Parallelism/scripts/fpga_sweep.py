#!/usr/bin/env python3
"""Run and summarize reproducible multi-resolution CPU/GPU/FPGA benchmarks."""

import argparse
import csv
import datetime as dt
import html
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import time


SCRIPT_DIR = Path(__file__).resolve().parent
PROJECT_DIR = SCRIPT_DIR.parent
DEFAULT_RESOLUTIONS = SCRIPT_DIR / "fpga_sweep_resolutions.txt"
DEFAULT_MODELS = ("sequential", "simd", "cuda", "fpga")
MAX_DIMENSION = 46340
MAX_RAYS = 2147483647


def parse_resolutions(value=None, resolution_file=DEFAULT_RESOLUTIONS):
    if value is None:
        entries = [
            line.split("#", 1)[0].strip()
            for line in Path(resolution_file).read_text(encoding="utf-8").splitlines()
        ]
        entries = [entry for entry in entries if entry]
    else:
        entries = [entry.strip() for entry in value.split()]

    if not entries:
        raise ValueError("the resolution list must not be empty")

    resolutions = []
    seen = set()
    for entry in entries:
        match = re.fullmatch(r"([1-9][0-9]*)x([1-9][0-9]*)", entry)
        if not match:
            raise ValueError(f"invalid resolution {entry!r}; expected WIDTHxHEIGHT")
        width, height = (int(value) for value in match.groups())
        rays = width * height
        if width > MAX_DIMENSION or height > MAX_DIMENSION or rays > MAX_RAYS:
            raise ValueError(f"resolution {entry} exceeds benchmark integer limits")
        if (width, height) in seen:
            raise ValueError(f"duplicate resolution: {entry}")
        seen.add((width, height))
        resolutions.append((width, height))
    return resolutions


def parse_finite(row, column, path, *, positive=False, nonnegative=False):
    try:
        value = float(row[column])
    except (KeyError, TypeError, ValueError) as error:
        raise ValueError(f"invalid {column} in {path}") from error
    if not math.isfinite(value):
        raise ValueError(f"non-finite {column} in {path}")
    if positive and value <= 0:
        raise ValueError(f"{column} must be positive in {path}")
    if nonnegative and value < 0:
        raise ValueError(f"{column} must be nonnegative in {path}")
    return value


def parse_integer(row, column, path, *, minimum=0):
    try:
        text = row[column]
        value = int(text)
    except (KeyError, TypeError, ValueError) as error:
        raise ValueError(f"invalid {column} in {path}") from error
    if str(value) != str(text).strip() or value < minimum:
        raise ValueError(f"invalid {column} in {path}")
    return value


def read_samples(path, expected_model, width, height, warmups, repetitions):
    required = {
        "model", "rays", "width", "height", "warmups", "repetitions",
        "run", "wall_time_s",
    }
    with Path(path).open(newline="", encoding="utf-8") as source:
        reader = csv.DictReader(source)
        if reader.fieldnames is None or not required.issubset(reader.fieldnames):
            raise ValueError(f"incomplete benchmark CSV header: {path}")
        rows = list(reader)

    if len(rows) != repetitions:
        raise ValueError(
            f"expected {repetitions} measured rows, found {len(rows)}: {path}"
        )

    samples = []
    jtag_ms = []
    cycles = []
    expected_rays = width * height
    for index, row in enumerate(rows, start=1):
        if row.get("model") != expected_model:
            raise ValueError(f"incompatible model in {path}")
        if parse_integer(row, "rays", path, minimum=1) != expected_rays:
            raise ValueError(f"ray count does not match resolution in {path}")
        if parse_integer(row, "width", path, minimum=1) != width:
            raise ValueError(f"width does not match resolution in {path}")
        if parse_integer(row, "height", path, minimum=1) != height:
            raise ValueError(f"height does not match resolution in {path}")
        if parse_integer(row, "warmups", path) != warmups:
            raise ValueError(f"warmup count differs between models in {path}")
        if parse_integer(row, "repetitions", path, minimum=1) != repetitions:
            raise ValueError(f"repetition count differs between models in {path}")
        if parse_integer(row, "run", path, minimum=1) != index:
            raise ValueError(f"missing, repeated, or unordered run number in {path}")
        samples.append(parse_finite(row, "wall_time_s", path, positive=True))

        if expected_model == "fpga":
            jtag_ms.append(parse_finite(
                row, "fpga_jtag_latency_ms", path, positive=True
            ))
            cycles.append(parse_integer(
                row, "fpga_hardware_cycles", path, minimum=1
            ))

    return {
        "samples": samples,
        "mean_s": statistics.mean(samples),
        "stddev_s": statistics.stdev(samples) if len(samples) > 1 else 0.0,
        "min_s": min(samples),
        "max_s": max(samples),
        "jtag_ms": jtag_ms,
        "cycles": cycles,
    }


def read_resolution(directory, width, height, warmups, repetitions):
    models = {}
    for model in DEFAULT_MODELS:
        path = directory / f"{model}_benchmark.csv"
        if path.exists():
            models[model] = read_samples(
                path, model, width, height, warmups, repetitions
            )
    single_model_path = directory / "benchmark.csv"
    if not models and single_model_path.is_file():
        with single_model_path.open(newline="", encoding="utf-8") as source:
            row = next(csv.DictReader(source), None)
        if row is not None and row.get("model") in DEFAULT_MODELS:
            model = row["model"]
            models[model] = read_samples(
                single_model_path, model, width, height, warmups, repetitions
            )
    if not models:
        raise ValueError(f"no model benchmark CSVs found in {directory}")
    if "sequential" not in models and len(models) > 1:
        raise ValueError(f"comparison requires sequential baseline in {directory}")
    return models


def validate_summary(directory, models):
    summary_path = directory / "summary_benchmark.csv"
    if len(models) < 2:
        return
    if not summary_path.is_file():
        raise ValueError(f"missing comparison summary: {summary_path}")
    with summary_path.open(newline="", encoding="utf-8") as source:
        reader = csv.DictReader(source)
        required = {
            "model", "mean_s", "stddev_s", "min_s", "max_s",
            "speedup_vs_sequential", "efficiency_vs_sequential",
            "parallelism_units", "parallelism_unit",
        }
        if reader.fieldnames is None or not required.issubset(reader.fieldnames):
            raise ValueError(f"incomplete comparison summary: {summary_path}")
        rows = list(reader)
    if len(rows) != len(models) or {row["model"] for row in rows} != set(models):
        raise ValueError(f"model set differs from raw CSVs: {summary_path}")
    for row in rows:
        model = row["model"]
        for column in ("mean_s", "stddev_s", "min_s", "max_s"):
            value = parse_finite(
                row, column, summary_path, nonnegative=(column == "stddev_s"),
                positive=(column != "stddev_s"),
            )
            measured = models[model][column]
            if not math.isclose(value, measured, rel_tol=1e-8, abs_tol=1e-12):
                raise ValueError(f"{column} differs from raw samples in {summary_path}")
        units = parse_integer(row, "parallelism_units", summary_path, minimum=1)
        unit = row["parallelism_unit"].strip()
        if not unit:
            raise ValueError(f"parallelism_unit is empty in {summary_path}")
        baseline_mean = models["sequential"]["mean_s"]
        expected_speedup = baseline_mean / models[model]["mean_s"]
        speedup = parse_finite(row, "speedup_vs_sequential", summary_path,
                                positive=True)
        efficiency = parse_finite(row, "efficiency_vs_sequential", summary_path,
                                  positive=True)
        if not math.isclose(speedup, expected_speedup, rel_tol=1e-8, abs_tol=1e-12):
            raise ValueError(f"speedup differs from raw samples in {summary_path}")
        expected_efficiency = expected_speedup / units
        if not math.isclose(efficiency, expected_efficiency,
                            rel_tol=1e-8, abs_tol=1e-12):
            raise ValueError(f"efficiency differs from speedup and units in {summary_path}")
        models[model].update({
            "parallelism_units": units,
            "parallelism_unit": unit,
            "efficiency_vs_sequential": efficiency,
        })


def compute_sweep(results_dir, resolutions, warmups, repetitions,
                  fpga_config=None):
    data = []
    expected_models = None
    hardware_by_model = {}
    for width, height in resolutions:
        directory = results_dir / f"{width}x{height}"
        if not directory.is_dir():
            raise ValueError(f"missing resolution directory: {directory}")
        models = read_resolution(directory, width, height, warmups, repetitions)
        validate_summary(directory, models)
        if expected_models is None:
            expected_models = set(models)
        elif set(models) != expected_models:
            raise ValueError(
                f"model set differs at {width}x{height}: "
                f"expected {sorted(expected_models)}, found {sorted(models)}"
            )
        for model in models:
            model_path = directory / f"{model}_benchmark.csv"
            if not model_path.exists():
                model_path = directory / "benchmark.csv"
            metadata = _read_model_metadata(model_path)
            for key in ("hardware", "model_config", "compiler", "compiler_version",
                        "build_type", "build_flags", "cuda_arch",
                        "parallelism_units", "parallelism_unit",
                        "fpga_lanes", "fpga_sof_id", "fpga_device",
                        "fpga_clock_mhz", "fpga_sof_verified_by_operator",
                        "fpga_sof_verification_status"):
                value = metadata.get(key)
                previous = hardware_by_model.setdefault((model, key), value)
                if value != previous:
                    raise ValueError(
                        f"{key} changed for {model} across resolutions"
                    )
            if model == "fpga" and fpga_config is not None:
                expected_config = {
                    "fpga_lanes": fpga_config["lanes"],
                    "fpga_sof_id": fpga_config["sof_id"] or "",
                    "fpga_device": fpga_config["device"],
                    "fpga_clock_mhz": fpga_config["clock_mhz"],
                    "fpga_sof_verified_by_operator": str(
                        fpga_config["sof_verified_by_operator"]
                    ).lower(),
                    "fpga_sof_verification_status": fpga_config[
                        "sof_verification_status"
                    ],
                }
                for key, expected_value in expected_config.items():
                    if metadata.get(key) != str(expected_value):
                        raise ValueError(f"{key} differs from campaign configuration")
                if metadata.get("parallelism_units") not in (None, str(fpga_config["lanes"])):
                    raise ValueError("benchmark FPGA lanes differ from campaign")
                models[model].update(expected_config)
            _validate_model_summary(directory, model, models[model], width, height,
                                    warmups, repetitions)
        data.append({"width": width, "height": height,
                     "rays": width * height, "models": models})
    return data


def _validate_model_summary(directory, model, measured, width, height,
                            warmups, repetitions):
    path = directory / f"{model}_summary.csv"
    if not path.is_file():
        raise ValueError(f"missing model summary: {path}")
    with path.open(newline="", encoding="utf-8") as source:
        reader = csv.DictReader(source)
        required = {
            "model", "rays", "width", "height", "repetitions", "warmups",
            "mean_s", "stddev_s", "min_s", "max_s",
        }
        if reader.fieldnames is None or not required.issubset(reader.fieldnames):
            raise ValueError(f"incomplete model summary: {path}")
        row = next(reader, None)
        extra_row = next(reader, None)
    if row is None or row["model"] != model or extra_row is not None:
        raise ValueError(f"missing or incompatible model summary row: {path}")
    expected = {
        "rays": width * height, "width": width, "height": height,
        "repetitions": repetitions, "warmups": warmups,
    }
    for column, value in expected.items():
        minimum = 0 if column == "warmups" else 1
        if parse_integer(row, column, path, minimum=minimum) != value:
            raise ValueError(f"{column} differs from raw samples in {path}")
    for column, key in (("mean_s", "mean_s"), ("stddev_s", "stddev_s"),
                        ("min_s", "min_s"), ("max_s", "max_s")):
        value = parse_finite(row, column, path, nonnegative=(column == "stddev_s"),
                             positive=(column != "stddev_s"))
        if not math.isclose(value, measured[key], rel_tol=1e-8, abs_tol=1e-12):
            raise ValueError(f"{column} differs from raw samples in {path}")
    if model == "fpga":
        jtag_mean = parse_finite(
            row, "fpga_jtag_latency_mean_ms", path, positive=True
        )
        cycles_mean = parse_finite(
            row, "fpga_hardware_cycles_mean", path, positive=True
        )
        if not math.isclose(jtag_mean, statistics.mean(measured["jtag_ms"]),
                            rel_tol=1e-8, abs_tol=1e-9):
            raise ValueError(f"JTAG latency differs from raw samples in {path}")
        if not math.isclose(cycles_mean, statistics.mean(measured["cycles"]),
                            rel_tol=1e-8, abs_tol=1e-9):
            raise ValueError(f"hardware cycles differ from raw samples in {path}")


def _read_model_metadata(path):
    with Path(path).open(newline="", encoding="utf-8") as source:
        reader = csv.DictReader(source)
        row = next(reader, None)
    if row is None:
        raise ValueError(f"benchmark CSV has no samples: {path}")
    return row


def write_summaries(results_dir, data, warmups, repetitions):
    summary_path = results_dir / "sweep_summary.csv"
    summary_fields = [
        "width", "height", "rays", "model", "warmups", "repetitions",
        "mean_s", "stddev_s", "min_s", "max_s", "speedup_vs_sequential",
        "speedup_stddev", "parallelism_units", "parallelism_unit",
        "efficiency_vs_sequential", "throughput_rays_s",
        "throughput_stddev_rays_s",
        "fpga_jtag_latency_mean_ms", "fpga_jtag_latency_stddev_ms",
        "fpga_hardware_cycles_mean", "fpga_hardware_cycles_stddev",
        "fpga_lanes", "fpga_sof_id", "fpga_device", "fpga_clock_mhz",
        "fpga_sof_verified_by_operator",
        "fpga_sof_verification_status",
    ]
    with summary_path.open("w", newline="", encoding="utf-8") as output:
        writer = csv.DictWriter(output, fieldnames=summary_fields)
        writer.writeheader()
        for resolution in data:
            models = resolution["models"]
            baseline = models.get("sequential")
            for model, result in models.items():
                speedup = ""
                speedup_stddev = ""
                if baseline is not None:
                    speedup = baseline["mean_s"] / result["mean_s"]
                    if model == "sequential":
                        speedup_stddev = 0.0
                    else:
                        relative_variance = (
                            (baseline["stddev_s"] / baseline["mean_s"]) ** 2
                            + (result["stddev_s"] / result["mean_s"]) ** 2
                        )
                        speedup_stddev = speedup * math.sqrt(relative_variance)
                throughput = resolution["rays"] / result["mean_s"]
                throughput_stddev = (
                    throughput * result["stddev_s"] / result["mean_s"]
                )
                jtag_mean = ""
                jtag_stddev = ""
                cycles_mean = ""
                cycles_stddev = ""
                if model == "fpga":
                    jtag_mean = statistics.mean(result["jtag_ms"])
                    jtag_stddev = (
                        statistics.stdev(result["jtag_ms"])
                        if repetitions > 1 else 0.0
                    )
                    cycles_mean = statistics.mean(result["cycles"])
                    cycles_stddev = (
                        statistics.stdev(result["cycles"])
                        if repetitions > 1 else 0.0
                    )
                writer.writerow({
                    "width": resolution["width"], "height": resolution["height"],
                    "rays": resolution["rays"], "model": model,
                    "warmups": warmups, "repetitions": repetitions,
                    "mean_s": result["mean_s"], "stddev_s": result["stddev_s"],
                    "min_s": result["min_s"], "max_s": result["max_s"],
                    "speedup_vs_sequential": speedup,
                    "speedup_stddev": speedup_stddev,
                    "parallelism_units": result.get("parallelism_units", ""),
                    "parallelism_unit": result.get("parallelism_unit", ""),
                    "efficiency_vs_sequential": result.get(
                        "efficiency_vs_sequential", ""
                    ),
                    "throughput_rays_s": throughput,
                    "throughput_stddev_rays_s": throughput_stddev,
                    "fpga_jtag_latency_mean_ms": jtag_mean,
                    "fpga_jtag_latency_stddev_ms": jtag_stddev,
                    "fpga_hardware_cycles_mean": cycles_mean,
                    "fpga_hardware_cycles_stddev": cycles_stddev,
                    "fpga_lanes": result.get("fpga_lanes", ""),
                    "fpga_sof_id": result.get("fpga_sof_id", ""),
                    "fpga_device": result.get("fpga_device", ""),
                    "fpga_clock_mhz": result.get("fpga_clock_mhz", ""),
                    "fpga_sof_verified_by_operator": result.get(
                        "fpga_sof_verified_by_operator", ""
                    ),
                    "fpga_sof_verification_status": result.get(
                        "fpga_sof_verification_status", ""
                    ),
                })

    with (results_dir / "ray_counts.csv").open(
            "w", newline="", encoding="utf-8") as output:
        writer = csv.writer(output)
        writer.writerow(("width", "height", "rays"))
        for resolution in data:
            writer.writerow((resolution["width"], resolution["height"],
                             resolution["rays"]))
    return summary_path


def write_plot(path, title, y_label, data, value_key, models):
    width, height = 1000, 620
    left, top, plot_width, plot_height = 100, 110, 820, 390
    all_x = [resolution["rays"] for resolution in data]
    x_min, x_max = min(all_x), max(all_x)
    x_log_min, x_log_max = math.log10(x_min), math.log10(x_max)
    if x_log_min == x_log_max:
        x_log_max = x_log_min + 1

    series = {}
    maximum = 0.0
    for model in models:
        points = []
        for resolution in data:
            result = resolution["models"].get(model)
            if result is None:
                continue
            if value_key == "mean_s":
                value = result["mean_s"] * 1000.0
                error = result["stddev_s"] * 1000.0
            elif value_key == "speedup":
                baseline = resolution["models"].get("sequential")
                if baseline is None:
                    continue
                value = baseline["mean_s"] / result["mean_s"]
                error = 0.0 if model == "sequential" else value * math.sqrt(
                    (baseline["stddev_s"] / baseline["mean_s"]) ** 2
                    + (result["stddev_s"] / result["mean_s"]) ** 2
                )
            elif value_key == "throughput":
                value = resolution["rays"] / result["mean_s"]
                error = value * result["stddev_s"] / result["mean_s"]
            elif value_key == "jtag":
                if not result["jtag_ms"]:
                    continue
                value = statistics.mean(result["jtag_ms"])
                error = (statistics.stdev(result["jtag_ms"])
                         if len(result["jtag_ms"]) > 1 else 0.0)
            elif value_key == "cycles":
                if not result["cycles"]:
                    continue
                value = statistics.mean(result["cycles"])
                error = (statistics.stdev(result["cycles"])
                         if len(result["cycles"]) > 1 else 0.0)
            else:
                raise ValueError(f"unsupported plot metric: {value_key}")
            points.append((resolution["rays"], value, error,
                           f'{resolution["width"]}x{resolution["height"]}'))
            maximum = max(maximum, value + error)
        if points:
            series[model] = points
    if not series:
        return False
    y_max = maximum * 1.12 if maximum > 0 else 1.0
    colors = ("#4C72B0", "#DD8452", "#55A868", "#C44E52")

    def x_pos(rays):
        return left + ((math.log10(rays) - x_log_min) /
                       (x_log_max - x_log_min)) * plot_width

    def y_pos(value):
        return top + plot_height - (value / y_max) * plot_height

    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as svg:
        svg.write(
            f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" '
            f'height="{height}" viewBox="0 0 {width} {height}">\n'
            '<rect width="100%" height="100%" fill="white"/>\n'
            f'<text x="500" y="38" text-anchor="middle" font-family="sans-serif" '
            f'font-size="22" font-weight="bold">{html.escape(title)}</text>\n'
            f'<text x="510" y="585" text-anchor="middle" '
            f'font-family="sans-serif" font-size="15">Rayos N = W × H (escala logarítmica)</text>\n'
            f'<text x="25" y="310" text-anchor="middle" font-family="sans-serif" '
            f'font-size="15" transform="rotate(-90 25 310)">{html.escape(y_label)}</text>\n'
        )
        for tick in range(6):
            value = y_max * tick / 5
            y = y_pos(value)
            svg.write(
                f'<line x1="{left}" y1="{y:.2f}" x2="{left + plot_width}" '
                f'y2="{y:.2f}" stroke="#ddd"/>\n'
                f'<text x="{left - 10}" y="{y + 4:.2f}" text-anchor="end" '
                f'font-family="sans-serif" font-size="12">{value:.3g}</text>\n'
            )
        x_ticks = sorted(set(all_x))
        for rays in x_ticks:
            x = x_pos(rays)
            svg.write(
                f'<line x1="{x:.2f}" y1="{top}" x2="{x:.2f}" '
                f'y2="{top + plot_height}" stroke="#eee"/>\n'
                f'<text x="{x:.2f}" y="{top + plot_height + 22}" '
                f'text-anchor="middle" font-family="sans-serif" font-size="12">{rays}</text>\n'
            )
        for index, (model, points) in enumerate(series.items()):
            color = colors[index % len(colors)]
            coordinates = " ".join(
                f"{x_pos(rays):.2f},{y_pos(value):.2f}"
                for rays, value, _, _ in points
            )
            svg.write(
                f'<polyline fill="none" stroke="{color}" stroke-width="2" '
                f'points="{coordinates}"/>\n'
            )
            for rays, value, error, label in points:
                x, y = x_pos(rays), y_pos(value)
                y_low = y_pos(max(0.0, value - error))
                y_high = y_pos(value + error)
                svg.write(
                    f'<g><title>{html.escape(model)} {html.escape(label)}: '
                    f'{value:.6g} ± {error:.6g}</title>\n'
                    f'<line x1="{x:.2f}" y1="{y_low:.2f}" x2="{x:.2f}" '
                    f'y2="{y_high:.2f}" stroke="{color}" stroke-width="1.5"/>\n'
                    f'<line x1="{x - 4:.2f}" y1="{y_low:.2f}" '
                    f'x2="{x + 4:.2f}" y2="{y_low:.2f}" stroke="{color}"/>\n'
                    f'<line x1="{x - 4:.2f}" y1="{y_high:.2f}" '
                    f'x2="{x + 4:.2f}" y2="{y_high:.2f}" stroke="{color}"/>\n'
                    f'<circle cx="{x:.2f}" cy="{y:.2f}" r="4" fill="{color}"/></g>\n'
                )
        legend_y = 82
        legend_step = 900 / max(1, len(series))
        for index, model in enumerate(series):
            x = 70 + index * legend_step
            color = colors[index % len(colors)]
            svg.write(
                f'<line x1="{x:.2f}" y1="{legend_y}" x2="{x + 24:.2f}" '
                f'y2="{legend_y}" stroke="{color}" stroke-width="2"/>\n'
                f'<text x="{x + 30:.2f}" y="{legend_y + 5}" '
                f'font-family="sans-serif" font-size="13">{html.escape(model)}</text>\n'
            )
        svg.write("</svg>\n")
    return True


def write_plots(results_dir, data):
    models = sorted(data[0]["models"])
    plots = (
        ("frame_time.svg", "Tiempo end-to-end por resolución",
         "Tiempo por frame (ms)", "mean_s"),
        ("speedup.svg", "Speedup frente al baseline secuencial",
         "Speedup (×)", "speedup"),
        ("scalability.svg", "Rendimiento frente al tamaño del problema",
         "Rayos por segundo", "throughput"),
        ("fpga_jtag_latency.svg", "FPGA: latencia end-to-end de JTAG",
         "Latencia JTAG por frame (ms)", "jtag"),
        ("fpga_hardware_cycles.svg", "FPGA: ciclos internos de hardware",
         "Ciclos por frame", "cycles"),
    )
    for filename, title, label, metric in plots:
        write_plot(results_dir / filename, title, label, data, metric, models)


def command_output(command, timeout=8):
    executable = shutil.which(command[0])
    if executable is None:
        return "unavailable"
    try:
        completed = subprocess.run(
            [executable, *command[1:]], capture_output=True, text=True,
            timeout=timeout, check=False,
        )
        output = (completed.stdout + completed.stderr).strip()
        return " | ".join(output.splitlines()[:4]) if output else f"exit={completed.returncode}"
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"unavailable: {error}"


def collect_metadata(args, resolutions, fpga_config):
    git_revision = command_output(["git", "-C", str(PROJECT_DIR), "rev-parse", "HEAD"])
    git_status = command_output([
        "git", "-C", str(PROJECT_DIR), "status", "--porcelain",
        "--untracked-files=no",
    ])
    cpu_model = os.environ.get("DLP_CPU_MODEL")
    if not cpu_model and Path("/proc/cpuinfo").exists():
        for line in Path("/proc/cpuinfo").read_text(
                encoding="utf-8", errors="replace").splitlines():
            if line.startswith("model name"):
                cpu_model = line.partition(":")[2].strip()
                break
    cpu_clock_mhz = os.environ.get("DLP_CPU_CLOCK_MHZ")
    frequency_path = Path("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq")
    if not cpu_clock_mhz and frequency_path.exists():
        try:
            cpu_clock_mhz = f"{int(frequency_path.read_text().strip()) / 1000:.2f}"
        except (OSError, ValueError):
            cpu_clock_mhz = None
    metadata = {
        "created_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
        "benchmark": str(args.benchmark.resolve()),
        "model": args.model,
        "include_fpga": fpga_config is not None,
        "resolutions": [
            {"width": width, "height": height, "rays": width * height}
            for width, height in resolutions
        ],
        "warmups": args.warmups,
        "repetitions": args.runs,
        "git_revision": git_revision,
        "git_worktree_status": git_status,
        "host": {
            "system": platform.platform(),
            "machine": platform.machine(),
            "cpu_model": cpu_model or "unavailable",
            "cpu_clock_mhz": cpu_clock_mhz or "not available",
        },
        "toolchain": {
            "quartus_stp": command_output([os.environ.get(
                "DLP_QUARTUS_STP", "quartus_stp"), "--version"]),
            "usb_blaster": command_output(["lsusb", "-d", "09fb:6010"]),
            "nvidia_smi": command_output(["nvidia-smi", "--query-gpu=name,driver_version",
                                          "--format=csv,noheader"]),
            "nvcc": command_output(["nvcc", "--version"]),
        },
        "python": sys.version,
        "sweep_script": str(Path(__file__).resolve()),
    }
    if fpga_config is not None:
        metadata["fpga"] = {
            **fpga_config,
            "quartus_stp": os.environ.get("DLP_QUARTUS_STP", "quartus_stp"),
        }
    return metadata


def resolve_fpga_config(args, include_fpga):
    """Resolve and validate the operator-declared FPGA setup.

    @param args Parsed command-line arguments for this sweep.
    @param include_fpga Whether --include-fpga was requested for model all.
    @return A constant FPGA configuration dictionary, or None without FPGA.
    @throws ValueError If FPGA-only settings are absent or used incompatibly.
    """
    fpga_enabled = args.model == "fpga" or include_fpga
    lanes = args.fpga_lanes
    sof_id = args.fpga_sof_id
    confirm_sof = args.confirm_fpga_sof
    assume_sof = args.assume_fpga_sof
    if not fpga_enabled:
        if lanes is not None or sof_id is not None or confirm_sof or assume_sof:
            raise ValueError("FPGA configuration options require FPGA in the sweep")
        return None
    if lanes not in (2, 4):
        raise ValueError("FPGA sweeps require --fpga-lanes 2 or 4")
    if confirm_sof == assume_sof:
        raise ValueError(
            "choose exactly one: --confirm-fpga-sof or --assume-fpga-sof"
        )
    if confirm_sof and (sof_id is None or not sof_id.strip()):
        raise ValueError(
            "verified FPGA sweeps require --fpga-sof-id with the SOF identifier"
        )
    if sof_id is not None:
        sof_id = sof_id.strip()
        if not sof_id:
            raise ValueError("--fpga-sof-id must not be empty")

    qsf_path = PROJECT_DIR / "fpga" / "quartus_project" / "ray_tracing_accel.qsf"
    configured_device = None
    if qsf_path.is_file():
        for line in qsf_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if "set_global_assignment -name DEVICE " in line:
                configured_device = line.rsplit(" ", 1)[-1].strip('"')
                break
    device = os.environ.get(
        "DLP_FPGA_DEVICE",
        configured_device or "Terasic DE1-SoC; Cyclone V 5CSEMA5F31C6",
    ).strip()
    clock_mhz = os.environ.get("DLP_FPGA_CLOCK_MHZ", "50").strip()
    try:
        if not device or not math.isfinite(float(clock_mhz)) or float(clock_mhz) <= 0:
            raise ValueError
    except ValueError as error:
        raise ValueError("DLP_FPGA_DEVICE and DLP_FPGA_CLOCK_MHZ must be valid") from error
    return {
        "lanes": lanes,
        "sof_id": sof_id,
        "device": device,
        "clock_mhz": clock_mhz,
        "sof_verified_by_operator": confirm_sof,
        "sof_verification_status": "verified" if confirm_sof else "assumed",
    }


def record_fpga_config(directory, model, config):
    """Attach the campaign's FPGA declaration to its benchmark result CSVs.

    @param directory Per-resolution directory containing benchmark outputs.
    @param model Selected benchmark model.
    @param config Validated FPGA campaign configuration.
    @throws ValueError If benchmark metadata reports a different lane count.
    """
    benchmark_path = directory / (
        "fpga_benchmark.csv" if model == "all" else "benchmark.csv"
    )
    summary_path = directory / "fpga_summary.csv"
    fields = {
        "fpga_lanes": config["lanes"],
        "fpga_sof_id": config["sof_id"] or "",
        "fpga_device": config["device"],
        "fpga_clock_mhz": config["clock_mhz"],
        "fpga_sof_verified_by_operator": str(
            config["sof_verified_by_operator"]
        ).lower(),
        "fpga_sof_verification_status": config["sof_verification_status"],
    }
    with benchmark_path.open(newline="", encoding="utf-8") as source:
        reader = csv.DictReader(source)
        if reader.fieldnames is None:
            raise ValueError(f"benchmark CSV has no header: {benchmark_path}")
        rows = list(reader)
        fieldnames = list(reader.fieldnames)
    if not rows:
        raise ValueError(f"benchmark CSV has no samples: {benchmark_path}")
    first_row = rows[0]
    if "parallelism_units" in first_row:
        try:
            actual_lanes = int(first_row["parallelism_units"])
        except (TypeError, ValueError) as error:
            raise ValueError(f"invalid FPGA lane metadata: {benchmark_path}") from error
        if actual_lanes != config["lanes"]:
            raise ValueError(f"benchmark FPGA lanes differ from campaign: {benchmark_path}")

    for field in fields:
        if field not in fieldnames:
            fieldnames.append(field)
    write_configured_csv(benchmark_path, rows, fieldnames, fields)
    if summary_path.is_file():
        with summary_path.open(newline="", encoding="utf-8") as source:
            reader = csv.DictReader(source)
            summary_fields = list(reader.fieldnames or [])
            summary_rows = list(reader)
        for field in fields:
            if field not in summary_fields:
                summary_fields.append(field)
        write_configured_csv(summary_path, summary_rows, summary_fields, fields)


def write_configured_csv(path, rows, fieldnames, fields):
    """Rewrite a CSV while adding the supplied campaign metadata columns.

    @param path CSV output path to update.
    @param rows Existing CSV rows.
    @param fieldnames Ordered CSV columns, including new metadata columns.
    @param fields Metadata values to add to every row.
    """
    with path.open("w", newline="", encoding="utf-8") as output:
        writer = csv.DictWriter(output, fieldnames=fieldnames)
        writer.writeheader()
        for row in rows:
            writer.writerow({**row, **fields})


def build_benchmark_command(args, width, height, directory, fpga_config,
                            include_fpga):
    """Build the exact benchmark invocation for one sweep resolution.

    @param args Parsed command-line arguments for this sweep.
    @param width Image width in pixels.
    @param height Image height in pixels.
    @param directory Per-resolution output directory.
    @param fpga_config Validated FPGA campaign configuration, if enabled.
    @param include_fpga Whether FPGA is included alongside model all.
    @return Argument vector ready for subprocess execution.
    """
    command = [
        str(args.benchmark.resolve()), "--model", args.model,
        "--width", str(width), "--height", str(height),
        "--warmup", str(args.warmups), "--runs", str(args.runs),
        "--output", str(directory / "benchmark.csv"),
    ]
    if include_fpga:
        command.append("--include-fpga")
    if fpga_config is not None:
        command.extend(("--fpga-lanes", str(fpga_config["lanes"])))
    return command


def run_sweep(args):
    if not args.benchmark.is_file() or not os.access(args.benchmark, os.X_OK):
        raise ValueError(f"benchmark executable not found or not executable: {args.benchmark}")
    if args.runs < 1 or args.warmups < 0:
        raise ValueError("runs must be > 0 and warmups must be >= 0")
    resolutions = parse_resolutions(args.resolutions)
    include_fpga_value = os.environ.get("DLP_SWEEP_INCLUDE_FPGA", "0")
    if include_fpga_value not in ("0", "1"):
        raise ValueError("DLP_SWEEP_INCLUDE_FPGA must be 0 or 1")
    include_fpga = include_fpga_value == "1"
    if include_fpga and args.model != "all":
        raise ValueError("FPGA inclusion requires --model all")
    fpga_config = resolve_fpga_config(args, include_fpga)

    results_dir = args.results_dir
    if results_dir is None:
        stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        results_dir = PROJECT_DIR / "results" / "fpga_validation" / "sweeps" / stamp
    results_dir.mkdir(parents=True, exist_ok=False)
    metadata = collect_metadata(args, resolutions, fpga_config)
    metadata["results_dir"] = str(results_dir.resolve())
    (results_dir / "sweep_metadata.json").write_text(
        json.dumps(metadata, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )

    for width, height in resolutions:
        directory = results_dir / f"{width}x{height}"
        directory.mkdir(parents=False, exist_ok=False)
        command = build_benchmark_command(
            args, width, height, directory, fpga_config, include_fpga
        )
        print(f"Running {width}x{height} ({width * height} rays): "
              f"{shlex.join(command)}", flush=True)
        log_path = directory / "benchmark.log"
        started_utc = dt.datetime.now(dt.timezone.utc).isoformat()
        start = time.monotonic()
        with log_path.open("w", encoding="utf-8") as log:
            log.write("$ " + shlex.join(command) + "\n")
            log.flush()
            process = subprocess.Popen(
                command, cwd=PROJECT_DIR, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True, bufsize=1,
            )
            assert process.stdout is not None
            for line in process.stdout:
                print(line, end="", flush=True)
                log.write(line)
            return_code = process.wait()
        run_metadata = {
            "command": command,
            "started_utc": started_utc,
            "duration_seconds": time.monotonic() - start,
            "return_code": return_code,
            "width": width,
            "height": height,
            "rays": width * height,
            "warmups": args.warmups,
            "repetitions": args.runs,
        }
        if fpga_config is not None:
            run_metadata["fpga"] = fpga_config
        (directory / "run_metadata.json").write_text(
            json.dumps(run_metadata, indent=2) + "\n", encoding="utf-8"
        )
        if return_code != 0:
            raise RuntimeError(
                f"benchmark failed for {width}x{height} (exit {return_code}); "
                f"see {log_path}"
            )
        if fpga_config is not None:
            record_fpga_config(directory, args.model, fpga_config)
        log_text = log_path.read_text(encoding="utf-8")
        if args.model == "all" and "Frame verification passed:" not in log_text:
            raise ValueError(
                f"frame comparison did not pass at {width}x{height}; see {log_path}"
            )

    data = compute_sweep(
        results_dir, resolutions, args.warmups, args.runs, fpga_config
    )
    validate_campaign_models(data, args.model, include_fpga)
    write_summaries(results_dir, data, args.warmups, args.runs)
    write_plots(results_dir, data)
    print(f"Sweep summary: {results_dir / 'sweep_summary.csv'}")
    print(f"Plots: {results_dir}/*.svg")
    return results_dir


def validate_campaign_models(data, model, include_fpga):
    """Reject an all-model campaign if any requested implementation is absent."""
    if model != "all":
        return
    required = {"sequential", "simd", "cuda"}
    if include_fpga:
        required.add("fpga")
    for resolution in data:
        missing = required - set(resolution["models"])
        if missing:
            width, height = resolution["width"], resolution["height"]
            raise ValueError(
                f"incomplete all-model campaign at {width}x{height}; "
                f"missing: {', '.join(sorted(missing))}"
            )


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "benchmark", nargs="?", type=Path,
        default=PROJECT_DIR / "build-cuda" / "ray_tracing" / "rt_benchmark",
    )
    parser.add_argument("results_dir", nargs="?", type=Path)
    parser.add_argument("runs", nargs="?", type=int, default=3)
    parser.add_argument("warmups", nargs="?", type=int, default=1)
    parser.add_argument("--model", default=os.environ.get("DLP_SWEEP_MODEL", "all"),
                        choices=("all", *DEFAULT_MODELS))
    parser.add_argument("--resolutions", default=os.environ.get("DLP_SWEEP_RESOLUTIONS"),
                        help="space-separated WIDTHxHEIGHT values")
    parser.add_argument(
        "--fpga-lanes", type=int, choices=(2, 4),
        default=os.environ.get("DLP_SWEEP_FPGA_LANES"),
        help="declared FPGA ray lanes (required when FPGA is included)",
    )
    parser.add_argument(
        "--fpga-sof-id", default=os.environ.get("DLP_SWEEP_FPGA_SOF_ID"),
        help="operator-reported SOF revision, filename, or checksum",
    )
    parser.add_argument(
        "--confirm-fpga-sof", action="store_true",
        help="confirm the programmed SOF and lane count were checked on the board",
    )
    parser.add_argument(
        "--assume-fpga-sof", action="store_true",
        help="run provisionally with declared lanes; metadata remains unverified",
    )
    args = parser.parse_args(argv)
    try:
        run_sweep(args)
        return 0
    except (OSError, ValueError, RuntimeError, csv.Error) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
