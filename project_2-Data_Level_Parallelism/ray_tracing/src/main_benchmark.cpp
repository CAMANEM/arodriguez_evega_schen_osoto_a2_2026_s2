/**
 * @file main_benchmark.cpp
 * @brief Driver del benchmark DLP — proyecto 2.
 *
 * Uso:
 *   rt_benchmark [--width W] [--height H] [--runs N] [--warmup N]
 *                [--fpga-lanes 2|4]
 *                [--output results/benchmark.csv] [--image results/frame.ppm]
 *
 * Variable paralelizable: N rayos = width × height.
 * Para un sweep de escalabilidad, varía --width y --height manteniendo el aspect
 * ratio o usa --width=N --height=1 para forzar exactamente N rayos en línea.
 */
#include "config/raytracing_config.hpp"
#include "core/strategies/IRenderer.h"
#include "core/strategies/FpgaRenderer.h"
#include "core/strategies/SimdRenderer.h"
#include "core/strategies/SequentialRenderer.h"
#ifdef DLP_ENABLE_CUDA
#include "core/strategies/CudaRenderer.h"
#endif
#include "utils/image_io.hpp"
#include "utils/Metrics.h"
#include "utils/Timer.hpp"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <ctime>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#ifndef DLP_GIT_REVISION
#define DLP_GIT_REVISION "unknown"
#endif
#ifndef DLP_GIT_DIRTY
#define DLP_GIT_DIRTY "unknown"
#endif
#ifndef DLP_COMPILER_ID
#define DLP_COMPILER_ID "unknown"
#endif
#ifndef DLP_COMPILER_VERSION
#define DLP_COMPILER_VERSION "unknown"
#endif
#ifndef DLP_BUILD_TYPE
#define DLP_BUILD_TYPE "unspecified"
#endif
#ifndef DLP_BUILD_FLAGS
#define DLP_BUILD_FLAGS "unspecified"
#endif
#ifndef DLP_CUDA_ARCH
#define DLP_CUDA_ARCH "not-built"
#endif

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

struct BenchmarkMetadata {
    std::string timestamp_utc;
    std::string git_revision = DLP_GIT_REVISION;
    std::string git_dirty = DLP_GIT_DIRTY;
    std::string compiler = DLP_COMPILER_ID;
    std::string compiler_version = DLP_COMPILER_VERSION;
    std::string build_type = DLP_BUILD_TYPE;
    std::string build_flags = DLP_BUILD_FLAGS;
    std::string cuda_arch = DLP_CUDA_ARCH;
    std::string hardware;
    std::string model_config;
    std::size_t parallelism_units = 1;
    std::string parallelism_unit;
};

static std::string csv_escape(const std::string& value) {
    if (value.find_first_of(",\"\r\n") == std::string::npos)
        return value;

    std::string escaped = "\"";
    for (char character : value) {
        if (character == '"') escaped += '"';
        escaped += character;
    }
    escaped += '"';
    return escaped;
}

static std::string timestamp_utc() {
    const std::time_t now = std::time(nullptr);
    std::tm utc{};
#ifdef _WIN32
    gmtime_s(&utc, &now);
#else
    gmtime_r(&now, &utc);
#endif
    char timestamp[32];
    std::strftime(timestamp, sizeof(timestamp), "%Y-%m-%dT%H:%M:%SZ", &utc);
    return timestamp;
}

static std::string host_cpu_name() {
    if (const char* configured = std::getenv("DLP_CPU_MODEL"))
        return configured;

#ifdef __linux__
    std::ifstream cpuinfo("/proc/cpuinfo");
    std::string line;
    while (std::getline(cpuinfo, line)) {
        if (line.rfind("model name", 0) != 0) continue;
        const std::size_t separator = line.find(':');
        if (separator == std::string::npos) continue;
        std::string name = line.substr(separator + 1);
        const std::size_t first = name.find_first_not_of(" \t");
        if (first != std::string::npos) name.erase(0, first);
        return name;
    }
#endif
    return "CPU model unavailable; set DLP_CPU_MODEL";
}

