#include "core/strategies/FpgaIsaBackend.h"

#include "config/raytracing_config.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <limits>
#include <memory>
#include <sstream>
#include <string_view>
#include <system_error>
#include <utility>

#ifdef _WIN32
#include <process.h>
#define DLP_POPEN _popen
#define DLP_PCLOSE _pclose
#else
#include <sys/wait.h>
#define DLP_POPEN popen
#define DLP_PCLOSE pclose
#endif

namespace {

std::string quote_shell_argument(const std::string& argument) {
#ifdef _WIN32
    std::string quoted = "\"";
    for (char character : argument) {
        if (character == '"')
            quoted += "\\\"";
        else
            quoted += character;
    }
    quoted += '"';
#else
    std::string quoted = "'";
    for (char character : argument) {
        if (character == '\'')
            quoted += "'\\''";
        else
            quoted += character;
    }
    quoted += '\'';
#endif
    return quoted;
}

std::filesystem::path make_temporary_path(const std::string& extension) {
    static std::atomic<std::uint64_t> next_id{0};
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    return std::filesystem::temp_directory_path() /
        ("dlp_fpga_isa_" + std::to_string(stamp) + "_" +
         std::to_string(next_id.fetch_add(1)) + extension);
}

class TemporaryScript {
public:
    explicit TemporaryScript(const std::string& source) : path_(make_temporary_path(".tcl")) {
        try {
            std::ofstream file(path_);
            if (!file)
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "could not create temporary Quartus Tcl script");
            file << source;
            if (!file)
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "could not write temporary Quartus Tcl script");
        } catch (...) {
            std::error_code ignored;
            std::filesystem::remove(path_, ignored);
            throw;
        }
    }

    ~TemporaryScript() {
        std::error_code ignored;
        std::filesystem::remove(path_, ignored);
    }

    const std::filesystem::path& path() const noexcept { return path_; }

private:
    std::filesystem::path path_;
};

std::string quote_tcl_word(const std::string& word) {
    std::string quoted = "\"";
    for (char character : word) {
        if (character == '\\' || character == '"' || character == '$' ||
            character == '[' || character == ']')
            quoted += '\\';
        if (character == '\n')
            quoted += "\\n";
        else
            quoted += character;
    }
    quoted += '"';
    return quoted;
}

std::string run_quartus_stp(const std::string& executable, const std::filesystem::path& script) {
    const std::string command = quote_shell_argument(executable) + " -t " +
        quote_shell_argument(script.string()) + " 2>&1";
    using Pipe = std::unique_ptr<FILE, int (*)(FILE*)>;
    Pipe process(DLP_POPEN(command.c_str(), "r"), DLP_PCLOSE);
    if (!process)
        throw FpgaRendererError(FpgaErrorCode::TransportError, "failed to launch Quartus STP");

    std::string output;
    std::array<char, 512> buffer{};
    while (std::fgets(buffer.data(), static_cast<int>(buffer.size()), process.get()))
        output += buffer.data();
    const int status = DLP_PCLOSE(process.release());
#ifdef _WIN32
    const bool success = status == 0;
#else
    const bool success = status != -1 && WIFEXITED(status) && WEXITSTATUS(status) == 0;
#endif
    if (!success) {
        const auto error_line = output.find("FPGA_ERROR ");
        if (error_line != std::string::npos) {
            const auto code_start = error_line + std::string_view("FPGA_ERROR ").size();
            const auto code_end = output.find(' ', code_start);
            const std::string error_code = output.substr(code_start, code_end - code_start);
            const auto message_start = code_end == std::string::npos ? code_end : code_end + 1;
            const auto message_end = message_start == std::string::npos
                ? message_start
                : output.find('\n', message_start);
            const std::string message = message_start == std::string::npos
                ? output
                : output.substr(message_start, message_end - message_start);
            if (error_code == "NO_HARDWARE" || error_code == "NO_DEVICE")
                throw FpgaRendererError(FpgaErrorCode::HardwareUnavailable, message);
            if (error_code == "MAILBOX_TIMEOUT")
                throw FpgaRendererError(FpgaErrorCode::MailboxTimeout, message);
            if (error_code == "ACCELERATOR_TIMEOUT")
                throw FpgaRendererError(FpgaErrorCode::AcceleratorTimeout, message);
            if (error_code == "PROTOCOL_ERROR")
                throw FpgaRendererError(FpgaErrorCode::ProtocolError, message);
        }
        throw FpgaRendererError(
            FpgaErrorCode::TransportError,
            "Quartus STP failed" + (output.empty() ? std::string{} : ": " + output));
    }
    return output;
}

