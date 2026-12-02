#pragma once
#include "core/strategies/IRenderer.h"
#include "geometry/Scene.h"

class SimdRenderer final : public IRenderer {
public:
    std::vector<Vector3> render_frame() override;
    std::string get_model_name() const override { return "simd"; }
    std::size_t get_parallelism_units() const override { return 4; }
    std::string get_parallelism_unit() const override { return "AVX2 double lanes"; }
    void set_camera_pos(const Vector2& pos) override;

private:
    Scene scene_;
    Vector2 camera_pos_;
};
