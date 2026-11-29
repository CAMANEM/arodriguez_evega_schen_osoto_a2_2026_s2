#include "config/raytracing_config.hpp"
#include "core/strategies/CudaRenderer.h"
#include "core/strategies/SequentialRenderer.h"

#include <cuda_runtime.h>

#include <array>
#include <cmath>
#include <iostream>
#include <utility>
#include <vector>

int main() {
    int device_count = 0;
    const cudaError_t device_status = cudaGetDeviceCount(&device_count);
    if (device_status == cudaErrorNoDevice ||
        device_status == cudaErrorInsufficientDriver ||
        (device_status == cudaSuccess && device_count == 0)) {
        cudaGetLastError();
        std::cout << "CUDA correctness test skipped: no usable CUDA device.\n";
        return 77;
    }
    if (device_status != cudaSuccess) {
        std::cerr << "cudaGetDeviceCount failed: "
                  << cudaGetErrorString(device_status) << '\n';
        return 1;
    }

    SequentialRenderer sequential;
    CudaRenderer cuda;
    sequential.set_camera_pos(constants::CAMERA_ORIGIN);
    cuda.set_camera_pos(constants::CAMERA_ORIGIN);

    const std::array<std::pair<int, int>, 4> resolutions = {{
        {17, 19}, {31, 33}, {16, 16}, {1, 1}
    }};
    for (const auto& resolution : resolutions) {
        constants::set_image_dimensions(resolution.first, resolution.second);
        const std::vector<Vector3> expected = sequential.render_frame();
        const std::vector<Vector3> actual = cuda.render_frame();
        if (actual.size() != expected.size()) {
            std::cerr << "CUDA frame has an unexpected number of pixels at "
                      << resolution.first << 'x' << resolution.second << ".\n";
            return 1;
        }

        for (std::size_t index = 0; index < expected.size(); ++index) {
            if (actual[index].x != expected[index].x ||
                actual[index].y != expected[index].y ||
                actual[index].z != expected[index].z) {
                std::cerr << "CUDA frame differs at pixel ("
                          << index % resolution.first << ", "
                          << index / resolution.first << ") for "
                          << resolution.first << 'x' << resolution.second << ".\n";
                return 1;
            }
        }

        const CudaRenderTimings& timings = cuda.last_timings();
        const std::size_t expected_pixels = expected.size();
        if (!std::isfinite(timings.h2d_ms) || timings.h2d_ms < 0.0 ||
            !std::isfinite(timings.kernel_ms) || timings.kernel_ms < 0.0 ||
            !std::isfinite(timings.d2h_ms) || timings.d2h_ms < 0.0 ||
            timings.h2d_bytes != constants::CIRCLES.size() * 6 * sizeof(double) ||
            timings.d2h_bytes != expected_pixels * sizeof(Vector3)) {
            std::cerr << "CUDA phase metrics are invalid at "
                      << resolution.first << 'x' << resolution.second << ".\n";
            return 1;
        }
        std::cout << "CUDA frame and phase metrics passed at "
                  << resolution.first << 'x' << resolution.second << ".\n";
    }

    return 0;
}