void append_jtag_helpers(std::ostringstream& script, std::int64_t timeout_ms) {
    script
        << "set IR_WRITE 1\n"
        << "set IR_READ_DATA 2\n"
        << "set IR_STATUS 3\n"
        << "set IR_SET_ADDRESS 4\n"
        << "set IR_READ_REQUEST 5\n"
        << "set zero_hex \"00000000\"\n"
        << "set timeout_polls " << timeout_ms << "\n"
        << "proc bits32 {value} { return [format \"%032b\" [expr {$value & 0xFFFFFFFF}]] }\n"
        << "proc read_mailbox_ready {} {\n"
        << "  global IR_STATUS\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_STATUS -no_captured_ir_value\n"
        << "  set ready [device_virtual_dr_shift -instance_index 0 -length 1 -dr_value 0 -value_in_hex]\n"
        << "  return [expr 0x$ready]\n"
        << "}\n"
        << "proc wait_mailbox {phase} {\n"
        << "  global timeout_polls\n"
        << "  for {set attempt 0} {$attempt < $timeout_polls} {incr attempt} {\n"
        << "    if {[read_mailbox_ready]} { return }\n"
        << "    after 1\n"
        << "  }\n"
        << "  set ::fpga_error_code MAILBOX_TIMEOUT\n"
        << "  error \"Virtual JTAG mailbox timeout: $phase\"\n"
        << "}\n"
        << "proc select_register {address} {\n"
        << "  global IR_SET_ADDRESS\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_SET_ADDRESS -no_captured_ir_value\n"
        << "  device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 $address] -no_captured_dr_value\n"
        << "}\n"
        << "proc write_register {address value} {\n"
        << "  global IR_WRITE\n"
        << "  wait_mailbox \"before register write\"\n"
        << "  select_register $address\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_WRITE -no_captured_ir_value\n"
        << "  device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 $value] -no_captured_dr_value\n"
        << "  wait_mailbox \"register write acknowledgement\"\n"
        << "}\n"
        << "proc read_register {address} {\n"
        << "  global IR_READ_REQUEST IR_READ_DATA zero_hex\n"
        << "  wait_mailbox \"before register read\"\n"
        << "  select_register $address\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_READ_REQUEST -no_captured_ir_value\n"
        << "  device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 0] -no_captured_dr_value\n"
        << "  wait_mailbox \"register read acknowledgement\"\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_READ_DATA -no_captured_ir_value\n"
        << "  set value [device_virtual_dr_shift -instance_index 0 -length 32 -dr_value $zero_hex -value_in_hex]\n"
        << "  return [expr 0x$value]\n"
        << "}\n"
        << "proc fail_if_protocol {status phase} {\n"
        << "  if {$status & 8} {\n"
        << "    set ::fpga_error_code PROTOCOL_ERROR\n"
        << "    error \"FPGA protocol_error during $phase (status 0x[format %08X $status]).\"\n"
        << "  }\n"
        << "}\n"
        << "proc ensure_idle {phase} {\n"
        << "  set status [read_register 7]\n"
        << "  fail_if_protocol $status $phase\n"
        << "  if {$status & 1} {\n"
        << "    set ::fpga_error_code PROTOCOL_ERROR\n"
        << "    error \"FPGA is busy during $phase.\"\n"
        << "  }\n"
        << "}\n";
}

