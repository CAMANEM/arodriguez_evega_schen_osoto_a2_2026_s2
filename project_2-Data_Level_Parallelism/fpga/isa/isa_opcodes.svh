/**
 * @file isa_opcodes.svh
 * @brief Definiciones binarias de opcodes del ISA mínimo del acelerador FPGA.
 *
 * Concilia los mnemónicos de la Demostración 2 (Cuadro II) con el transporte
 * Virtual JTAG (IR_* + mapa de registros 0..52) y el registro REG_ISA_COMMAND (52).
 */
`ifndef RAY_TRACING_ISA_OPCODES_SVH
`define RAY_TRACING_ISA_OPCODES_SVH

`define ISA_SET_SCENE    8'h01
`define ISA_LOAD_BUFFER  8'h02
`define ISA_EXEC_BATCH   8'h03
`define ISA_READ_STATUS  8'h04
`define ISA_READ_OUTPUT  8'h05
`define ISA_CFG_BATCH    8'h06

`endif
