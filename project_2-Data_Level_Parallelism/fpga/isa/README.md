# Especificación binaria del ISA mínimo FPGA

Este documento formaliza el ISA mínimo del acelerador de *Ray Tracing* 2D en FPGA (`DE1-SoC`, `5CSEMA5F31C6` @ 50 MHz), conciliando:
1. El conjunto de instrucciones del **Cuadro II de la Demostración 2** (`LOAD_SCENE`, `LOAD_RAYS`, `CFG_BATCH`, `START`, `READ_STATUS`, `READ_OUT`).
2. Los opcodes de 8 bits definidos en [`isa_opcodes.svh`](file:///home/oscar/Documents/GitHub/arodriguez_evega_schen_osoto_a2_2026_s2/project_2-Data_Level_Parallelism/fpga/isa/isa_opcodes.svh).
3. El transporte físico **Virtual JTAG** (`sld_virtual_jtag`, instancia `0`) y el mapa de registros de 32 bits (`0..52`).

---

## 1. Arquitectura de protocolo (dos capas)

El enlace host-FPGA opera en dos capas complementarias:

1. **Capa de transporte físico Virtual JTAG (`IR_*` + *mailbox* `tck ↔ clk_sys`)**:
   - Instancia `sld_virtual_jtag`: `sld_instance_index = 0`, `sld_ir_width = 3`.
   - Palabra de comando interna en `virtual_jtag_register.sv` (`41 bits`):
     - `[40]`: `command_is_read` (`0` = escritura, `1` = lectura).
     - `[39:32]`: `command_address` (8 bits, direcciones válidas `0..52`; cualquier acceso con dirección `> 52` activa `protocol_error`).
     - `[31:0]`: `command_value` (palabra de 32 bits, Q16.16 con signo o registro de control/estado).

| Instrucción IR | Código binario (3 bits) | Dirección DR | Tamaño DR | Semántica |
|---|---:|---|---|---|
| `IR_WRITE` | `3'b001` | Host → FPGA | 32 bits | Si `mailbox_ready == 1`, envía escritura a `selected_address_tck` con `shift_register[31:0]`. |
| `IR_READ_DATA` | `3'b010` | FPGA → Host | 32 bits | Desplaza hacia TDO el valor capturado en `readback_tck`. |
| `IR_STATUS` | `3'b011` | FPGA → Host | 1 bit (LSB de 32) | Expone `mailbox_ready` (`1` = libre, `0` = ocupado cruzando dominios `tck ↔ clk_sys`). |
| `IR_SET_ADDRESS` | `3'b100` | Host → FPGA | 32 bits (`[7:0]` útil) | Fija `selected_address_tck` para la siguiente operación `IR_WRITE` o `IR_READ_REQUEST`. |
| `IR_READ_REQUEST` | `3'b101` | Host → FPGA | 32 bits (dummy `0`) | Si `mailbox_ready == 1`, solicita lectura del registro `selected_address_tck` hacia `readback_system`. |

2. **Capa ISA mínima (`isa_opcodes.svh` + `REG_ISA_COMMAND`)**:
   - El host C++ emite cada instrucción como una escritura al registro `REG_ISA_COMMAND` (`52`), dentro de una única sesión Quartus STP por frame. Los datos se transfieren por las direcciones de registro asociadas; el opcode no sustituye al transporte de palabras de datos.
   - En el RTL, `CFG_BATCH` configura el tamaño y `EXEC_BATCH` inicia el cálculo. `LOAD_SCENE`, `LOAD_RAYS`, `READ_STATUS` y `READ_OUT` registran `last_isa_opcode`; sus datos/lecturas se realizan mediante los registros asociados. Durante `busy`, el host consulta directamente `REG_STATUS` porque una escritura de opcode se rechazaría como escritura ocupada. Tras `DONE`, emite `READ_STATUS` y `READ_OUT` de forma explícita.
   - `FpgaRenderer` prepara el mismo flujo tipado para `JTagBackend` y `MockBackend`. El mock valida el rango Q16.16, los lotes y la reconstrucción row-major sin Quartus ni placa. El test compara los valores de `FpgaIsaOpcode` con las macros de este archivo.

---

## 2. Codificación binaria de instrucciones ISA

| Mnemónico (Demo 2) | Macro (`isa_opcodes.svh`) | Opcode (8 bits) | Formato en `REG_ISA_COMMAND` (`52`) | Registros asociados | Semántica y validación |
|---|---|---|---|---|---|
| `LOAD_SCENE` (`LOAD_IMG`) | `ISA_SET_SCENE` | `8'h01` | `{24'd0, 8'h01}` | `29..37` (3 círculos) o `4..6` (legacy 1 círculo) | El opcode identifica la instrucción; el host carga centros `(cx, cy)` y radio al cuadrado `r²` escribiendo los registros en **Q16.16 (32 bits con signo)**. Escribir `29..37` fija `scene_count = 3` (reutilizable entre lotes). Escribir `4..6` fija `scene_count = 1`. Rechazado con `protocol_error` si `busy == 1`. |
| `LOAD_RAYS` | `ISA_LOAD_BUFFER` | `8'h02` | `{24'd0, 8'h02}` | `13..28` (4 rayos) o `0..3` (legacy 1 rayo) | El host carga orígenes `(ox, oy)` y direcciones `(dx, dy)` escribiendo los registros en **Q16.16 (32 bits con signo)** para hasta 4 rayos del lote. Rechazado con `protocol_error` si `busy == 1`. |
| `CFG_BATCH` | `ISA_CFG_BATCH` | `8'h06` | `{16'd0, batch_size[7:0], 8'h06}` | `12` (`REG_BATCH_SIZE`) o `52` | Configura la cantidad de rayos activos del lote (`batch_size` ∈ `{1, 2, 3, 4}`). Si `batch_size == 0` o `batch_size > 4` (o `busy == 1`), el RTL activa `protocol_error` sin saturación silenciosa y conserva el `batch_size` previo válido. |
| `START` (`EXEC`) | `ISA_EXEC_BATCH` | `8'h03` | `{24'd0, 8'h03}` | `7` (`REG_CONTROL[0]`) o `52` | Limpia banderas previas (`REG_CONTROL = 0x6`) e inicia ejecución (`REG_CONTROL = 0x1` o `ISA_EXEC_BATCH`). Lleva `control_unit` por `IDLE → LOAD → BUSY → DONE` y habilita `cycle_count` (64 bits). Activa `protocol_error` si `busy == 1` o `batch_size ∉ [1..4]`. |
| `READ_STATUS` | `ISA_READ_STATUS` | `8'h04` | `{24'd0, 8'h04}` | `7` (`REG_STATUS`), `10..11` (`REG_CYCLES_LO/HI`) | El host consulta las banderas (`busy`, `done_sticky`, `hit`, `protocol_error`) y el contador interno de ciclos de 64 bits mediante lecturas de registros. La cifra de ciclos excluye la latencia JTAG. |
| `READ_OUT` (`READ_RAYS`) | `ISA_READ_OUTPUT` | `8'h05` | `{24'd0, 8'h05}` | `38..51` (lote) o `8..9` (legacy) | El host recupera máscara `batch_hit` (`38`), discriminantes de 64 bits (`39..46`), índice del círculo ganador por rayo (`47`) y `t_near` Q16.16 (`48..51`) en orden del lote (`0..batch_size-1`) mediante lecturas de registros. |

---

## 3. Mapa completo de registros (`0..52`)

### 3.1 Registros de control, estado, ciclos y compatibilidad (`0..11`)

| Dirección | Nombre | Acceso | Formato | Descripción |
|---:|---|---|---|---|
| `0` | `REG_RAY_OX` | R/W | Q16.16 (`int32`) | Origen X legado (escribe también `ray_ox_buffer[0]`). |
| `1` | `REG_RAY_OY` | R/W | Q16.16 (`int32`) | Origen Y legado (escribe también `ray_oy_buffer[0]`). |
| `2` | `REG_RAY_DX` | R/W | Q16.16 (`int32`) | Dirección X legada (escribe también `ray_dx_buffer[0]`). |
| `3` | `REG_RAY_DY` | R/W | Q16.16 (`int32`) | Dirección Y legada (escribe también `ray_dy_buffer[0]`). |
| `4` | `REG_SCENE_CX` | R/W | Q16.16 (`int32`) | Centro X de círculo único legado (`scene_count <= 1`). |
| `5` | `REG_SCENE_CY` | R/W | Q16.16 (`int32`) | Centro Y de círculo único legado (`scene_count <= 1`). |
| `6` | `REG_SCENE_R2` | R/W | Q16.16 (`int32`) | Radio al cuadrado legado (`scene_count <= 1`). |
| `7` (W) | `REG_CONTROL` | W | Bitmask `[2:0]` | Bit `0`: `start`; Bit `1`: limpia `done_sticky`; Bit `2`: limpia `protocol_error`. |
| `7` (R) | `REG_STATUS` | R | Bitmask `[3:0]` | `[0]=busy`, `[1]=done_sticky`, `[2]=hit`, `[3]=protocol_error`. |
| `8` | `REG_DISCRIMINANT_LO` | R | `uint32` | Bits `[31:0]` de `discriminant` de 64 bits (último rayo). |
| `9` | `REG_DISCRIMINANT_HI` | R | `int32` | Bits `[63:32]` de `discriminant` de 64 bits (último rayo). |
| `10` | `REG_CYCLES_LO` | R | `uint32` | Bits `[31:0]` del contador de ciclos de 64 bits (`clk_sys` 50 MHz). |
| `11` | `REG_CYCLES_HI` | R | `uint32` | Bits `[63:32]` del contador de ciclos de 64 bits (`clk_sys` 50 MHz). |

### 3.2 Registros de lote de rayos (`12..28`)

| Dirección | Nombre | Acceso | Formato | Descripción |
|---:|---|---|---|---|
| `12` | `REG_BATCH_SIZE` | R/W | `uint32` (`1..4`) | Cantidad de rayos activos en el lote. Valores `0` o `> 4` generan `protocol_error`. |
| `13..16` | `REG_RAY_OX_0..3` | R/W | Q16.16 (`int32`) | Coordenada `origin.x` de los rayos `0..3`. |
| `17..20` | `REG_RAY_OY_0..3` | R/W | Q16.16 (`int32`) | Coordenada `origin.y` de los rayos `0..3`. |
| `21..24` | `REG_RAY_DX_0..3` | R/W | Q16.16 (`int32`) | Componente `direction.x` de los rayos `0..3`. |
| `25..28` | `REG_RAY_DY_0..3` | R/W | Q16.16 (`int32`) | Componente `direction.y` de los rayos `0..3`. |

### 3.3 Registros de escena reutilizable (`29..37`)

Al reset (`reset_n = 0`), la FPGA inicializa `scene_count = 3` con los tres círculos de la escena por defecto (rojo, verde, azul). Escribir en `29..37` fija `scene_count = 3` y mantiene los valores entre lotes consecutivos.

| Dirección | Nombre | Acceso | Formato | Descripción |
|---:|---|---|---|---|
| `29..31` | `REG_SCENE_CX_0..2` | R/W | Q16.16 (`int32`) | Centro X de los círculos `0..2`. |
| `32..34` | `REG_SCENE_CY_0..2` | R/W | Q16.16 (`int32`) | Centro Y de los círculos `0..2`. |
| `35..37` | `REG_SCENE_R2_0..2` | R/W | Q16.16 (`int32`) | Radio al cuadrado (`r²`) de los círculos `0..2`. |

### 3.4 Registros de salida del lote y comando ISA (`38..52`)

| Dirección | Nombre | Acceso | Formato | Descripción |
|---:|---|---|---|---|
| `38` | `REG_BATCH_HIT` | R | `{28'd0, hit[3:0]}` | Máscara de impacto por rayo (`bit i = 1` si el rayo `i` impactó algún círculo). |
| `39..42` | `REG_BATCH_DISC_LO_0..3` | R | `uint32` | Bits `[31:0]` del discriminante saturado de 64 bits (Q32.32) para rayos `0..3`. |
| `43..46` | `REG_BATCH_DISC_HI_0..3` | R | `int32` | Bits `[63:32]` del discriminante saturado de 64 bits (Q32.32) para rayos `0..3`. |
| `47` | `REG_BATCH_HIT_CIRCLE` | R | 4 nibbles `[15:0]` | Índice del círculo ganador (`t_near` mínimo) por rayo: `[3:0]`=rayo 0, `[7:4]`=rayo 1, `[11:8]`=rayo 2, `[15:12]`=rayo 3 (`0..2` en impacto, `0xF` si no hay impacto). |
| `48..51` | `REG_BATCH_T_NEAR_0..3` | R | Q16.16 (`int32`) | Distancia `t_near` positiva más cercana del círculo ganador para rayos `0..3` (`0` si no hay impacto). |
| `52` | `REG_ISA_COMMAND` | R/W | `[31:8]` arg, `[7:0]` opcode | Ejecuta o registra opcodes ISA (`0x01..0x06`); la lectura retorna `{24'd0, last_isa_opcode}`. |

> Cualquier lectura o escritura a una dirección `> 52` activa `protocol_error` (`REG_STATUS[3] = 1`).

## 4. Secuencia generada por el host C++

Cada frame se agrupa en un flujo de instrucciones semánticas. Para cada lote, el orden es:

```text
LOAD_SCENE (una vez; opcode 01 + escena en 29..37)
por cada lote:
  LOAD_RAYS (opcode 02 + rayos activos en 13..28)
  CFG_BATCH (opcode 06 + batch_size en [15:8])
  EXEC_BATCH (opcode 03, tras limpiar REG_CONTROL con 06)
  READ_STATUS (opcode 04 + REG_STATUS y ciclos 10..11)
  READ_OUT (opcode 05 + nibbles de ganador en 47)
```

`CFG_BATCH` y `EXEC_BATCH` llevan su argumento/opcode en la misma escritura de 32 bits a `52`. El host comprueba que la configuración devuelta en `12` coincide, rechaza `busy` y `protocol_error`, limpia las banderas previas antes de iniciar, y aplica timeout independiente para mailbox y cálculo. `READ_STATUS` y `READ_OUT` son escrituras opcode seguidas por las lecturas a los registros de datos.

El backend JTAG serializa el flujo en un solo proceso `quartus_stp` y una sola apertura/bloqueo del dispositivo por frame, no ejecuta un proceso por instrucción. La interfaz C++ y el modo mock no incluyen ni enlazan bibliotecas propietarias de Quartus.

## 5. Validación ejecutada

El 2026-12-02, la prueba física `virtual_jtag_register_test.tcl` pasó en la DE1-SoC, incluidos `CFG_BATCH`, `EXEC_BATCH`, resultados exactos del lote de cuatro rayos y rechazo de tamaños inválidos. Después, `rt_benchmark --model all --include-fpga --width 17 --height 19 --runs 1 --warmup 0` ejecutó la ruta de instrucciones C++/JTAG y verificó igualdad RGB exacta entre sequential, SIMD y FPGA para los 323 píxeles. La sesión FPGA midió 23861 ciclos internos y 2685 ms de latencia de transporte.
