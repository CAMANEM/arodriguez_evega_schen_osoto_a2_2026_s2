#pragma once

#include <array>
#include <chrono>
#include <cstdint>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

enum class FpgaErrorCode {
    InvalidInput,
    HardwareUnavailable,
    MailboxTimeout,
    AcceleratorTimeout,
    ProtocolError,
    TransportError
};

class FpgaRendererError : public std::runtime_error {
public:
    FpgaRendererError(FpgaErrorCode code, const std::string& message);
    FpgaErrorCode code() const noexcept;

private:
    FpgaErrorCode code_;
};

// Host-side semantic commands; JTagBackend translates them to register accesses.
enum class FpgaIsaOpcode : std::uint8_t {
    LoadScene = 0x01,
    LoadRays = 0x02,
    ExecuteBatch = 0x03,
    ReadStatus = 0x04,
    ReadOutput = 0x05,
    ConfigureBatch = 0x06
};

struct FpgaIsaScene {
    std::array<std::int32_t, 3> center_x{};
    std::array<std::int32_t, 3> center_y{};
    std::array<std::int32_t, 3> radius_squared{};
};

struct FpgaIsaRay {
    std::int32_t origin_x = 0;
    std::int32_t origin_y = 0;
    std::int32_t direction_x = 0;
    std::int32_t direction_y = 0;
};

struct FpgaIsaInstruction {
    FpgaIsaOpcode opcode = FpgaIsaOpcode::ReadStatus;
    std::uint8_t argument = 0;
    FpgaIsaScene scene{};
    std::vector<FpgaIsaRay> rays;
};

struct FpgaIsaBatchResult {
    std::uint32_t hit_mask = 0;
    std::uint32_t output_word = 0;
    std::uint64_t hardware_cycles = 0;
    std::uint32_t status = 0;
};

struct FpgaIsaExecutionResult {
    std::vector<FpgaIsaBatchResult> batches;
    double transport_latency_ms = 0.0;
};

class FpgaIsaBackend {
public:
    virtual ~FpgaIsaBackend() = default;

    virtual FpgaIsaExecutionResult execute(
        const std::vector<FpgaIsaInstruction>& instructions,
        std::chrono::milliseconds timeout) = 0;
};

class JTagBackend final : public FpgaIsaBackend {
public:
    explicit JTagBackend(std::string quartus_stp = {});
    FpgaIsaExecutionResult execute(
        const std::vector<FpgaIsaInstruction>& instructions,
        std::chrono::milliseconds timeout) override;

private:
    std::string quartus_stp_;
    bool scene_loaded_ = false;
    FpgaIsaScene loaded_scene_{};
};

enum class FpgaMockFault {
    None,
    Busy,
    ProtocolError,
    MailboxTimeout,
    AcceleratorTimeout
};

class MockBackend final : public FpgaIsaBackend {
public:
    explicit MockBackend(FpgaMockFault fault = FpgaMockFault::None);
    FpgaIsaExecutionResult execute(
        const std::vector<FpgaIsaInstruction>& instructions,
        std::chrono::milliseconds timeout) override;

    const std::vector<FpgaIsaInstruction>& last_instructions() const noexcept;

private:
    FpgaMockFault fault_;
    std::vector<FpgaIsaInstruction> last_instructions_;
};

