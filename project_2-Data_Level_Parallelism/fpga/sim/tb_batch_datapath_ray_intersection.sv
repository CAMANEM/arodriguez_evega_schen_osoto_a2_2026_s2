`timescale 1ns/1ps

module tb_batch_datapath_ray_intersection;
    localparam integer RAY_COUNT = 4;
    localparam integer CIRCLE_COUNT = 3;

    logic clk = 1'b0;
    logic reset_n = 1'b0;
    logic start = 1'b0;
    logic [7:0] batch_size = 8'd2;
    logic signed [31:0] ray_ox [0:RAY_COUNT-1];
    logic signed [31:0] ray_oy [0:RAY_COUNT-1];
    logic signed [31:0] ray_dx [0:RAY_COUNT-1];
    logic signed [31:0] ray_dy [0:RAY_COUNT-1];
    logic signed [31:0] scene_cx [0:CIRCLE_COUNT-1];
    logic signed [31:0] scene_cy [0:CIRCLE_COUNT-1];
    logic signed [31:0] scene_r2 [0:CIRCLE_COUNT-1];
    logic busy;
    logic done;
    logic hit;
    logic signed [63:0] discriminant;
    logic [RAY_COUNT-1:0] batch_hit;
    logic signed [63:0] batch_discriminant [0:RAY_COUNT-1];

    always #10 clk = ~clk;

    batch_datapath_ray_intersection dut (.*);

    initial begin
        ray_ox[0] = -32'sd262144; ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;   ray_dy[0] = 32'sd0;
        ray_ox[1] = 32'sd196608;  ray_oy[1] = 32'sd0;
        ray_dx[1] = 32'sd65536;   ray_dy[1] = 32'sd0;
        ray_ox[2] = 32'sd0;        ray_oy[2] = 32'sd0;
        ray_dx[2] = 32'sd65536;   ray_dy[2] = 32'sd0;
        ray_ox[3] = 32'sd0;        ray_oy[3] = 32'sd196608;
        ray_dx[3] = 32'sd65536;   ray_dy[3] = 32'sd0;

        scene_cx[0] = -32'sd196608; scene_cy[0] = 32'sd0;
        scene_r2[0] = 32'sd47368;
        scene_cx[1] = 32'sd0;       scene_cy[1] = 32'sd0;
        scene_r2[1] = 32'sd119430;
        scene_cx[2] = 32'sd196608;  scene_cy[2] = 32'sd0;
        scene_r2[2] = 32'sd27689;

        #25 reset_n = 1'b1;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;

        wait(done);
        #1;
        if (batch_hit !== 4'b0001)
            $fatal(1, "expected batch_hit=0001, got %b", batch_hit);
        $display("PASS: batch of three circles and four-ray buffer");
        $finish;
    end
endmodule
