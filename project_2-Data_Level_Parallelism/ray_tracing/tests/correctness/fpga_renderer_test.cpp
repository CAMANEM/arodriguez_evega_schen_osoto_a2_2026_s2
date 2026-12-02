#include "core/strategies/FpgaRenderer.h"

#include "config/raytracing_config.hpp"

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

#ifdef _WIN32
#include <cstdlib>
#endif

namespace {

/** @brief Falla la prueba con un diagnóstico cuando una condición no se cumple. */
void require(bool condition, const std::string& message) {
    if (!condition)
        throw std::runtime_error(message);
}

/** @brief Establece o elimina el modo de error del ejecutable Quartus simulado. */
void set_mock_error(bool enabled) {
#ifdef _WIN32
    _putenv_s("DLP_FPGA_MOCK_ERROR", enabled ? "1" : "");
#else
    if (enabled)
        setenv("DLP_FPGA_MOCK_ERROR", "1", 1);
    else
        unsetenv("DLP_FPGA_MOCK_ERROR");
#endif
}

/** @brief Simula `quartus_stp -t` leyendo el script y emitiendo resultados de dos lotes. */
int run_mock_quartus(int argc, char* argv[]) {
    if (argc != 3 || std::string(argv[1]) != "-t")
        return 2;
    if (std::getenv("DLP_FPGA_MOCK_ERROR") != nullptr) {
        std::cout << "FPGA_ERROR NO_HARDWARE simulated USB-Blaster unavailable\n";
        return 1;
    }

    std::ifstream script(argv[2]);
    std::ostringstream source;
    source << script.rdbuf();
    if (!script || source.str().find("{$batch < 2}") == std::string::npos) {
        std::cout << "FPGA_ERROR TRANSPORT generated batch script is invalid\n";
        return 1;
    }

    const std::string open_marker = "set ray_file [open \"";
    const std::size_t path_begin = source.str().find(open_marker);
    if (path_begin == std::string::npos) {
        std::cout << "FPGA_ERROR TRANSPORT generated ray input path is missing\n";
        return 1;
    }
    const std::size_t path_start = path_begin + open_marker.size();
    const std::size_t path_end = source.str().find("\" r]", path_start);
    if (path_end == std::string::npos) {
        std::cout << "FPGA_ERROR TRANSPORT generated ray input path is malformed\n";
        return 1;
    }

    std::ifstream ray_data(source.str().substr(path_start, path_end - path_start));
    std::string ray_line;
    std::size_t ray_count = 0;
    while (std::getline(ray_data, ray_line)) {
        std::istringstream values(ray_line);
        std::int32_t ox = 0;
        std::int32_t oy = 0;
        std::int32_t dx = 0;
        std::int32_t dy = 0;
        if (!(values >> ox >> oy >> dx >> dy))
            break;
        ++ray_count;
    }
    if (ray_count != 6) {
        std::cout << "FPGA_ERROR TRANSPORT expected six row-major ray inputs\n";
        return 1;
    }

    std::cout << "FPGA_RESULT 0 0000F210 00000000 0000002A\n"
              << "FPGA_RESULT 1 0000FFF2 00000000 00000010\n";
    return 0;
}

/** @brief Verifica orden row-major, salida de color, ciclos y códigos de error host. */
void test_renderer(const std::string& executable) {
    constants::set_image_dimensions(3, 2);
    FpgaRenderer renderer(executable);
    renderer.set_camera_pos(constants::CAMERA_ORIGIN);
    const std::vector<Vector3> frame = renderer.render_frame();

    require(renderer.get_model_name() == "fpga", "renderer model name mismatch");
    require(frame.size() == 6, "renderer did not return all frame pixels");
    require(frame[0].x == 1.0 && frame[0].y == 0.0 && frame[0].z == 0.0,
            "row-major pixel 0 did not map to circle 0");
    require(frame[1].x == 0.0 && frame[1].y == 1.0 && frame[1].z == 0.0,
            "row-major pixel 1 did not map to circle 1");
    require(frame[2].x == 0.0 && frame[2].y == 0.0 && frame[2].z == 1.0,
            "row-major pixel 2 did not map to circle 2");
    require(frame[3].x == constants::BACKGROUND_COLOR.x &&
            frame[3].y == constants::BACKGROUND_COLOR.y &&
            frame[3].z == constants::BACKGROUND_COLOR.z,
            "row-major pixel 3 did not map to the background");
    require(frame[4].x == 0.0 && frame[4].y == 0.0 && frame[4].z == 1.0,
            "partial second batch lost pixel 4");
    require(frame[5].x == constants::BACKGROUND_COLOR.x &&
            frame[5].y == constants::BACKGROUND_COLOR.y &&
            frame[5].z == constants::BACKGROUND_COLOR.z,
            "partial second batch lost pixel 5");
    require(renderer.last_hardware_cycles() == 58, "hardware cycle counts were not combined");
    require(renderer.last_jtag_latency_ms() > 0.0, "JTAG latency was not recorded");

    set_mock_error(true);
    try {
        FpgaRenderer unavailable(executable);
        unavailable.render_frame();
        throw std::runtime_error("unavailable hardware did not raise an error");
    } catch (const FpgaRendererError& error) {
        require(error.code() == FpgaErrorCode::HardwareUnavailable,
                "hardware-unavailable error code mismatch");
    }
    set_mock_error(false);

    try {
        FpgaRenderer invalid_input(executable);
        invalid_input.set_camera_pos(
            Vector2(std::numeric_limits<double>::quiet_NaN(), 0.0));
        invalid_input.render_frame();
        throw std::runtime_error("non-finite camera input did not raise an error");
    } catch (const FpgaRendererError& error) {
        require(error.code() == FpgaErrorCode::InvalidInput, "invalid-input error code mismatch");
    }
}

} // namespace

/** @brief Runs the FPGA renderer assertions or serves as the fake Quartus child process. */
int main(int argc, char* argv[]) {
    if (argc > 1)
        return run_mock_quartus(argc, argv);
    try {
        test_renderer(std::filesystem::absolute(argv[0]).string());
        std::cout << "PASS: FPGA renderer batching, ordering, cycles, and error codes\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "FAIL: " << error.what() << '\n';
        return 1;
    }
}
