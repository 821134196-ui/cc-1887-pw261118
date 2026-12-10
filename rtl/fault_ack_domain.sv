// -----------------------------------------------------------------------------
// fault_ack_domain.sv
//
// The third clock domain ("confirmation" domain).  It receives published
// summaries from the manager over an asynchronous FIFO, registers them, and
// returns a confirmation to the manager over a second asynchronous FIFO.
//
//   * summaries are presented one per cycle with a simple valid/ready stream;
//     the confirmation for record k is returned a fixed number of cycles after
//     it was seen, so the testbench can drive "late" confirmations by
//     stretching that latency.
//   * the confirmation carries source + generation + serial, so the manager can
//     release exactly the originating summary and nothing else.
//   * duplicated or stale confirmations are harmless: the manager matches them
//     to a pending entry and ignores them if no entry owns that identity.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module fault_ack_domain #(
    parameter integer SEQ_W   = 4,
    parameter integer GEN_W   = 2,
    parameter integer CNT_W   = 10,
    parameter integer SER_W   = 8,
    parameter integer LAT     = 3          // confirmation latency in ack clocks
) (
    input  wire             clk,
    input  wire             rst_n,

    // ---- summaries arriving from the manager --------------------------------
    input  wire             in_valid,
    output wire             in_ready,
    input  wire [1:0]       in_src,
    input  wire [GEN_W-1:0] in_gen,
    input  wire [SEQ_W-1:0] in_lo,
    input  wire [SEQ_W-1:0] in_hi,
    input  wire [CNT_W-1:0] in_cnt,
    input  wire [SER_W-1:0] in_ser,

    // ---- confirmations returned to the manager ------------------------------
    output wire             out_valid,
    output wire [1:0]       out_src,
    output wire [GEN_W-1:0] out_gen,
    output wire [SER_W-1:0] out_ser,
    input  wire             out_ready,

    // ---- status -------------------------------------------------------------
    output reg  [CNT_W-1:0] received_count,
    output reg  [CNT_W-1:0] confirmed_count
);

    // ---- accept a summary and hold it in a small pipeline -------------------
    // in_ready follows out_ready when the pipeline is empty.  The pipeline is
    // a shift register of valid bits plus a parallel record shift register; it
    // accepts a new record every cycle once the tail is free.
    reg                          pipe_v [0:LAT-1];
    reg [1:0]                    pipe_src [0:LAT-1];
    reg [GEN_W-1:0]              pipe_gen [0:LAT-1];
    reg [SER_W-1:0]              pipe_ser [0:LAT-1];

    wire tail_free = ~pipe_v[LAT-1];
    wire out_fire  = pipe_v[LAT-1] && out_ready;
    // The pipeline advances only when the tail can leave (or is empty).
    wire advance   = tail_free | out_fire;
    assign in_ready = advance;

    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < LAT; i = i + 1) begin
                pipe_v[i]   <= 1'b0;
                pipe_src[i] <= 2'd0;
                pipe_gen[i] <= {GEN_W{1'b0}};
                pipe_ser[i] <= {SER_W{1'b0}};
            end
            received_count  <= {CNT_W{1'b0}};
            confirmed_count <= {CNT_W{1'b0}};
        end else if (advance) begin
            pipe_v[0]   <= in_valid;
            pipe_src[0] <= in_src;
            pipe_gen[0] <= in_gen;
            pipe_ser[0] <= in_ser;
            for (i = LAT - 1; i > 0; i = i - 1) begin
                pipe_v[i]   <= pipe_v[i-1];
                pipe_src[i] <= pipe_src[i-1];
                pipe_gen[i] <= pipe_gen[i-1];
                pipe_ser[i] <= pipe_ser[i-1];
            end
            if (in_valid)
                received_count <= received_count + {{(CNT_W-1){1'b0}}, 1'b1};
            if (out_fire)
                confirmed_count <= confirmed_count + {{(CNT_W-1){1'b0}}, 1'b1};
        end
    end

    assign out_valid = pipe_v[LAT-1];
    assign out_src   = pipe_src[LAT-1];
    assign out_gen   = pipe_gen[LAT-1];
    assign out_ser   = pipe_ser[LAT-1];

endmodule
`default_nettype wire
