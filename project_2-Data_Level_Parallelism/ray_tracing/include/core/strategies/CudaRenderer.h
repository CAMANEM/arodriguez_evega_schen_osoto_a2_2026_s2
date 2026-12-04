#pragma once

#include "config/raytracing_config.hpp"
#include "core/strategies/IRenderer.h"

#include <cstddef>
#include <string>
#include <vector>

/**
 * @brief Tiempos y bytes transferidos por las fases medidas de un frame CUDA.
 */
struct CudaRenderTimings {
    double h2d_ms = 0.0;
    double kernel_ms = 0.0;
    double d2h_ms = 0.0;
    std::size_t h2d_bytes = 0;
    std::size_t d2h_bytes = 0;
};

/**
 * @brief Renderer CUDA que asigna un hilo a cada píxel de la imagen.
 *
 * @details La escena se copia al dispositivo como datos simples y el kernel
 * calcula intersecciones rayo-círculo en paralelo. El resultado se devuelve
 * como un buffer row-major compatible con las demás estrategias.
 */
class CudaRenderer final : public IRenderer {
public:
    /**
     * @brief Renderiza un frame completo con CUDA.
     * @return Colores RGB en orden row-major.
     * @throws std::runtime_error Si una operación CUDA falla.
     */
    std::vector<Vector3> render_frame() override;

    /**
     * @brief Obtiene las métricas de fases del último frame renderizado.
     * @return Tiempos CUDA y bytes transferidos en H2D, kernel y D2H.
     */
    const CudaRenderTimings& last_timings() const { return last_timings_; }

    /** @return Número de multiprocesadores de la GPU activa. */
    std::size_t get_parallelism_units() const override;

    /** @return Nombre del dispositivo CUDA activo. */
    std::string get_device_name() const;

    /** @return Unidad usada para eficiencia CUDA. */
    std::string get_parallelism_unit() const override { return "GPU multiprocessors"; }

    /**
     * @brief Obtiene el identificador de esta estrategia.
     * @return El nombre "cuda".
     */
    std::string get_model_name() const override { return "cuda"; }

    /**
     * @brief Establece la posición de cámara usada por el siguiente frame.
     * @param pos Posición 2D de la cámara.
     */
    void set_camera_pos(const Vector2& pos) override;

private:
    Vector2 camera_pos_ = constants::CAMERA_ORIGIN;
    CudaRenderTimings last_timings_;
};
