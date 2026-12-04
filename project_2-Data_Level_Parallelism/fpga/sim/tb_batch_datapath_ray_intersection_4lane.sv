`timescale 1ns/1ps

module tb_batch_datapath_ray_intersection_4lane;
    localparam integer RAY_COUNT = 4;
    localparam integer MAX_OBJECTS = 4;

    logic clk = 1'b0;
    logic reset_n = 1'b0;
    logic start = 1'b0;
    logic [7:0] batch_size = 8'd4;
    logic [2:0] scene_count = 3'd4;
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
    integer all_lanes_overlap_cycles = 0;
    integer inactive_fourth_lane_cycles = 0;

    always #10 clk = ~clk;
    always @(posedge clk) begin
        if (reset_n && (&dut.lane_busy))
            all_lanes_overlap_cycles <= all_lanes_overlap_cycles + 1;
        if (reset_n && dut.busy && batch_size == 8'd3 && !dut.lane_busy[3])
            inactive_fourth_lane_cycles <= inactive_fourth_lane_cycles + 1;
    end

    batch_datapath_ray_intersection_4lane #(
        .RAY_COUNT(RAY_COUNT),
        .MAX_OBJECTS(MAX_OBJECTS)
    ) dut (.*);

    task automatic run_batch(input logic [7:0] requested_size);
        begin
            @(negedge clk);
            batch_size = requested_size;
            start = 1'b1;
            @(negedge clk);
            start = 1'b0;
            wait(done);
            #1;
        end
    endtask

    initial begin
        ray_ox[0] = -32'sd131072; ray_oy[0] = 32'sd0;
        ray_dx[0] = 32'sd65536;   ray_dy[0] = 32'sd0;
        ray_ox[1] = 32'sd131072;  ray_oy[1] = 32'sd0;
        ray_dx[1] = 32'sd65536;   ray_dy[1] = 32'sd0;
        ray_ox[2] = -32'sd131072; ray_oy[2] = 32'sd0;
        ray_dx[2] = 32'sd0;       ray_dy[2] = 32'sd0;
        ray_ox[3] = -32'sd131072; ray_oy[3] = 32'sd65536;
        ray_dx[3] = 32'sd65536;   ray_dy[3] = 32'sd0;

        scene_cx[0] = 32'sd0; scene_cy[0] = 32'sd0;
        scene_r2[0] = 32'sd65536;
        for (int object_index = 1; object_index < MAX_OBJECTS; object_index++) begin
            scene_cx[object_index] = 32'sd0;
            scene_cy[object_index] = 32'sd655360;
            scene_r2[object_index] = 32'sd65536;
        end

        #25 reset_n = 1'b1;
        run_batch(8'd4);
        if (batch_hit !== 4'b1001 ||
            batch_discriminant[0] !== 64'shFFFFFE7400080001 ||
            batch_discriminant[1] !== 64'shFFFFFE7400000000 ||
            batch_discriminant[2] !== 64'sd0 ||
            batch_discriminant[3] !== 64'shFFFFFEC000080001 ||
            batch_hit_circle[0] !== 4'd0 ||
            batch_hit_circle[1] !== 4'hF ||
            batch_hit_circle[2] !== 4'hF ||
            batch_hit_circle[3] !== 4'd0 ||
            batch_t_near[0] !== 32'sd65536 ||
            batch_t_near[1] !== 32'sd0 ||
            batch_t_near[2] !== 32'sd0 ||
            batch_t_near[3] !== 32'sd130710)
            $fatal(1, "four-lane outputs failed: hit=%b disc=%h,%h,%h,%h circle=%h,%h,%h,%h t=%h,%h,%h,%h",
                batch_hit, batch_discriminant[0], batch_discriminant[1],
                batch_discriminant[2], batch_discriminant[3],
                batch_hit_circle[0], batch_hit_circle[1],
                batch_hit_circle[2], batch_hit_circle[3],
                batch_t_near[0], batch_t_near[1], batch_t_near[2], batch_t_near[3]);
        if (all_lanes_overlap_cycles == 0)
            $fatal(1, "all four lanes never overlapped in execution");

        run_batch(8'd3);
        if (batch_hit !== 4'b0001 ||
            batch_hit_circle[0] !== 4'd0 ||
            batch_hit_circle[1] !== 4'hF ||
            batch_hit_circle[2] !== 4'hF ||
            batch_hit_circle[3] !== 4'hF ||
            batch_t_near[0] !== 32'sd65536 ||
            batch_t_near[1] !== 32'sd0 ||
            batch_t_near[2] !== 32'sd0 ||
            batch_t_near[3] !== 32'sd0)
            $fatal(1, "three-ray partial batch failed: hit=%b", batch_hit);
        if (inactive_fourth_lane_cycles == 0)
            $fatal(1, "fourth lane was active during a three-ray batch");

        run_batch(8'd1);
        if (batch_hit !== 4'b0001 ||
            batch_hit_circle[0] !== 4'd0 ||
            batch_hit_circle[1] !== 4'hF ||
            batch_hit_circle[2] !== 4'hF ||
            batch_hit_circle[3] !== 4'hF)
            $fatal(1, "single-ray batch retained stale lane results");

        scene_count = 3'd1;
        scene_cx[0] = -32'sd196608;
        scene_cy[0] = 32'sd0;
        scene_r2[0] = 32'sd47368;
        ray_ox[0] = 32'sd0;
        ray_oy[0] = 32'sd524288;
        ray_dx[0] = -32'sd16789;
        ray_dy[0] = -32'sd63349;
        run_batch(8'd1);
        if (batch_hit[0] !== 1'b0 || batch_hit_circle[0] !== 4'hF)
            $fatal(1, "near-tangent ray outside the red circle was reported as a hit");

        $display("PASS: four-lane exact outputs and simultaneous execution");
        $display("PASS: partial batches of three and one preserve result order");
        $display("PASS: Q16.16 near-tangent ray remains a miss");
        $finish;
    end
endmodule