static BenchmarkMetadata make_metadata(const IRenderer& renderer) {
    BenchmarkMetadata metadata;
    metadata.timestamp_utc = timestamp_utc();
    metadata.parallelism_units = renderer.get_parallelism_units();
    metadata.parallelism_unit = renderer.get_parallelism_unit();

#ifdef DLP_ENABLE_CUDA
    if (const auto* cuda = dynamic_cast<const CudaRenderer*>(&renderer)) {
        metadata.hardware = cuda->get_device_name();
        metadata.model_config = "double; block=16x16; arch=" + metadata.cuda_arch;
    } else
#endif
    if (dynamic_cast<const FpgaRenderer*>(&renderer) != nullptr) {
        metadata.hardware = "Terasic DE1-SoC; Cyclone V 5CSEMA5F31C6; 50 MHz";
        metadata.model_config = "Q16.16; batch_capacity=4; " +
            std::to_string(metadata.parallelism_units) + " ray lanes";
    } else if (renderer.get_model_name() == "simd") {
        metadata.hardware = host_cpu_name();
        metadata.model_config = "double; AVX2; 4 lanes";
    } else {
        metadata.hardware = host_cpu_name();
        metadata.model_config = "double; scalar";
    }
    return metadata;
}

static void write_metadata_header(std::ofstream& file) {
    file << ",measurement_scope,timestamp_utc,git_revision,git_dirty,compiler,"
            "compiler_version,build_type,build_flags,cuda_arch,hardware,model_config,"
            "parallelism_units,parallelism_unit";
}

static void write_metadata_values(std::ofstream& file,
                                  const BenchmarkMetadata& metadata,
                                  const char* scope) {
    file << ',' << scope << ',' << csv_escape(metadata.timestamp_utc)
         << ',' << csv_escape(metadata.git_revision)
         << ',' << csv_escape(metadata.git_dirty)
         << ',' << csv_escape(metadata.compiler)
         << ',' << csv_escape(metadata.compiler_version)
         << ',' << csv_escape(metadata.build_type)
         << ',' << csv_escape(metadata.build_flags)
         << ',' << csv_escape(metadata.cuda_arch)
         << ',' << csv_escape(metadata.hardware)
         << ',' << csv_escape(metadata.model_config)
         << ',' << metadata.parallelism_units
         << ',' << csv_escape(metadata.parallelism_unit);
}

static int parse_positive_int(const std::string& val, const char* opt) {
    std::size_t pos = 0;
    const int r = std::stoi(val, &pos);
    if (pos != val.size() || r < 1)
        throw std::invalid_argument(std::string(opt) + " must be a positive integer");
    return r;
}

/** @brief Escribe un CSV con una fila por ejecución más la fila de resumen. */
static void write_csv(const std::string& path,
                      const std::string& model,
                      int rays, int width, int height, int warmups,
                      const std::vector<double>& times,
                      const std::vector<double>& fpga_transport_ms,
                      const std::vector<std::uint64_t>& fpga_hardware_cycles,
                      const dlp::RunStats& stats,
                      const BenchmarkMetadata& metadata) {
    const std::filesystem::path out(path);
    if (out.has_parent_path())
        std::filesystem::create_directories(out.parent_path());

    std::ofstream f(path);
    if (!f) throw std::runtime_error("could not open CSV: " + path);
    f << std::setprecision(12);

            f << "model,rays,width,height,warmups,repetitions,run,wall_time_s,"
                "fpga_jtag_latency_ms,fpga_hardware_cycles";
        write_metadata_header(f);
        f << '\n';
        for (int i = 0; i < static_cast<int>(times.size()); ++i) {
        f << model << ',' << rays << ',' << width << ',' << height << ','
                    << warmups << ',' << stats.runs << ',' << (i + 1) << ',' << times[i];
                if (i < static_cast<int>(fpga_transport_ms.size()) &&
                        i < static_cast<int>(fpga_hardware_cycles.size())) {
                        f << ',' << fpga_transport_ms[static_cast<std::size_t>(i)]
                            << ',' << fpga_hardware_cycles[static_cast<std::size_t>(i)];
                } else {
                        f << ",,";
                }
                write_metadata_values(f, metadata, "end_to_end");
                f << '\n';
        }
}

