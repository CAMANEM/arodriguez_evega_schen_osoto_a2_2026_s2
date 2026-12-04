#include "core/strategies/FpgaRenderer.h"

#include "config/raytracing_config.hpp"
#include "geometry/Ray.h"

#include <algorithm>
#include <cmath>
#include <limits>
#include <utility>

namespace {

std::vector<Circle> make_default_scene() {
    std::vector<Circle> circles;
    circles.reserve(constants::CIRCLES.size());
    for (const auto& circle : constants::CIRCLES)
        circles.emplace_back(circle.center, circle.radius, circle.color);
    return circles;
}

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

} // namespace

FpgaRenderer::FpgaRenderer(
    std::string quartus_stp,
    std::chrono::milliseconds timeout,
    std::size_t ray_lanes)
    : backend_(std::make_shared<JTagBackend>(std::move(quartus_stp))),
      timeout_(timeout),
      ray_lanes_(ray_lanes),
      circles_(make_default_scene()) {
    if (timeout_.count() <= 0)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA timeout must be positive");
    if (ray_lanes_ != 2 && ray_lanes_ != 4)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA ray lanes must be 2 or 4");
}

FpgaRenderer::FpgaRenderer(
    std::shared_ptr<FpgaIsaBackend> backend,
    std::chrono::milliseconds timeout,
    std::size_t ray_lanes)
    : backend_(std::move(backend)),
      timeout_(timeout),
      ray_lanes_(ray_lanes),
      circles_(make_default_scene()) {
    if (!backend_)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA backend must not be null");
    if (timeout_.count() <= 0)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA timeout must be positive");
    if (ray_lanes_ != 2 && ray_lanes_ != 4)
        throw FpgaRendererError(FpgaErrorCode::InvalidInput, "FPGA ray lanes must be 2 or 4");
}

