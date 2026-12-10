// -----------------------------------------------------------------------------
// fault_collector_top.sv
//
// Top level.  Three fault sources on three unrelated clocks, a manager clock
// domain, and a separate confirmation clock domain.
//
// Clock domains
//   src0_clk / src1_clk / src2_clk : one per fault source (independent)
//   mgr_clk                        : manager, pending table, panel
//   ack_clk                        : summary receive + confirmation
//
// Crossing scheme
//   source -> manager : one level four-phase handshake per source; a frozen
//                       summary is what crosses, faults are not crossed
//   manager -> ack    : asynchronous FIFO of summary records
//   ack -> manager    : asynchronous FIFO of confirmation records
//   manager -> source : one release toggle per source generation, 2-flop sync
//
// Panel / status outputs are in the manager clock domain.
//
// Note on single-source reset: the RTL supports resetting one source alone at
// a quiescent point (no offer pending, nothing outstanding).  In simulation the
// testbench must not change a source's clock while its clock is running; it
// simply asserts that source's rst_n low while the others keep running.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module fault_collector_top #(
    parameter integer SEQ_W      = 4,
    parameter integer GEN_W      = 2,
    parameter integer CNT_W      = 10,
    parameter integer SER_W      = 8,
    parameter integer NSRC       = 3,
    parameter integer PEND_DEPTH = 4,
    parameter integer FIFO_AW    = 2,
    parameter integer SYNC_STAGES= 2,
    parameter integer ACK_LAT    = 3
) (
    // ---- three independent source clocks -----------------------------------
    input  wire        src0_clk, input wire src0_rst_n, input wire src0_fault,
    input  wire        src1_clk, input wire src1_rst_n, input wire src1_fault,
    input  wire        src2_clk, input wire src2_rst_n, input wire src2_fault,

    // ---- manager clock ------------------------------------------------------
    input  wire        mgr_clk, input wire mgr_rst_n,

    // ---- confirmation clock -------------------------------------------------
    input  wire        ack_clk, input wire ack_rst_n,

    // ---- manual clear (manager domain, one-cycle pulse) --------------------
    input  wire        clear_pulse,

    // ---- test hook: hold confirmation consumption in the manager -----------
    // While high the manager leaves arriving confirmations in the FIFO.  Used
    // by the testbench to place a late confirmation exactly on the same cycle
    // as a clear plus a new event.  Tied low in normal operation.
    input  wire        cnf_hold,
    // test hook: hold summary publication in the manager (tie low)
    input  wire        pub_hold,
    // test hook: inject a (stale) confirmation into the ack->manager FIFO
    input  wire        cnf_inj_valid,
    input  wire [1:0]  cnf_inj_src,
    input  wire [GEN_W-1:0] cnf_inj_gen,
    input  wire [SER_W-1:0] cnf_inj_ser,

    // ---- observable status (manager domain) --------------------------------
    output wire [CNT_W:0]              fault_total,
    output wire [CNT_W:0]              panel_total,
    output wire [CNT_W:0]              clear_base,
    output wire [3:0]                  pending_count,
    output wire [3:0]                  pending_mask,
    output wire [NSRC-1:0]             stall_mask,
    output wire [NSRC*SEQ_W-1:0]       stall_lo,
    output wire [NSRC*SEQ_W-1:0]       stall_hi,
    output wire                        overload,
    output wire [CNT_W:0]              held_total,
    output wire [CNT_W:0]              fault_total_all,
    // per-source confirmation visibility
    output wire [NSRC*CNT_W-1:0]       source_evt_count,
    output wire [NSRC*CNT_W-1:0]       source_conf_count,
    output wire [NSRC*SEQ_W-1:0]       source_conf_hi,
    output wire [CNT_W-1:0]            ack_rx_count,
    output wire [CNT_W-1:0]            ack_cnf_count,
    // per-source handshake visibility
    output wire [NSRC-1:0]             src_pub_valid_o,
    output wire [NSRC-1:0]             src_ack_o,
    output wire [NSRC-1:0]             src_busy_o,
    output wire [NSRC*2-1:0]           src_out_cnt_o
);

    // ---- source-side nets ---------------------------------------------------
    wire [NSRC-1:0]                    src_pub_valid;
    wire [NSRC*(GEN_W+2*SEQ_W+CNT_W+SER_W)-1:0] src_pub_data;
    wire [NSRC-1:0]                    src_pub_ack;
    wire [NSRC*(1<<GEN_W)-1:0]         rel_tgl;
    wire [NSRC*CNT_W-1:0]              src_evt;
    wire [NSRC*CNT_W-1:0]              src_pub;
    wire [NSRC*CNT_W-1:0]              src_conf;
    wire [NSRC*SEQ_W-1:0]              src_conf_hi;
    wire [NSRC-1:0]                    src_busy_w;
    wire [2:0]                         src_outq0, src_outq1, src_outq2;

    // ---- manager -> ack summary stream -------------------------------------
    wire                               sum_valid;
    wire [1:0]                         sum_src;
    wire [GEN_W-1:0]                   sum_gen;
    wire [SEQ_W-1:0]                   sum_lo, sum_hi;
    wire [CNT_W-1:0]                   sum_cnt;
    wire [SER_W-1:0]                   sum_ser;
    wire                               sum_wr_full;
    wire                               sum_fifo_ok;
    wire                               sum_fifo_rd;
    wire                               sum_fifo_empty;

    // ---- ack -> manager confirmation stream --------------------------------
    wire                               cnf_valid;
    wire [1:0]                         cnf_src;
    wire [GEN_W-1:0]                   cnf_gen;
    wire [SER_W-1:0]                   cnf_ser;
    wire                               cnf_pop;
    wire                               cnf_wr_full;
    wire                               cnf_empty;

    // ---- offer synchronisation into the manager domain ---------------------
    // valid is level and held until ack, so a 2-flop synchroniser is enough.
    // The data is stable for the whole handshake and is sampled directly by
    // the manager in the cycle it commits.
    wire [NSRC-1:0] mgr_valid;
    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_v0 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_valid[0]), .sync_out(mgr_valid[0]));
    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_v1 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_valid[1]), .sync_out(mgr_valid[1]));
    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_v2 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_valid[2]), .sync_out(mgr_valid[2]));

    // ---- ack synchronised back into each source domain ---------------------
    wire [NSRC-1:0] src_ack_sync;
    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_a0 (
        .clk(src0_clk), .rst_n(src0_rst_n), .async_in(src_pub_ack[0]), .sync_out(src_ack_sync[0]));
    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_a1 (
        .clk(src1_clk), .rst_n(src1_rst_n), .async_in(src_pub_ack[1]), .sync_out(src_ack_sync[1]));
    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_a2 (
        .clk(src2_clk), .rst_n(src2_rst_n), .async_in(src_pub_ack[2]), .sync_out(src_ack_sync[2]));

    // ---- offer data synchronised into the manager domain -------------------
    // Frozen by the source for the whole handshake, so no per-bit handshake is
    // needed; the two flops give the timing path a full destination clock.
    wire [NSRC*GEN_W-1:0] mgr_gen;
    wire [NSRC*SEQ_W-1:0] mgr_lo, mgr_hi;
    wire [NSRC*CNT_W-1:0] mgr_cnt;
    wire [NSRC*SER_W-1:0] mgr_ser;

    fault_cdc_sync #(.WIDTH(GEN_W), .STAGES(SYNC_STAGES)) u_g0 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[0*(GEN_W+2*SEQ_W+CNT_W+SER_W) + 2*SEQ_W+CNT_W+SER_W +: GEN_W]), .sync_out(mgr_gen[0*GEN_W +: GEN_W]));
    fault_cdc_sync #(.WIDTH(SEQ_W), .STAGES(SYNC_STAGES)) u_l0 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[0*(GEN_W+2*SEQ_W+CNT_W+SER_W) + SEQ_W+CNT_W+SER_W +: SEQ_W]), .sync_out(mgr_lo[0*SEQ_W +: SEQ_W]));
    fault_cdc_sync #(.WIDTH(SEQ_W), .STAGES(SYNC_STAGES)) u_h0 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[0*(GEN_W+2*SEQ_W+CNT_W+SER_W) + CNT_W+SER_W +: SEQ_W]), .sync_out(mgr_hi[0*SEQ_W +: SEQ_W]));
    fault_cdc_sync #(.WIDTH(CNT_W), .STAGES(SYNC_STAGES)) u_c0 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[0*(GEN_W+2*SEQ_W+CNT_W+SER_W) + SER_W +: CNT_W]), .sync_out(mgr_cnt[0*CNT_W +: CNT_W]));
    fault_cdc_sync #(.WIDTH(SER_W), .STAGES(SYNC_STAGES)) u_s0 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[0*(GEN_W+2*SEQ_W+CNT_W+SER_W) +: SER_W]), .sync_out(mgr_ser[0*SER_W +: SER_W]));

    fault_cdc_sync #(.WIDTH(GEN_W), .STAGES(SYNC_STAGES)) u_g1 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[1*(GEN_W+2*SEQ_W+CNT_W+SER_W) + 2*SEQ_W+CNT_W+SER_W +: GEN_W]), .sync_out(mgr_gen[1*GEN_W +: GEN_W]));
    fault_cdc_sync #(.WIDTH(SEQ_W), .STAGES(SYNC_STAGES)) u_l1 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[1*(GEN_W+2*SEQ_W+CNT_W+SER_W) + SEQ_W+CNT_W+SER_W +: SEQ_W]), .sync_out(mgr_lo[1*SEQ_W +: SEQ_W]));
    fault_cdc_sync #(.WIDTH(SEQ_W), .STAGES(SYNC_STAGES)) u_h1 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[1*(GEN_W+2*SEQ_W+CNT_W+SER_W) + CNT_W+SER_W +: SEQ_W]), .sync_out(mgr_hi[1*SEQ_W +: SEQ_W]));
    fault_cdc_sync #(.WIDTH(CNT_W), .STAGES(SYNC_STAGES)) u_c1 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[1*(GEN_W+2*SEQ_W+CNT_W+SER_W) + SER_W +: CNT_W]), .sync_out(mgr_cnt[1*CNT_W +: CNT_W]));
    fault_cdc_sync #(.WIDTH(SER_W), .STAGES(SYNC_STAGES)) u_s1 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[1*(GEN_W+2*SEQ_W+CNT_W+SER_W) +: SER_W]), .sync_out(mgr_ser[1*SER_W +: SER_W]));

    fault_cdc_sync #(.WIDTH(GEN_W), .STAGES(SYNC_STAGES)) u_g2 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[2*(GEN_W+2*SEQ_W+CNT_W+SER_W) + 2*SEQ_W+CNT_W+SER_W +: GEN_W]), .sync_out(mgr_gen[2*GEN_W +: GEN_W]));
    fault_cdc_sync #(.WIDTH(SEQ_W), .STAGES(SYNC_STAGES)) u_l2 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[2*(GEN_W+2*SEQ_W+CNT_W+SER_W) + SEQ_W+CNT_W+SER_W +: SEQ_W]), .sync_out(mgr_lo[2*SEQ_W +: SEQ_W]));
    fault_cdc_sync #(.WIDTH(SEQ_W), .STAGES(SYNC_STAGES)) u_h2 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[2*(GEN_W+2*SEQ_W+CNT_W+SER_W) + CNT_W+SER_W +: SEQ_W]), .sync_out(mgr_hi[2*SEQ_W +: SEQ_W]));
    fault_cdc_sync #(.WIDTH(CNT_W), .STAGES(SYNC_STAGES)) u_c2 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[2*(GEN_W+2*SEQ_W+CNT_W+SER_W) + SER_W +: CNT_W]), .sync_out(mgr_cnt[2*CNT_W +: CNT_W]));
    fault_cdc_sync #(.WIDTH(SER_W), .STAGES(SYNC_STAGES)) u_s2 (
        .clk(mgr_clk), .rst_n(mgr_rst_n), .async_in(src_pub_data[2*(GEN_W+2*SEQ_W+CNT_W+SER_W) +: SER_W]), .sync_out(mgr_ser[2*SER_W +: SER_W]));

    // ========================================================================
    // Fault sources
    // ========================================================================

    fault_source #(.SRC_ID(0), .SEQ_W(SEQ_W), .GEN_W(GEN_W), .CNT_W(CNT_W),
                   .SER_W(SER_W), .SYNC_STAGES(SYNC_STAGES)) u_src0 (
        .clk(src0_clk), .rst_n(src0_rst_n), .fault_in(src0_fault),
        .pub_valid(src_pub_valid[0]),
        .pub_data(src_pub_data[0*(GEN_W+2*SEQ_W+CNT_W+SER_W) +: (GEN_W+2*SEQ_W+CNT_W+SER_W)]),
        .pub_ack(src_ack_sync[0]),
        .rel_tgl(rel_tgl[0*(1<<GEN_W) +: (1<<GEN_W)]),
        .evt_count(src_evt[0*CNT_W +: CNT_W]),
        .pub_count(src_pub[0*CNT_W +: CNT_W]),
        .confirmed_count(src_conf[0*CNT_W +: CNT_W]),
        .confirmed_hi(src_conf_hi[0*SEQ_W +: SEQ_W]),
        .last_seq(), .out_count(src_outq0), .held_count(), .busy(src_busy_w[0]));

    fault_source #(.SRC_ID(1), .SEQ_W(SEQ_W), .GEN_W(GEN_W), .CNT_W(CNT_W),
                   .SER_W(SER_W), .SYNC_STAGES(SYNC_STAGES)) u_src1 (
        .clk(src1_clk), .rst_n(src1_rst_n), .fault_in(src1_fault),
        .pub_valid(src_pub_valid[1]),
        .pub_data(src_pub_data[1*(GEN_W+2*SEQ_W+CNT_W+SER_W) +: (GEN_W+2*SEQ_W+CNT_W+SER_W)]),
        .pub_ack(src_ack_sync[1]),
        .rel_tgl(rel_tgl[1*(1<<GEN_W) +: (1<<GEN_W)]),
        .evt_count(src_evt[1*CNT_W +: CNT_W]),
        .pub_count(src_pub[1*CNT_W +: CNT_W]),
        .confirmed_count(src_conf[1*CNT_W +: CNT_W]),
        .confirmed_hi(src_conf_hi[1*SEQ_W +: SEQ_W]),
        .last_seq(), .out_count(src_outq1), .held_count(), .busy(src_busy_w[1]));

    fault_source #(.SRC_ID(2), .SEQ_W(SEQ_W), .GEN_W(GEN_W), .CNT_W(CNT_W),
                   .SER_W(SER_W), .SYNC_STAGES(SYNC_STAGES)) u_src2 (
        .clk(src2_clk), .rst_n(src2_rst_n), .fault_in(src2_fault),
        .pub_valid(src_pub_valid[2]),
        .pub_data(src_pub_data[2*(GEN_W+2*SEQ_W+CNT_W+SER_W) +: (GEN_W+2*SEQ_W+CNT_W+SER_W)]),
        .pub_ack(src_ack_sync[2]),
        .rel_tgl(rel_tgl[2*(1<<GEN_W) +: (1<<GEN_W)]),
        .evt_count(src_evt[2*CNT_W +: CNT_W]),
        .pub_count(src_pub[2*CNT_W +: CNT_W]),
        .confirmed_count(src_conf[2*CNT_W +: CNT_W]),
        .confirmed_hi(src_conf_hi[2*SEQ_W +: SEQ_W]),
        .last_seq(), .out_count(src_outq2), .held_count(), .busy(src_busy_w[2]));

    // ========================================================================
    // Manager
    // ========================================================================
    fault_mgr #(.SEQ_W(SEQ_W), .GEN_W(GEN_W), .CNT_W(CNT_W), .SER_W(SER_W),
                .NSRC(NSRC), .PEND_DEPTH(PEND_DEPTH)) u_mgr (
        .clk(mgr_clk), .rst_n(mgr_rst_n),
        .src_valid(mgr_valid), .src_gen(mgr_gen), .src_lo(mgr_lo),
        .src_hi(mgr_hi), .src_cnt(mgr_cnt), .src_ser(mgr_ser),
        .src_ack(src_pub_ack),
        .rel_tgl(rel_tgl),
        .clear_pulse(clear_pulse),
        .pub_valid(sum_valid), .pub_src(sum_src), .pub_gen(sum_gen),
        .pub_lo(sum_lo), .pub_hi(sum_hi), .pub_cnt(sum_cnt), .pub_ser(sum_ser),
        .pub_ready(sum_fifo_ok & ~pub_hold),
        .cnf_valid(cnf_valid), .cnf_src(cnf_src), .cnf_gen(cnf_gen),
        .cnf_ser(cnf_ser), .cnf_pop(cnf_pop), .cnf_hold(cnf_hold),
        .fault_total(fault_total), .panel_total(panel_total),
        .clear_base(clear_base),
        .pending_count(pending_count), .pending_mask(pending_mask),
        .pend_pub(),
        .stall_mask(stall_mask), .stall_lo(stall_lo), .stall_hi(stall_hi),
        .overload(overload),
        .held_total(held_total), .fault_total_all(fault_total_all),
        .pend_src_flat(), .pend_gen_flat(), .pend_lo_flat(),
        .pend_hi_flat(), .pend_cnt_flat(), .pend_ser_flat());

    // ========================================================================
    // Summary FIFO: manager clock -> ack clock
    // ========================================================================
    wire [(2+GEN_W+2*SEQ_W+CNT_W+SER_W)-1:0] sum_fifo_wdata =
        {sum_src, sum_gen, sum_lo, sum_hi, sum_cnt, sum_ser};
    wire [(2+GEN_W+2*SEQ_W+CNT_W+SER_W)-1:0] sum_fifo_rdata;

    fault_async_fifo #(.WIDTH(2+GEN_W+2*SEQ_W+CNT_W+SER_W), .AW(FIFO_AW))
    u_sum_fifo (
        .wr_clk(mgr_clk), .wr_rst_n(mgr_rst_n),
        .wr_en(sum_valid), .wr_data(sum_fifo_wdata), .wr_full(sum_wr_full),
        .rd_clk(ack_clk), .rd_rst_n(ack_rst_n),
        .rd_en(sum_fifo_rd), .rd_data(sum_fifo_rdata), .rd_empty(sum_fifo_empty));

    assign sum_fifo_ok = ~sum_wr_full;

    fault_ack_domain #(.SEQ_W(SEQ_W), .GEN_W(GEN_W), .CNT_W(CNT_W), .SER_W(SER_W),
                       .LAT(ACK_LAT)) u_ack (
        .clk(ack_clk), .rst_n(ack_rst_n),
        .in_valid(~sum_fifo_empty), .in_ready(sum_fifo_rd),
        .in_src(sum_fifo_rdata[2*SEQ_W+CNT_W+SER_W+GEN_W +: 2]),
        .in_gen(sum_fifo_rdata[2*SEQ_W+CNT_W+SER_W +: GEN_W]),
        .in_lo(sum_fifo_rdata[SEQ_W+CNT_W+SER_W +: SEQ_W]),
        .in_hi(sum_fifo_rdata[CNT_W+SER_W +: SEQ_W]),
        .in_cnt(sum_fifo_rdata[SER_W +: CNT_W]),
        .in_ser(sum_fifo_rdata[0 +: SER_W]),
        .out_valid(ack_cnf_valid), .out_src(ack_cnf_src), .out_gen(ack_cnf_gen),
        .out_ser(ack_cnf_ser), .out_ready(~cnf_fifo_wr_full),
        .received_count(ack_rx_count), .confirmed_count(ack_cnf_count));

    // ========================================================================
    // Confirmation FIFO: ack clock -> manager clock
    // ========================================================================
    wire                  ack_cnf_valid;
    wire [1:0]            ack_cnf_src;
    wire [GEN_W-1:0]      ack_cnf_gen;
    wire [SER_W-1:0]      ack_cnf_ser;

    wire [(2+GEN_W+SER_W)-1:0] cnf_fifo_wdata = {ack_cnf_src, ack_cnf_gen, ack_cnf_ser};
    wire [(2+GEN_W+SER_W)-1:0] cnf_fifo_rdata;
    wire                       cnf_fifo_wr_full;
    wire                       cnf_fifo_empty;

    // injected (duplicate/stale) confirmations share the same FIFO write port
    wire [(2+GEN_W+SER_W)-1:0] cnf_fifo_wdata_i =
        cnf_inj_valid ? {cnf_inj_src, cnf_inj_gen, cnf_inj_ser} : cnf_fifo_wdata;

    fault_async_fifo #(.WIDTH(2+GEN_W+SER_W), .AW(FIFO_AW))
    u_cnf_fifo (
        .wr_clk(ack_clk), .wr_rst_n(ack_rst_n),
        .wr_en((ack_cnf_valid | cnf_inj_valid) && ~cnf_fifo_wr_full),
        .wr_data(cnf_fifo_wdata_i),
        .wr_full(cnf_fifo_wr_full),
        .rd_clk(mgr_clk), .rd_rst_n(mgr_rst_n),
        .rd_en(cnf_pop), .rd_data(cnf_fifo_rdata), .rd_empty(cnf_fifo_empty));

    assign cnf_valid = ~cnf_fifo_empty;
    assign cnf_src   = cnf_fifo_rdata[SER_W+GEN_W +: 2];
    assign cnf_gen   = cnf_fifo_rdata[SER_W +: GEN_W];
    assign cnf_ser   = cnf_fifo_rdata[0 +: SER_W];

    // ========================================================================
    // Status aggregation
    // ========================================================================
    assign source_evt_count  = src_evt;
    assign source_conf_count = src_conf;
    assign source_conf_hi    = src_conf_hi;
    assign src_pub_valid_o   = src_pub_valid;
    assign src_ack_o         = src_pub_ack;
    assign src_busy_o        = src_busy_w;
    assign src_out_cnt_o     = {src_outq2, src_outq1, src_outq0};

endmodule
`default_nettype wire