void validate_instructions(const std::vector<FpgaIsaInstruction>& instructions) {
    std::size_t cursor = 0;
    if (instructions.empty() || instructions[cursor++].opcode != FpgaIsaOpcode::LoadScene)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "ISA stream must begin with LOAD_SCENE");

    std::size_t batch_count = 0;
    while (cursor < instructions.size()) {
        if (cursor + 5 > instructions.size() ||
            instructions[cursor].opcode != FpgaIsaOpcode::LoadRays ||
            instructions[cursor + 1].opcode != FpgaIsaOpcode::ConfigureBatch ||
            instructions[cursor + 2].opcode != FpgaIsaOpcode::ExecuteBatch ||
            instructions[cursor + 3].opcode != FpgaIsaOpcode::ReadStatus ||
            instructions[cursor + 4].opcode != FpgaIsaOpcode::ReadOutput)
            throw FpgaRendererError(
                FpgaErrorCode::InvalidInput, "malformed ISA batch instruction sequence");

        const auto& rays = instructions[cursor].rays;
        const auto batch_size = instructions[cursor + 1].argument;
        if (rays.empty() || rays.size() > 4 || batch_size == 0 || batch_size > 4 ||
            batch_size != rays.size())
            throw FpgaRendererError(
                FpgaErrorCode::InvalidInput, "CFG_BATCH must match 1..4 loaded rays");
        ++batch_count;
        cursor += 5;
    }
    if (batch_count == 0)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "ISA stream contains no batches");
}

std::uint64_t parse_hex64(const std::string& text) {
    try {
        std::size_t parsed = 0;
        const auto value = std::stoull(text, &parsed, 16);
        if (parsed != text.size())
            throw std::invalid_argument("trailing characters");
        return value;
    } catch (const std::exception&) {
        throw FpgaRendererError(FpgaErrorCode::TransportError, "invalid hexadecimal FPGA result");
    }
}

std::uint32_t parse_hex32(const std::string& text) {
    const auto value = parse_hex64(text);
    if (value > std::numeric_limits<std::uint32_t>::max())
        throw FpgaRendererError(FpgaErrorCode::TransportError, "FPGA result exceeds 32 bits");
    return static_cast<std::uint32_t>(value);
}

FpgaIsaExecutionResult parse_jtag_results(const std::string& output, std::size_t batch_count) {
    FpgaIsaExecutionResult result;
    result.batches.resize(batch_count);
    std::vector<bool> statuses(batch_count, false);
    std::vector<bool> outputs(batch_count, false);
    std::istringstream lines(output);
    std::string line;
    while (std::getline(lines, line)) {
        if (line.rfind("FPGA_STATUS ", 0) == 0) {
            std::istringstream fields(line.substr(12));
            std::size_t index = 0;
            std::string status_hex, cycles_hi_hex, cycles_lo_hex;
            if (!(fields >> index >> status_hex >> cycles_hi_hex >> cycles_lo_hex) ||
                index >= batch_count || statuses[index])
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "malformed or duplicate FPGA status record");
            const auto cycles_hi = parse_hex32(cycles_hi_hex);
            const auto cycles_lo = parse_hex32(cycles_lo_hex);
            result.batches[index].status = parse_hex32(status_hex);
            result.batches[index].hardware_cycles =
                (static_cast<std::uint64_t>(cycles_hi) << 32) | cycles_lo;
            statuses[index] = true;
        } else if (line.rfind("FPGA_RESULT ", 0) == 0) {
            std::istringstream fields(line.substr(12));
            std::size_t index = 0;
            std::string hit_mask_hex, word_hex;
            if (!(fields >> index >> hit_mask_hex >> word_hex) ||
                index >= batch_count || outputs[index])
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "malformed or duplicate FPGA output record");
            result.batches[index].hit_mask = parse_hex32(hit_mask_hex);
            result.batches[index].output_word =
                parse_hex32(word_hex);
            outputs[index] = true;
        }
    }
    for (std::size_t i = 0; i < batch_count; ++i) {
        if (!statuses[i] || !outputs[i])
            throw FpgaRendererError(
                FpgaErrorCode::TransportError, "Quartus output omitted status or output records");
        if ((result.batches[i].status & 8U) != 0)
            throw FpgaRendererError(FpgaErrorCode::ProtocolError, "FPGA reported protocol_error");
        if ((result.batches[i].status & 1U) != 0 || (result.batches[i].status & 2U) == 0)
            throw FpgaRendererError(
                FpgaErrorCode::AcceleratorTimeout, "FPGA status did not indicate completed batch");
    }
    return result;
}

