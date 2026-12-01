`timescale 1ns/1ps

module tb_batch_datapath_ray_intersection;
    localparam integer RAY_COUNT = 4;
    localparam integer CIRCLE_COUNT = 3;

    logic clk = 1'b0;
    logic reset_n = 1'b0;
    logic start = 1'b0;
    logic [7:0] batch_size = 8'd2;
    logic [1:0] scene_count = 2'd3;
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
    logic [1:0] batch_hit_circle [0:RAY_COUNT-1];
    logic signed [31:0] batch_t_near [0:RAY_COUNT-1];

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
        if (batch_hit_circle[0] !== 2'd0 || batch_t_near[0] <= 0)
            $fatal(1, "expected ray 0 to select circle 0 with positive t_near");
        if (batch_hit_circle[1] !== 2'd3 || batch_t_near[1] !== 0)
            $fatal(1, "expected ray 1 to have no winning circle or t_near");

        // Single-circle compatibility mode (matches legacy registers 0-6)
        @(negedge clk);
        batch_size = 8'd1;
        scene_count = 2'd1;
        scene_cx[0] = 32'sd0;
        scene_cy[0] = 32'sd0;
        scene_r2[0] = 32'sd65536;
        // Wide products, non-unit stress
        ray_ox[0] = -32'sd655360000;
        ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd655360000;
        ray_dy[0] = 32'sd0;

        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit !== 4'b0001 ||
            batch_discriminant[0] !== 64'sd1717986918400000000 ||
            batch_hit_circle[0] !== 2'd0 || batch_t_near[0] <= 0)
            $fatal(1, "wide stress failed: hit=%b disc=%0d", batch_hit, batch_discriminant[0]);

        // Ray pointing away in 1-circle mode must ignore circles 1 and 2
        @(negedge clk);
        ray_ox[0] = 32'sd131072;
        ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;
        ray_dy[0] = 32'sd0;

        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit !== 4'b0000 ||
            batch_discriminant[0] !== 64'sd17179869184 ||
            batch_hit_circle[0] !== 2'd3 || batch_t_near[0] !== 0)
            $fatal(1, "1-circle away failed: hit=%b disc=%0d", batch_hit, batch_discriminant[0]);

        // Repeat the same forward-hit operation without resetting the datapath.
        @(negedge clk);
        ray_ox[0] = -32'sd131072;
        ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;
        ray_dy[0] = 32'sd0;
        for (int repeat_index = 0; repeat_index < 2; repeat_index = repeat_index + 1) begin
            @(negedge clk); start = 1'b1;
            @(negedge clk); start = 1'b0;
            wait(done);
            #1;
            if (batch_hit !== 4'b0001 ||
                batch_discriminant[0] !== 64'sh0000000400000000 ||
                batch_hit_circle[0] !== 2'd0 ||
                batch_t_near[0] !== 32'sd65536)
                $fatal(1, "repeated forward hit %0d failed: hit=%b disc=0x%016h",
                    repeat_index, batch_hit, batch_discriminant[0]);
        end

        // Four-ray batch: forward hit, away miss, zero direction, and tangent.
        @(negedge clk);
        batch_size = 8'd4;
        ray_ox[0] = -32'sd131072; ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;   ray_dy[0] = 32'sd0;
        ray_ox[1] = 32'sd131072; ray_oy[1] = 32'sd0;
        ray_dx[1] = 32'sd65536;  ray_dy[1] = 32'sd0;
        ray_ox[2] = -32'sd131072; ray_oy[2] = 32'sd0;
        ray_dx[2] = 32'sd0;       ray_dy[2] = 32'sd0;
        ray_ox[3] = -32'sd131072; ray_oy[3] = 32'sd65536;
        ray_dx[3] = 32'sd65536;   ray_dy[3] = 32'sd0;

        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit !== 4'b1001 ||
            batch_discriminant[0] !== 64'sh0000000400000000 ||
            batch_discriminant[1] !== 64'sh0000000400000000 ||
            batch_discriminant[2] !== 64'sd0 ||
            batch_discriminant[3] !== 64'sd0 ||
            batch_hit_circle[0] !== 2'd0 ||
            batch_hit_circle[1] !== 2'd3 ||
            batch_hit_circle[2] !== 2'd3 ||
            batch_hit_circle[3] !== 2'd0 ||
            batch_t_near[0] !== 32'sd65536 ||
            batch_t_near[1] !== 32'sd0 ||
            batch_t_near[2] !== 32'sd0 ||
            batch_t_near[3] !== 32'sd131072)
            $fatal(1, "four-ray batch failed: hit=%b disc0=0x%016h disc1=0x%016h",
                batch_hit, batch_discriminant[0], batch_discriminant[1]);

        $display("PASS: exact four-ray batch outputs");
        $display("PASS: batch of three circles and four-ray buffer");
        $finish;
    end
endmodule
