#include "core/strategies/FpgaRenderer.h"

#include "config/raytracing_config.hpp"
#include "geometry/Ray.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iomanip>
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

/** @brief Convierte un valor real a Q16.16 y rechaza valores no representables. */
std::int32_t to_q16_16(double value, const std::string& field) {
    constexpr double scale = 65536.0;
    if (!std::isfinite(value))
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, field + " is not finite");

    const double scaled = std::round(value * scale);
    if (scaled < static_cast<double>(std::numeric_limits<std::int32_t>::min()) ||
        scaled > static_cast<double>(std::numeric_limits<std::int32_t>::max()))
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, field + " is outside Q16.16 range");
    return static_cast<std::int32_t>(scaled);
}

/** @brief Escapa un argumento de proceso para el shell del sistema operativo. */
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
    return quoted;
#else
    std::string quoted = "'";
    for (char character : argument) {
        if (character == '\'')
            quoted += "'\\''";
        else
            quoted += character;
    }
    quoted += '\'';
    return quoted;
#endif
}

/** @brief Genera una ruta temporal exclusiva con la extensión solicitada. */
std::filesystem::path make_temporary_path(const std::string& extension) {
    static std::atomic<std::uint64_t> next_id{0};
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    return std::filesystem::temp_directory_path() /
        ("dlp_fpga_jtag_" + std::to_string(stamp) + "_" +
         std::to_string(next_id.fetch_add(1)) + extension);
}

/** @brief Guarda un script Tcl temporal y elimina el archivo al salir de alcance. */
class TemporaryScript {
public:
    /** @brief Escribe el script proporcionado en una ruta temporal única. */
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

    /** @brief Elimina el archivo temporal de la sesión Quartus. */
    ~TemporaryScript() {
        std::error_code ignored;
        std::filesystem::remove(path_, ignored);
    }

    /** @return Ruta absoluta al script temporal. */
    const std::filesystem::path& path() const noexcept { return path_; }

private:
    std::filesystem::path path_;
};

/** @brief Guarda los rayos Q16.16 en un archivo temporal consumido por Tcl. */
class TemporaryRayData {
public:
    /** @brief Calcula y serializa rayos row-major sin retenerlos todos en memoria. */
    TemporaryRayData(int width, int height, const Vector2& camera)
        : path_(make_temporary_path(".rays")) {
        try {
            std::ofstream file(path_);
            if (!file)
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "could not create temporary FPGA ray data");
            for (int y = 0; y < height; ++y) {
                for (int x = 0; x < width; ++x) {
                    const Ray ray = make_ray(x, y, camera);
                    file << to_q16_16(ray.origin.x, "ray origin x") << ' '
                         << to_q16_16(ray.origin.y, "ray origin y") << ' '
                         << to_q16_16(ray.direction.x, "ray direction x") << ' '
                         << to_q16_16(ray.direction.y, "ray direction y") << '\n';
                }
            }
            file.close();
            if (!file)
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "failed to write temporary FPGA ray data");
        } catch (...) {
            std::error_code ignored;
            std::filesystem::remove(path_, ignored);
            throw;
        }
    }

    /** @brief Elimina el archivo temporal de entradas al salir de alcance. */
    ~TemporaryRayData() {
        std::error_code ignored;
        std::filesystem::remove(path_, ignored);
    }

    /** @return Ruta absoluta al archivo con los rayos serializados. */
    const std::filesystem::path& path() const noexcept { return path_; }

private:
    std::filesystem::path path_;
};

/** @brief Escapa una ruta como una palabra segura de Tcl entre comillas dobles. */
std::string quote_tcl_word(const std::string& word) {
    std::string quoted = "\"";
    for (char character : word) {
        if (character == '\\' || character == '"' || character == '$' ||
            character == '[' || character == ']') {
            quoted += '\\';
        }
        if (character == '\n')
            quoted += "\\n";
        else
            quoted += character;
    }
    quoted += '"';
    return quoted;
}

