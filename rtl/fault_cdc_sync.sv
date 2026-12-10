// -----------------------------------------------------------------------------
// fault_cdc_sync.sv
//
// Generic multi-flop synchroniser for quasi-static / toggle style vectors.
//
// Used for the manager -> source release ring and for the final status word.
// The values crossing these wires are held stable until they have completed a
// full round trip through the destination clock domain (the source only
// changes a slot after it has re-observed that slot's release), so the
// synchroniser never samples a vector that is mid-transition.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module fault_cdc_sync #(
    parameter integer WIDTH = 1,
    parameter integer STAGES = 2
) (
    input  wire             clk,
    input  wire             rst_n,
    input  wire [WIDTH-1:0] async_in,
    output wire [WIDTH-1:0] sync_out
);

    reg [WIDTH-1:0] sync_pipe [0:STAGES-1];
    integer i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < STAGES; i = i + 1)
                sync_pipe[i] <= {WIDTH{1'b0}};
        end else begin
            sync_pipe[0] <= async_in;
            for (i = 1; i < STAGES; i = i + 1)
                sync_pipe[i] <= sync_pipe[i-1];
        end
    end

    assign sync_out = sync_pipe[STAGES-1];

endmodule
`default_nettype wire
