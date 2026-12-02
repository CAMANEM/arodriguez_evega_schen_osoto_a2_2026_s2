import csv
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import fpga_sweep


class FpgaSweepTests(unittest.TestCase):
    models = ("sequential", "simd", "fpga")

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.resolutions = ((17, 19), (32, 32), (64, 64))
        self._write_fixture()

    def tearDown(self):
        self.temporary.cleanup()

    def _write_fixture(self):
        for resolution_index, (width, height) in enumerate(self.resolutions):
            directory = self.root / f"{width}x{height}"
            directory.mkdir()
            rays = width * height
            summary_rows = []
            for model_index, model in enumerate(self.models):
                base = 0.001 * (model_index + 1) * (resolution_index + 1)
                samples = [base, base * 1.1, base * 0.9]
                fields = [
                    "model", "rays", "width", "height", "warmups",
                    "repetitions", "run", "wall_time_s",
                    "fpga_jtag_latency_ms", "fpga_hardware_cycles",
                ]
                with (directory / f"{model}_benchmark.csv").open(
                        "w", newline="", encoding="utf-8") as output:
                    writer = csv.DictWriter(output, fieldnames=fields)
                    writer.writeheader()
                    for run, sample in enumerate(samples, start=1):
                        writer.writerow({
                            "model": model, "rays": rays, "width": width,
                            "height": height, "warmups": 1, "repetitions": 3,
                            "run": run, "wall_time_s": sample,
                            "fpga_jtag_latency_ms": 8 + run if model == "fpga" else "",
                            "fpga_hardware_cycles": 500 + run if model == "fpga" else "",
                        })
                mean = sum(samples) / len(samples)
                deviation = fpga_sweep.statistics.stdev(samples)
                model_summary = {
                    "model": model, "rays": rays, "width": width,
                    "height": height, "repetitions": 3, "warmups": 1,
                    "mean_s": mean, "stddev_s": deviation,
                    "min_s": min(samples), "max_s": max(samples),
                    "fpga_jtag_latency_mean_ms": 10 if model == "fpga" else "",
                    "fpga_hardware_cycles_mean": 502 if model == "fpga" else "",
                }
                with (directory / f"{model}_summary.csv").open(
                        "w", newline="", encoding="utf-8") as output:
                    writer = csv.DictWriter(output, fieldnames=model_summary.keys())
                    writer.writeheader()
                    writer.writerow(model_summary)
                summary_rows.append(model_summary)
            comparison_fields = (
                "model", "mean_s", "stddev_s", "min_s", "max_s",
            )
            with (directory / "summary_benchmark.csv").open(
                    "w", newline="", encoding="utf-8") as output:
                writer = csv.DictWriter(output, fieldnames=comparison_fields)
                writer.writeheader()
                for row in summary_rows:
                    writer.writerow({key: row[key] for key in comparison_fields})

    def test_three_resolution_integration_writes_dispersion_and_fpga_metrics(self):
        resolutions = fpga_sweep.parse_resolutions(
            "17x19 32x32 64x64"
        )
        data = fpga_sweep.compute_sweep(self.root, resolutions, 1, 3)
        summary_path = fpga_sweep.write_summaries(self.root, data, 1, 3)
        fpga_sweep.write_plots(self.root, data)

        with summary_path.open(newline="", encoding="utf-8") as source:
            rows = list(csv.DictReader(source))
        self.assertEqual(len(rows), 9)
        fpga_rows = [row for row in rows if row["model"] == "fpga"]
        self.assertTrue(all(float(row["fpga_jtag_latency_mean_ms"]) > 0
                            for row in fpga_rows))
        self.assertTrue(all(float(row["fpga_hardware_cycles_mean"]) > 0
                            for row in fpga_rows))
        self.assertTrue(all(float(row["stddev_s"]) > 0 for row in fpga_rows))
        self.assertTrue((self.root / "ray_counts.csv").is_file())
        self.assertIn("y1=", (self.root / "frame_time.svg").read_text())
        self.assertTrue((self.root / "speedup.svg").is_file())
        self.assertTrue((self.root / "scalability.svg").is_file())
        self.assertTrue((self.root / "fpga_jtag_latency.svg").is_file())
        self.assertTrue((self.root / "fpga_hardware_cycles.svg").is_file())

    def test_default_resolution_set_is_versioned_and_growing(self):
        resolutions = fpga_sweep.parse_resolutions()
        self.assertEqual(len(resolutions), 5)
        self.assertEqual(resolutions[0], (17, 19))
        self.assertEqual(resolutions[-1], (256, 256))
        self.assertEqual(
            [width * height for width, height in resolutions],
            sorted(width * height for width, height in resolutions),
        )

    def test_invalid_series_and_incompatible_models_are_rejected(self):
        bad_csv = self.root / "17x19" / "fpga_benchmark.csv"
        text = bad_csv.read_text(encoding="utf-8").replace(",0.003,", ",nan,", 1)
        bad_csv.write_text(text, encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "non-finite"):
            fpga_sweep.compute_sweep(self.root, self.resolutions, 1, 3)

        bad_csv.write_text(
            "model,rays,width,height,warmups,repetitions,run,wall_time_s\n"
            "wrong,323,17,19,1,3,1,0.1\n"
            "wrong,323,17,19,1,3,2,0.1\n"
            "wrong,323,17,19,1,3,3,0.1\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(ValueError, "incompatible model"):
            fpga_sweep.compute_sweep(self.root, self.resolutions, 1, 3)

    def test_incompatible_model_sets_across_resolutions_are_rejected(self):
        directory = self.root / "32x32"
        (directory / "fpga_benchmark.csv").unlink()
        (directory / "fpga_summary.csv").unlink()
        summary_path = directory / "summary_benchmark.csv"
        lines = summary_path.read_text(encoding="utf-8").splitlines()
        summary_path.write_text(
            "\n".join(line for line in lines if not line.startswith("fpga,")) + "\n",
            encoding="utf-8",
        )
        with self.assertRaisesRegex(ValueError, "model set differs at 32x32"):
            fpga_sweep.compute_sweep(self.root, self.resolutions, 1, 3)

    def test_incomplete_csv_is_rejected(self):
        bad_csv = self.root / "17x19" / "simd_benchmark.csv"
        bad_csv.write_text("model,rays,wall_time_s\nsimd,323,0.1\n",
                           encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "incomplete benchmark CSV header"):
            fpga_sweep.compute_sweep(self.root, self.resolutions, 1, 3)

    def test_resolution_parser_rejects_duplicates_and_overflow(self):
        with self.assertRaisesRegex(ValueError, "duplicate"):
            fpga_sweep.parse_resolutions("17x19 17x19")
        with self.assertRaisesRegex(ValueError, "limits"):
            fpga_sweep.parse_resolutions("46340x46341")


if __name__ == "__main__":
    unittest.main()
