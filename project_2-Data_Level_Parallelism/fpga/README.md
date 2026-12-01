# Acelerador FPGA de interseccion rayo-circulo

## Arquitectura

```mermaid
flowchart LR
    H[Host por JTAG] --> J[Virtual JTAG Register]
    J --> B[Buffer de rayos y escena]
    J --> C[Control Unit]
    C -->|LOAD/BUSY/DONE| D[Batch Datapath]
    B --> D
    D --> O[Buffer de resultados]
    O --> J
```

El diseno procesa hasta cuatro rayos por lote y tres circulos por rayo. Todos los datos externos usan formato Q16.16 con valores de 32 bits. Los resultados discriminantes se conservan en 64 bits.

## Modulos

- `virtual_jtag_register.sv`: transporte JTAG, buffers de entrada/salida y registros de estado.
- `control_unit.sv`: estados `IDLE`, `LOAD`, `BUSY` y `DONE`, contador interno y pulso de arranque.
- `batch_datapath_ray_intersection.sv`: procesa el lote contra los tres circulos y calcula el impacto agregado por rayo. El cálculo aritmético está segmentado en `PREP`, `MULTIPLY`, `COEFF`, `DISC_MUL` y `EVAL` para cumplir el reloj de 50 MHz; agrega cuatro ciclos internos por rayo respecto a la evaluación monolítica anterior.
- `ray_tracing_accel.sv`: top-level del acelerador.
- `datapath_ray_intersection.sv`: kernel Q16.16 individual conservado para pruebas y reutilizacion (incluye calculo iterativo de `t_near` y deteccion `arithmetic_error`).

## Escena por defecto

Los tres circulos compartidos se cargan al reset:

| Circulo | Centro X | Centro Y | r^2 Q16.16 |
|---|---:|---:|---:|
| Rojo | -3.0 | 0.0 | 47368 |
| Verde | 0.0 | 0.0 | 119430 |
| Azul | 3.0 | 0.0 | 27689 |

La escena puede sobrescribirse mediante JTAG y permanece cargada entre lotes diferentes.

## Registros JTAG

Los registros 0-11 mantienen compatibilidad con la interfaz individual previa (escribir en `4-6` activa modo de 1 circulo; escribir en `29-37` restaura la escena de 3 circulos). El lote usa las direcciones 12-46:

- `12`: cantidad de rayos del lote (`1..4`); `0` o `>4` activa `protocol_error` y no se satura.
- `13-16`: `ray_ox` de los rayos 0-3.
- `17-20`: `ray_oy` de los rayos 0-3.
- `21-24`: `ray_dx` de los rayos 0-3.
- `25-28`: `ray_dy` de los rayos 0-3.
- `29-31`: `scene_cx` de los tres circulos.
- `32-34`: `scene_cy` de los tres circulos.
- `35-37`: `scene_r2` de los tres circulos.
- `38`: mascara de impacto de los cuatro rayos.
- `39-42`: discriminante bajo de los rayos 0-3.
- `43-46`: discriminante alto de los rayos 0-3.
- `47`: índice del círculo ganador por rayo (nibble `0..2`; `0xF` si no hay impacto).
- `48-51`: `t_near` en Q16.16 por rayo.
- `52`: comando ISA mínimo (`isa/isa_opcodes.svh`).

Escribir el bit 0 del registro 7 inicia el lote. El registro 7 tambien expone estado, impacto global, discriminante de compatibilidad y error de protocolo mediante los bits existentes.

La especificación de opcodes y su relación con Virtual JTAG está en
[`isa/README.md`](isa/README.md). El benchmark expone `--model fpga`, que usa
`quartus_stp` (configurable mediante `DLP_QUARTUS_STP`), transmite el frame en
lotes row-major de hasta cuatro rayos y reporta por separado la latencia JTAG y
los ciclos internos leídos de `10-11`.

## Pruebas

El testbench `sim/tb_datapath_ray_intersection.sv` valida el kernel individual. El testbench `sim/tb_batch_datapath_ray_intersection.sv` valida dos rayos contra tres circulos y la mascara de impactos del lote.

Herramientas previstas:

```sh
iverilog -g2012 -s tb_datapath_ray_intersection \
  fpga/rtl/src/datapath_ray_intersection.sv \
  fpga/sim/tb_datapath_ray_intersection.sv

iverilog -g2012 -s tb_batch_datapath_ray_intersection \
  fpga/rtl/src/batch_datapath_ray_intersection.sv \
  fpga/sim/tb_batch_datapath_ray_intersection.sv
```

## Quartus Prime

El proyecto de sintesis es `quartus_project/ray_tracing_accel.qsf`; los testbenches se ejecutan por separado y no forman parte de sus fuentes RTL. Desde la raiz de `project_2-Data_Level_Parallelism/`:

```sh
cd fpga/quartus_project
quartus_sh --flow compile ray_tracing_accel
```

El QSF carga `constraints/ray_tracing_accel.sdc` (reloj de 50 MHz) y asigna las señales a pines de la DE1-SoC:

| Senal RTL | Pin DE1-SoC | Uso |
|---|---|---|
| `clk_50mhz` | `PIN_AF14` | `CLOCK_50` |
| `reset_n` | `PIN_AA14` | `KEY[0]`, activo bajo |
| `heartbeat` | `PIN_V16` | `LEDR[0]` |
| `busy` | `PIN_W16` | `LEDR[1]` |
| `done` | `PIN_V17` | `LEDR[2]` |
| `hit` | `PIN_V18` | `LEDR[3]` |

Las señales externas usan el estandar `3.3-V LVTTL`.
