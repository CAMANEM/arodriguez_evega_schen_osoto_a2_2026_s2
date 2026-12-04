#include "core/strategies/FpgaRenderer.h"

#include "config/raytracing_config.hpp"
#include "geometry/PixelKernel.h"

#include <array>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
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

/** @brief Simula `quartus_stp -t` validando el flujo ISA de dos lotes. */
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
    const std::string generated_script = source.str();
    const std::vector<std::string> required{
        "write_register 12 4", "write_register 12 2", "write_register 7 6",
        "write_register 7 1", "write_register 13", "write_register 14",
        "write_register 15", "write_register 16", "write_register 52 3",
        "write_register 53 2", "write_register 54", "write_register 55",
        "write_register 56", "read_register 38", "read_register 47"
    };
    std::string missing;
    for (const auto& token : required) {
        if (generated_script.find(token) == std::string::npos)
            missing += " " + token;
    }
    if (!script || !missing.empty()) {
        std::cout << "FPGA_ERROR TRANSPORT generated batch script is invalid:" << missing << '\n';
        return 1;
    }

    std::cout << "FPGA_STATUS 0 00000002 00000000 0000002A\n"
              << "FPGA_STATUS 1 00000002 00000000 00000010\n"
    << "FPGA_RESULT 0 00000007 0000F210\n"
    << "FPGA_RESULT 1 00000001 0000FFF2\n";
    return 0;
}

