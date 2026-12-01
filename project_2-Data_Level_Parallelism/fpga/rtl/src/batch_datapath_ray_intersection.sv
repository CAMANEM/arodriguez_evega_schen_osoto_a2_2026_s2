/**
 * @brief Datapath por lotes de intersección rayo-círculo en punto fijo Q16.16.
 *
 * Evalúa hasta RAY_COUNT (4) rayos contra hasta CIRCLE_COUNT (3) círculos,
 * calculando impacto, discriminante saturado de 64 bits, índice del círculo
 * más cercano y distancia t_near en Q16.16 mediante raíz cuadrada y división
 * iterativas por hardware.
 */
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
    output logic signed [63:0] batch_discriminant [0:RAY_COUNT-1],
    output logic [1:0] batch_hit_circle [0:RAY_COUNT-1],
    output logic signed [31:0] batch_t_near [0:RAY_COUNT-1]
);

    typedef enum logic [3:0] {
        IDLE,
        PREP,
        MULTIPLY,
        COEFF,
        DISC_MUL,
        EVAL,
        SQRT,
        SELECT_WINNER,
        DIVIDE,
        FINISH
    } state_t;
    state_t state;

    logic [7:0] ray_index;
    logic [7:0] active_count;
    logic [1:0] active_circles;

    logic signed [31:0] prep_dx;
    logic signed [31:0] prep_dy;
    logic signed [31:0] prep_ocx [0:CIRCLE_COUNT-1];
    logic signed [31:0] prep_ocy [0:CIRCLE_COUNT-1];
    logic signed [31:0] prep_r2 [0:CIRCLE_COUNT-1];
    logic signed [63:0] dx_squared_reg;
    logic signed [63:0] dy_squared_reg;
    logic signed [63:0] dx_ocx_reg [0:CIRCLE_COUNT-1];
    logic signed [63:0] dy_ocy_reg [0:CIRCLE_COUNT-1];
    logic signed [63:0] ocx_squared_reg [0:CIRCLE_COUNT-1];
    logic signed [63:0] ocy_squared_reg [0:CIRCLE_COUNT-1];
    logic signed [64:0] a_sum_q32;
    logic signed [64:0] b_sum_q32 [0:CIRCLE_COUNT-1];
    logic signed [65:0] b_twice_sum_q32 [0:CIRCLE_COUNT-1];
    logic signed [64:0] c_sum_q32 [0:CIRCLE_COUNT-1];
    logic signed [63:0] a_q16_next;
    logic signed [63:0] b_q16_next [0:CIRCLE_COUNT-1];
    logic signed [63:0] c_q16_next [0:CIRCLE_COUNT-1];
    logic signed [63:0] a_q16_stage;
    logic signed [63:0] b_q16_stage [0:CIRCLE_COUNT-1];
    logic signed [63:0] c_q16_stage [0:CIRCLE_COUNT-1];
    logic signed [127:0] a_extended;
    logic signed [127:0] b_extended [0:CIRCLE_COUNT-1];
    logic signed [127:0] c_extended [0:CIRCLE_COUNT-1];
    logic signed [127:0] delta_full [0:CIRCLE_COUNT-1];
    logic signed [127:0] b_squared_reg [0:CIRCLE_COUNT-1];
    logic signed [127:0] ac_product_reg [0:CIRCLE_COUNT-1];
    logic delta_fits_64 [0:CIRCLE_COUNT-1];
    logic circle_hit_cand [0:CIRCLE_COUNT-1];
    logic signed [63:0] best_delta;
    logic ray_hit_any;

    logic signed [63:0] a_q16_reg;
    logic signed [63:0] b_q16_reg [0:CIRCLE_COUNT-1];
    logic cand_hit_reg [0:CIRCLE_COUNT-1];
    logic [1:0] winner_circle_reg;

    logic [63:0] sqrt_operand [0:CIRCLE_COUNT-1];
    logic [33:0] sqrt_remainder [0:CIRCLE_COUNT-1];
    logic [31:0] sqrt_root [0:CIRCLE_COUNT-1];
    logic [5:0] sqrt_iteration;
    logic [33:0] sqrt_trial_remainder [0:CIRCLE_COUNT-1];
    logic [33:0] sqrt_candidate [0:CIRCLE_COUNT-1];
    logic [33:0] sqrt_remainder_next [0:CIRCLE_COUNT-1];
    logic [31:0] sqrt_root_shifted [0:CIRCLE_COUNT-1];
    logic [31:0] sqrt_root_next [0:CIRCLE_COUNT-1];

    logic signed [63:0] near_num_q16 [0:CIRCLE_COUNT-1];
    logic winner_valid;
    logic [1:0] winner_idx_comb;
    logic signed [63:0] winner_num_comb;

    logic [63:0] division_dividend;
    logic [63:0] division_divisor;
    logic [64:0] division_remainder;
    logic [63:0] division_quotient;
    logic [6:0] division_iteration;
    logic [64:0] division_trial_remainder;
    logic [64:0] division_remainder_next;
    logic [63:0] division_quotient_shifted;
    logic [63:0] division_quotient_next;

    integer ci;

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
        active_circles = (scene_count == 2'd0) ? 2'd1 :
                         ((scene_count > CIRCLE_COUNT) ? CIRCLE_COUNT[1:0] : scene_count);
        a_sum_q32 = {dx_squared_reg[63], dx_squared_reg} +
                    {dy_squared_reg[63], dy_squared_reg};
        a_q16_next = $signed(a_sum_q32) >>> 16;
        a_extended = {{64{a_q16_stage[63]}}, a_q16_stage};

        best_delta = 64'sd0;
        ray_hit_any = 1'b0;

        for (ci = 0; ci < CIRCLE_COUNT; ci = ci + 1) begin
            b_sum_q32[ci] = {dx_ocx_reg[ci][63], dx_ocx_reg[ci]} +
                            {dy_ocy_reg[ci][63], dy_ocy_reg[ci]};
            b_twice_sum_q32[ci] = {b_sum_q32[ci], 1'b0};
            c_sum_q32[ci] = {ocx_squared_reg[ci][63], ocx_squared_reg[ci]} +
                            {ocy_squared_reg[ci][63], ocy_squared_reg[ci]};

            b_q16_next[ci] = $signed(b_twice_sum_q32[ci]) >>> 16;
            c_q16_next[ci] = ($signed(c_sum_q32[ci]) >>> 16) - $signed(prep_r2[ci]);
            b_extended[ci] = {{64{b_q16_stage[ci][63]}}, b_q16_stage[ci]};
            c_extended[ci] = {{64{c_q16_stage[ci][63]}}, c_q16_stage[ci]};

            delta_full[ci] = b_squared_reg[ci] - (ac_product_reg[ci] <<< 2);
            delta_fits_64[ci] = (delta_full[ci][127:64] == {64{delta_full[ci][63]}});
            circle_hit_cand[ci] = (a_q16_stage > 0) && (delta_full[ci] >= 0) &&
                                  (b_q16_stage[ci] < 0) && (c_q16_stage[ci] > 0);

            if (ci < active_circles) begin
                if (ci == 0)
                    best_delta = sat64(delta_full[ci]);
                else if (sat64(delta_full[ci]) < best_delta)
                    best_delta = sat64(delta_full[ci]);

                if (circle_hit_cand[ci] && delta_fits_64[ci])
                    ray_hit_any = 1'b1;
            end
        end
    end

    always_comb begin
        for (ci = 0; ci < CIRCLE_COUNT; ci = ci + 1) begin
            sqrt_trial_remainder[ci] = {sqrt_remainder[ci][31:0], sqrt_operand[ci][63:62]};
            sqrt_root_shifted[ci] = {sqrt_root[ci][30:0], 1'b0};
            sqrt_candidate[ci] = {1'b0, sqrt_root_shifted[ci], 1'b0} | 34'd1;
            if (sqrt_trial_remainder[ci] >= sqrt_candidate[ci]) begin
                sqrt_remainder_next[ci] = sqrt_trial_remainder[ci] - sqrt_candidate[ci];
                sqrt_root_next[ci] = sqrt_root_shifted[ci] | 32'd1;
            end else begin
                sqrt_remainder_next[ci] = sqrt_trial_remainder[ci];
                sqrt_root_next[ci] = sqrt_root_shifted[ci];
            end

            near_num_q16[ci] = -b_q16_reg[ci] - $signed({32'd0, sqrt_root[ci]});
        end

        winner_valid = 1'b0;
        winner_idx_comb = 2'd3;
        winner_num_comb = 64'sd0;
        for (ci = 0; ci < CIRCLE_COUNT; ci = ci + 1) begin
            if (cand_hit_reg[ci] &&
                (near_num_q16[ci] > 0) &&
                (near_num_q16[ci][63:48] == 16'd0)) begin
                if (!winner_valid || (near_num_q16[ci] < winner_num_comb)) begin
                    winner_valid = 1'b1;
                    winner_idx_comb = ci[1:0];
                    winner_num_comb = near_num_q16[ci];
                end
            end
        end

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
            batch_hit <= '0;
            a_q16_reg <= '0;
            prep_dx <= '0;
            prep_dy <= '0;
            dx_squared_reg <= '0;
            dy_squared_reg <= '0;
            a_q16_stage <= '0;
            winner_circle_reg <= 2'd3;
            sqrt_iteration <= '0;
            division_dividend <= '0;
            division_divisor <= '0;
            division_remainder <= '0;
            division_quotient <= '0;
            division_iteration <= '0;
            for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                prep_ocx[ri] <= '0;
                prep_ocy[ri] <= '0;
                prep_r2[ri] <= '0;
                dx_ocx_reg[ri] <= '0;
                dy_ocy_reg[ri] <= '0;
                ocx_squared_reg[ri] <= '0;
                ocy_squared_reg[ri] <= '0;
                b_q16_stage[ri] <= '0;
                c_q16_stage[ri] <= '0;
                b_squared_reg[ri] <= '0;
                ac_product_reg[ri] <= '0;
                b_q16_reg[ri] <= '0;
                cand_hit_reg[ri] <= 1'b0;
                sqrt_operand[ri] <= '0;
                sqrt_remainder[ri] <= '0;
                sqrt_root[ri] <= '0;
            end
            for (ri = 0; ri < RAY_COUNT; ri = ri + 1) begin
                batch_discriminant[ri] <= '0;
                batch_hit_circle[ri] <= 2'd3;
                batch_t_near[ri] <= 32'sd0;
            end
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
                        for (ri = 0; ri < RAY_COUNT; ri = ri + 1) begin
                            batch_discriminant[ri] <= '0;
                            batch_hit_circle[ri] <= 2'd3;
                            batch_t_near[ri] <= 32'sd0;
                        end
                        busy <= 1'b1;
                        state <= PREP;
                    end
                end

                PREP: begin
                    prep_dx <= ray_dx[ray_index];
                    prep_dy <= ray_dy[ray_index];
                    for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                        prep_ocx[ri] <= $signed(ray_ox[ray_index]) - $signed(scene_cx[ri]);
                        prep_ocy[ri] <= $signed(ray_oy[ray_index]) - $signed(scene_cy[ri]);
                        prep_r2[ri] <= scene_r2[ri];
                    end
                    state <= MULTIPLY;
                end

                MULTIPLY: begin
                    dx_squared_reg <= $signed(prep_dx) * $signed(prep_dx);
                    dy_squared_reg <= $signed(prep_dy) * $signed(prep_dy);
                    for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                        dx_ocx_reg[ri] <= $signed(prep_dx) * $signed(prep_ocx[ri]);
                        dy_ocy_reg[ri] <= $signed(prep_dy) * $signed(prep_ocy[ri]);
                        ocx_squared_reg[ri] <= $signed(prep_ocx[ri]) * $signed(prep_ocx[ri]);
                        ocy_squared_reg[ri] <= $signed(prep_ocy[ri]) * $signed(prep_ocy[ri]);
                    end
                    state <= COEFF;
                end

                COEFF: begin
                    a_q16_stage <= a_q16_next;
                    for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                        b_q16_stage[ri] <= b_q16_next[ri];
                        c_q16_stage[ri] <= c_q16_next[ri];
                    end
                    state <= DISC_MUL;
                end

                DISC_MUL: begin
                    for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                        b_squared_reg[ri] <= b_extended[ri] * b_extended[ri];
                        ac_product_reg[ri] <= a_extended * c_extended[ri];
                    end
                    state <= EVAL;
                end

                EVAL: begin
                    if (ray_index < active_count) begin
                        batch_discriminant[ray_index] <= best_delta;
                        discriminant <= best_delta;
                        hit <= 1'b0;

                        if (!ray_hit_any) begin
                            batch_hit[ray_index] <= 1'b0;
                            batch_hit_circle[ray_index] <= 2'd3;
                            batch_t_near[ray_index] <= 32'sd0;
                            if (ray_index + 1 == active_count)
                                state <= FINISH;
                            else begin
                                ray_index <= ray_index + 1'b1;
                                state <= PREP;
                            end
                        end else begin
                            a_q16_reg <= a_q16_stage;
                            for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                                b_q16_reg[ri] <= b_q16_stage[ri];
                                cand_hit_reg[ri] <= (ri < active_circles) &&
                                                    circle_hit_cand[ri] &&
                                                    delta_fits_64[ri];
                                sqrt_operand[ri] <= delta_fits_64[ri] ? delta_full[ri][63:0] : 64'd0;
                                sqrt_remainder[ri] <= '0;
                                sqrt_root[ri] <= '0;
                            end
                            sqrt_iteration <= '0;
                            state <= SQRT;
                        end
                    end else begin
                        state <= FINISH;
                    end
                end

                SQRT: begin
                    for (ri = 0; ri < CIRCLE_COUNT; ri = ri + 1) begin
                        sqrt_remainder[ri] <= sqrt_remainder_next[ri];
                        sqrt_root[ri] <= sqrt_root_next[ri];
                        sqrt_operand[ri] <= {sqrt_operand[ri][61:0], 2'b00};
                    end
                    if (sqrt_iteration == 6'd31)
                        state <= SELECT_WINNER;
                    else
                        sqrt_iteration <= sqrt_iteration + 1'b1;
                end

                SELECT_WINNER: begin
                    if (winner_valid &&
                        (a_q16_reg > 0) &&
                        (a_q16_reg[63:62] == 2'b00)) begin
                        winner_circle_reg <= winner_idx_comb;
                        division_dividend <= {winner_num_comb[47:0], 16'd0};
                        division_divisor <= {a_q16_reg[62:0], 1'b0};
                        division_remainder <= '0;
                        division_quotient <= '0;
                        division_iteration <= '0;
                        state <= DIVIDE;
                    end else begin
                        batch_hit[ray_index] <= 1'b0;
                        batch_hit_circle[ray_index] <= 2'd3;
                        batch_t_near[ray_index] <= 32'sd0;
                        if (ray_index + 1 == active_count)
                            state <= FINISH;
                        else begin
                            ray_index <= ray_index + 1'b1;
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
                            batch_hit_circle[ray_index] <= 2'd3;
                            batch_t_near[ray_index] <= 32'sd0;
                            hit <= 1'b0;
                        end
                        if (ray_index + 1 == active_count)
                            state <= FINISH;
                        else begin
                            ray_index <= ray_index + 1'b1;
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