std::uint32_t mock_output_word(const FpgaIsaScene& scene, const std::vector<FpgaIsaRay>& rays) {
    constexpr double q_scale = 65536.0;
    std::uint32_t output = 0;
    for (std::size_t lane = 0; lane < rays.size(); ++lane) {
        const auto& ray = rays[lane];
        const double ox = static_cast<double>(ray.origin_x) / q_scale;
        const double oy = static_cast<double>(ray.origin_y) / q_scale;
        const double dx = static_cast<double>(ray.direction_x) / q_scale;
        const double dy = static_cast<double>(ray.direction_y) / q_scale;
        const double a = dx * dx + dy * dy;
        double best_t = std::numeric_limits<double>::infinity();
        std::uint32_t winner = 0xF;
        for (std::size_t circle = 0; circle < 3; ++circle) {
            const double ocx = ox - static_cast<double>(scene.center_x[circle]) / q_scale;
            const double ocy = oy - static_cast<double>(scene.center_y[circle]) / q_scale;
            const double r2 = static_cast<double>(scene.radius_squared[circle]) / q_scale;
            const double b = 2.0 * (dx * ocx + dy * ocy);
            const double c = ocx * ocx + ocy * ocy - r2;
            const double discriminant = b * b - 4.0 * a * c;
            if (a <= 0.0 || b >= 0.0 || c <= 0.0 || discriminant < 0.0)
                continue;
            const double t = (-b - std::sqrt(discriminant)) / (2.0 * a);
            if (t > 0.0 && t < best_t) {
                best_t = t;
                winner = static_cast<std::uint32_t>(circle);
            }
        }
        output |= winner << (lane * 4);
    }
    return output;
}

bool same_scene(const FpgaIsaScene& lhs, const FpgaIsaScene& rhs) {
    return lhs.center_x == rhs.center_x && lhs.center_y == rhs.center_y &&
        lhs.radius_squared == rhs.radius_squared;
}

} // namespace

FpgaRendererError::FpgaRendererError(FpgaErrorCode code, const std::string& message)
    : std::runtime_error(message), code_(code) {}

FpgaErrorCode FpgaRendererError::code() const noexcept {
    return code_;
}

JTagBackend::JTagBackend(std::string quartus_stp) : quartus_stp_(std::move(quartus_stp)) {
    if (quartus_stp_.empty()) {
        if (const char* configured = std::getenv("DLP_QUARTUS_STP"))
            quartus_stp_ = configured;
        else
            quartus_stp_ = "quartus_stp";
    }
}

