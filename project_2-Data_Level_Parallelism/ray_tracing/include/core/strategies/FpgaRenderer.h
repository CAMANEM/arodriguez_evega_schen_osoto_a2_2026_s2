#pragma once

#include "core/strategies/IRenderer.h"

#include <chrono>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <vector>

/** @brief Códigos de error reportados por el puente host-FPGA. */
enum class FpgaErrorCode {
    /** @brief Entrada no representable en Q16.16 o timeout no positivo. */
    InvalidInput,
    /** @brief No se detectó USB-Blaster o dispositivo FPGA 5CSE. */
    HardwareUnavailable,
    /** @brief El mailbox Virtual JTAG no respondió dentro del timeout. */
    MailboxTimeout,
    /** @brief El acelerador no completó el lote dentro del timeout. */
    AcceleratorTimeout,
    /** @brief El RTL reportó protocol_error o un índice de círculo inválido. */
    ProtocolError,
    /** @brief Falló Quartus STP, el transporte o el formato de respuesta. */
    TransportError
};

/**
 * @brief Excepción del renderer FPGA que conserva un código de error estable.
 */
class FpgaRendererError : public std::runtime_error {
public:
    /** @brief Construye el error con su código y diagnóstico legible. */
    FpgaRendererError(FpgaErrorCode code, const std::string& message);

    /** @return Código categórico del fallo FPGA. */
    FpgaErrorCode code() const noexcept;

private:
    FpgaErrorCode code_;
};

/**
 * @brief Renderer que transmite rayos por Virtual JTAG y recupera colores FPGA.
 *
 * Usa `quartus_stp -t` para ejecutar un frame completo en una sola sesión JTAG.
 * La ruta del ejecutable puede indicarse en el constructor o en
 * `DLP_QUARTUS_STP`; el valor predeterminado es `quartus_stp`.
 */
class FpgaRenderer : public IRenderer {
public:
    /**
     * @brief Crea el renderer FPGA.
     * @param quartus_stp Ruta de Quartus STP; vacía usa la variable de entorno o el PATH.
     * @param timeout Tiempo máximo de espera de mailbox y cálculo en milisegundos.
     */
    explicit FpgaRenderer(
        std::string quartus_stp = {},
        std::chrono::milliseconds timeout = std::chrono::seconds(30));

    /** @brief Renderiza el frame row-major en lotes JTAG de hasta cuatro rayos. */
    std::vector<Vector3> render_frame() override;

    /** @return Identificador del renderer FPGA. */
    std::string get_model_name() const override;

    /** @brief Actualiza la cámara usada para construir los rayos del siguiente frame. */
    void set_camera_pos(const Vector2& pos) override;

    /** @return Latencia total de pared de la última sesión Quartus STP, en milisegundos. */
    double last_jtag_latency_ms() const noexcept;

    /** @return Suma de ciclos internos reportados por los lotes del último frame. */
    std::uint64_t last_hardware_cycles() const noexcept;

private:
    std::string quartus_stp_;
    std::chrono::milliseconds timeout_;
    Vector2 camera_pos_;
    bool scene_loaded_ = false;
    double last_jtag_latency_ms_ = 0.0;
    std::uint64_t last_hardware_cycles_ = 0;
};