/** @brief Ejecuta Quartus STP y devuelve su salida combinada de diagnóstico. */
std::string run_quartus_stp(const std::string& executable, const std::filesystem::path& script) {
    const std::string command = quote_shell_argument(executable) + " -t " +
        quote_shell_argument(script.string()) + " 2>&1";
    using Pipe = std::unique_ptr<FILE, int (*)(FILE*)>;
    Pipe process(DLP_POPEN(command.c_str(), "r"), DLP_PCLOSE);
    if (!process)
        throw FpgaRendererError(
            FpgaErrorCode::TransportError, "failed to launch Quartus STP");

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
            const std::string message = message_start == std::string::npos
                ? output
                : output.substr(message_start, output.find('\n', message_start) - message_start);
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

/** @brief Emite las operaciones Virtual JTAG compartidas por una sesión Tcl. */
void append_jtag_helpers(std::ostringstream& script, int timeout_polls) {
    script
        << "set IR_WRITE 1\n"
        << "set IR_READ_DATA 2\n"
        << "set IR_STATUS 3\n"
        << "set IR_SET_ADDRESS 4\n"
        << "set IR_READ_REQUEST 5\n"
        << "set timeout_polls " << timeout_polls << "\n"
        << "#/** @brief Encodes a 32-bit JTAG register word in shift order. */\n"
        << "proc bits32 {value} { return [format \"%032b\" [expr {$value & 0xFFFFFFFF}]] }\n"
        << "#/** @brief Reads the Virtual JTAG mailbox-ready bit. */\n"
        << "proc read_mailbox_ready {} {\n"
        << "  global IR_STATUS\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_STATUS -no_captured_ir_value\n"
        << "  set ready [device_virtual_dr_shift -instance_index 0 -length 1 -dr_value 0 -value_in_hex]\n"
        << "  return [expr 0x$ready]\n"
        << "}\n"
        << "#/** @brief Waits for the mailbox with a bounded timeout. */\n"
        << "proc wait_mailbox {phase} {\n"
        << "  global timeout_polls\n"
        << "  for {set attempt 0} {$attempt < $timeout_polls} {incr attempt} {\n"
        << "    if {[read_mailbox_ready]} { return }\n"
        << "    after 1\n"
        << "  }\n"
        << "  set ::fpga_error_code MAILBOX_TIMEOUT\n"
        << "  error \"Virtual JTAG mailbox timeout: $phase\"\n"
        << "}\n"
        << "#/** @brief Selects a 32-bit register address for the next transfer. */\n"
        << "proc select_register {address} {\n"
        << "  global IR_SET_ADDRESS\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_SET_ADDRESS -no_captured_ir_value\n"
        << "  device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 $address] -no_captured_dr_value\n"
        << "}\n"
        << "#/** @brief Writes one register and waits for mailbox acknowledgement. */\n"
        << "proc write_register {address value} {\n"
        << "  global IR_WRITE\n"
        << "  wait_mailbox \"before register write\"\n"
        << "  select_register $address\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_WRITE -no_captured_ir_value\n"
        << "  device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 $value] -no_captured_dr_value\n"
        << "  wait_mailbox \"register write acknowledgement\"\n"
        << "}\n"
        << "#/** @brief Requests and returns one 32-bit register value. */\n"
        << "proc read_register {address} {\n"
        << "  global IR_READ_REQUEST IR_READ_DATA\n"
        << "  wait_mailbox \"before register read\"\n"
        << "  select_register $address\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_READ_REQUEST -no_captured_ir_value\n"
        << "  device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 0] -no_captured_dr_value\n"
        << "  wait_mailbox \"register read acknowledgement\"\n"
        << "  device_virtual_ir_shift -instance_index 0 -ir_value $IR_READ_DATA -no_captured_ir_value\n"
        << "  set value [device_virtual_dr_shift -instance_index 0 -length 32 -dr_value [bits32 0] -value_in_hex]\n"
        << "  return [expr 0x$value]\n"
        << "}\n";
}

/** @brief Valida los resultados Tcl y suma ciclos de hardware de todos los lotes. */
std::vector<std::uint32_t> parse_results(
    const std::string& output, std::size_t batch_count, std::uint64_t& total_cycles) {
    std::vector<std::uint32_t> winners(batch_count);
    std::vector<bool> received(batch_count, false);
    std::istringstream lines(output);
    std::string line;
    total_cycles = 0;

    while (std::getline(lines, line)) {
        if (line.rfind("FPGA_RESULT ", 0) != 0)
            continue;
        std::istringstream fields(line.substr(12));
        std::size_t batch = 0;
        std::string winner_hex;
        std::string cycles_hi_hex;
        std::string cycles_lo_hex;
        if (!(fields >> batch >> winner_hex >> cycles_hi_hex >> cycles_lo_hex) ||
            batch >= batch_count || received[batch])
            throw FpgaRendererError(
                FpgaErrorCode::TransportError, "malformed or duplicate Quartus result record");

        try {
            winners[batch] = static_cast<std::uint32_t>(std::stoul(winner_hex, nullptr, 16));
            const auto cycles_hi = std::stoull(cycles_hi_hex, nullptr, 16);
            const auto cycles_lo = std::stoull(cycles_lo_hex, nullptr, 16);
            const std::uint64_t cycles = (cycles_hi << 32) | cycles_lo;
            if (std::numeric_limits<std::uint64_t>::max() - total_cycles < cycles)
                throw FpgaRendererError(
                    FpgaErrorCode::TransportError, "hardware cycle total overflow");
            total_cycles += cycles;
        } catch (const std::invalid_argument&) {
            throw FpgaRendererError(
                FpgaErrorCode::TransportError, "invalid hexadecimal Quartus result record");
        } catch (const std::out_of_range&) {
            throw FpgaRendererError(
                FpgaErrorCode::TransportError, "out-of-range Quartus result record");
        }
        received[batch] = true;
    }

    for (bool was_received : received) {
        if (!was_received)
            throw FpgaRendererError(
                FpgaErrorCode::TransportError, "Quartus output omitted one or more batch results");
    }
    return winners;
}

} // namespace