FpgaIsaExecutionResult JTagBackend::execute(
    const std::vector<FpgaIsaInstruction>& instructions,
    std::chrono::milliseconds timeout) {
    if (timeout.count() <= 0)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA timeout must be positive");
    validate_instructions(instructions);

    const auto timeout_polls = std::clamp<std::int64_t>(
        timeout.count(), 1, std::numeric_limits<int>::max());
    std::ostringstream script;
    script << "set ::fpga_error_code TRANSPORT\n";
    append_jtag_helpers(script, timeout_polls);
    script
        << "if {[catch {\n"
        << "  set hardware_names [get_hardware_names]\n"
        << "  if {[llength $hardware_names] == 0} {\n"
        << "    set ::fpga_error_code NO_HARDWARE\n"
        << "    error \"No JTAG hardware found; connect the DE1-SoC USB-Blaster.\"\n"
        << "  }\n"
        << "  set hardware_name [lindex $hardware_names 0]\n"
        << "  set device_names [get_device_names -hardware_name $hardware_name]\n"
        << "  set device_name \"\"\n"
        << "  foreach candidate $device_names {\n"
        << "    if {[string match \"*5CSE*\" $candidate]} { set device_name $candidate; break }\n"
        << "  }\n"
        << "  if {$device_name eq \"\"} {\n"
        << "    set ::fpga_error_code NO_DEVICE\n"
        << "    error \"Cyclone V 5CSE device not found on $hardware_name.\"\n"
        << "  }\n"
        << "  open_device -hardware_name $hardware_name -device_name $device_name\n"
        << "  device_lock -timeout 10000\n"
        << "  set batch_index 0\n"
        << "  set status 0\n"
        << "  set cycles_hi 0\n"
        << "  set cycles_lo 0\n"
        << "  set initial_status [read_register 7]\n"
        << "  if {$initial_status & 1} { set ::fpga_error_code PROTOCOL_ERROR; error \"FPGA is busy at frame start.\" }\n"
        << "  if {$initial_status & 8} { write_register 7 6 }\n";

    for (const auto& instruction : instructions) {
        switch (instruction.opcode) {
            case FpgaIsaOpcode::LoadScene: {
                script << "  ensure_idle LOAD_SCENE\n"
                       << "  write_register 52 1\n";
                if (!scene_loaded_ || !same_scene(instruction.scene, loaded_scene_)) {
                    for (std::size_t i = 0; i < 3; ++i) {
                        script << "  write_register " << (29 + i) << ' '
                               << instruction.scene.center_x[i] << "\n"
                               << "  write_register " << (32 + i) << ' '
                               << instruction.scene.center_y[i] << "\n"
                               << "  write_register " << (35 + i) << ' '
                               << instruction.scene.radius_squared[i] << "\n";
                    }
                }
                script << "  fail_if_protocol [read_register 7] LOAD_SCENE\n";
                break;
            }
            case FpgaIsaOpcode::LoadRays:
                script << "  ensure_idle LOAD_RAYS\n"
                       << "  write_register 52 2\n";
                for (std::size_t lane = 0; lane < instruction.rays.size(); ++lane) {
                    const auto& ray = instruction.rays[lane];
                    script << "  write_register " << (13 + lane) << ' ' << ray.origin_x << "\n"
                           << "  write_register " << (17 + lane) << ' ' << ray.origin_y << "\n"
                           << "  write_register " << (21 + lane) << ' ' << ray.direction_x << "\n"
                           << "  write_register " << (25 + lane) << ' ' << ray.direction_y << "\n";
                }
                script << "  fail_if_protocol [read_register 7] LOAD_RAYS\n";
                break;
            case FpgaIsaOpcode::ConfigureBatch:
                script << "  ensure_idle CFG_BATCH\n"
                       << "  write_register 52 " << ((instruction.argument << 8) | 6U) << "\n"
                       << "  set configured_batch [read_register 12]\n"
                       << "  fail_if_protocol [read_register 7] CFG_BATCH\n"
                       << "  if {$configured_batch != " << static_cast<unsigned>(instruction.argument)
                       << "} { set ::fpga_error_code PROTOCOL_ERROR; error \"CFG_BATCH was not accepted.\" }\n";
                break;
            case FpgaIsaOpcode::ExecuteBatch:
                script << "  ensure_idle EXEC_BATCH\n"
                       << "  write_register 7 6\n"
                       << "  write_register 52 3\n"
                       << "  set completed 0\n"
                       << "  for {set attempt 0} {$attempt < " << timeout_polls << "} {incr attempt} {\n"
                       << "    set status [read_register 7]\n"
                       << "    fail_if_protocol $status EXEC_BATCH\n"
                       << "    if {(($status & 2) != 0) && (($status & 1) == 0)} { set completed 1; break }\n"
                       << "    after 1\n"
                       << "  }\n"
                       << "  if {!$completed} { set ::fpga_error_code ACCELERATOR_TIMEOUT; error \"FPGA batch timed out.\" }\n";
                break;
            case FpgaIsaOpcode::ReadStatus:
                script << "  write_register 52 4\n"
                       << "  set status [read_register 7]\n"
                       << "  fail_if_protocol $status READ_STATUS\n"
                       << "  set cycles_lo [read_register 10]\n"
                       << "  set cycles_hi [read_register 11]\n"
                       << "  puts [format \"FPGA_STATUS %d %08X %08X %08X\" $batch_index $status $cycles_hi $cycles_lo]\n";
                break;
            case FpgaIsaOpcode::ReadOutput:
                script << "  write_register 52 5\n"
                       << "  set output_mask [read_register 38]\n"
                       << "  set output_word [read_register 47]\n"
                       << "  puts [format \"FPGA_RESULT %d %08X %08X\" $batch_index $output_mask $output_word]\n"
                       << "  incr batch_index\n";
                break;
        }
    }
    script
        << "  device_unlock\n"
        << "  close_device\n"
        << "} message]} {\n"
        << "  puts \"FPGA_ERROR $::fpga_error_code $message\"\n"
        << "  catch {device_unlock}\n"
        << "  catch {close_device}\n"
        << "  exit 1\n"
        << "}\n";

    const auto started = std::chrono::steady_clock::now();
    TemporaryScript temporary_script(script.str());
    const std::string output = run_quartus_stp(quartus_stp_, temporary_script.path());
    std::size_t batch_count = 0;
    for (const auto& instruction : instructions)
        batch_count += instruction.opcode == FpgaIsaOpcode::ReadOutput ? 1U : 0U;
    auto result = parse_jtag_results(output, batch_count);
    result.transport_latency_ms = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - started).count();
    scene_loaded_ = true;
    loaded_scene_ = instructions.front().scene;
    return result;
}