static void write_model_summary_csv(const std::string& path,
                                                                        const std::string& model,
                                                                        int rays, int width, int height, int warmups,
                                                                        const dlp::RunStats& stats,
                                                                        const std::vector<double>& fpga_transport_ms,
                                                                        const std::vector<std::uint64_t>& fpga_hardware_cycles,
                                                                        const BenchmarkMetadata& metadata) {
        const std::filesystem::path out(path);
        if (out.has_parent_path())
                std::filesystem::create_directories(out.parent_path());

        std::ofstream f(path);
        if (!f) throw std::runtime_error("could not open summary CSV: " + path);
        f << std::setprecision(12);
            f << "model,rays,width,height,repetitions,warmups,mean_s,stddev_s,min_s,max_s,"
                "fpga_jtag_latency_mean_ms,fpga_hardware_cycles_mean";
        write_metadata_header(f);
        f << '\n';
    f << model << ',' << rays << ',' << width << ',' << height << ','
      << stats.runs << ',' << warmups << ','
            << stats.mean_s << ',' << stats.stddev_s << ',' << stats.min_s << ',' << stats.max_s;
        if (!fpga_transport_ms.empty() && !fpga_hardware_cycles.empty()) {
                long double transport_total = 0.0L;
                long double cycles_total = 0.0L;
                for (double latency : fpga_transport_ms) transport_total += latency;
                for (std::uint64_t cycles : fpga_hardware_cycles) cycles_total += cycles;
                f << ',' << static_cast<double>(transport_total / fpga_transport_ms.size())
                    << ',' << static_cast<double>(cycles_total / fpga_hardware_cycles.size());
        } else {
                f << ",,";
        }
        write_metadata_values(f, metadata, "model_summary");
        f << '\n';
}

#ifdef DLP_ENABLE_CUDA
/** @brief Escribe una muestra por repetición para las fases medidas con eventos CUDA. */
static void write_cuda_phase_csv(
    const std::string& path,
    int rays, int width, int height, int warmups,
    const std::vector<double>& wall_times,
    const std::vector<CudaRenderTimings>& timings,
    const BenchmarkMetadata& metadata) {
    const std::filesystem::path out(path);
    if (out.has_parent_path())
        std::filesystem::create_directories(out.parent_path());

    std::ofstream file(path);
    if (!file)
        throw std::runtime_error("could not open CUDA phase CSV: " + path);
    file << std::setprecision(12)
            << "model,rays,width,height,warmups,repetitions,run,wall_time_s,"
            "h2d_ms,kernel_ms,d2h_ms,h2d_bytes,d2h_bytes,"
                "h2d_bandwidth_gbs,d2h_bandwidth_gbs";
     write_metadata_header(file);
     file << '\n';
    for (std::size_t index = 0; index < timings.size(); ++index) {
        const CudaRenderTimings& timing = timings[index];
        const double h2d_bandwidth = timing.h2d_ms > 0.0
            ? static_cast<double>(timing.h2d_bytes) / (timing.h2d_ms * 1.0e6)
            : 0.0;
        const double d2h_bandwidth = timing.d2h_ms > 0.0
            ? static_cast<double>(timing.d2h_bytes) / (timing.d2h_ms * 1.0e6)
            : 0.0;
        file << "cuda," << rays << ',' << width << ',' << height << ','
             << warmups << ',' << timings.size() << ',' << (index + 1) << ','
             << wall_times[index] << ',' << timing.h2d_ms << ','
             << timing.kernel_ms << ',' << timing.d2h_ms << ','
             << timing.h2d_bytes << ',' << timing.d2h_bytes << ','
               << h2d_bandwidth << ',' << d2h_bandwidth;
           write_metadata_values(file, metadata, "cuda_phases");
           file << '\n';
    }
}
#endif