/** @brief Crea la excepción conservando el código del fallo recibido. */
FpgaRendererError::FpgaRendererError(FpgaErrorCode code, const std::string& message)
    : std::runtime_error(message), code_(code) {}

/** @return Código categórico del fallo FPGA. */
FpgaErrorCode FpgaRendererError::code() const noexcept {
    return code_;
}

/** @brief Resuelve Quartus STP y valida el timeout configurado. */
FpgaRenderer::FpgaRenderer(std::string quartus_stp, std::chrono::milliseconds timeout)
    : quartus_stp_(std::move(quartus_stp)), timeout_(timeout) {
    if (timeout_.count() <= 0)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA timeout must be positive");
    if (quartus_stp_.empty()) {
        if (const char* configured = std::getenv("DLP_QUARTUS_STP"))
            quartus_stp_ = configured;
        else
            quartus_stp_ = "quartus_stp";
    }
}

/** @brief Renderiza el frame row-major en lotes JTAG de hasta cuatro rayos. */
std::vector<Vector3> FpgaRenderer::render_frame() {
    using namespace constants;
    const std::size_t pixel_count =
        static_cast<std::size_t>(IMAGE_WIDTH) * static_cast<std::size_t>(IMAGE_HEIGHT);
    const std::size_t batch_count = (pixel_count + 3) / 4;
    last_hardware_cycles_ = 0;
    TemporaryRayData ray_data(IMAGE_WIDTH, IMAGE_HEIGHT, camera_pos_);

    std::array<std::array<std::int32_t, 4>, 3> scene{};
    for (std::size_t circle = 0; circle < CIRCLES.size(); ++circle) {
        scene[circle] = {
            to_q16_16(CIRCLES[circle].center.x, "scene center x"),
            to_q16_16(CIRCLES[circle].center.y, "scene center y"),
            to_q16_16(CIRCLES[circle].radius * CIRCLES[circle].radius, "scene radius squared"),
            0
        };
    }

    std::ostringstream script;
    const auto timeout_polls = static_cast<int>(std::clamp<std::int64_t>(
        timeout_.count(), 1, std::numeric_limits<int>::max()));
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
        << "  set ray_file [open " << quote_tcl_word(ray_data.path().string()) << " r]\n";

    if (!scene_loaded_) {
        for (std::size_t circle = 0; circle < scene.size(); ++circle) {
            script << "  write_register " << (29 + circle) << ' ' << scene[circle][0] << "\n"
                   << "  write_register " << (32 + circle) << ' ' << scene[circle][1] << "\n"
                   << "  write_register " << (35 + circle) << ' ' << scene[circle][2] << "\n";
        }
    }

    script
        << "  for {set batch 0} {$batch < " << batch_count << "} {incr batch} {\n"
        << "    set first_ray [expr {$batch * 4}]\n"
        << "    set active_count [expr {min(4, " << pixel_count << " - $first_ray)}]\n"
        << "    write_register 7 6\n"
        << "    write_register 12 $active_count\n"
        << "    for {set lane 0} {$lane < $active_count} {incr lane} {\n"
        << "      if {[gets $ray_file ray_line] < 0} { error \"FPGA ray input ended prematurely.\" }\n"
        << "      set ray_words [split $ray_line \" \"]\n"
        << "      foreach base {13 17 21 25} component {0 1 2 3} {\n"
        << "        write_register [expr {$base + $lane}] [lindex $ray_words $component]\n"
        << "      }\n"
        << "    }\n"
        << "    write_register 7 1\n"
        << "    set completed 0\n"
        << "    for {set attempt 0} {$attempt < " << timeout_polls << "} {incr attempt} {\n"
        << "      set status [read_register 7]\n"
        << "      if {$status & 8} {\n"
        << "        set ::fpga_error_code PROTOCOL_ERROR\n"
        << "        error \"FPGA reported protocol_error (status 0x[format %08X $status]).\"\n"
        << "      }\n"
        << "      if {(($status & 2) != 0) && (($status & 1) == 0)} { set completed 1; break }\n"
        << "      after 1\n"
        << "    }\n"
        << "    if {!$completed} {\n"
        << "      set ::fpga_error_code ACCELERATOR_TIMEOUT\n"
        << "      error \"FPGA did not complete batch $batch before timeout.\"\n"
        << "    }\n"
        << "    set winner_word [read_register 47]\n"
        << "    set cycles_lo [read_register 10]\n"
        << "    set cycles_hi [read_register 11]\n"
        << "    puts [format \"FPGA_RESULT %d %08X %08X %08X\" $batch $winner_word $cycles_hi $cycles_lo]\n"
        << "  }\n"
        << "  close $ray_file\n";
    script
        << "  device_unlock\n"
        << "  close_device\n"
        << "} message]} {\n"
        << "  puts \"FPGA_ERROR $::fpga_error_code $message\"\n"
        << "  catch {close $ray_file}\n"
        << "  catch {device_unlock}\n"
        << "  catch {close_device}\n"
        << "  exit 1\n"
        << "}\n";

    const auto started = std::chrono::steady_clock::now();
    try {
        TemporaryScript temporary_script(script.str());
        const std::string output = run_quartus_stp(quartus_stp_, temporary_script.path());
        std::uint64_t hardware_cycles = 0;
        const auto winner_words = parse_results(output, batch_count, hardware_cycles);

        std::vector<Vector3> frame(pixel_count, BACKGROUND_COLOR);
        for (std::size_t pixel = 0; pixel < pixel_count; ++pixel) {
            const std::size_t batch = pixel / 4;
            const std::size_t lane = pixel % 4;
            const std::uint32_t circle = (winner_words[batch] >> (lane * 4)) & 0xF;
            if (circle == 0xF)
                continue;
            if (circle >= CIRCLES.size())
                throw FpgaRendererError(
                    FpgaErrorCode::ProtocolError, "FPGA returned an invalid winning circle index");
            frame[pixel] = CIRCLES[circle].color;
        }

        scene_loaded_ = true;
        last_hardware_cycles_ = hardware_cycles;
        last_jtag_latency_ms_ = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - started).count();
        return frame;
    } catch (...) {
        last_jtag_latency_ms_ = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - started).count();
        throw;
    }
}

/** @return Identificador del renderer FPGA. */
std::string FpgaRenderer::get_model_name() const {
    return "fpga";
}

/** @brief Actualiza la cámara usada para construir los rayos del siguiente frame. */
void FpgaRenderer::set_camera_pos(const Vector2& pos) {
    camera_pos_ = pos;
    pixel_kernel_.set_camera_pos(pos);
}

/** @return Latencia total de pared de la última sesión Quartus STP, en milisegundos. */
double FpgaRenderer::last_jtag_latency_ms() const noexcept {
    return last_jtag_latency_ms_;
}

/** @return Suma de ciclos internos reportados por los lotes del último frame. */
std::uint64_t FpgaRenderer::last_hardware_cycles() const noexcept {
    return last_hardware_cycles_;
}