MockBackend::MockBackend(FpgaMockFault fault) : fault_(fault) {}

FpgaIsaExecutionResult MockBackend::execute(
    const std::vector<FpgaIsaInstruction>& instructions,
    std::chrono::milliseconds timeout) {
    if (timeout.count() <= 0)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA timeout must be positive");
    last_instructions_ = instructions;
    validate_instructions(instructions);
    switch (fault_) {
        case FpgaMockFault::Busy:
        case FpgaMockFault::ProtocolError:
            throw FpgaRendererError(FpgaErrorCode::ProtocolError, "mock FPGA reported protocol_error");
        case FpgaMockFault::MailboxTimeout:
            throw FpgaRendererError(FpgaErrorCode::MailboxTimeout, "mock mailbox timed out");
        case FpgaMockFault::AcceleratorTimeout:
            throw FpgaRendererError(FpgaErrorCode::AcceleratorTimeout, "mock accelerator timed out");
        case FpgaMockFault::None:
            break;
    }

    FpgaIsaExecutionResult result;
    const FpgaIsaScene& scene = instructions.front().scene;
    for (std::size_t cursor = 1; cursor < instructions.size(); cursor += 5) {
        const auto& rays = instructions[cursor].rays;
        FpgaIsaBatchResult batch;
        batch.output_word = mock_output_word(scene, rays);
        for (std::size_t lane = 0; lane < rays.size(); ++lane) {
            if (((batch.output_word >> (lane * 4)) & 0xFU) != 0xFU)
                batch.hit_mask |= 1U << lane;
        }
        batch.hardware_cycles = 58U + 12U * rays.size();
        batch.status = 2U;
        result.batches.push_back(batch);
    }
    return result;
}

const std::vector<FpgaIsaInstruction>& MockBackend::last_instructions() const noexcept {
    return last_instructions_;
}

