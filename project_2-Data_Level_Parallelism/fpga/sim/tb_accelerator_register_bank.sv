`timescale 1ns/1ps

module tb_accelerator_register_bank;
    logic clk_sys = 1'b0;
    logic reset_n = 1'b0;
    logic request_valid = 1'b0;
    logic request_ready;
    logic request_write = 1'b0;
    logic [7:0] request_address = 8'd0;
    logic [31:0] request_data = 32'd0;
    logic [31:0] response_data;
    logic busy = 1'b0;
    logic done = 1'b0;
    logic hit = 1'b0;
    logic signed [63:0] discriminant = 64'sd0;
    logic [63:0] cycle_count = 64'd0;
    logic signed [31:0] ray_ox;
    logic signed [31:0] ray_oy;
    logic signed [31:0] ray_dx;
    logic signed [31:0] ray_dy;
    logic signed [31:0] scene_cx;
    logic signed [31:0] scene_cy;
    logic signed [31:0] scene_r2;
    logic signed [31:0] ray_ox_buffer [0:3];
    logic signed [31:0] ray_oy_buffer [0:3];
    logic signed [31:0] ray_dx_buffer [0:3];
    logic signed [31:0] ray_dy_buffer [0:3];
    logic signed [31:0] scene_cx_buffer [0:3];
    logic signed [31:0] scene_cy_buffer [0:3];
    logic signed [31:0] scene_r2_buffer [0:3];
    logic [7:0] batch_size;
    logic [2:0] scene_count;
    logic [3:0] batch_hit = 4'd0;
    logic signed [63:0] batch_discriminant [0:3];
    logic [3:0] batch_hit_circle [0:3];
    logic signed [31:0] batch_t_near [0:3];
    logic accelerator_start;

    always #10 clk_sys = ~clk_sys;

    accelerator_register_bank #(.MAX_OBJECTS(4)) dut (.*);

    task automatic write_reg(input logic [7:0] address,
                             input logic [31:0] value);
        begin
            @(negedge clk_sys);
            request_write = 1'b1;
            request_address = address;
            request_data = value;
            request_valid = 1'b1;
            @(posedge clk_sys);
            #1;
            request_valid = 1'b0;
        end
    endtask

    task automatic read_reg(input logic [7:0] address,
                            output logic [31:0] value);
        begin
            @(negedge clk_sys);
            request_write = 1'b0;
            request_address = address;
            request_valid = 1'b1;
            #1;
            value = response_data;
            @(posedge clk_sys);
            #1;
            request_valid = 1'b0;
        end
    endtask

    logic [31:0] read_value;

    initial begin
        for (int i = 0; i < 4; i = i + 1) begin
            batch_discriminant[i] = 64'sd0;
            batch_hit_circle[i] = 4'hF;
            batch_t_near[i] = 32'sd0;
        end

        repeat (2) @(negedge clk_sys);
        reset_n = 1'b1;
        @(negedge clk_sys);

        if (request_ready !== 1'b1 || scene_count !== 3'd3 ||
            scene_cx_buffer[0] !== -32'sd196608 ||
            scene_cx_buffer[2] !== 32'sd196608)
            $fatal(1, "register bank reset defaults did not initialize");

        write_reg(8'd13, 32'hFFFE0000);
        if (ray_ox_buffer[0] !== -32'sd131072)
            $fatal(1, "ray input write did not update buffer");
        read_reg(8'd13, read_value);
        if (read_value !== 32'hFFFE0000)
            $fatal(1, "ray input readback mismatch: 0x%08h", read_value);

        write_reg(8'd12, 32'd4);
        read_reg(8'd12, read_value);
        if (read_value !== 32'd4 || batch_size !== 8'd4)
            $fatal(1, "valid batch size write/readback failed");

        write_reg(8'd12, 32'd0);
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) == 0)
            $fatal(1, "invalid batch size did not set protocol_error");

        write_reg(8'd7, 32'd4);
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) != 0)
            $fatal(1, "protocol_error clear bit did not clear the flag");

        write_reg(8'd7, 32'd1);
        if (accelerator_start !== 1'b1)
            $fatal(1, "control start did not produce accelerator_start");
        @(posedge clk_sys);
        #1;
        if (accelerator_start !== 1'b0)
            $fatal(1, "accelerator_start was not a one-cycle pulse");

        busy = 1'b1;
        write_reg(8'd13, 32'd123);
        busy = 1'b0;
        if (ray_ox_buffer[0] !== -32'sd131072)
            $fatal(1, "write while busy modified the input buffer");
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) == 0)
            $fatal(1, "write while busy did not set protocol_error");

        write_reg(8'd7, 32'd4);
        write_reg(8'd52, 32'd4);
        read_reg(8'd52, read_value);
        if (read_value !== 32'd4 || scene_count !== 3'd4)
            $fatal(1, "four-object scene count was not accepted");
        write_reg(8'd53, 32'd3);
        write_reg(8'd54, 32'sd0);
        write_reg(8'd55, 32'sd0);
        write_reg(8'd56, 32'sd65536);
        if (scene_cx_buffer[3] !== 32'sd0 ||
            scene_cy_buffer[3] !== 32'sd0 ||
            scene_r2_buffer[3] !== 32'sd65536)
            $fatal(1, "indexed fourth-object descriptor was not written");
        write_reg(8'd7, 32'd4);
        write_reg(8'd52, 32'd0);
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) == 0 || scene_count !== 3'd4)
            $fatal(1, "zero-object scene was not rejected atomically");

        write_reg(8'd7, 32'd4);
        write_reg(8'd52, 32'd5);
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) == 0 || scene_count !== 3'd4)
            $fatal(1, "invalid scene count was not rejected atomically");

        write_reg(8'd7, 32'd4);
        write_reg(8'd53, 32'd4);
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) == 0)
            $fatal(1, "out-of-range scene index was not rejected");

        write_reg(8'd7, 32'd4);
        write_reg(8'd53, 32'd3);
        read_reg(8'd56, read_value);
        if (read_value !== 32'd65536)
            $fatal(1, "indexed descriptor readback failed");
        read_reg(8'd57, read_value);
        if (read_value !== 32'd0)
            $fatal(1, "out-of-range read did not return zero");
        read_reg(8'd7, read_value);
        if ((read_value & 32'd8) == 0)
            $fatal(1, "out-of-range read did not set protocol_error");

        $display("PASS: accelerator register bank and indexed scene transactions");
        $finish;
    end
endmodule
