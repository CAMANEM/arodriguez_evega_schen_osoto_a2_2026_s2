// Static simulation stub for top-level elaboration; Quartus uses the vendor IP.
module sld_virtual_jtag #(
    parameter sld_auto_instance_index = "NO",
    parameter sld_instance_index = 0,
    parameter sld_ir_width = 3
) (
    input  logic [sld_ir_width-1:0] ir_out,
    input  logic                    tdo,
    output logic [sld_ir_width-1:0] ir_in,
    output logic                    tck,
    output logic                    tdi,
    output logic                    virtual_state_cdr,
    output logic                    virtual_state_cir,
    output logic                    virtual_state_e1dr,
    output logic                    virtual_state_e2dr,
    output logic                    virtual_state_pdr,
    output logic                    virtual_state_sdr,
    output logic                    virtual_state_udr,
    output logic                    virtual_state_uir
);
    initial begin
        ir_in = '0;
        tck = 1'b0;
        tdi = 1'b0;
        virtual_state_cdr = 1'b0;
        virtual_state_cir = 1'b0;
        virtual_state_e1dr = 1'b0;
        virtual_state_e2dr = 1'b0;
        virtual_state_pdr = 1'b0;
        virtual_state_sdr = 1'b0;
        virtual_state_udr = 1'b0;
        virtual_state_uir = 1'b0;
    end

endmodule
