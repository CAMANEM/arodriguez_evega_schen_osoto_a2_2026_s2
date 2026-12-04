/**
 * @brief Banco de registros del acelerador y buffers de rayos/escena/resultados.
 *
 * Acepta transacciones síncronas de lectura/escritura desde un transporte
 * externo. No depende de Virtual JTAG ni de un protocolo de host específico.
 */
module accelerator_register_bank #(
    parameter integer MAX_OBJECTS = 4
) (
    input  logic                    clk_sys,
    input  logic                    reset_n,
    input  logic                    request_valid,
    output logic                    request_ready,
    input  logic                    request_write,
    input  logic        [7:0]       request_address,
    input  logic        [31:0]      request_data,
    output logic        [31:0]      response_data,
    input  logic                    busy,
    input  logic                    done,
    input  logic                    hit,
    input  logic signed [63:0]      discriminant,
    input  logic        [63:0]      cycle_count,
    output logic signed [31:0]      ray_ox,
    output logic signed [31:0]      ray_oy,
    output logic signed [31:0]      ray_dx,
    output logic signed [31:0]      ray_dy,
    output logic signed [31:0]      scene_cx,
    output logic signed [31:0]      scene_cy,
    output logic signed [31:0]      scene_r2,
    output logic signed [31:0]      ray_ox_buffer [0:3],
    output logic signed [31:0]      ray_oy_buffer [0:3],
    output logic signed [31:0]      ray_dx_buffer [0:3],
    output logic signed [31:0]      ray_dy_buffer [0:3],
    output logic signed [31:0]      scene_cx_buffer [0:MAX_OBJECTS-1],
    output logic signed [31:0]      scene_cy_buffer [0:MAX_OBJECTS-1],
    output logic signed [31:0]      scene_r2_buffer [0:MAX_OBJECTS-1],
    output logic        [7:0]       batch_size,
    output logic        [2:0]       scene_count,
    input  logic        [3:0]       batch_hit,
    input  logic signed [63:0]      batch_discriminant [0:3],
    input  logic        [3:0]       batch_hit_circle [0:3],
    input  logic signed [31:0]      batch_t_near [0:3],
    output logic                    accelerator_start
);

    localparam logic [3:0] REG_RAY_OX       = 4'd0;
    localparam logic [3:0] REG_RAY_OY       = 4'd1;
    localparam logic [3:0] REG_RAY_DX       = 4'd2;
    localparam logic [3:0] REG_RAY_DY       = 4'd3;
    localparam logic [3:0] REG_SCENE_CX     = 4'd4;
    localparam logic [3:0] REG_SCENE_CY     = 4'd5;
    localparam logic [3:0] REG_SCENE_R2     = 4'd6;
    localparam logic [3:0] REG_CONTROL      = 4'd7;
    localparam logic [3:0] REG_STATUS       = 4'd7;
    localparam logic [3:0] REG_DISCRIMINANT_LO = 4'd8;
    localparam logic [3:0] REG_DISCRIMINANT_HI = 4'd9;
    localparam logic [3:0] REG_CYCLES_LO    = 4'd10;
    localparam logic [3:0] REG_CYCLES_HI    = 4'd11;

    localparam logic [7:0] REG_BATCH_SIZE    = 8'd12;
    localparam logic [7:0] REG_RAY_OX_0      = 8'd13;
    localparam logic [7:0] REG_RAY_OY_0      = 8'd17;
    localparam logic [7:0] REG_RAY_DX_0      = 8'd21;
    localparam logic [7:0] REG_RAY_DY_0      = 8'd25;
    localparam logic [7:0] REG_SCENE_CX_0    = 8'd29;
    localparam logic [7:0] REG_SCENE_CY_0    = 8'd32;
    localparam logic [7:0] REG_SCENE_R2_0    = 8'd35;
    localparam logic [7:0] REG_BATCH_HIT     = 8'd38;
    localparam logic [7:0] REG_BATCH_DISC_LO_0 = 8'd39;
    localparam logic [7:0] REG_BATCH_DISC_HI_0 = 8'd43;
    localparam logic [7:0] REG_BATCH_HIT_CIRCLE = 8'd47;
    localparam logic [7:0] REG_BATCH_T_NEAR_0   = 8'd48;
    localparam logic [7:0] REG_SCENE_COUNT      = 8'd52;
    localparam logic [7:0] REG_SCENE_INDEX      = 8'd53;
    localparam logic [7:0] REG_SCENE_CX_CURRENT = 8'd54;
    localparam logic [7:0] REG_SCENE_CY_CURRENT = 8'd55;
    localparam logic [7:0] REG_SCENE_R2_CURRENT = 8'd56;
    localparam logic [7:0] MAX_REGISTER_ADDR    = REG_SCENE_R2_CURRENT;

    logic done_sticky;
    logic protocol_error;
    logic [7:0] scene_index_reg;
    logic [31:0] read_data_system;
    logic [3:0] circle_nibble [0:3];

    assign request_ready = 1'b1;
    assign response_data = read_data_system;

    always_comb begin
        for (int idx = 0; idx < 4; idx = idx + 1) begin
            circle_nibble[idx] = batch_hit[idx] ? batch_hit_circle[idx] : 4'hF;
        end

        case (request_address)
            REG_RAY_OX:          read_data_system = ray_ox;
            REG_RAY_OY:          read_data_system = ray_oy;
            REG_RAY_DX:          read_data_system = ray_dx;
            REG_RAY_DY:          read_data_system = ray_dy;
            REG_SCENE_CX:        read_data_system = scene_cx;
            REG_SCENE_CY:        read_data_system = scene_cy;
            REG_SCENE_R2:        read_data_system = scene_r2;
            REG_STATUS:          read_data_system = {
                28'd0, protocol_error, hit, done_sticky, busy
            };
            REG_DISCRIMINANT_LO: read_data_system = discriminant[31:0];
            REG_DISCRIMINANT_HI: read_data_system = discriminant[63:32];
            REG_CYCLES_LO:       read_data_system = cycle_count[31:0];
            REG_CYCLES_HI:       read_data_system = cycle_count[63:32];
            REG_BATCH_SIZE:      read_data_system = {24'd0, batch_size};
            REG_BATCH_HIT:       read_data_system = {28'd0, batch_hit};
            REG_SCENE_COUNT:     read_data_system = {29'd0, scene_count};
            REG_SCENE_INDEX:     read_data_system = {24'd0, scene_index_reg};
            REG_BATCH_HIT_CIRCLE: read_data_system = {
                16'd0, circle_nibble[3], circle_nibble[2], circle_nibble[1], circle_nibble[0]
            };
            REG_SCENE_CX_CURRENT: read_data_system =
                scene_index_reg < MAX_OBJECTS ? scene_cx_buffer[scene_index_reg] : 32'd0;
            REG_SCENE_CY_CURRENT: read_data_system =
                scene_index_reg < MAX_OBJECTS ? scene_cy_buffer[scene_index_reg] : 32'd0;
            REG_SCENE_R2_CURRENT: read_data_system =
                scene_index_reg < MAX_OBJECTS ? scene_r2_buffer[scene_index_reg] : 32'd0;
            default: begin
                read_data_system = 32'd0;
                if (request_address >= REG_RAY_OX_0 && request_address < REG_RAY_OX_0 + 8'd4)
                    read_data_system = ray_ox_buffer[request_address - REG_RAY_OX_0];
                else if (request_address >= REG_RAY_OY_0 && request_address < REG_RAY_OY_0 + 8'd4)
                    read_data_system = ray_oy_buffer[request_address - REG_RAY_OY_0];
                else if (request_address >= REG_RAY_DX_0 && request_address < REG_RAY_DX_0 + 8'd4)
                    read_data_system = ray_dx_buffer[request_address - REG_RAY_DX_0];
                else if (request_address >= REG_RAY_DY_0 && request_address < REG_RAY_DY_0 + 8'd4)
                    read_data_system = ray_dy_buffer[request_address - REG_RAY_DY_0];
                else if (request_address >= REG_SCENE_CX_0 && request_address < REG_SCENE_CX_0 + 8'd3)
                    read_data_system = scene_cx_buffer[request_address - REG_SCENE_CX_0];
                else if (request_address >= REG_SCENE_CY_0 && request_address < REG_SCENE_CY_0 + 8'd3)
                    read_data_system = scene_cy_buffer[request_address - REG_SCENE_CY_0];
                else if (request_address >= REG_SCENE_R2_0 && request_address < REG_SCENE_R2_0 + 8'd3)
                    read_data_system = scene_r2_buffer[request_address - REG_SCENE_R2_0];
                else if (request_address >= REG_BATCH_DISC_LO_0 && request_address < REG_BATCH_DISC_LO_0 + 8'd4)
                    read_data_system = batch_discriminant[request_address - REG_BATCH_DISC_LO_0][31:0];
                else if (request_address >= REG_BATCH_DISC_HI_0 && request_address < REG_BATCH_DISC_HI_0 + 8'd4)
                    read_data_system = batch_discriminant[request_address - REG_BATCH_DISC_HI_0][63:32];
                else if (request_address >= REG_BATCH_T_NEAR_0 && request_address < REG_BATCH_T_NEAR_0 + 8'd4)
                    read_data_system = batch_t_near[request_address - REG_BATCH_T_NEAR_0];
            end
        endcase
    end

    always_ff @(posedge clk_sys or negedge reset_n) begin
        if (!reset_n) begin
            ray_ox             <= 32'sd0;
            ray_oy             <= 32'sd0;
            ray_dx             <= 32'sd0;
            ray_dy             <= 32'sd0;
            scene_cx           <= -32'sd196608;
            scene_cy           <= 32'sd0;
            scene_r2           <= 32'sd47368;
            batch_size         <= 8'd1;
            scene_count        <= 3'd3;
            scene_index_reg    <= 8'd0;
            for (int ri = 0; ri < 4; ri = ri + 1) begin
                ray_ox_buffer[ri] <= 32'sd0;
                ray_oy_buffer[ri] <= 32'sd0;
                ray_dx_buffer[ri] <= 32'sd0;
                ray_dy_buffer[ri] <= 32'sd0;
            end
            for (int ri = 0; ri < MAX_OBJECTS; ri = ri + 1) begin
                scene_cx_buffer[ri] <= 32'sd0;
                scene_cy_buffer[ri] <= 32'sd0;
                scene_r2_buffer[ri] <= 32'sd0;
            end
            scene_cx_buffer[0] <= -32'sd196608;
            scene_cy_buffer[0] <= 32'sd0;
            scene_r2_buffer[0] <= 32'sd47368;
            scene_cx_buffer[1] <= 32'sd0;
            scene_cy_buffer[1] <= 32'sd0;
            scene_r2_buffer[1] <= 32'sd119430;
            scene_cx_buffer[2] <= 32'sd196608;
            scene_cy_buffer[2] <= 32'sd0;
            scene_r2_buffer[2] <= 32'sd27689;
            accelerator_start <= 1'b0;
            done_sticky        <= 1'b0;
            protocol_error     <= 1'b0;
        end else begin
            accelerator_start <= 1'b0;

            if (done)
                done_sticky <= 1'b1;

            if (request_valid && request_ready) begin
                if (!request_write) begin
                    if (request_address > MAX_REGISTER_ADDR)
                        protocol_error <= 1'b1;
                end else if (busy && request_address <= MAX_REGISTER_ADDR) begin
                    protocol_error <= 1'b1;
                end else begin
                    case (request_address)
                        REG_RAY_OX: begin
                            ray_ox <= $signed(request_data);
                            ray_ox_buffer[0] <= $signed(request_data);
                        end
                        REG_RAY_OY: begin
                            ray_oy <= $signed(request_data);
                            ray_oy_buffer[0] <= $signed(request_data);
                        end
                        REG_RAY_DX: begin
                            ray_dx <= $signed(request_data);
                            ray_dx_buffer[0] <= $signed(request_data);
                        end
                        REG_RAY_DY: begin
                            ray_dy <= $signed(request_data);
                            ray_dy_buffer[0] <= $signed(request_data);
                        end
                        REG_SCENE_CX: begin
                            scene_cx <= $signed(request_data);
                            scene_cx_buffer[0] <= $signed(request_data);
                            scene_count <= 3'd1;
                        end
                        REG_SCENE_CY: begin
                            scene_cy <= $signed(request_data);
                            scene_cy_buffer[0] <= $signed(request_data);
                            scene_count <= 3'd1;
                        end
                        REG_SCENE_R2: begin
                            scene_r2 <= $signed(request_data);
                            scene_r2_buffer[0] <= $signed(request_data);
                            scene_count <= 3'd1;
                        end
                        REG_BATCH_SIZE: begin
                            if (request_data == 32'd0 || request_data > 32'd4)
                                protocol_error <= 1'b1;
                            else
                                batch_size <= request_data[7:0];
                        end
                        REG_CONTROL: begin
                            if (request_data[2])
                                protocol_error <= 1'b0;
                            if (request_data[1])
                                done_sticky <= 1'b0;
                            if (request_data[0]) begin
                                if (busy || (batch_size == 8'd0) || (batch_size > 8'd4) ||
                                    (scene_count == 3'd0) || (scene_count > MAX_OBJECTS)) begin
                                    protocol_error <= 1'b1;
                                end else begin
                                    accelerator_start <= 1'b1;
                                    done_sticky <= 1'b0;
                                end
                            end
                        end
                        REG_SCENE_COUNT: begin
                            if (request_data[31:3] != 29'd0 ||
                                request_data[2:0] == 3'd0 ||
                                request_data[2:0] > MAX_OBJECTS) begin
                                protocol_error <= 1'b1;
                            end else begin
                                scene_count <= request_data[2:0];
                                if (scene_index_reg >= request_data[2:0])
                                    scene_index_reg <= 8'd0;
                            end
                        end
                        REG_SCENE_INDEX: begin
                            if (request_data[31:8] != 24'd0 ||
                                request_data[7:0] >= scene_count ||
                                request_data[7:0] >= MAX_OBJECTS) begin
                                protocol_error <= 1'b1;
                            end else begin
                                scene_index_reg <= request_data[7:0];
                            end
                        end
                        REG_SCENE_CX_CURRENT: begin
                            if (scene_index_reg >= scene_count ||
                                scene_index_reg >= MAX_OBJECTS) begin
                                protocol_error <= 1'b1;
                            end else begin
                                scene_cx_buffer[scene_index_reg] <= $signed(request_data);
                                if (scene_index_reg == 0) scene_cx <= $signed(request_data);
                            end
                        end
                        REG_SCENE_CY_CURRENT: begin
                            if (scene_index_reg >= scene_count ||
                                scene_index_reg >= MAX_OBJECTS) begin
                                protocol_error <= 1'b1;
                            end else begin
                                scene_cy_buffer[scene_index_reg] <= $signed(request_data);
                                if (scene_index_reg == 0) scene_cy <= $signed(request_data);
                            end
                        end
                        REG_SCENE_R2_CURRENT: begin
                            if (scene_index_reg >= scene_count ||
                                scene_index_reg >= MAX_OBJECTS) begin
                                protocol_error <= 1'b1;
                            end else begin
                                scene_r2_buffer[scene_index_reg] <= $signed(request_data);
                                if (scene_index_reg == 0) scene_r2 <= $signed(request_data);
                            end
                        end
                        default: begin
                            if (request_address >= REG_RAY_OX_0 && request_address < REG_RAY_OX_0 + 8'd4) begin
                                ray_ox_buffer[request_address - REG_RAY_OX_0] <= $signed(request_data);
                                if (request_address == REG_RAY_OX_0) ray_ox <= $signed(request_data);
                            end else if (request_address >= REG_RAY_OY_0 && request_address < REG_RAY_OY_0 + 8'd4) begin
                                ray_oy_buffer[request_address - REG_RAY_OY_0] <= $signed(request_data);
                                if (request_address == REG_RAY_OY_0) ray_oy <= $signed(request_data);
                            end else if (request_address >= REG_RAY_DX_0 && request_address < REG_RAY_DX_0 + 8'd4) begin
                                ray_dx_buffer[request_address - REG_RAY_DX_0] <= $signed(request_data);
                                if (request_address == REG_RAY_DX_0) ray_dx <= $signed(request_data);
                            end else if (request_address >= REG_RAY_DY_0 && request_address < REG_RAY_DY_0 + 8'd4) begin
                                ray_dy_buffer[request_address - REG_RAY_DY_0] <= $signed(request_data);
                                if (request_address == REG_RAY_DY_0) ray_dy <= $signed(request_data);
                            end else if (request_address >= REG_SCENE_CX_0 && request_address < REG_SCENE_CX_0 + 8'd3) begin
                                scene_cx_buffer[request_address - REG_SCENE_CX_0] <= $signed(request_data);
                                if (request_address == REG_SCENE_CX_0) scene_cx <= $signed(request_data);
                                scene_count <= 3'd3;
                            end else if (request_address >= REG_SCENE_CY_0 && request_address < REG_SCENE_CY_0 + 8'd3) begin
                                scene_cy_buffer[request_address - REG_SCENE_CY_0] <= $signed(request_data);
                                if (request_address == REG_SCENE_CY_0) scene_cy <= $signed(request_data);
                                scene_count <= 3'd3;
                            end else if (request_address >= REG_SCENE_R2_0 && request_address < REG_SCENE_R2_0 + 8'd3) begin
                                scene_r2_buffer[request_address - REG_SCENE_R2_0] <= $signed(request_data);
                                if (request_address == REG_SCENE_R2_0) scene_r2 <= $signed(request_data);
                                scene_count <= 3'd3;
                            end else protocol_error <= 1'b1;
                        end
                    endcase
                end
            end
        end
    end

endmodule
