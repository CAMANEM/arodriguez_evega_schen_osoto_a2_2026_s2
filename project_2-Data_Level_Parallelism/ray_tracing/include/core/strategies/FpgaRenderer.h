#pragma once

#include "core/strategies/FpgaIsaBackend.h"
#include "core/strategies/IRenderer.h"
#include "geometry/Circle.h"

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

/**
 * @brief Renderer que emite instrucciones ISA y recupera colores FPGA.
 *
 * Usa una sesión Quartus STP por frame con el backend predeterminado, o permite
 * inyectar un backend mock para ejecutar y probar el flujo sin FPGA.
 */
class FpgaRenderer : public IRenderer {
public:
    /**
     * @brief Crea el renderer FPGA.
     * @param quartus_stp Ruta de Quartus STP; vacía usa la variable de entorno o el PATH.
     * @param timeout Tiempo máximo de espera de mailbox y cálculo en milisegundos.
     * @param ray_lanes Cantidad esperada en el SOF cargado; solo se registra como metadata.
     */
    explicit FpgaRenderer(
        std::string quartus_stp = {},
        std::chrono::milliseconds timeout = std::chrono::seconds(30),
        std::size_t ray_lanes = 2);

    /**
     * @brief Crea el renderer con un backend ISA inyectado.
     * @param backend Backend que ejecuta las instrucciones semánticas.
     * @param timeout Tiempo máximo de espera de mailbox y cálculo en milisegundos.
     * @param ray_lanes Cantidad esperada en el SOF cargado; solo se registra como metadata.
     */
    explicit FpgaRenderer(
        std::shared_ptr<FpgaIsaBackend> backend,
        std::chrono::milliseconds timeout = std::chrono::seconds(30),
        std::size_t ray_lanes = 2);

    /** @brief Renderiza el frame row-major en lotes JTAG de hasta cuatro rayos. */
    std::vector<Vector3> render_frame() override;

    /** @return Identificador del renderer FPGA. */
    std::string get_model_name() const override;

    /** @return Número de lanes esperado en el bitstream FPGA cargado. */
    std::size_t get_parallelism_units() const override { return ray_lanes_; }

    /** @return Unidad usada para interpretar el grado de paralelismo FPGA. */
    std::string get_parallelism_unit() const override { return "FPGA ray lanes"; }

    /** @brief Actualiza la cámara usada para construir los rayos del siguiente frame. */
    void set_camera_pos(const Vector2& pos) override;

    /** @brief Reemplaza la escena de círculos soportada por la FPGA. */
    void set_scene(std::vector<Circle> circles);

    /** @return Latencia total de pared de la última sesión Quartus STP, en milisegundos. */
    double last_jtag_latency_ms() const noexcept;

    /** @return Suma de ciclos internos reportados por los lotes del último frame. */
    std::uint64_t last_hardware_cycles() const noexcept;

private:
    std::shared_ptr<FpgaIsaBackend> backend_;
    std::chrono::milliseconds timeout_;
    std::size_t ray_lanes_;
    Vector2 camera_pos_;
    std::vector<Circle> circles_;
    double last_jtag_latency_ms_ = 0.0;
    std::uint64_t last_hardware_cycles_ = 0;
};