/** @brief Verifica orden row-major, salida de color, ciclos y códigos de error host. */
void test_renderer(const std::string& executable) {
    constants::set_image_dimensions(3, 2);
    FpgaRenderer renderer(executable);
    renderer.set_camera_pos(constants::CAMERA_ORIGIN);
    const std::vector<Vector3> frame = renderer.render_frame();

    require(renderer.get_model_name() == "fpga", "renderer model name mismatch");
    require(renderer.get_parallelism_units() == 2,
            "renderer did not report both FPGA ray lanes");
    require(renderer.get_parallelism_unit() == "FPGA ray lanes",
            "renderer reported an incorrect FPGA parallelism unit");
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

void test_mock_batches_and_faults() {
    FpgaRenderer four_lane_metadata(std::make_shared<MockBackend>(),
                                    std::chrono::seconds(30), 4);
    require(four_lane_metadata.get_parallelism_units() == 4,
            "four-lane renderer metadata did not preserve the requested lane count");

    try {
        FpgaRenderer invalid_lane_count(std::make_shared<MockBackend>(),
                                        std::chrono::seconds(30), 3);
        throw std::runtime_error("unsupported FPGA lane count was accepted");
    } catch (const FpgaRendererError& error) {
        require(error.code() == FpgaErrorCode::InvalidInput,
                "unsupported FPGA lane count returned the wrong error");
    }

    for (std::size_t count = 1; count <= 5; ++count) {
        constants::set_image_dimensions(1, static_cast<int>(count));
        auto backend = std::make_shared<MockBackend>();
        FpgaRenderer renderer(backend);
        renderer.set_camera_pos(constants::CAMERA_ORIGIN);
        const auto frame = renderer.render_frame();
        require(frame.size() == count, "mock backend returned an incorrect frame size");

        const auto& instructions = backend->last_instructions();
        require(instructions.front().opcode == FpgaIsaOpcode::LoadScene,
                "mock instruction stream did not begin with LOAD_SCENE");
        require(instructions.front().scene.circles.size() == FPGA_MAX_OBJECTS - 1,
                "default scene did not preserve its three circle descriptors");
        std::size_t ray_cursor = 0;
        std::vector<std::uint8_t> batch_sizes;
        for (std::size_t cursor = 1; cursor < instructions.size(); cursor += 5) {
            require(instructions[cursor].opcode == FpgaIsaOpcode::LoadRays,
                    "mock instruction stream omitted LOAD_RAYS");
            require(instructions[cursor + 1].opcode == FpgaIsaOpcode::ConfigureBatch &&
                    instructions[cursor + 2].opcode == FpgaIsaOpcode::ExecuteBatch &&
                    instructions[cursor + 3].opcode == FpgaIsaOpcode::ReadStatus &&
                    instructions[cursor + 4].opcode == FpgaIsaOpcode::ReadOutput,
                    "mock batch did not issue all five ISA operations");
            require(instructions[cursor].rays.size() <= 4,
                    "mock batch exceeded the four-ray hardware capacity");
            batch_sizes.push_back(instructions[cursor + 1].argument);
            ray_cursor += instructions[cursor].rays.size();
        }
        require(ray_cursor == count, "mock batching lost row-major rays");
        if (count == 5)
            require(batch_sizes.size() == 2 && batch_sizes[0] == 4 && batch_sizes[1] == 1,
                    "five rays were not split into a 4+1 batch sequence");
        else
            require(batch_sizes.size() == 1 && batch_sizes[0] == count,
                    "partial batch size was not preserved");
    }

    constants::set_image_dimensions(3, 2);
    FpgaRenderer mock_renderer(std::make_shared<MockBackend>());
    mock_renderer.set_camera_pos(constants::CAMERA_ORIGIN);
    const auto mock_frame = mock_renderer.render_frame();
    const std::array<Vector3, 6> expected_frame{{
        {1.0, 1.0, 1.0}, {1.0, 0.0, 0.0}, {0.0, 0.0, 1.0},
        {1.0, 1.0, 1.0}, {1.0, 1.0, 1.0}, {1.0, 1.0, 1.0}
    }};
    require(mock_frame.size() == expected_frame.size(), "mock RGB frame size mismatch");
    for (std::size_t pixel = 0; pixel < expected_frame.size(); ++pixel) {
        require(mock_frame[pixel].x == expected_frame[pixel].x &&
                mock_frame[pixel].y == expected_frame[pixel].y &&
                mock_frame[pixel].z == expected_frame[pixel].z,
                "mock frame did not reconstruct row-major RGB output at pixel " +
                    std::to_string(pixel) + ": " + std::to_string(mock_frame[pixel].x) + "," +
                    std::to_string(mock_frame[pixel].y) + "," +
                    std::to_string(mock_frame[pixel].z));
    }
    PixelKernel sequential_baseline;
    sequential_baseline.set_camera_pos(constants::CAMERA_ORIGIN);
    for (int y = 0; y < constants::IMAGE_HEIGHT; ++y) {
        for (int x = 0; x < constants::IMAGE_WIDTH; ++x) {
            const std::size_t pixel =
                static_cast<std::size_t>(y) * constants::IMAGE_WIDTH + x;
            const Vector3 expected = sequential_baseline.compute(x, y);
            require(mock_frame[pixel].x == expected.x &&
                    mock_frame[pixel].y == expected.y &&
                    mock_frame[pixel].z == expected.z,
                    "mock FPGA frame diverged from sequential baseline at pixel " +
                        std::to_string(pixel));
        }
    }

    constants::set_image_dimensions(2, 1);
    auto four_object_backend = std::make_shared<MockBackend>();
    FpgaRenderer four_object_renderer(four_object_backend);
    four_object_renderer.set_camera_pos(Vector2(0.0, 0.0));
    four_object_renderer.set_scene({
        Circle(Vector2(20.0, 20.0), 0.0, Vector3(1.0, 0.0, 0.0)),
        Circle(Vector2(30.0, 30.0), 0.0, Vector3(0.0, 1.0, 0.0)),
        Circle(Vector2(40.0, 40.0), 0.0, Vector3(0.0, 0.0, 1.0)),
        Circle(Vector2(0.0, 2.0), 0.5, Vector3(1.0, 0.0, 1.0))
    });
    const auto four_object_frame = four_object_renderer.render_frame();
    require(four_object_backend->last_instructions().front().scene.circles.size() == 4,
            "custom four-object scene was not passed to the backend");
    require(four_object_frame[1].x == 1.0 && four_object_frame[1].y == 0.0 &&
            four_object_frame[1].z == 1.0,
            "fourth object hit did not map to its configured color");

    for (std::size_t object_count = 1; object_count <= 2; ++object_count) {
        auto backend = std::make_shared<MockBackend>();
        FpgaRenderer renderer(backend);
        std::vector<Circle> circles;
        for (std::size_t object = 0; object < object_count; ++object)
            circles.emplace_back(Vector2(10.0 + static_cast<double>(object), 10.0), 0.5,
                                 Vector3(1.0, 1.0, 1.0));
        renderer.set_scene(std::move(circles));
        renderer.render_frame();
        require(backend->last_instructions().front().scene.circles.size() == object_count,
                "custom scene size was not preserved by the host backend");
    }

    try {
        four_object_renderer.set_scene(std::vector<Circle>(FPGA_MAX_OBJECTS + 1,
            Circle(Vector2(0.0, 1.0), 0.5, Vector3(1.0, 1.0, 1.0))));
        throw std::runtime_error("scene larger than FPGA capacity was accepted");
    } catch (const FpgaRendererError& error) {
        require(error.code() == FpgaErrorCode::InvalidInput,
                    "oversized scene returned the wrong error code");
    }
    try {
        four_object_renderer.set_scene({});
        throw std::runtime_error("empty FPGA scene was accepted");
    } catch (const FpgaRendererError& error) {
        require(error.code() == FpgaErrorCode::InvalidInput,
                    "empty scene returned the wrong error code");
    }

    const std::array<std::pair<FpgaMockFault, FpgaErrorCode>, 4> faults{{
        {FpgaMockFault::Busy, FpgaErrorCode::ProtocolError},
        {FpgaMockFault::ProtocolError, FpgaErrorCode::ProtocolError},
        {FpgaMockFault::MailboxTimeout, FpgaErrorCode::MailboxTimeout},
        {FpgaMockFault::AcceleratorTimeout, FpgaErrorCode::AcceleratorTimeout}
    }};
    constants::set_image_dimensions(1, 1);
    for (const auto& fault : faults) {
        try {
            FpgaRenderer renderer(std::make_shared<MockBackend>(fault.first));
            renderer.render_frame();
            throw std::runtime_error("mock fault did not raise an FPGA error");
        } catch (const FpgaRendererError& error) {
            require(error.code() == fault.second, "mock fault returned the wrong error code");
        }
    }

    for (std::uint8_t invalid_size : {std::uint8_t{0}, std::uint8_t{5}}) {
        MockBackend invalid_batch;
        std::vector<FpgaIsaInstruction> invalid_stream(6);
        invalid_stream[0].opcode = FpgaIsaOpcode::LoadScene;
        invalid_stream[0].scene.circles.push_back({0, 0, 65536});
        invalid_stream[1].opcode = FpgaIsaOpcode::LoadRays;
        invalid_stream[1].rays.resize(1);
        invalid_stream[2].opcode = FpgaIsaOpcode::ConfigureBatch;
        invalid_stream[2].argument = invalid_size;
        invalid_stream[3].opcode = FpgaIsaOpcode::ExecuteBatch;
        invalid_stream[4].opcode = FpgaIsaOpcode::ReadStatus;
        invalid_stream[5].opcode = FpgaIsaOpcode::ReadOutput;
        try {
            invalid_batch.execute(invalid_stream, std::chrono::seconds(1));
            throw std::runtime_error("invalid CFG_BATCH was accepted by the mock backend");
        } catch (const FpgaRendererError& error) {
            require(error.code() == FpgaErrorCode::InvalidInput,
                    "invalid CFG_BATCH returned the wrong error code");
        }
    }
}

} // namespace

/** @brief Runs the FPGA renderer assertions or serves as the fake Quartus child process. */
int main(int argc, char* argv[]) {
    if (argc > 1)
        return run_mock_quartus(argc, argv);
    try {
        test_renderer(std::filesystem::absolute(argv[0]).string());
        test_mock_batches_and_faults();
        std::cout << "PASS: FPGA ISA, mock batches, JTAG transport, and error codes\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "FAIL: " << error.what() << '\n';
        return 1;
    }
}
