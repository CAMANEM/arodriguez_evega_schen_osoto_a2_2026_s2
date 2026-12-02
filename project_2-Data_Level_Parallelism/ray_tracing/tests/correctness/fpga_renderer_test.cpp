#include "core/strategies/FpgaRenderer.h"

#include "config/raytracing_config.hpp"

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
        "write_register 52 1", "write_register 52 2", "write_register 52 3",
        "write_register 52 4", "write_register 52 5", "write_register 52 518",
        "write_register 52 1030", "write_register 13", "write_register 14",
        "write_register 15", "write_register 16", "read_register 38", "read_register 47"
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

void test_opcode_consistency() {
#ifndef DLP_ISA_SVH_PATH
#error DLP_ISA_SVH_PATH must point to the SystemVerilog opcode definitions
#endif
    std::ifstream definitions(DLP_ISA_SVH_PATH);
    require(static_cast<bool>(definitions), "could not read SystemVerilog opcode definitions");
    const std::vector<std::pair<std::string, std::uint8_t>> opcodes{
        {"ISA_SET_SCENE", static_cast<std::uint8_t>(FpgaIsaOpcode::LoadScene)},
        {"ISA_LOAD_BUFFER", static_cast<std::uint8_t>(FpgaIsaOpcode::LoadRays)},
        {"ISA_EXEC_BATCH", static_cast<std::uint8_t>(FpgaIsaOpcode::ExecuteBatch)},
        {"ISA_READ_STATUS", static_cast<std::uint8_t>(FpgaIsaOpcode::ReadStatus)},
        {"ISA_READ_OUTPUT", static_cast<std::uint8_t>(FpgaIsaOpcode::ReadOutput)},
        {"ISA_CFG_BATCH", static_cast<std::uint8_t>(FpgaIsaOpcode::ConfigureBatch)}
    };
    std::ostringstream contents;
    contents << definitions.rdbuf();
    for (const auto& opcode : opcodes) {
        const char* digits = "0123456789ABCDEF";
        const std::string value{
            digits[(opcode.second >> 4) & 0xF], digits[opcode.second & 0xF]};
        std::istringstream lines(contents.str());
        std::string line;
        bool matches = false;
        while (std::getline(lines, line)) {
            if (line.rfind("`define " + opcode.first, 0) == 0 &&
                line.find("8'h" + value) != std::string::npos)
                matches = true;
        }
        require(matches,
                "C++ opcode does not match the SystemVerilog ISA definition: " + opcode.first);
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
        test_opcode_consistency();
        std::cout << "PASS: FPGA ISA, mock batches, JTAG transport, and error codes\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "FAIL: " << error.what() << '\n';
        return 1;
    }
}
