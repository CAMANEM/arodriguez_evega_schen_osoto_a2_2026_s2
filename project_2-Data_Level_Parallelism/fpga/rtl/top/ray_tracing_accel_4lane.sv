module ray_tracing_accel_4lane #(
    parameter integer MAX_OBJECTS = 4
) (
    input  logic clk_50mhz,
    input  logic reset_n,
    output logic busy,
    output logic done,
    output logic heartbeat,
    output logic hit
);
    ray_tracing_accel #(
        .MAX_OBJECTS(MAX_OBJECTS),
        .RAY_LANES(4)
    ) accelerator (
        .clk_50mhz(clk_50mhz),
        .reset_n(reset_n),
        .busy(busy),
        .done(done),
        .heartbeat(heartbeat),
        .hit(hit)
    );
endmodule