std::vector<Vector3> FpgaRenderer::render_frame() {
    using namespace constants;
    last_hardware_cycles_ = 0;
    last_jtag_latency_ms_ = 0.0;

    const std::size_t pixel_count =
        static_cast<std::size_t>(IMAGE_WIDTH) * static_cast<std::size_t>(IMAGE_HEIGHT);
    const std::size_t batch_count = (pixel_count + 3) / 4;
    FpgaIsaScene scene;
    scene.circles.reserve(circles_.size());
    for (const auto& circle : circles_) {
        scene.circles.push_back({
            to_q16_16(circle.center.x, "scene center x"),
            to_q16_16(circle.center.y, "scene center y"),
            to_q16_16(circle.radius * circle.radius, "scene radius squared")
        });
    }

    std::vector<FpgaIsaInstruction> instructions;
    instructions.reserve(1 + batch_count * 5);
    FpgaIsaInstruction load_scene;
    load_scene.opcode = FpgaIsaOpcode::LoadScene;
    load_scene.scene = scene;
    instructions.push_back(load_scene);

    std::vector<FpgaIsaRay> rays;
    rays.reserve(4);
    for (int y = 0; y < IMAGE_HEIGHT; ++y) {
        for (int x = 0; x < IMAGE_WIDTH; ++x) {
            const Ray ray = make_ray(x, y, camera_pos_);
            rays.push_back({
                to_q16_16(ray.origin.x, "ray origin x"),
                to_q16_16(ray.origin.y, "ray origin y"),
                to_q16_16(ray.direction.x, "ray direction x"),
                to_q16_16(ray.direction.y, "ray direction y")
            });
            if (rays.size() == 4 || (x == IMAGE_WIDTH - 1 && y == IMAGE_HEIGHT - 1)) {
                FpgaIsaInstruction load_rays;
                load_rays.opcode = FpgaIsaOpcode::LoadRays;
                load_rays.rays = std::move(rays);
                instructions.push_back(std::move(load_rays));
                rays.clear();
                rays.reserve(4);

                FpgaIsaInstruction configure;
                configure.opcode = FpgaIsaOpcode::ConfigureBatch;
                configure.argument = static_cast<std::uint8_t>(
                    instructions.back().rays.size());
                instructions.push_back(configure);
                instructions.push_back({FpgaIsaOpcode::ExecuteBatch});
                instructions.push_back({FpgaIsaOpcode::ReadStatus});
                instructions.push_back({FpgaIsaOpcode::ReadOutput});
            }
        }
    }

    const auto result = backend_->execute(instructions, timeout_);
    if (result.batches.size() != batch_count)
        throw FpgaRendererError(
            FpgaErrorCode::TransportError, "FPGA backend returned an unexpected batch count");

    std::vector<Vector3> frame(pixel_count, BACKGROUND_COLOR);
    for (std::size_t batch_index = 0; batch_index < batch_count; ++batch_index) {
        const auto& batch = result.batches[batch_index];
        const std::size_t batch_size = instructions[1 + batch_index * 5].rays.size();
        const std::uint32_t valid_mask = (1U << batch_size) - 1U;
        if ((batch.hit_mask & ~valid_mask) != 0)
            throw FpgaRendererError(
                FpgaErrorCode::ProtocolError, "FPGA returned hit bits outside the configured batch");
        for (std::size_t lane = 0; lane < batch_size; ++lane) {
            const bool hit_bit = (batch.hit_mask & (1U << lane)) != 0;
            const bool has_winner = ((batch.output_word >> (lane * 4)) & 0xFU) != 0xFU;
            if (hit_bit != has_winner)
                throw FpgaRendererError(
                    FpgaErrorCode::ProtocolError, "FPGA hit mask disagrees with winner indices");
        }
    }

    for (std::size_t pixel = 0; pixel < pixel_count; ++pixel) {
        const auto& batch = result.batches[pixel / 4];
        if ((batch.status & 8U) != 0)
            throw FpgaRendererError(FpgaErrorCode::ProtocolError, "FPGA reported protocol_error");
        if ((batch.status & 1U) != 0 || (batch.status & 2U) == 0)
            throw FpgaRendererError(
                FpgaErrorCode::AcceleratorTimeout, "FPGA status did not indicate completed batch");
        const std::uint32_t circle = (batch.output_word >> ((pixel % 4) * 4)) & 0xFU;
        if (circle == 0xFU)
            continue;
        if (circle >= circles_.size())
            throw FpgaRendererError(
                FpgaErrorCode::ProtocolError, "FPGA returned an invalid winning circle index");
        frame[pixel] = circles_[circle].color;
    }

    for (const auto& batch : result.batches) {
        if (std::numeric_limits<std::uint64_t>::max() - last_hardware_cycles_ <
            batch.hardware_cycles)
            throw FpgaRendererError(FpgaErrorCode::TransportError, "hardware cycle total overflow");
        last_hardware_cycles_ += batch.hardware_cycles;
    }
    last_jtag_latency_ms_ = result.transport_latency_ms;
    return frame;
}

std::string FpgaRenderer::get_model_name() const {
    return "fpga";
}

void FpgaRenderer::set_camera_pos(const Vector2& pos) {
    camera_pos_ = pos;
    pixel_kernel_.set_camera_pos(pos);
}

void FpgaRenderer::set_scene(std::vector<Circle> circles) {
    if (circles.empty() || circles.size() > FPGA_MAX_OBJECTS)
        throw FpgaRendererError(
            FpgaErrorCode::InvalidInput,
            "FPGA scene must contain between 1 and " +
                std::to_string(FPGA_MAX_OBJECTS) + " circles");

    for (const auto& circle : circles) {
        to_q16_16(circle.center.x, "scene center x");
        to_q16_16(circle.center.y, "scene center y");
        to_q16_16(circle.radius * circle.radius, "scene radius squared");
    }
    circles_ = std::move(circles);
}

double FpgaRenderer::last_jtag_latency_ms() const noexcept {
    return last_jtag_latency_ms_;
}

std::uint64_t FpgaRenderer::last_hardware_cycles() const noexcept {
    return last_hardware_cycles_;
}