struct ModelRunSummary {
    std::string model;
    dlp::RunStats stats;
    BenchmarkMetadata metadata;
};

static void write_comparison_summary_csv(
    const std::string& path,
    int rays,
    int width, int height, int warmups,
    const std::vector<ModelRunSummary>& summaries) {
    const auto baseline = std::find_if(
        summaries.begin(), summaries.end(),
        [](const ModelRunSummary& summary) { return summary.model == "sequential"; });
    if (baseline == summaries.end() || !std::isfinite(baseline->stats.mean_s) ||
        baseline->stats.mean_s <= 0.0)
        throw std::runtime_error("cannot calculate comparison without a positive sequential baseline");

    for (const auto& summary : summaries) {
        if (!std::isfinite(summary.stats.mean_s) || summary.stats.mean_s <= 0.0 ||
            summary.metadata.parallelism_units == 0) {
            throw std::runtime_error("cannot calculate comparison for model with non-positive mean time: "
                                     + summary.model);
        }
    }

    const std::filesystem::path out(path);
    if (out.has_parent_path())
        std::filesystem::create_directories(out.parent_path());

    std::ofstream f(path);
    if (!f) throw std::runtime_error("could not open summary CSV: " + path);
    f << std::setprecision(12);
            f << "model,role,rays,width,height,repetitions,warmups,mean_s,stddev_s,min_s,max_s,"
                "speedup_vs_sequential,"
                "efficiency_vs_sequential,improvement_percent_vs_sequential";
            write_metadata_header(f);
            f << '\n';

    for (const auto& summary : summaries) {
           const bool is_baseline = summary.model == "sequential";
           const dlp::RunStats& stats = summary.stats;
           const double speedup = is_baseline ? 1.0 : baseline->stats.mean_s / stats.mean_s;
        const double efficiency = speedup / summary.metadata.parallelism_units;
        const double improvement_percent = (speedup - 1.0) * 100.0;
           f << summary.model << ',' << (is_baseline ? "baseline" : "experiment") << ','
            << rays << ',' << width << ',' << height << ',' << stats.runs << ',' << warmups << ','
          << stats.mean_s << ',' << stats.stddev_s << ','
            << stats.min_s << ',' << stats.max_s << ','
                    << summary.metadata.parallelism_units << ','
                    << csv_escape(summary.metadata.parallelism_unit) << ','
                    << speedup << ',' << efficiency << ',' << improvement_percent;
                write_metadata_values(f, summary.metadata, "comparison");
                f << '\n';
    }
}

static std::unique_ptr<IRenderer> create_renderer(
    const std::string& model,
    std::size_t fpga_ray_lanes) {
    if (model == "sequential")
        return std::make_unique<SequentialRenderer>();
    if (model == "simd")
        return std::make_unique<SimdRenderer>();
    if (model == "fpga")
        return std::make_unique<FpgaRenderer>(
            std::string{}, std::chrono::seconds(30), fpga_ray_lanes);
#ifdef DLP_ENABLE_CUDA
    if (model == "cuda")
        return std::make_unique<CudaRenderer>();
#endif
    throw std::invalid_argument("unsupported renderer: " + model);
}

