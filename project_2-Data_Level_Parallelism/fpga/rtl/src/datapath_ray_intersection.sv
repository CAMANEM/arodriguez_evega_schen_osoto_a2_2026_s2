module datapath_ray_intersection (
    input  logic               clk,
    input  logic               reset_n,
    input  logic               input_valid,
    input  logic signed [31:0] ray_ox,
    input  logic signed [31:0] ray_oy,
    input  logic signed [31:0] ray_dx,
    input  logic signed [31:0] ray_dy,
    input  logic signed [31:0] scene_cx,
    input  logic signed [31:0] scene_cy,
    input  logic signed [31:0] scene_r2,
    output logic               result_valid,
    output logic               hit,
    output logic signed [63:0] discriminant,
    output logic signed [31:0] t_near,
    output logic               arithmetic_error
);

    typedef enum logic [1:0] {
        IDLE,
        SQRT,
        PREPARE_DIVISION,
        DIVIDE
    } state_t;

    state_t state;

    logic signed [32:0] ocx_wide;
    logic signed [32:0] ocy_wide;
    logic signed [31:0] ocx;
    logic signed [31:0] ocy;
    logic signed [63:0] dx_squared;
    logic signed [63:0] dy_squared;
    logic signed [63:0] dx_ocx;
    logic signed [63:0] dy_ocy;
    logic signed [63:0] ocx_squared;
    logic signed [63:0] ocy_squared;
    logic signed [64:0] a_sum_q32;
    logic signed [64:0] b_sum_q32;
    logic signed [65:0] b_twice_sum_q32;
    logic signed [64:0] c_sum_q32;
    logic signed [63:0] a_q16_16;
    logic signed [63:0] b_q16_16;
    logic signed [63:0] c_q16_16;
    logic signed [127:0] a_extended;
    logic signed [127:0] b_extended;
    logic signed [127:0] c_extended;
    logic signed [127:0] b_squared;
    logic signed [127:0] four_ac;
    logic signed [127:0] delta_full;
    logic coordinate_overflow;
    logic delta_fits_64;
    logic hit_candidate;

    logic signed [63:0] a_q16_16_reg;
    logic signed [63:0] b_q16_16_reg;

    logic [63:0] sqrt_operand;
    logic [33:0] sqrt_remainder;
    logic [31:0] sqrt_root;
    logic [5:0] sqrt_iteration;
    logic [33:0] sqrt_trial_remainder;
    logic [33:0] sqrt_candidate;
    logic [33:0] sqrt_remainder_next;
    logic [31:0] sqrt_root_shifted;
    logic [31:0] sqrt_root_next;

    logic signed [63:0] near_numerator_q16;
    logic [63:0] division_dividend;
    logic [63:0] division_divisor;
    logic [64:0] division_remainder;
    logic [63:0] division_quotient;
    logic [6:0] division_iteration;
    logic [64:0] division_trial_remainder;
    logic [64:0] division_remainder_next;
    logic [63:0] division_quotient_shifted;
    logic [63:0] division_quotient_next;

    always_comb begin
        ocx_wide = $signed({ray_ox[31], ray_ox}) -
                   $signed({scene_cx[31], scene_cx});
        ocy_wide = $signed({ray_oy[31], ray_oy}) -
                   $signed({scene_cy[31], scene_cy});
        ocx = ocx_wide[31:0];
        ocy = ocy_wide[31:0];
        coordinate_overflow = (ocx_wide[32] != ocx_wide[31]) ||
                              (ocy_wide[32] != ocy_wide[31]);

        dx_squared = $signed(ray_dx) * $signed(ray_dx);
        dy_squared = $signed(ray_dy) * $signed(ray_dy);
        dx_ocx = $signed(ray_dx) * $signed(ocx);
        dy_ocy = $signed(ray_dy) * $signed(ocy);
        ocx_squared = $signed(ocx) * $signed(ocx);
        ocy_squared = $signed(ocy) * $signed(ocy);

        // Products are Q32.32; shift back to Q16.16.
        a_sum_q32 = {dx_squared[63], dx_squared} +
                    {dy_squared[63], dy_squared};
        b_sum_q32 = {dx_ocx[63], dx_ocx} +
                    {dy_ocy[63], dy_ocy};
        b_twice_sum_q32 = {b_sum_q32, 1'b0};
        c_sum_q32 = {ocx_squared[63], ocx_squared} +
                    {ocy_squared[63], ocy_squared};
        a_q16_16 = $signed(a_sum_q32) >>> 16;
        b_q16_16 = $signed(b_twice_sum_q32) >>> 16;
        c_q16_16 = ($signed(c_sum_q32) >>> 16) - $signed(scene_r2);

        // b² and 4ac are retained at the wider intermediate precision.
        a_extended = {{64{a_q16_16[63]}}, a_q16_16};
        b_extended = {{64{b_q16_16[63]}}, b_q16_16};
        c_extended = {{64{c_q16_16[63]}}, c_q16_16};
        b_squared = b_extended * b_extended;
        four_ac = (a_extended * c_extended) <<< 2;
        delta_full = b_squared - four_ac;
        delta_fits_64 = delta_full[127:64] == {64{delta_full[63]}};
        hit_candidate = (a_q16_16 > 0) &&
                        (delta_full >= 0) &&
                        (b_q16_16 < 0) &&
                        (c_q16_16 > 0);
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

        near_numerator_q16 = -b_q16_16_reg -
                             $signed({32'd0, sqrt_root});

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

    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n) begin
            state                 <= IDLE;
            result_valid          <= 1'b0;
            hit                   <= 1'b0;
            discriminant          <= '0;
            t_near                <= '0;
            arithmetic_error      <= 1'b0;
            a_q16_16_reg          <= '0;
            b_q16_16_reg          <= '0;
            sqrt_operand          <= '0;
            sqrt_remainder        <= '0;
            sqrt_root             <= '0;
            sqrt_iteration        <= '0;
            division_dividend     <= '0;
            division_divisor      <= '0;
            division_remainder    <= '0;
            division_quotient     <= '0;
            division_iteration    <= '0;
        end else begin
            result_valid <= 1'b0;

            case (state)
                IDLE: begin
                    if (input_valid) begin
                        hit              <= 1'b0;
                        t_near           <= '0;
                        discriminant     <= delta_full[63:0];
                        arithmetic_error <= 1'b0;

                        if (coordinate_overflow || !delta_fits_64) begin
                            arithmetic_error <= 1'b1;
                            result_valid     <= 1'b1;
                        end else if (!hit_candidate) begin
                            result_valid <= 1'b1;
                        end else begin
                            a_q16_16_reg   <= a_q16_16;
                            b_q16_16_reg   <= b_q16_16;
                            sqrt_operand   <= delta_full[63:0];
                            sqrt_remainder <= '0;
                            sqrt_root      <= '0;
                            sqrt_iteration <= '0;
                            state          <= SQRT;
                        end
                    end
                end

                SQRT: begin
                    sqrt_remainder <= sqrt_remainder_next;
                    sqrt_root      <= sqrt_root_next;
                    sqrt_operand   <= {sqrt_operand[61:0], 2'b00};
                    if (sqrt_iteration == 6'd31) begin
                        state <= PREPARE_DIVISION;
                    end else begin
                        sqrt_iteration <= sqrt_iteration + 1'b1;
                    end
                end

                PREPARE_DIVISION: begin
                    if ((near_numerator_q16 <= 0) ||
                        (near_numerator_q16[63:48] != 16'd0) ||
                        (a_q16_16_reg <= 0) ||
                        (a_q16_16_reg[63:62] != 2'b00)) begin
                        arithmetic_error <= 1'b1;
                        result_valid     <= 1'b1;
                        state            <= IDLE;
                    end else begin
                        division_dividend  <= {
                            near_numerator_q16[47:0], 16'd0
                        };
                        division_divisor   <= {
                            a_q16_16_reg[62:0], 1'b0
                        };
                        division_remainder <= '0;
                        division_quotient  <= '0;
                        division_iteration <= '0;
                        state              <= DIVIDE;
                    end
                end

                DIVIDE: begin
                    division_remainder <= division_remainder_next;
                    division_quotient  <= division_quotient_next;
                    division_dividend  <= {division_dividend[62:0], 1'b0};
                    if (division_iteration == 7'd63) begin
                        result_valid <= 1'b1;
                        state        <= IDLE;
                        if (division_quotient_next[63:31] != 0) begin
                            arithmetic_error <= 1'b1;
                            hit              <= 1'b0;
                            t_near           <= '0;
                        end else begin
                            hit    <= 1'b1;
                            t_near <= $signed(division_quotient_next[31:0]);
                        end
                    end else begin
                        division_iteration <= division_iteration + 1'b1;
                    end
                end

                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end

endmodule
