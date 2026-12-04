module ray_tracing_accel #(
    parameter integer MAX_OBJECTS = 4,
    parameter integer RAY_LANES = 2
) (
    input  logic        clk_50mhz,
    input  logic        reset_n,
    output logic        busy,
    output logic        done,
    output logic        heartbeat,
    output logic        hit
);

    logic [63:0] cycle_count;
    logic signed [63:0] ray_discriminant;
    logic control_exec_start;
    logic signed [31:0] jtag_ray_ox;
    logic signed [31:0] jtag_ray_oy;
    logic signed [31:0] jtag_ray_dx;
    logic signed [31:0] jtag_ray_dy;
    logic signed [31:0] jtag_scene_cx;
    logic signed [31:0] jtag_scene_cy;
    logic signed [31:0] jtag_scene_r2;
    logic signed [31:0] jtag_ray_ox_buffer [0:3];
    logic signed [31:0] jtag_ray_oy_buffer [0:3];
    logic signed [31:0] jtag_ray_dx_buffer [0:3];
    logic signed [31:0] jtag_ray_dy_buffer [0:3];
    logic signed [31:0] jtag_scene_cx_buffer [0:MAX_OBJECTS-1];
    logic signed [31:0] jtag_scene_cy_buffer [0:MAX_OBJECTS-1];
    logic signed [31:0] jtag_scene_r2_buffer [0:MAX_OBJECTS-1];
    logic [7:0] jtag_batch_size;
    logic [2:0] jtag_scene_count;
    logic [3:0] batch_hit_vector;
    logic signed [63:0] batch_discriminant [0:3];
    logic [3:0] batch_hit_circle [0:3];
    logic signed [31:0] batch_t_near [0:3];
    logic batch_done;
    logic accelerator_start;
    logic request_valid;
    logic request_ready;
    logic request_write;
    logic [7:0] request_address;
    logic [31:0] request_data;
    logic [31:0] response_data;

    virtual_jtag_transport jtag_transport (
        .clk_sys(clk_50mhz),
        .reset_n(reset_n),
        .request_valid(request_valid),
        .request_ready(request_ready),
        .request_write(request_write),
        .request_address(request_address),
        .request_data(request_data),
        .response_data(response_data)
    );

    accelerator_register_bank #(
        .MAX_OBJECTS(MAX_OBJECTS)
    ) register_bank (
        .clk_sys(clk_50mhz),
        .reset_n(reset_n),
        .request_valid(request_valid),
        .request_ready(request_ready),
        .request_write(request_write),
        .request_address(request_address),
        .request_data(request_data),
        .response_data(response_data),
        .busy(busy),
        .done(done),
        .hit(hit),
        .discriminant(ray_discriminant),
        .cycle_count(cycle_count),
        .ray_ox(jtag_ray_ox),
        .ray_oy(jtag_ray_oy),
        .ray_dx(jtag_ray_dx),
        .ray_dy(jtag_ray_dy),
        .scene_cx(jtag_scene_cx),
        .scene_cy(jtag_scene_cy),
        .scene_r2(jtag_scene_r2),
        .ray_ox_buffer(jtag_ray_ox_buffer),
        .ray_oy_buffer(jtag_ray_oy_buffer),
        .ray_dx_buffer(jtag_ray_dx_buffer),
        .ray_dy_buffer(jtag_ray_dy_buffer),
        .scene_cx_buffer(jtag_scene_cx_buffer),
        .scene_cy_buffer(jtag_scene_cy_buffer),
        .scene_r2_buffer(jtag_scene_r2_buffer),
        .batch_size(jtag_batch_size),
        .scene_count(jtag_scene_count),
        .batch_hit(batch_hit_vector),
        .batch_discriminant(batch_discriminant),
        .batch_hit_circle(batch_hit_circle),
        .batch_t_near(batch_t_near),
        .accelerator_start(accelerator_start)
    );

    control_unit controller (
        .clk(clk_50mhz),
        .reset_n(reset_n),
        .start(accelerator_start),
        .compute_done(batch_done),
        .exec_start(control_exec_start),
        .busy(busy),
        .done(done),
        .cycle_count(cycle_count)
    );

    generate
        if (RAY_LANES == 2) begin : dual_lane_datapath
            batch_datapath_ray_intersection #(
                .MAX_OBJECTS(MAX_OBJECTS)
            ) batch_datapath (
                .clk(clk_50mhz),
                .reset_n(reset_n),
                .start(control_exec_start),
                .batch_size(jtag_batch_size),
                .scene_count(jtag_scene_count),
                .ray_ox(jtag_ray_ox_buffer),
                .ray_oy(jtag_ray_oy_buffer),
                .ray_dx(jtag_ray_dx_buffer),
                .ray_dy(jtag_ray_dy_buffer),
                .scene_cx(jtag_scene_cx_buffer),
                .scene_cy(jtag_scene_cy_buffer),
                .scene_r2(jtag_scene_r2_buffer),
                .busy(),
                .done(batch_done),
                .hit(hit),
                .discriminant(ray_discriminant),
                .batch_hit(batch_hit_vector),
                .batch_discriminant(batch_discriminant),
                .batch_hit_circle(batch_hit_circle),
                .batch_t_near(batch_t_near)
            );
        end else if (RAY_LANES == 4) begin : quad_lane_datapath
            batch_datapath_ray_intersection_4lane #(
                .MAX_OBJECTS(MAX_OBJECTS)
            ) batch_datapath (
                .clk(clk_50mhz),
                .reset_n(reset_n),
                .start(control_exec_start),
                .batch_size(jtag_batch_size),
                .scene_count(jtag_scene_count),
                .ray_ox(jtag_ray_ox_buffer),
                .ray_oy(jtag_ray_oy_buffer),
                .ray_dx(jtag_ray_dx_buffer),
                .ray_dy(jtag_ray_dy_buffer),
                .scene_cx(jtag_scene_cx_buffer),
                .scene_cy(jtag_scene_cy_buffer),
                .scene_r2(jtag_scene_r2_buffer),
                .busy(),
                .done(batch_done),
                .hit(hit),
                .discriminant(ray_discriminant),
                .batch_hit(batch_hit_vector),
                .batch_discriminant(batch_discriminant),
                .batch_hit_circle(batch_hit_circle),
                .batch_t_near(batch_t_near)
            );
        end
    endgenerate

    always_ff @(posedge clk_50mhz or negedge reset_n) begin
        if (!reset_n) begin
            heartbeat   <= 1'b0;
        end else begin
            heartbeat <= ~heartbeat;
        end
    end

endmodule