static bool frames_match(const std::vector<Vector3>& expected,
                         const std::vector<Vector3>& actual,
                         std::size_t& mismatch_index) {
    if (expected.size() != actual.size()) {
        mismatch_index = std::min(expected.size(), actual.size());
        return false;
    }

    for (std::size_t i = 0; i < expected.size(); ++i) {
        if (expected[i].x != actual[i].x ||
            expected[i].y != actual[i].y ||
            expected[i].z != actual[i].z) {
            mismatch_index = i;
            return false;
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

int main(int argc, char* argv[]) {
    try {
        int         runs        = 10;
        int         warmup      = 1;
        int         img_width   = constants::IMAGE_WIDTH;
        int         img_height  = constants::IMAGE_HEIGHT;
        std::string model       = "sequential";
        std::string output_csv  = constants::CSV_FILE_SEQUENTIAL;
        std::string output_img  = constants::IMAGE_FILE_SEQUENTIAL;
        bool        output_specified = false;
        bool        save_image  = false;
        bool        include_fpga = false;
        int         fpga_ray_lanes = 2;
        bool        fpga_ray_lanes_specified = false;

        for (int i = 1; i < argc; ++i) {
            const std::string arg = argv[i];
            if ((arg == "--help" || arg == "-h")) {
                std::cout <<
                    "Usage: rt_benchmark [options]\n"
                    "  --width  N    image width  (default 100)\n"
                    "  --height N    image height (default 100)\n"
                    "              N rayos = width * height\n"
                    "  --model NAME  renderer: sequential, simd, "
#ifdef DLP_ENABLE_CUDA
                    "cuda, "
#endif
                    "fpga, or all (default sequential)\n"
                    "  --runs   N    measured repetitions (default 10)\n"
                    "  --warmup N    discarded warmup runs (default 1)\n"
                    "  --fpga-lanes N expected FPGA lanes (2 or 4; must match loaded SOF)\n"
                    "  --output PATH CSV path (or output directory with --model all)\n"
                    "  --include-fpga include FPGA in --model all (requires DE1-SoC/JTAG)\n"
                    "  --image  PATH save last rendered frame as PPM\n";
                return 0;
            } else if (arg == "--width"  && i + 1 < argc) {
                img_width  = parse_positive_int(argv[++i], "--width");
            } else if (arg == "--height" && i + 1 < argc) {
                img_height = parse_positive_int(argv[++i], "--height");
            } else if (arg == "--model" && i + 1 < argc) {
                model = argv[++i];
            } else if (arg == "--fpga-lanes" && i + 1 < argc) {
                fpga_ray_lanes = parse_positive_int(argv[++i], "--fpga-lanes");
                fpga_ray_lanes_specified = true;
            } else if (arg == "--runs"   && i + 1 < argc) {
                runs   = parse_positive_int(argv[++i], "--runs");
            } else if (arg == "--warmup" && i + 1 < argc) {
                warmup = std::stoi(argv[++i]);
                if (warmup < 0)
                    throw std::invalid_argument("--warmup must be >= 0");
            } else if (arg == "--output" && i + 1 < argc) {
                output_csv = argv[++i];
                output_specified = true;
            } else if (arg == "--image"  && i + 1 < argc) {
                output_img = argv[++i];
                save_image = true;
            } else if (arg == "--include-fpga") {
                include_fpga = true;
            } else {
                throw std::invalid_argument("unknown or incomplete argument: " + arg);
            }
        }

        constants::set_image_dimensions(img_width, img_height);
        const int rays = constants::IMAGE_WIDTH * constants::IMAGE_HEIGHT;

        std::vector<std::string> models;
        if (model == "all") {
            models = {"sequential", "simd"};
#ifdef DLP_ENABLE_CUDA
            models.push_back("cuda");
#endif
            if (include_fpga)
                models.push_back("fpga");
        } else if (model == "sequential" || model == "simd" || model == "fpga")
            models = {model};
#ifdef DLP_ENABLE_CUDA
        else if (model == "cuda")
            models = {model};
#else
        else if (model == "cuda")
            throw std::invalid_argument(
                "CUDA renderer is not enabled; configure with -DDLP_ENABLE_CUDA=ON");
#endif
        else
            throw std::invalid_argument("--model must be sequential, simd, fpga, or all");
        if (include_fpga && model != "all")
            throw std::invalid_argument("--include-fpga requires --model all");
        if (fpga_ray_lanes != 2 && fpga_ray_lanes != 4)
            throw std::invalid_argument("--fpga-lanes must be 2 or 4");
        if (fpga_ray_lanes_specified &&
            model != "fpga" && !(model == "all" && include_fpga))
            throw std::invalid_argument(
                "--fpga-lanes requires --model fpga or --model all --include-fpga");

        std::time_t now = std::time(nullptr);
        std::tm* tm_now = std::localtime(&now);
        char timestamp[32];
        std::strftime(timestamp, sizeof(timestamp), "%Y%m%d_%H%M%S", tm_now);

        const std::filesystem::path default_output_dir =
            std::filesystem::path(constants::CSV_FILE_SEQUENTIAL).parent_path();
        const std::filesystem::path requested_output(output_csv);
        const std::filesystem::path all_output_dir =
            output_specified ? requested_output.parent_path() : default_output_dir;
        std::vector<std::pair<std::string, std::vector<Vector3>>> final_frames;
        std::vector<ModelRunSummary> model_summaries;

        for (const std::string& current_model : models) {
            std::unique_ptr<IRenderer> renderer =
                create_renderer(current_model, static_cast<std::size_t>(fpga_ray_lanes));
            renderer->set_camera_pos(constants::CAMERA_ORIGIN);

            for (int w = 0; w < warmup; ++w)
                renderer->render_frame();

            std::vector<double> times;
            times.reserve(runs);
            std::vector<double> fpga_transport_ms;
            std::vector<std::uint64_t> fpga_hardware_cycles;
#ifdef DLP_ENABLE_CUDA
            std::vector<CudaRenderTimings> cuda_timings;
            CudaRenderer* cuda_renderer = dynamic_cast<CudaRenderer*>(renderer.get());
            if (cuda_renderer != nullptr)
                cuda_timings.reserve(runs);
#endif
            std::vector<Vector3> last_frame;
            Timer timer;
            for (int r = 0; r < runs; ++r) {
                timer.start();
                last_frame = renderer->render_frame();
                times.push_back(timer.stopAndGetMilliseconds() / 1000.0);
                if (auto* fpga_renderer = dynamic_cast<FpgaRenderer*>(renderer.get())) {
                    fpga_transport_ms.push_back(fpga_renderer->last_jtag_latency_ms());
                    fpga_hardware_cycles.push_back(fpga_renderer->last_hardware_cycles());
                    std::cout << "FPGA transport: "
                              << std::fixed << std::setprecision(3)
                              << fpga_renderer->last_jtag_latency_ms() << " ms; hardware cycles: "
                              << fpga_renderer->last_hardware_cycles() << '\n';
                }
#ifdef DLP_ENABLE_CUDA
                if (cuda_renderer != nullptr)
                    cuda_timings.push_back(cuda_renderer->last_timings());
#endif
            }
            final_frames.emplace_back(current_model, std::move(last_frame));

            const dlp::RunStats stats = dlp::RunStats::from_times(times);
            const BenchmarkMetadata metadata = make_metadata(*renderer);
            model_summaries.push_back({current_model, stats, metadata});
            std::cout << "model=" << renderer->get_model_name()
                      << "  rays=" << rays
                      << "  (" << constants::IMAGE_WIDTH << 'x' << constants::IMAGE_HEIGHT << ')'
                      << "  warmup=" << warmup << "  runs=" << runs << '\n';
            for (int i = 0; i < static_cast<int>(times.size()); ++i)
                std::cout << "Execution " << (i + 1) << ": "
                          << std::fixed << std::setprecision(6) << times[i] << " s\n";

            std::cout << '\n'
                      << std::left << std::setw(12) << "mean_s"
                      << std::left << std::setw(12) << "stddev_s"
                      << std::left << std::setw(12) << "min_s"
                      << std::left << std::setw(12) << "max_s" << '\n';
            std::cout << std::fixed << std::setprecision(6)
                      << std::left << std::setw(12) << stats.mean_s
                      << std::left << std::setw(12) << stats.stddev_s
                      << std::left << std::setw(12) << stats.min_s
                      << std::left << std::setw(12) << stats.max_s << '\n';

            std::filesystem::path model_output;
            if (models.size() > 1 || !output_specified) {
                const std::filesystem::path output_dir =
                    models.size() > 1 ? all_output_dir : default_output_dir;
                model_output = output_dir / (current_model + "_benchmark.csv");
            } else {
                model_output = requested_output;
            }

            const std::filesystem::path log_dir = model_output.parent_path() / "log";
            const std::string log_csv =
                (log_dir / ("execution_" + current_model + "_" +
                            std::string(timestamp) + ".csv")).string();
            const std::filesystem::path model_summary_output =
                model_output.parent_path() / (current_model + "_summary.csv");
            const std::string log_summary_csv =
                (log_dir / ("execution_" + current_model + "_summary_" +
                            std::string(timestamp) + ".csv")).string();
            write_csv(model_output.string(), current_model, rays,
                      img_width, img_height, warmup, times, fpga_transport_ms,
                      fpga_hardware_cycles, stats, metadata);
            write_csv(log_csv, current_model, rays,
                      img_width, img_height, warmup, times, fpga_transport_ms,
                      fpga_hardware_cycles, stats, metadata);
            write_model_summary_csv(model_summary_output.string(), current_model,
                                    rays, img_width, img_height, warmup, stats,
                                    fpga_transport_ms, fpga_hardware_cycles, metadata);
            write_model_summary_csv(log_summary_csv, current_model,
                                    rays, img_width, img_height, warmup, stats,
                                    fpga_transport_ms, fpga_hardware_cycles, metadata);
#ifdef DLP_ENABLE_CUDA
            if (cuda_renderer != nullptr) {
                const std::filesystem::path phase_output =
                    model_output.parent_path() / "cuda_phases.csv";
                const std::filesystem::path phase_log =
                    log_dir / ("execution_cuda_phases_" + std::string(timestamp) + ".csv");
                write_cuda_phase_csv(phase_output.string(), rays, img_width, img_height,
                                     warmup, times, cuda_timings, metadata);
                write_cuda_phase_csv(phase_log.string(), rays, img_width, img_height,
                                     warmup, times, cuda_timings, metadata);
                std::cout << "CUDA phase CSV: " << phase_output.string() << '\n';
            }
#endif
            std::cout << "CSV: " << model_output.string() << '\n';
            std::cout << "Summary CSV: " << model_summary_output.string() << '\n';
            std::cout << "Log: " << log_csv << '\n';

            if (save_image) {
                std::filesystem::path model_image(output_img);
                if (models.size() > 1) {
                    model_image = model_image.parent_path() /
                        (model_image.stem().string() + "_" + current_model +
                         model_image.extension().string());
                }
                write_ppm(model_image.string(), final_frames.back().second);
                std::cout << "Image: " << model_image.string() << '\n';
            }
        }

        if (final_frames.size() > 1) {
            const auto& baseline = final_frames.front();
            for (std::size_t i = 1; i < final_frames.size(); ++i) {
                std::size_t mismatch_index = 0;
                if (!frames_match(baseline.second, final_frames[i].second, mismatch_index)) {
                    throw std::runtime_error(
                        "final frame mismatch between " + baseline.first + " and " +
                        final_frames[i].first + " at pixel " +
                        std::to_string(mismatch_index));
                }
            }
            std::cout << "Frame verification passed: all " << final_frames.size()
                      << " models produced identical colors for " << rays << " pixels.\n";

            const std::string summary_path =
                (all_output_dir / "summary_benchmark.csv").string();
            write_comparison_summary_csv(summary_path, rays, img_width, img_height,
                                         warmup, model_summaries);
            std::cout << "Summary CSV: " << summary_path << '\n';
        }

        return 0;
    } catch (const std::exception& e) {
        std::cerr << "Error: " << e.what() << '\n';
        return 1;
    }
}
