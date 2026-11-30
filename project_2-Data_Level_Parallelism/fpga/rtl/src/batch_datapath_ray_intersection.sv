module batch_datapath_ray_intersection #(
    parameter integer RAY_COUNT = 4,
    parameter integer CIRCLE_COUNT = 3
) (
    input  logic clk,
    input  logic reset_n,
    input  logic start,
    input  logic [7:0] batch_size,
    input  logic [1:0] scene_count,
    input  logic signed [31:0] ray_ox [0:RAY_COUNT-1],
    input  logic signed [31:0] ray_oy [0:RAY_COUNT-1],
    input  logic signed [31:0] ray_dx [0:RAY_COUNT-1],
    input  logic signed [31:0] ray_dy [0:RAY_COUNT-1],
    input  logic signed [31:0] scene_cx [0:CIRCLE_COUNT-1],
    input  logic signed [31:0] scene_cy [0:CIRCLE_COUNT-1],
    input  logic signed [31:0] scene_r2 [0:CIRCLE_COUNT-1],
    output logic busy,
    output logic done,
    output logic hit,
    output logic signed [63:0] discriminant,
    output logic [RAY_COUNT-1:0] batch_hit,
    output logic signed [63:0] batch_discriminant [0:RAY_COUNT-1]
);

    typedef enum logic [1:0] {IDLE, PROCESS, FINISH} state_t;
    state_t state;

    logic [7:0] ray_index;
    logic [7:0] active_count;
    logic [1:0] active_circles;

    logic signed [31:0] ocx [0:CIRCLE_COUNT-1];
    logic signed [31:0] ocy [0:CIRCLE_COUNT-1];
    logic signed [63:0] dx_squared;
    logic signed [63:0] dy_squared;
    logic signed [63:0] dx_ocx [0:CIRCLE_COUNT-1];
    logic signed [63:0] dy_ocy [0:CIRCLE_COUNT-1];
    logic signed [63:0] ocx_squared [0:CIRCLE_COUNT-1];
    logic signed [63:0] ocy_squared [0:CIRCLE_COUNT-1];
    logic signed [64:0] a_sum_q32;
    logic signed [64:0] b_sum_q32 [0:CIRCLE_COUNT-1];
    logic signed [65:0] b_twice_sum_q32 [0:CIRCLE_COUNT-1];
    logic signed [64:0] c_sum_q32 [0:CIRCLE_COUNT-1];
    logic signed [63:0] a_q16 [0:CIRCLE_COUNT-1];
    logic signed [63:0] b_q16 [0:CIRCLE_COUNT-1];
    logic signed [63:0] c_q16 [0:CIRCLE_COUNT-1];
    logic signed [127:0] a_extended [0:CIRCLE_COUNT-1];
    logic signed [127:0] b_extended [0:CIRCLE_COUNT-1];
    logic signed [127:0] c_extended [0:CIRCLE_COUNT-1];
    logic signed [127:0] delta_full [0:CIRCLE_COUNT-1];
    logic signed [63:0] best_delta;
    logic ray_hit_any;

    integer ci;

    function automatic signed [63:0] sat64(input signed [127:0] value);
        if (value > 128'sd9223372036854775807)
            sat64 = 64'h7fffffffffffffff;
        else if (value < -128'sd9223372036854775808)
            sat64 = 64'h8000000000000000;
        else
            sat64 = value[63:0];
    endfunction

    always_comb begin
        active_circles = (scene_count == 2'd0) ? 2'd1 :
                         ((scene_count > CIRCLE_COUNT) ? CIRCLE_COUNT[1:0] : scene_count);
        dx_squared = $signed(ray_dx[ray_index]) * $signed(ray_dx[ray_index]);
        dy_squared = $signed(ray_dy[ray_index]) * $signed(ray_dy[ray_index]);
        a_sum_q32 = {dx_squared[63], dx_squared} + {dy_squared[63], dy_squared};

        best_delta = 64'sd0;
        ray_hit_any = 1'b0;

        for (ci = 0; ci < CIRCLE_COUNT; ci = ci + 1) begin
            ocx[ci] = $signed(ray_ox[ray_index]) - $signed(scene_cx[ci]);
            ocy[ci] = $signed(ray_oy[ray_index]) - $signed(scene_cy[ci]);
            dx_ocx[ci] = $signed(ray_dx[ray_index]) * $signed(ocx[ci]);
            dy_ocy[ci] = $signed(ray_dy[ray_index]) * $signed(ocy[ci]);
            ocx_squared[ci] = $signed(ocx[ci]) * $signed(ocx[ci]);
            ocy_squared[ci] = $signed(ocy[ci]) * $signed(ocy[ci]);

            b_sum_q32[ci] = {dx_ocx[ci][63], dx_ocx[ci]} + {dy_ocy[ci][63], dy_ocy[ci]};
            b_twice_sum_q32[ci] = {b_sum_q32[ci], 1'b0};
            c_sum_q32[ci] = {ocx_squared[ci][63], ocx_squared[ci]} + {ocy_squared[ci][63], ocy_squared[ci]};

            a_q16[ci] = $signed(a_sum_q32) >>> 16;
            b_q16[ci] = $signed(b_twice_sum_q32[ci]) >>> 16;
            c_q16[ci] = ($signed(c_sum_q32[ci]) >>> 16) - $signed(scene_r2[ci]);

            a_extended[ci] = {{64{a_q16[ci][63]}}, a_q16[ci]};
            b_extended[ci] = {{64{b_q16[ci][63]}}, b_q16[ci]};
            c_extended[ci] = {{64{c_q16[ci][63]}}, c_q16[ci]};

            delta_full[ci] =
                (b_extended[ci] * b_extended[ci])
                - ((a_extended[ci] * c_extended[ci]) <<< 2);

            if (ci < active_circles) begin
                if (ci == 0)
                    best_delta = sat64(delta_full[ci]);
                else if (sat64(delta_full[ci]) < best_delta)
                    best_delta = sat64(delta_full[ci]);

                if ((a_q16[ci] > 0) && (delta_full[ci] >= 0) &&
                    (b_q16[ci] < 0) && (c_q16[ci] > 0))
                    ray_hit_any = 1'b1;
            end
        end
    end

    integer ri;

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state <= IDLE;
            busy <= 1'b0;
            done <= 1'b0;
            hit <= 1'b0;
            discriminant <= '0;
            ray_index <= 8'd0;
            active_count <= 8'd0;
            batch_hit <= '0;
            for (ri = 0; ri < RAY_COUNT; ri = ri + 1)
                batch_discriminant[ri] <= '0;
        end else begin
            done <= 1'b0;

            case (state)
                IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        active_count <= (batch_size > RAY_COUNT) ? RAY_COUNT : batch_size;
                        ray_index <= 8'd0;
                        hit <= 1'b0;
                        batch_hit <= '0;
                        for (ri = 0; ri < RAY_COUNT; ri = ri + 1)
                            batch_discriminant[ri] <= '0;
                        busy <= 1'b1;
                        state <= PROCESS;
                    end
                end

                PROCESS: begin
                    if (ray_index < active_count) begin
                        batch_discriminant[ray_index] <= best_delta;
                        discriminant <= best_delta;
                        hit <= 1'b0;

                        if (ray_hit_any) begin
                            batch_hit[ray_index] <= 1'b1;
                            hit <= 1'b1;
                        end

                        if (ray_index + 1 == active_count)
                            state <= FINISH;
                        else
                            ray_index <= ray_index + 1'b1;
                    end else begin
                        state <= FINISH;
                    end
                end

                FINISH: begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    hit <= |batch_hit;
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
