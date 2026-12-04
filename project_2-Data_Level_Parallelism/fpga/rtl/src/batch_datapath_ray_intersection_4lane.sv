/**
 * @brief Executes each batch on four independent ray-intersection lanes.
 *
 * A lane is started only when its input ray is active. Results remain indexed
 * by the original batch order, including for partial batches.
 */
module batch_datapath_ray_intersection_4lane #(
    parameter integer RAY_COUNT = 4,
    parameter integer MAX_OBJECTS = 4
) (
    input  logic clk,
    input  logic reset_n,
    input  logic start,
    input  logic [7:0] batch_size,
    input  logic [2:0] scene_count,
    input  logic signed [31:0] ray_ox [0:RAY_COUNT-1],
    input  logic signed [31:0] ray_oy [0:RAY_COUNT-1],
    input  logic signed [31:0] ray_dx [0:RAY_COUNT-1],
    input  logic signed [31:0] ray_dy [0:RAY_COUNT-1],
    input  logic signed [31:0] scene_cx [0:MAX_OBJECTS-1],
    input  logic signed [31:0] scene_cy [0:MAX_OBJECTS-1],
    input  logic signed [31:0] scene_r2 [0:MAX_OBJECTS-1],
    output logic busy,
    output logic done,
    output logic hit,
    output logic signed [63:0] discriminant,
    output logic [RAY_COUNT-1:0] batch_hit,
    output logic signed [63:0] batch_discriminant [0:RAY_COUNT-1],
    output logic [3:0] batch_hit_circle [0:RAY_COUNT-1],
    output logic signed [31:0] batch_t_near [0:RAY_COUNT-1]
);
    localparam integer RAY_LANES = 4;
    localparam logic [7:0] RAY_COUNT_U8 = RAY_COUNT[7:0];

    typedef enum logic [1:0] {
        BATCH_IDLE,
        BATCH_RUN,
        BATCH_FINISH
    } batch_state_t;
    batch_state_t batch_state;

    logic [7:0] active_count;
    logic [RAY_LANES-1:0] lane_active;
    logic [RAY_LANES-1:0] lane_complete;
    logic [RAY_LANES-1:0] lane_start;
    logic [RAY_LANES-1:0] lane_busy;
    logic [RAY_LANES-1:0] lane_done;
    logic [RAY_LANES-1:0] lane_hit;
    logic all_lanes_complete;
    logic signed [63:0] lane_discriminant [0:RAY_LANES-1];
    logic signed [31:0] lane_ray_ox [0:RAY_LANES-1];
    logic signed [31:0] lane_ray_oy [0:RAY_LANES-1];
    logic signed [31:0] lane_ray_dx [0:RAY_LANES-1];
    logic signed [31:0] lane_ray_dy [0:RAY_LANES-1];
    logic lane_batch_hit [0:RAY_LANES-1];
    logic signed [63:0] lane_batch_discriminant [0:RAY_LANES-1];
    logic [3:0] lane_batch_hit_circle [0:RAY_LANES-1];
    logic signed [31:0] lane_batch_t_near [0:RAY_LANES-1];

    integer lane_index;
    integer result_index;

    always_comb begin
        all_lanes_complete = 1'b1;
        for (lane_index = 0; lane_index < RAY_LANES; lane_index = lane_index + 1) begin
            lane_ray_ox[lane_index] = ray_ox[lane_index];
            lane_ray_oy[lane_index] = ray_oy[lane_index];
            lane_ray_dx[lane_index] = ray_dx[lane_index];
            lane_ray_dy[lane_index] = ray_dy[lane_index];
            if (lane_active[lane_index] &&
                !(lane_complete[lane_index] || lane_done[lane_index]))
                all_lanes_complete = 1'b0;
        end
    end

    genvar lane;
    generate
        for (lane = 0; lane < RAY_LANES; lane = lane + 1) begin : ray_lanes
            ray_intersection_lane_scalar #(
                .MAX_OBJECTS(MAX_OBJECTS)
            ) intersection (
                .clk(clk),
                .reset_n(reset_n),
                .start(lane_start[lane]),
                .scene_count(scene_count),
                .ray_ox(lane_ray_ox[lane]),
                .ray_oy(lane_ray_oy[lane]),
                .ray_dx(lane_ray_dx[lane]),
                .ray_dy(lane_ray_dy[lane]),
                .scene_cx(scene_cx),
                .scene_cy(scene_cy),
                .scene_r2(scene_r2),
                .busy(lane_busy[lane]),
                .done(lane_done[lane]),
                .hit(lane_hit[lane]),
                .discriminant(lane_discriminant[lane]),
                .batch_hit(lane_batch_hit[lane]),
                .batch_discriminant(lane_batch_discriminant[lane]),
                .batch_hit_circle(lane_batch_hit_circle[lane]),
                .batch_t_near(lane_batch_t_near[lane])
            );
        end
    endgenerate

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            batch_state <= BATCH_IDLE;
            busy <= 1'b0;
            done <= 1'b0;
            hit <= 1'b0;
            discriminant <= '0;
            active_count <= '0;
            lane_active <= '0;
            lane_complete <= '1;
            lane_start <= '0;
            batch_hit <= '0;
            for (result_index = 0; result_index < RAY_COUNT; result_index = result_index + 1) begin
                batch_discriminant[result_index] <= '0;
                batch_hit_circle[result_index] <= 4'hF;
                batch_t_near[result_index] <= 32'sd0;
            end
        end else begin
            done <= 1'b0;
            lane_start <= '0;

            case (batch_state)
                BATCH_IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        active_count <= (batch_size > RAY_COUNT_U8) ?
                                        RAY_COUNT_U8 : batch_size;
                        lane_active <= '0;
                        lane_complete <= '1;
                        for (result_index = 0; result_index < RAY_COUNT;
                             result_index = result_index + 1) begin
                            if (result_index < batch_size) begin
                                lane_active[result_index] <= 1'b1;
                                lane_complete[result_index] <= 1'b0;
                                lane_start[result_index] <= 1'b1;
                            end
                            batch_discriminant[result_index] <= '0;
                            batch_hit_circle[result_index] <= 4'hF;
                            batch_t_near[result_index] <= 32'sd0;
                        end
                        batch_hit <= '0;
                        busy <= 1'b1;
                        hit <= 1'b0;
                        batch_state <= BATCH_RUN;
                    end
                end

                BATCH_RUN: begin
                    for (result_index = 0; result_index < RAY_COUNT;
                         result_index = result_index + 1) begin
                        if (lane_active[result_index] && lane_done[result_index] &&
                            !lane_complete[result_index]) begin
                            batch_hit[result_index] <= lane_batch_hit[result_index];
                            batch_discriminant[result_index] <=
                                lane_batch_discriminant[result_index];
                            batch_hit_circle[result_index] <=
                                lane_batch_hit_circle[result_index];
                            batch_t_near[result_index] <= lane_batch_t_near[result_index];
                            lane_complete[result_index] <= 1'b1;
                        end
                    end

                    if (all_lanes_complete)
                        batch_state <= BATCH_FINISH;
                end

                BATCH_FINISH: begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    hit <= |batch_hit;
                    if (active_count != 8'd0)
                        discriminant <= batch_discriminant[active_count - 8'd1];
                    batch_state <= BATCH_IDLE;
                end

                default: batch_state <= BATCH_IDLE;
            endcase
        end
    end
endmodule

module ray_intersection_lane_scalar #(
    parameter integer MAX_OBJECTS = 4
) (
    input  logic clk,
    input  logic reset_n,
    input  logic start,
    input  logic [2:0] scene_count,
    input  logic signed [31:0] ray_ox,
    input  logic signed [31:0] ray_oy,
    input  logic signed [31:0] ray_dx,
    input  logic signed [31:0] ray_dy,
    input  logic signed [31:0] scene_cx [0:MAX_OBJECTS-1],
    input  logic signed [31:0] scene_cy [0:MAX_OBJECTS-1],
    input  logic signed [31:0] scene_r2 [0:MAX_OBJECTS-1],
    output logic busy,
    output logic done,
    output logic hit,
    output logic signed [63:0] discriminant,
    output logic batch_hit,
    output logic signed [63:0] batch_discriminant,
    output logic [3:0] batch_hit_circle,
    output logic signed [31:0] batch_t_near
);
    logic signed [31:0] ray_ox_array [0:0];
    logic signed [31:0] ray_oy_array [0:0];
    logic signed [31:0] ray_dx_array [0:0];
    logic signed [31:0] ray_dy_array [0:0];
    logic [0:0] lane_batch_hit;
    logic signed [63:0] lane_batch_discriminant [0:0];
    logic [3:0] lane_batch_hit_circle [0:0];
    logic signed [31:0] lane_batch_t_near [0:0];

    always_comb begin
        ray_ox_array[0] = ray_ox;
        ray_oy_array[0] = ray_oy;
        ray_dx_array[0] = ray_dx;
        ray_dy_array[0] = ray_dy;
        batch_hit = lane_batch_hit[0];
        batch_discriminant = lane_batch_discriminant[0];
        batch_hit_circle = lane_batch_hit_circle[0];
        batch_t_near = lane_batch_t_near[0];
    end

    ray_intersection_lane #(
        .RAY_COUNT(1),
        .MAX_OBJECTS(MAX_OBJECTS)
    ) lane (
        .clk(clk),
        .reset_n(reset_n),
        .start(start),
        .batch_size(8'd1),
        .scene_count(scene_count),
        .ray_ox(ray_ox_array),
        .ray_oy(ray_oy_array),
        .ray_dx(ray_dx_array),
        .ray_dy(ray_dy_array),
        .scene_cx(scene_cx),
        .scene_cy(scene_cy),
        .scene_r2(scene_r2),
        .busy(busy),
        .done(done),
        .hit(hit),
        .discriminant(discriminant),
        .batch_hit(lane_batch_hit),
        .batch_discriminant(lane_batch_discriminant),
        .batch_hit_circle(lane_batch_hit_circle),
        .batch_t_near(lane_batch_t_near)
    );
endmodule
