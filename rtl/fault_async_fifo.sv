// -----------------------------------------------------------------------------
// fault_async_fifo.sv
//
// Dual-clock FIFO with Gray-coded pointers (Cummings style).
//
//   * manager -> ack domain : stream of summary records
//   * ack domain -> manager : stream of confirmation records
//
// Both resets are asserted together at power-up.  The FIFO is not designed for
// a mid-stream reset of only one side (that is true of any pointer-based async
// FIFO); the testbench only resets individual *sources*, never the FIFO itself
// while it is carrying data.
//
// wr_full and rd_empty are registered flags.  wr_en must be qualified with
// ~wr_full by the writer, exactly as the write-side logic in fault_mgr and
// fault_ack_domain does.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module fault_async_fifo #(
    parameter integer WIDTH = 8,
    parameter integer AW    = 4            // depth = 2**AW
) (
    // write side
    input  wire             wr_clk,
    input  wire             wr_rst_n,
    input  wire             wr_en,
    input  wire [WIDTH-1:0] wr_data,
    output reg              wr_full,
    // read side
    input  wire             rd_clk,
    input  wire             rd_rst_n,
    input  wire             rd_en,
    output wire [WIDTH-1:0] rd_data,
    output reg              rd_empty
);

    localparam integer DEPTH = (1 << AW);

    reg [WIDTH-1:0] mem [0:DEPTH-1];

    reg  [AW:0] wr_bin, wr_gray;
    reg  [AW:0] rd_bin, rd_gray;
    reg  [AW:0] rd_gray_s1, rd_gray_s2;   // read pointer, write domain
    reg  [AW:0] wr_gray_s1, wr_gray_s2;   // write pointer, read domain

    // -------------------------------------------------------------------------
    // write domain
    // -------------------------------------------------------------------------
    wire [AW:0] wr_bin_inc  = wr_bin + {{AW{1'b0}}, (wr_en & ~wr_full)};
    wire [AW:0] wr_gray_inc = (wr_bin_inc >> 1) ^ wr_bin_inc;

    // next write pointer would be one slot past the synchronised read pointer
    wire [AW:0] wr_full_cmp = {~rd_gray_s2[AW:AW-1], rd_gray_s2[AW-2:0]};
    wire        wr_full_nxt = (wr_gray_inc == wr_full_cmp);

    always @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            wr_bin     <= {(AW+1){1'b0}};
            wr_gray    <= {(AW+1){1'b0}};
            wr_full    <= 1'b0;
            rd_gray_s1 <= {(AW+1){1'b0}};
            rd_gray_s2 <= {(AW+1){1'b0}};
        end else begin
            wr_bin     <= wr_bin_inc;
            wr_gray    <= wr_gray_inc;
            wr_full    <= wr_full_nxt;
            rd_gray_s1 <= rd_gray;
            rd_gray_s2 <= rd_gray_s1;
        end
    end

    always @(posedge wr_clk) begin
        if (wr_en & ~wr_full)
            mem[wr_bin[AW-1:0]] <= wr_data;
    end

    // -------------------------------------------------------------------------
    // read domain
    // -------------------------------------------------------------------------
    wire [AW:0] rd_bin_inc  = rd_bin + {{AW{1'b0}}, (rd_en & ~rd_empty)};
    wire [AW:0] rd_gray_inc = (rd_bin_inc >> 1) ^ rd_bin_inc;
    wire        rd_empty_nxt = (rd_gray_inc == wr_gray_s2);

    always @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            rd_bin     <= {(AW+1){1'b0}};
            rd_gray    <= {(AW+1){1'b0}};
            rd_empty   <= 1'b1;
            wr_gray_s1 <= {(AW+1){1'b0}};
            wr_gray_s2 <= {(AW+1){1'b0}};
        end else begin
            rd_bin     <= rd_bin_inc;
            rd_gray    <= rd_gray_inc;
            rd_empty   <= rd_empty_nxt;
            wr_gray_s1 <= wr_gray;
            wr_gray_s2 <= wr_gray_s1;
        end
    end

    assign rd_data = mem[rd_bin[AW-1:0]];

endmodule
`default_nettype wire
