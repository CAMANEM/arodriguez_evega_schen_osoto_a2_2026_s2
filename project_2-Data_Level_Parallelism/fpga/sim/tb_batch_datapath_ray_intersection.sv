`timescale 1ns/1ps

module tb_batch_datapath_ray_intersection;
    localparam integer RAY_COUNT = 4;
    localparam integer MAX_OBJECTS = 4;

    logic clk = 1'b0;
    logic reset_n = 1'b0;
    logic start = 1'b0;
    logic [7:0] batch_size = 8'd2;
    logic [2:0] scene_count = 3'd3;
    logic signed [31:0] ray_ox [0:RAY_COUNT-1];
    logic signed [31:0] ray_oy [0:RAY_COUNT-1];
    logic signed [31:0] ray_dx [0:RAY_COUNT-1];
    logic signed [31:0] ray_dy [0:RAY_COUNT-1];
    logic signed [31:0] scene_cx [0:MAX_OBJECTS-1];
    logic signed [31:0] scene_cy [0:MAX_OBJECTS-1];
    logic signed [31:0] scene_r2 [0:MAX_OBJECTS-1];
    logic busy;
    logic done;
    logic hit;
    logic signed [63:0] discriminant;
    logic [RAY_COUNT-1:0] batch_hit;
    logic signed [63:0] batch_discriminant [0:RAY_COUNT-1];
    logic [3:0] batch_hit_circle [0:RAY_COUNT-1];
    logic signed [31:0] batch_t_near [0:RAY_COUNT-1];
    integer simultaneous_lane_cycles = 0;

    always #10 clk = ~clk;
    always @(posedge clk) begin
        if (reset_n && dut.lane0_busy && dut.lane1_busy)
            simultaneous_lane_cycles <= simultaneous_lane_cycles + 1;
    end

    batch_datapath_ray_intersection #(.MAX_OBJECTS(MAX_OBJECTS)) dut (.*);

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
        scene_cx[3] = 32'sd0;       scene_cy[3] = 32'sd0;
        scene_r2[3] = 32'sd0;

        #25 reset_n = 1'b1;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;

        wait(done);
        #1;
        if (batch_hit !== 4'b0001)
            $fatal(1, "expected batch_hit=0001, got %b", batch_hit);
        if (batch_hit_circle[0] !== 4'd0 || batch_t_near[0] <= 0)
            $fatal(1, "expected ray 0 to select circle 0 with positive t_near");
        if (batch_hit_circle[1] !== 4'hF || batch_t_near[1] !== 0)
            $fatal(1, "expected ray 1 to have no winning circle or t_near");

        // The fourth object index must remain distinct from the miss sentinel.
        @(negedge clk);
        batch_size = 8'd1;
        scene_count = 3'd4;
        for (int object_index = 0; object_index < 3; object_index = object_index + 1) begin
            scene_cx[object_index] = 32'sd0;
            scene_cy[object_index] = 32'sd0;
            scene_r2[object_index] = 32'sd0;
        end
        scene_cx[3] = 32'sd0;
        scene_cy[3] = 32'sd0;
        scene_r2[3] = 32'sd65536;
        ray_ox[0] = -32'sd131072;
        ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;
        ray_dy[0] = 32'sd0;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit[0] !== 1'b1 || batch_hit_circle[0] !== 4'd3 ||
            batch_t_near[0] !== 32'sd65536)
            $fatal(1, "fourth object hit was confused with miss sentinel");

        // The nearest hit must be independent of object order.
        @(negedge clk);
        scene_count = 3'd2;
        scene_cx[0] = 32'sd0;
        scene_cy[0] = 32'sd0;
        scene_r2[0] = 32'sd65536;
        scene_cx[1] = 32'sd131072;
        scene_cy[1] = 32'sd0;
        scene_r2[1] = 32'sd65536;
        ray_ox[0] = -32'sd262144;
        ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;
        ray_dy[0] = 32'sd0;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit[0] !== 1'b1 || batch_hit_circle[0] !== 4'd0 ||
            batch_t_near[0] !== 32'sd196608 ||
            batch_discriminant[0] !== 64'sh0000000400000000)
            $fatal(1, "nearest object selection failed in forward order");

        @(negedge clk);
        scene_cx[0] = 32'sd131072;
        scene_cx[1] = 32'sd0;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit[0] !== 1'b1 || batch_hit_circle[0] !== 4'd1 ||
            batch_t_near[0] !== 32'sd196608 ||
            batch_discriminant[0] !== 64'sh0000000400000000)
            $fatal(1, "nearest object selection changed after reordering");

        // Single-circle compatibility mode (matches legacy registers 0-6)
        @(negedge clk);
        batch_size = 8'd1;
        scene_count = 3'd1;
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
            batch_hit_circle[0] !== 4'd0 || batch_t_near[0] <= 0)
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
            batch_hit_circle[0] !== 4'hF || batch_t_near[0] !== 0)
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
                batch_hit_circle[0] !== 4'd0 ||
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
            batch_hit_circle[0] !== 4'd0 ||
            batch_hit_circle[1] !== 4'hF ||
            batch_hit_circle[2] !== 4'hF ||
            batch_hit_circle[3] !== 4'd0 ||
            batch_t_near[0] !== 32'sd65536 ||
            batch_t_near[1] !== 32'sd0 ||
            batch_t_near[2] !== 32'sd0 ||
            batch_t_near[3] !== 32'sd131072)
            $fatal(1, "four-ray batch failed: hit=%b disc0=0x%016h disc1=0x%016h",
                batch_hit, batch_discriminant[0], batch_discriminant[1]);

        if (simultaneous_lane_cycles == 0)
            $fatal(1, "the two ray lanes never overlapped in execution");

        // Odd-sized batches must leave the second lane idle for the final ray.
        @(negedge clk);
        batch_size = 8'd3;
        @(negedge clk); start = 1'b1;
        @(negedge clk); start = 1'b0;
        wait(done);
        #1;
        if (batch_hit !== 4'b0001 ||
            batch_hit_circle[0] !== 4'd0 ||
            batch_hit_circle[1] !== 4'hF ||
            batch_hit_circle[2] !== 4'hF ||
            batch_hit_circle[3] !== 4'hF ||
            batch_t_near[0] !== 32'sd65536 ||
            batch_t_near[1] !== 32'sd0 ||
            batch_t_near[2] !== 32'sd0)
            $fatal(1, "odd three-ray batch did not preserve ordered outputs");

        $display("PASS: exact four-ray batch outputs");
        $display("PASS: dual-lane overlap and odd three-ray batch");
        $finish;
    end
endmodule
