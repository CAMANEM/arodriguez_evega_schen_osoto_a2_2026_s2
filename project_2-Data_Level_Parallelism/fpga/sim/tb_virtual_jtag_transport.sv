`timescale 1ns/1ps

module tb_virtual_jtag_transport;
    logic clk_sys = 1'b0;
    logic reset_n = 1'b1;
    logic request_valid;
    logic request_ready = 1'b1;
    logic request_write;
    logic [7:0] request_address;
    logic [31:0] request_data;
    logic [31:0] response_data;
    logic [31:0] registers [0:255];

    always #10 clk_sys = ~clk_sys;

    assign response_data = registers[request_address];

    virtual_jtag_transport dut (
        .clk_sys(clk_sys),
        .reset_n(reset_n),
        .request_valid(request_valid),
        .request_ready(request_ready),
        .request_write(request_write),
        .request_address(request_address),
        .request_data(request_data),
        .response_data(response_data)
    );

    always_ff @(posedge clk_sys or negedge reset_n) begin
        if (!reset_n) begin
            for (int index = 0; index < 256; index = index + 1)
                registers[index] <= 32'd0;
        end else if (request_valid && request_ready && request_write) begin
            registers[request_address] <= request_data;
        end
    end

    task automatic pulse_tck;
        begin
            #5;
            dut.virtual_jtag.tck = 1'b1;
            #5;
            dut.virtual_jtag.tck = 1'b0;
        end
    endtask

    task automatic drive_scan(input logic [2:0] instruction,
                              input logic [31:0] value);
        begin
            dut.virtual_jtag.ir_in = instruction;
            dut.virtual_jtag.virtual_state_sdr = 1'b1;
            for (int bit_index = 0; bit_index < 32; bit_index = bit_index + 1) begin
                dut.virtual_jtag.tdi = value[bit_index];
                pulse_tck();
            end
            dut.virtual_jtag.virtual_state_sdr = 1'b0;
            dut.virtual_jtag.virtual_state_udr = 1'b1;
            pulse_tck();
            dut.virtual_jtag.virtual_state_udr = 1'b0;
        end
    endtask

    task automatic capture_scan(input logic [2:0] instruction);
        begin
            dut.virtual_jtag.ir_in = instruction;
            dut.virtual_jtag.virtual_state_cdr = 1'b1;
            pulse_tck();
            dut.virtual_jtag.virtual_state_cdr = 1'b0;
        end
    endtask

    task automatic shift_out_word(output logic [31:0] value);
        begin
            dut.virtual_jtag.virtual_state_sdr = 1'b1;
            for (int bit_index = 0; bit_index < 32; bit_index = bit_index + 1) begin
                value[bit_index] = dut.virtual_jtag.tdo;
                dut.virtual_jtag.tdi = 1'b0;
                pulse_tck();
            end
            dut.virtual_jtag.virtual_state_sdr = 1'b0;
        end
    endtask

    task automatic settle_mailbox;
        begin
            repeat (12)
                pulse_tck();
            if (!dut.mailbox_ready)
                $fatal(1, "Virtual JTAG mailbox did not become ready");
        end
    endtask

    logic [31:0] read_value;

    initial begin
        #1 reset_n = 1'b0;
        repeat (3) @(negedge clk_sys);
        repeat (3) pulse_tck();
        reset_n = 1'b1;
        repeat (3) pulse_tck();
        settle_mailbox();

        drive_scan(3'b100, 32'd13);
        drive_scan(3'b001, 32'hA55A1234);
        settle_mailbox();
        if (registers[13] !== 32'hA55A1234)
            $fatal(1, "Virtual JTAG write transaction was not delivered");

        drive_scan(3'b100, 32'd13);
        drive_scan(3'b101, 32'd0);
        settle_mailbox();
        pulse_tck();
        capture_scan(3'b010);
        shift_out_word(read_value);
        if (read_value !== 32'hA55A1234)
            $fatal(1, "Virtual JTAG readback mismatch: 0x%08h", read_value);

        $display("PASS: Virtual JTAG transport write/read and mailbox handshake");
        $finish;
    end
endmodule
