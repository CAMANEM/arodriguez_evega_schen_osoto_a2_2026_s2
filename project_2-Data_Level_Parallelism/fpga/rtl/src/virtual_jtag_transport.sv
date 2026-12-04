/**
 * @brief Puente de transacciones de registro sobre Virtual JTAG.
 *
 * Encapsula la IP sld_virtual_jtag, el protocolo IR/DR y el mailbox CDC.
 * La interfaz de sistema es independiente del mapa de registros del acelerador.
 */
module virtual_jtag_transport (
    input  logic        clk_sys,
    input  logic        reset_n,
    output logic        request_valid,
    input  logic        request_ready,
    output logic        request_write,
    output logic [7:0]  request_address,
    output logic [31:0] request_data,
    input  logic [31:0] response_data
);

    localparam logic [2:0] IR_WRITE         = 3'b001;
    localparam logic [2:0] IR_READ_DATA     = 3'b010;
    localparam logic [2:0] IR_STATUS        = 3'b011;
    localparam logic [2:0] IR_SET_ADDRESS   = 3'b100;
    localparam logic [2:0] IR_READ_REQUEST  = 3'b101;

    wire [2:0] ir_in;
    wire tck;
    wire tdi;
    wire tdo;
    wire capture_dr;
    wire shift_dr;
    wire update_dr;

    logic [31:0] shift_register;
    logic [40:0] mailbox_command;
    logic [7:0] selected_address_tck;
    logic request_toggle;
    logic request_sync_1;
    logic request_sync_2;
    logic acknowledge_toggle;
    logic acknowledge_sync_1;
    logic acknowledge_sync_2;
    logic [31:0] readback_system;
    logic [31:0] readback_tck;
    logic [1:0] sys_reset_sync;
    logic [1:0] tck_reset_sync;

    wire sys_reset_n = sys_reset_sync[1];
    wire tck_reset_n = tck_reset_sync[1];
    wire mailbox_ready = acknowledge_sync_2 == request_toggle;
    wire command_is_read = mailbox_command[40];

    assign tdo = shift_register[0];
    assign request_valid = request_sync_2 != acknowledge_toggle;
    assign request_write = !command_is_read;
    assign request_address = mailbox_command[39:32];
    assign request_data = mailbox_command[31:0];

    sld_virtual_jtag #(
        .sld_auto_instance_index("NO"),
        .sld_instance_index(0),
        .sld_ir_width(3)
    ) virtual_jtag (
        .ir_out(3'b000),
        .tdo(tdo),
        .ir_in(ir_in),
        .tck(tck),
        .tdi(tdi),
        .virtual_state_cdr(capture_dr),
        .virtual_state_cir(),
        .virtual_state_e1dr(),
        .virtual_state_e2dr(),
        .virtual_state_pdr(),
        .virtual_state_sdr(shift_dr),
        .virtual_state_udr(update_dr),
        .virtual_state_uir()
    );

    always_ff @(posedge clk_sys or negedge reset_n) begin
        if (!reset_n)
            sys_reset_sync <= 2'b00;
        else
            sys_reset_sync <= {sys_reset_sync[0], 1'b1};
    end

    always_ff @(posedge tck or negedge reset_n) begin
        if (!reset_n)
            tck_reset_sync <= 2'b00;
        else
            tck_reset_sync <= {tck_reset_sync[0], 1'b1};
    end

    always_ff @(posedge clk_sys or negedge sys_reset_n) begin
        if (!sys_reset_n) begin
            request_sync_1     <= 1'b0;
            request_sync_2     <= 1'b0;
            acknowledge_toggle <= 1'b0;
            readback_system    <= 32'd0;
        end else begin
            request_sync_1 <= request_toggle;
            request_sync_2 <= request_sync_1;

            if (request_valid && request_ready) begin
                if (command_is_read)
                    readback_system <= response_data;
                acknowledge_toggle <= request_sync_2;
            end
        end
    end

    always_ff @(posedge tck or negedge tck_reset_n) begin
        if (!tck_reset_n) begin
            shift_register        <= 32'd0;
            mailbox_command       <= 41'd0;
            selected_address_tck  <= 8'd0;
            request_toggle        <= 1'b0;
            acknowledge_sync_1    <= 1'b0;
            acknowledge_sync_2    <= 1'b0;
            readback_tck          <= 32'd0;
        end else begin
            acknowledge_sync_1 <= acknowledge_toggle;
            acknowledge_sync_2 <= acknowledge_sync_1;

            if (mailbox_ready)
                readback_tck <= readback_system;

            if (capture_dr) begin
                case (ir_in)
                    IR_READ_DATA: shift_register <= readback_tck;
                    IR_STATUS:    shift_register <= {31'd0, mailbox_ready};
                    default:      shift_register <= 32'd0;
                endcase
            end else if (shift_dr) begin
                shift_register <= {tdi, shift_register[31:1]};
            end else if (update_dr) begin
                case (ir_in)
                    IR_SET_ADDRESS: begin
                        selected_address_tck <= shift_register[7:0];
                    end
                    IR_WRITE: begin
                        if (mailbox_ready) begin
                            mailbox_command <= {
                                1'b0, selected_address_tck, shift_register
                            };
                            request_toggle <= ~request_toggle;
                        end
                    end
                    IR_READ_REQUEST: begin
                        if (mailbox_ready) begin
                            mailbox_command <= {
                                1'b1, selected_address_tck, 32'd0
                            };
                            request_toggle <= ~request_toggle;
                        end
                    end
                    default: begin
                    end
                endcase
            end
        end
    end

endmodule
