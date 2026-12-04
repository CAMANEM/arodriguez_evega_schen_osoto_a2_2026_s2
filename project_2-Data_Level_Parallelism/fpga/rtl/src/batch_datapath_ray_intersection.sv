/**
 * @brief Lane de intersección rayo-círculo en punto fijo Q16.16.
 *
 * Evalúa un rayo contra los objetos activos en serie y reutiliza un multiplicador
 * para calcular los productos de coeficientes y discriminantes.
 */
module ray_intersection_lane #(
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
    localparam logic [7:0] RAY_COUNT_U8 = RAY_COUNT[7:0];

    typedef enum logic [4:0] {
        IDLE,
        PREP,
        MUL_DX_SQ,
        MUL_DY_SQ,
        MUL_DX_OCX,
        MUL_DY_OCY,
        MUL_OCX_SQ,
        MUL_OCY_SQ,
        COEFF,
        DISC_MUL_B_SQ,
        DISC_MUL_AC,
        EVAL,
        SQRT,
        SELECT_WINNER,
        OBJECT_NEXT,
        OBJECT_DONE,
        DIVIDE,
        FINISH
    } state_t;
    state_t state;

    logic [7:0] ray_index;
    logic [7:0] active_count;
    logic [2:0] active_circles;
    logic [2:0] object_index;

    logic signed [31:0] prep_dx;
    logic signed [31:0] prep_dy;
    logic signed [31:0] prep_ocx;
    logic signed [31:0] prep_ocy;
    logic signed [31:0] prep_r2;
    logic signed [63:0] dx_squared_reg;
    logic signed [63:0] dy_squared_reg;
    logic signed [63:0] dx_ocx_reg;
    logic signed [63:0] dy_ocy_reg;
    logic signed [63:0] ocx_squared_reg;
    logic signed [63:0] ocy_squared_reg;
    logic signed [64:0] a_sum_q32;
    logic signed [64:0] b_sum_q32;
    logic signed [65:0] b_twice_sum_q32;
    logic signed [64:0] c_sum_q32;
    logic signed [64:0] c_full_q32;
    logic signed [64:0] a_q16_shifted;
    logic signed [65:0] b_q16_shifted;
    logic signed [64:0] c_q16_shifted;
    logic signed [63:0] a_q16_next;
    logic signed [63:0] b_q16_next;
    logic signed [63:0] c_q16_next;
    logic signed [63:0] a_q16_stage;
    logic signed [63:0] b_q16_stage;
    logic signed [63:0] c_q16_stage;
    logic signed [127:0] a_extended;
    logic signed [127:0] b_extended;
    logic signed [127:0] c_extended;
    logic signed [127:0] delta_full;
    logic signed [127:0] b_squared_reg;
    logic signed [127:0] ac_product_reg;
    logic delta_fits_64;
    logic circle_hit_cand;
    logic signed [63:0] delta_saturated;
    logic signed [63:0] best_delta_reg;

    logic signed [63:0] a_q16_reg;
    logic signed [63:0] b_q16_reg;
    logic signed [127:0] multiply_a;
    logic signed [127:0] multiply_b;
    logic signed [127:0] multiply_result;
    logic [3:0] winner_circle_reg;
    logic winner_valid_reg;
    logic signed [63:0] winner_num_reg;

    logic [63:0] sqrt_operand;
    logic [33:0] sqrt_remainder;
    logic [31:0] sqrt_root;
    logic [5:0] sqrt_iteration;
    logic [33:0] sqrt_trial_remainder;
    logic [33:0] sqrt_candidate;
    logic [33:0] sqrt_remainder_next;
    logic [31:0] sqrt_root_shifted;
    logic [31:0] sqrt_root_next;

    logic signed [63:0] near_num_q16;
    logic near_num_valid;

    logic [63:0] division_dividend;
    logic [63:0] division_divisor;
    logic [64:0] division_remainder;
    logic [63:0] division_quotient;
    logic [6:0] division_iteration;
    logic [64:0] division_trial_remainder;
    logic [64:0] division_remainder_next;
    logic [63:0] division_quotient_shifted;
    logic [63:0] division_quotient_next;

    /**
     * @brief Satura un valor con signo de 128 bits al rango de 64 bits con signo.
     * @param value Valor intermedio de 128 bits del discriminante.
     * @return Valor saturado en complemento a dos de 64 bits.
     */
    function automatic signed [63:0] sat64(input signed [127:0] value);
        if (value > 128'sd9223372036854775807)
            sat64 = 64'h7fffffffffffffff;
        else if (value < -128'sd9223372036854775808)
            sat64 = 64'h8000000000000000;
        else
            sat64 = value[63:0];
    endfunction

    always_comb begin
        active_circles = (scene_count == 3'd0) ? 3'd1 :
                         ((scene_count > MAX_OBJECTS) ? MAX_OBJECTS[2:0] : scene_count);
        a_sum_q32 = {dx_squared_reg[63], dx_squared_reg} +
                    {dy_squared_reg[63], dy_squared_reg};
        a_q16_shifted = ($signed(a_sum_q32) + 65'sd32768) >>> 16;
        a_q16_next = a_q16_shifted[63:0];
        a_extended = {{64{a_q16_stage[63]}}, a_q16_stage};

        b_sum_q32 = {dx_ocx_reg[63], dx_ocx_reg} +
                    {dy_ocy_reg[63], dy_ocy_reg};
        b_twice_sum_q32 = {b_sum_q32, 1'b0};
        c_sum_q32 = {ocx_squared_reg[63], ocx_squared_reg} +
                    {ocy_squared_reg[63], ocy_squared_reg};
        c_full_q32 = c_sum_q32 -
                 ($signed({{33{prep_r2[31]}}, prep_r2}) <<< 16);
        b_q16_shifted = (b_twice_sum_q32 >= 0) ?
                ($signed(b_twice_sum_q32) + 66'sd32768) >>> 16 :
                ($signed(b_twice_sum_q32) - 66'sd32768) >>> 16;
        b_q16_next = b_q16_shifted[63:0];
        c_q16_shifted = (c_full_q32 >= 0) ?
                ($signed(c_full_q32) + 65'sd32768) >>> 16 :
                ($signed(c_full_q32) - 65'sd32768) >>> 16;
        c_q16_next = c_q16_shifted[63:0];
        b_extended = {{64{b_q16_stage[63]}}, b_q16_stage};
        c_extended = {{64{c_q16_stage[63]}}, c_q16_stage};

        delta_full = b_squared_reg - (ac_product_reg <<< 2);
        delta_fits_64 = (delta_full[127:64] == {64{delta_full[63]}});
        delta_saturated = sat64(delta_full);
        circle_hit_cand = (a_q16_stage > 0) && (delta_full >= 0) &&
                          (b_q16_stage < 0) && (c_q16_stage > 0);
    end

    always_comb begin
        multiply_a = '0;
        multiply_b = '0;
        case (state)
            MUL_DX_SQ: begin
                multiply_a = {{96{prep_dx[31]}}, prep_dx};
                multiply_b = {{96{prep_dx[31]}}, prep_dx};
            end
            MUL_DY_SQ: begin
                multiply_a = {{96{prep_dy[31]}}, prep_dy};
                multiply_b = {{96{prep_dy[31]}}, prep_dy};
            end
            MUL_DX_OCX: begin
                multiply_a = {{96{prep_dx[31]}}, prep_dx};
                multiply_b = {{96{prep_ocx[31]}}, prep_ocx};
            end
            MUL_DY_OCY: begin
                multiply_a = {{96{prep_dy[31]}}, prep_dy};
                multiply_b = {{96{prep_ocy[31]}}, prep_ocy};
            end
            MUL_OCX_SQ: begin
                multiply_a = {{96{prep_ocx[31]}}, prep_ocx};
                multiply_b = {{96{prep_ocx[31]}}, prep_ocx};
            end
            MUL_OCY_SQ: begin
                multiply_a = {{96{prep_ocy[31]}}, prep_ocy};
                multiply_b = {{96{prep_ocy[31]}}, prep_ocy};
            end
            DISC_MUL_B_SQ: begin
                multiply_a = b_extended;
                multiply_b = b_extended;
            end
            DISC_MUL_AC: begin
                multiply_a = a_extended;
                multiply_b = c_extended;
            end
            default: begin
                multiply_a = '0;
                multiply_b = '0;
            end
        endcase
        multiply_result = multiply_a * multiply_b;
    end

    always_comb begin
        sqrt_trial_remainder = {sqrt_remainder[31:0], sqrt_operand[63:62]};
        sqrt_root_shifted = {sqrt_root[30:0], 1'b0};
        sqrt_candidate = {1'b0, sqrt_root_shifted, 1'b0} | 34'd1;
        if (sqrt_trial_remainder >= sqrt_candidate) begin
            sqrt_remainder_next = sqrt_trial_remainder - sqrt_candidate;
            sqrt_root_next = sqrt_root_shifted | 32'd1;
        end else begin
            sqrt_remainder_next = sqrt_trial_remainder;
            sqrt_root_next = sqrt_root_shifted;
        end

        near_num_q16 = -b_q16_reg - $signed({32'd0, sqrt_root});
        near_num_valid = (near_num_q16 > 0) && (near_num_q16[63:48] == 16'd0);

        division_trial_remainder = {
            division_remainder[63:0],
            division_dividend[63]
        };
        division_quotient_shifted = {
            division_quotient[62:0],
            1'b0
        };
        if (division_trial_remainder >= {1'b0, division_divisor}) begin
            division_remainder_next =
                division_trial_remainder - {1'b0, division_divisor};
            division_quotient_next = division_quotient_shifted | 64'd1;
        end else begin
            division_remainder_next = division_trial_remainder;
            division_quotient_next = division_quotient_shifted;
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
            object_index <= 3'd0;
            batch_hit <= '0;
            a_q16_reg <= '0;
            prep_dx <= '0;
            prep_dy <= '0;
            prep_ocx <= '0;
            prep_ocy <= '0;
            prep_r2 <= '0;
            dx_squared_reg <= '0;
            dy_squared_reg <= '0;
            dx_ocx_reg <= '0;
            dy_ocy_reg <= '0;
            ocx_squared_reg <= '0;
            ocy_squared_reg <= '0;
            a_q16_stage <= '0;
            b_q16_stage <= '0;
            c_q16_stage <= '0;
            b_squared_reg <= '0;
            ac_product_reg <= '0;
            best_delta_reg <= '0;
            b_q16_reg <= '0;
            winner_circle_reg <= 4'hF;
            winner_valid_reg <= 1'b0;
            winner_num_reg <= '0;
            sqrt_operand <= '0;
            sqrt_remainder <= '0;
            sqrt_root <= '0;
            sqrt_iteration <= '0;
            division_dividend <= '0;
            division_divisor <= '0;
            division_remainder <= '0;
            division_quotient <= '0;
            division_iteration <= '0;
            for (ri = 0; ri < RAY_COUNT; ri = ri + 1) begin
                batch_discriminant[ri] <= '0;
                batch_hit_circle[ri] <= 4'hF;
                batch_t_near[ri] <= 32'sd0;
            end
        end else begin
            done <= 1'b0;

            case (state)
                IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        active_count <= (batch_size > RAY_COUNT_U8) ? RAY_COUNT_U8 : batch_size;
                        ray_index <= 8'd0;
                        object_index <= 3'd0;
                        best_delta_reg <= '0;
                        winner_valid_reg <= 1'b0;
                        winner_num_reg <= '0;
                        winner_circle_reg <= 4'hF;
                        hit <= 1'b0;
                        batch_hit <= '0;
                        for (ri = 0; ri < RAY_COUNT; ri = ri + 1) begin
                            batch_discriminant[ri] <= '0;
                            batch_hit_circle[ri] <= 4'hF;
                            batch_t_near[ri] <= 32'sd0;
                        end
                        busy <= 1'b1;
                        state <= PREP;
                    end
                end

                PREP: begin
                    prep_dx <= ray_dx[ray_index];
                    prep_dy <= ray_dy[ray_index];
                    prep_ocx <= $signed(ray_ox[ray_index]) -
                                $signed(scene_cx[object_index]);
                    prep_ocy <= $signed(ray_oy[ray_index]) -
                                $signed(scene_cy[object_index]);
                    prep_r2 <= scene_r2[object_index];
                    state <= MUL_DX_SQ;
                end

                MUL_DX_SQ: begin
                    dx_squared_reg <= multiply_result[63:0];
                    state <= MUL_DY_SQ;
                end

                MUL_DY_SQ: begin
                    dy_squared_reg <= multiply_result[63:0];
                    state <= MUL_DX_OCX;
                end

                MUL_DX_OCX: begin
                    dx_ocx_reg <= multiply_result[63:0];
                    state <= MUL_DY_OCY;
                end

                MUL_DY_OCY: begin
                    dy_ocy_reg <= multiply_result[63:0];
                    state <= MUL_OCX_SQ;
                end

                MUL_OCX_SQ: begin
                    ocx_squared_reg <= multiply_result[63:0];
                    state <= MUL_OCY_SQ;
                end

                MUL_OCY_SQ: begin
                    ocy_squared_reg <= multiply_result[63:0];
                    state <= COEFF;
                end

                COEFF: begin
                    a_q16_stage <= a_q16_next;
                    a_q16_reg <= a_q16_next;
                    b_q16_stage <= b_q16_next;
                    c_q16_stage <= c_q16_next;
                    state <= DISC_MUL_B_SQ;
                end

                DISC_MUL_B_SQ: begin
                    b_squared_reg <= multiply_result;
                    state <= DISC_MUL_AC;
                end

                DISC_MUL_AC: begin
                    ac_product_reg <= multiply_result;
                    state <= EVAL;
                end

                EVAL: begin
                    if ((object_index == 3'd0) ||
                        (delta_saturated < best_delta_reg))
                        best_delta_reg <= delta_saturated;

                    if (circle_hit_cand && delta_fits_64) begin
                        b_q16_reg <= b_q16_stage;
                        sqrt_operand <= delta_full[63:0];
                        sqrt_remainder <= '0;
                        sqrt_root <= '0;
                        sqrt_iteration <= '0;
                        state <= SQRT;
                    end else begin
                        state <= OBJECT_NEXT;
                    end
                end

                SQRT: begin
                    sqrt_remainder <= sqrt_remainder_next;
                    sqrt_root <= sqrt_root_next;
                    sqrt_operand <= {sqrt_operand[61:0], 2'b00};
                    if (sqrt_iteration == 6'd31)
                        state <= SELECT_WINNER;
                    else
                        sqrt_iteration <= sqrt_iteration + 1'b1;
                end

                SELECT_WINNER: begin
                    if (near_num_valid &&
                        (!winner_valid_reg || (near_num_q16 < winner_num_reg))) begin
                        winner_valid_reg <= 1'b1;
                        winner_num_reg <= near_num_q16;
                        winner_circle_reg <= object_index;
                    end
                    state <= OBJECT_NEXT;
                end

                OBJECT_NEXT: begin
                    if (object_index < (active_circles - 3'd1)) begin
                        object_index <= object_index + 1'b1;
                        state <= PREP;
                    end else begin
                        state <= OBJECT_DONE;
                    end
                end

                OBJECT_DONE: begin
                    batch_discriminant[ray_index] <= best_delta_reg;
                    discriminant <= best_delta_reg;
                    hit <= 1'b0;
                    if (winner_valid_reg &&
                        (a_q16_reg > 0) &&
                        (a_q16_reg[63:62] == 2'b00)) begin
                        division_dividend <= {winner_num_reg[47:0], 16'd0};
                        division_divisor <= {a_q16_reg[62:0], 1'b0};
                        division_remainder <= '0;
                        division_quotient <= '0;
                        division_iteration <= '0;
                        state <= DIVIDE;
                    end else begin
                        batch_hit[ray_index] <= 1'b0;
                        batch_hit_circle[ray_index] <= 4'hF;
                        batch_t_near[ray_index] <= 32'sd0;
                        if (ray_index + 1 == active_count) begin
                            state <= FINISH;
                        end else begin
                            ray_index <= ray_index + 1'b1;
                            object_index <= 3'd0;
                            best_delta_reg <= '0;
                            winner_valid_reg <= 1'b0;
                            winner_num_reg <= '0;
                            winner_circle_reg <= 4'hF;
                            state <= PREP;
                        end
                    end
                end

                DIVIDE: begin
                    division_remainder <= division_remainder_next;
                    division_quotient <= division_quotient_next;
                    division_dividend <= {division_dividend[62:0], 1'b0};
                    if (division_iteration == 7'd63) begin
                        if (division_quotient_next[63:31] == 0) begin
                            batch_hit[ray_index] <= 1'b1;
                            batch_hit_circle[ray_index] <= winner_circle_reg;
                            batch_t_near[ray_index] <= $signed(division_quotient_next[31:0]);
                            hit <= 1'b1;
                        end else begin
                            batch_hit[ray_index] <= 1'b0;
                            batch_hit_circle[ray_index] <= 4'hF;
                            batch_t_near[ray_index] <= 32'sd0;
                            hit <= 1'b0;
                        end
                        if (ray_index + 1 == active_count) begin
                            state <= FINISH;
                        end else begin
                            ray_index <= ray_index + 1'b1;
                            object_index <= 3'd0;
                            best_delta_reg <= '0;
                            winner_valid_reg <= 1'b0;
                            winner_num_reg <= '0;
                            winner_circle_reg <= 4'hF;
                            state <= PREP;
                        end
                    end else begin
                        division_iteration <= division_iteration + 1'b1;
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

/**
 * @brief Ejecuta un batch con dos lanes independientes de rayos.
 *
 * Cada lane recorre la escena serialmente; los resultados se escriben en el
 * orden original del batch y el lane impar queda inactivo cuando no hay trabajo.
 */
module batch_datapath_ray_intersection #(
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
    localparam integer RAY_LANES = 2;
    localparam logic [7:0] RAY_LANES_U8 = RAY_LANES[7:0];
    localparam logic [7:0] LANE1_OFFSET = RAY_LANES_U8 - 8'd1;
    localparam logic [7:0] RAY_COUNT_U8 = RAY_COUNT[7:0];

    typedef enum logic [1:0] {
        BATCH_IDLE,
        BATCH_RUN,
        BATCH_FINISH
    } batch_state_t;
    batch_state_t batch_state;

    logic [7:0] active_count;
    logic [7:0] ray_base;
    logic lane1_active;
    logic lane0_complete;
    logic lane1_complete;
    logic lane0_start;
    logic lane1_start;
    logic lane0_busy;
    logic lane1_busy;
    logic lane0_done;
    logic lane1_done;
    logic lane0_hit;
    logic lane1_hit;
    logic signed [63:0] lane0_discriminant;
    logic signed [63:0] lane1_discriminant;

    logic signed [31:0] lane0_ray_ox [0:0];
    logic signed [31:0] lane0_ray_oy [0:0];
    logic signed [31:0] lane0_ray_dx [0:0];
    logic signed [31:0] lane0_ray_dy [0:0];
    logic signed [31:0] lane1_ray_ox [0:0];
    logic signed [31:0] lane1_ray_oy [0:0];
    logic signed [31:0] lane1_ray_dx [0:0];
    logic signed [31:0] lane1_ray_dy [0:0];

    logic [0:0] lane0_batch_hit;
    logic [0:0] lane1_batch_hit;
    logic signed [63:0] lane0_batch_discriminant [0:0];
    logic signed [63:0] lane1_batch_discriminant [0:0];
    logic [3:0] lane0_batch_hit_circle [0:0];
    logic [3:0] lane1_batch_hit_circle [0:0];
    logic signed [31:0] lane0_batch_t_near [0:0];
    logic signed [31:0] lane1_batch_t_near [0:0];

    integer ri;

    always_comb begin
        lane0_ray_ox[0] = ray_ox[ray_base];
        lane0_ray_oy[0] = ray_oy[ray_base];
        lane0_ray_dx[0] = ray_dx[ray_base];
        lane0_ray_dy[0] = ray_dy[ray_base];
        lane1_ray_ox[0] = ray_ox[ray_base + LANE1_OFFSET];
        lane1_ray_oy[0] = ray_oy[ray_base + LANE1_OFFSET];
        lane1_ray_dx[0] = ray_dx[ray_base + LANE1_OFFSET];
        lane1_ray_dy[0] = ray_dy[ray_base + LANE1_OFFSET];
    end

    ray_intersection_lane #(
        .RAY_COUNT(1),
        .MAX_OBJECTS(MAX_OBJECTS)
    ) lane0 (
        .clk(clk),
        .reset_n(reset_n),
        .start(lane0_start),
        .batch_size(8'd1),
        .scene_count(scene_count),
        .ray_ox(lane0_ray_ox),
        .ray_oy(lane0_ray_oy),
        .ray_dx(lane0_ray_dx),
        .ray_dy(lane0_ray_dy),
        .scene_cx(scene_cx),
        .scene_cy(scene_cy),
        .scene_r2(scene_r2),
        .busy(lane0_busy),
        .done(lane0_done),
        .hit(lane0_hit),
        .discriminant(lane0_discriminant),
        .batch_hit(lane0_batch_hit),
        .batch_discriminant(lane0_batch_discriminant),
        .batch_hit_circle(lane0_batch_hit_circle),
        .batch_t_near(lane0_batch_t_near)
    );

    ray_intersection_lane #(
        .RAY_COUNT(1),
        .MAX_OBJECTS(MAX_OBJECTS)
    ) lane1 (
        .clk(clk),
        .reset_n(reset_n),
        .start(lane1_start),
        .batch_size(8'd1),
        .scene_count(scene_count),
        .ray_ox(lane1_ray_ox),
        .ray_oy(lane1_ray_oy),
        .ray_dx(lane1_ray_dx),
        .ray_dy(lane1_ray_dy),
        .scene_cx(scene_cx),
        .scene_cy(scene_cy),
        .scene_r2(scene_r2),
        .busy(lane1_busy),
        .done(lane1_done),
        .hit(lane1_hit),
        .discriminant(lane1_discriminant),
        .batch_hit(lane1_batch_hit),
        .batch_discriminant(lane1_batch_discriminant),
        .batch_hit_circle(lane1_batch_hit_circle),
        .batch_t_near(lane1_batch_t_near)
    );

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            batch_state <= BATCH_IDLE;
            busy <= 1'b0;
            done <= 1'b0;
            hit <= 1'b0;
            discriminant <= '0;
            active_count <= '0;
            ray_base <= '0;
            lane1_active <= 1'b0;
            lane0_complete <= 1'b0;
            lane1_complete <= 1'b0;
            lane0_start <= 1'b0;
            lane1_start <= 1'b0;
            batch_hit <= '0;
            for (ri = 0; ri < RAY_COUNT; ri = ri + 1) begin
                batch_discriminant[ri] <= '0;
                batch_hit_circle[ri] <= 4'hF;
                batch_t_near[ri] <= 32'sd0;
            end
        end else begin
            done <= 1'b0;
            lane0_start <= 1'b0;
            lane1_start <= 1'b0;

            case (batch_state)
                BATCH_IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        active_count <= (batch_size > RAY_COUNT_U8) ?
                                        RAY_COUNT_U8 : batch_size;
                        ray_base <= 8'd0;
                        lane1_active <= (batch_size > LANE1_OFFSET);
                        lane0_complete <= 1'b0;
                        lane1_complete <= (batch_size <= LANE1_OFFSET);
                        lane0_start <= 1'b1;
                        lane1_start <= (batch_size > LANE1_OFFSET);
                        batch_hit <= '0;
                        for (ri = 0; ri < RAY_COUNT; ri = ri + 1) begin
                            batch_discriminant[ri] <= '0;
                            batch_hit_circle[ri] <= 4'hF;
                            batch_t_near[ri] <= 32'sd0;
                        end
                        busy <= 1'b1;
                        hit <= 1'b0;
                        batch_state <= BATCH_RUN;
                    end
                end

                BATCH_RUN: begin
                    if (lane0_done && !lane0_complete) begin
                        batch_hit[ray_base] <= lane0_batch_hit[0];
                        batch_discriminant[ray_base] <= lane0_batch_discriminant[0];
                        batch_hit_circle[ray_base] <= lane0_batch_hit_circle[0];
                        batch_t_near[ray_base] <= lane0_batch_t_near[0];
                        lane0_complete <= 1'b1;
                    end

                    if (lane1_active && lane1_done && !lane1_complete) begin
                        batch_hit[ray_base + LANE1_OFFSET] <= lane1_batch_hit[0];
                        batch_discriminant[ray_base + LANE1_OFFSET] <= lane1_batch_discriminant[0];
                        batch_hit_circle[ray_base + LANE1_OFFSET] <= lane1_batch_hit_circle[0];
                        batch_t_near[ray_base + LANE1_OFFSET] <= lane1_batch_t_near[0];
                        lane1_complete <= 1'b1;
                    end

                    if ((lane0_complete || lane0_done) &&
                        (!lane1_active || lane1_complete || lane1_done)) begin
                        if (ray_base + RAY_LANES_U8 >= active_count) begin
                            batch_state <= BATCH_FINISH;
                        end else begin
                            ray_base <= ray_base + RAY_LANES_U8;
                            lane1_active <=
                                (ray_base + RAY_LANES_U8 + LANE1_OFFSET < active_count);
                            lane0_complete <= 1'b0;
                            lane1_complete <=
                                (ray_base + RAY_LANES_U8 + LANE1_OFFSET >= active_count);
                            lane0_start <= 1'b1;
                            lane1_start <=
                                (ray_base + RAY_LANES_U8 + LANE1_OFFSET < active_count);
                        end
                    end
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
