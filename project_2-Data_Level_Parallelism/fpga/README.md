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
- `batch_datapath_ray_intersection.sv`: procesa el lote contra los tres circulos y calcula el impacto agregado por rayo.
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

- `12`: cantidad de rayos del lote, limitada a cuatro.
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

Escribir el bit 0 del registro 7 inicia el lote. El registro 7 tambien expone estado, impacto global, discriminante de compatibilidad y error de protocolo mediante los bits existentes.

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
