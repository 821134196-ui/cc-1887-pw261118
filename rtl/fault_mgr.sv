// -----------------------------------------------------------------------------
// fault_mgr.sv
//
// Manager-side summary collection (manager clock domain).
//
// Chosen scheme: per-source generation + sequence watermark (scheme B).
// Fault pulses are never crossed; each source freezes a contiguous batch of
// faults into one summary and crosses it with a four-phase level handshake.
// The source owns the generation and the sequence watermark; the manager owns
// the four-entry pending table and issues the final per-generation releases.
//
// Each source input (valid and data) is already synchronised by the top level:
// valid through a 2-flop synchroniser, data sampled directly because it is held
// stable by the source for the whole handshake.
//
// Back-pressure and the four-entry limit
//   src_ack[p] is raised only in the cycle the offered summary is committed to
//   a free slot.  With the table full no ack is raised: the summary stays
//   frozen at the source (pub_valid high, data stable) and later faults keep
//   accumulating in its next batch.  Nothing is dropped and at most four
//   summaries are ever unconfirmed in the manager.
//
//   stall_mask marks every source that is offering but has not been
//   acknowledged.  hold_lo/hold_hi are the offered sequence intervals of those
//   sources, captured in the manager clock domain.  With all four slots busy
//   and another source offering, overload is asserted; fault_total keeps
//   counting every committed fault (it is never reduced by the full table).
//
// Clear boundary
//   clear_pulse advances the baseline: clear_base <= fault_total and
//   panel_total <= 0.  The pending table is untouched, so an unconfirmed
//   summary is never deleted and its later confirmation only frees its own
//   slot and toggles its own release.  panel_total is incremented on accept and
//   zeroed only by clear, so a late or duplicate confirmation can never erase
//   faults above the baseline.  An accept in the same cycle as a clear is
//   ordered after the clear (the baseline snapshots the total before the
//   accept), so simultaneous clear + new fault is counted by the new baseline.
//
// Publication
//   One record per cycle, oldest committed first, when the summary FIFO has
//   room.  A slot released in cycle N can be re-filled in N+1 and published in
//   N+1, so valid summaries publish back-to-back once space is freed.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module fault_mgr #(
    parameter integer SEQ_W      = 4,
    parameter integer GEN_W      = 2,
    parameter integer CNT_W      = 10,
    parameter integer SER_W      = 8,
    parameter integer NSRC       = 3,
    parameter integer PEND_DEPTH = 4
) (
    input  wire                       clk,
    input  wire                       rst_n,

    // ---- per-source offer handshake (valid already synchronised) -----------
    input  wire [NSRC-1:0]            src_valid,
    input  wire [NSRC*GEN_W-1:0]      src_gen,
    input  wire [NSRC*SEQ_W-1:0]      src_lo,
    input  wire [NSRC*SEQ_W-1:0]      src_hi,
    input  wire [NSRC*CNT_W-1:0]      src_cnt,
    input  wire [NSRC*SER_W-1:0]      src_ser,
    output reg  [NSRC-1:0]            src_ack,

    // ---- final release (one toggle per generation, per source) --------------
    output reg  [NSRC*(1<<GEN_W)-1:0] rel_tgl,

    // ---- manual clear -------------------------------------------------------
    input  wire                       clear_pulse,

    // ---- summary stream to the confirmation domain --------------------------
    output wire                       pub_valid,
    output wire [1:0]                 pub_src,
    output wire [GEN_W-1:0]           pub_gen,
    output wire [SEQ_W-1:0]           pub_lo,
    output wire [SEQ_W-1:0]           pub_hi,
    output wire [CNT_W-1:0]           pub_cnt,
    output wire [SER_W-1:0]           pub_ser,
    input  wire                       pub_ready,

    // ---- confirmations from the confirmation domain -------------------------
    input  wire                       cnf_valid,
    input  wire [1:0]                 cnf_src,
    input  wire [GEN_W-1:0]           cnf_gen,
    input  wire [SER_W-1:0]           cnf_ser,
    output wire                       cnf_pop,
    input  wire                       cnf_hold,      // test hook, tie low


    // ---- totals / status ----------------------------------------------------
    output reg  [CNT_W:0]             fault_total,
    output reg  [CNT_W:0]             panel_total,
    output reg  [CNT_W:0]             clear_base,
    output wire [3:0]                 pending_count,
    output wire [3:0]                 pending_mask,
    output wire [PEND_DEPTH-1:0]      pend_pub,
    output wire [NSRC-1:0]            stall_mask,
    output wire [NSRC*SEQ_W-1:0]      stall_lo,
    output wire [NSRC*SEQ_W-1:0]      stall_hi,
    output wire                       overload,
    // faults committed plus faults inside summaries held back at the sources
    output wire [CNT_W:0]             held_total,
    output wire [CNT_W:0]             fault_total_all,
    // flat snapshots of the pending table for the testbench / status word
    output wire [PEND_DEPTH*2-1:0]        pend_src_flat,
    output wire [PEND_DEPTH*GEN_W-1:0]    pend_gen_flat,
    output wire [PEND_DEPTH*SEQ_W-1:0]    pend_lo_flat,
    output wire [PEND_DEPTH*SEQ_W-1:0]    pend_hi_flat,
    output wire [PEND_DEPTH*CNT_W-1:0]    pend_cnt_flat,
    output wire [PEND_DEPTH*SER_W-1:0]    pend_ser_flat
);

    localparam integer NS = (1 << GEN_W);

    // ---- pending table ------------------------------------------------------
    reg [PEND_DEPTH-1:0] p_valid;
    reg [PEND_DEPTH-1:0] p_pub;
    reg [1:0]            p_src [0:PEND_DEPTH-1];
    reg [GEN_W-1:0]      p_gen [0:PEND_DEPTH-1];
    reg [SEQ_W-1:0]      p_lo  [0:PEND_DEPTH-1];
    reg [SEQ_W-1:0]      p_hi  [0:PEND_DEPTH-1];
    reg [CNT_W-1:0]      p_cnt [0:PEND_DEPTH-1];
    reg [SER_W-1:0]      p_ser [0:PEND_DEPTH-1];

    // ---- source arbitration -------------------------------------------------
    reg [NSRC-1:0] src_busy;      // ack raised, waiting for the source to drop valid
    reg [1:0]      rr;

    wire [PEND_DEPTH-1:0] free_mask = ~p_valid;
    wire                  any_free  = |free_mask;
    wire [PEND_DEPTH-1:0] free_one  = free_mask & (~free_mask + 1'b1);

    wire [NSRC-1:0] cand = src_valid & ~src_busy;

    // explicit rotating priority, no dynamic modulo
    reg [1:0] pick;
    reg       pick_ok;
    always @* begin
        pick    = 2'd0;
        pick_ok = 1'b0;
        case (rr)
            2'd0: begin
                if      (cand[0]) begin pick = 2'd0; pick_ok = 1'b1; end
                else if (cand[1]) begin pick = 2'd1; pick_ok = 1'b1; end
                else if (cand[2]) begin pick = 2'd2; pick_ok = 1'b1; end
            end
            2'd1: begin
                if      (cand[1]) begin pick = 2'd1; pick_ok = 1'b1; end
                else if (cand[2]) begin pick = 2'd2; pick_ok = 1'b1; end
                else if (cand[0]) begin pick = 2'd0; pick_ok = 1'b1; end
            end
            default: begin
                if      (cand[2]) begin pick = 2'd2; pick_ok = 1'b1; end
                else if (cand[0]) begin pick = 2'd0; pick_ok = 1'b1; end
                else if (cand[1]) begin pick = 2'd1; pick_ok = 1'b1; end
            end
        endcase
    end

    wire accept = any_free && pick_ok;

    wire [GEN_W-1:0] in_gen = src_gen[pick*GEN_W +: GEN_W];
    wire [SEQ_W-1:0] in_lo  = src_lo [pick*SEQ_W +: SEQ_W];
    wire [SEQ_W-1:0] in_hi  = src_hi [pick*SEQ_W +: SEQ_W];
    wire [CNT_W-1:0] in_cnt = src_cnt[pick*CNT_W +: CNT_W];
    wire [SER_W-1:0] in_ser = src_ser[pick*SER_W +: SER_W];

    // ---- held-offer reporting ----------------------------------------------
    // A summary held back at its source keeps pub_valid high and its data
    // frozen, so the offer buses are stable and can be reported directly.
    // stall_mask says which sources are actually being held; the interval
    // fields for the other sources are stale and must be ignored.
    assign stall_mask = cand;
    assign stall_lo   = src_lo;
    assign stall_hi   = src_hi;
    assign overload  = (|cand) && ~any_free;

    // Faults contained in summaries that are being held at their sources are
    // not committed yet, but they must still be visible in the fault total:
    // the table being full must not appear to lose them.
    wire [CNT_W:0] held_cnt =
        (cand[0] ? {{(CNT_W+1-CNT_W){1'b0}}, src_cnt[0*CNT_W +: CNT_W]} : {(CNT_W+1){1'b0}}) +
        (cand[1] ? {{(CNT_W+1-CNT_W){1'b0}}, src_cnt[1*CNT_W +: CNT_W]} : {(CNT_W+1){1'b0}}) +
        (cand[2] ? {{(CNT_W+1-CNT_W){1'b0}}, src_cnt[2*CNT_W +: CNT_W]} : {(CNT_W+1){1'b0}});

    assign held_total      = held_cnt;
    assign fault_total_all = fault_total + held_cnt;

    // ---- confirmation lookup (source + generation + serial) -----------------
    reg [PEND_DEPTH-1:0] cnf_hit;
    integer m;
    always @* begin
        cnf_hit = {PEND_DEPTH{1'b0}};
        for (m = 0; m < PEND_DEPTH; m = m + 1)
            if (p_valid[m] && (p_src[m] == cnf_src) &&
                (p_gen[m] == cnf_gen) && (p_ser[m] == cnf_ser))
                cnf_hit[m] = 1'b1;
    end

    reg [1:0] cnf_idx;
    integer q;
    always @* begin
        cnf_idx = 2'd0;
        for (q = 0; q < PEND_DEPTH; q = q + 1)
            if (cnf_hit[q])
                cnf_idx = q;
    end

    wire cnf_ok = cnf_valid && !cnf_hold && (|cnf_hit);
    assign cnf_pop = cnf_valid && !cnf_hold;  // drain duplicates / stale too

    // ---- publication selection ----------------------------------------------
    reg [1:0] head;
    reg       head_ok;
    integer h;
    always @* begin
        head    = 2'd0;
        head_ok = 1'b0;
        for (h = PEND_DEPTH - 1; h >= 0; h = h - 1)
            if (p_valid[h] && !p_pub[h]) begin
                head    = h;
                head_ok = 1'b1;
            end
    end

    wire pub_go = head_ok && pub_ready;

    assign pub_valid = pub_go;
    assign pub_src   = p_src[head];
    assign pub_gen   = p_gen[head];
    assign pub_lo    = p_lo[head];
    assign pub_hi    = p_hi[head];
    assign pub_cnt   = p_cnt[head];
    assign pub_ser   = p_ser[head];

    // ---- status flattening --------------------------------------------------
    assign pending_mask = p_valid;
    assign pend_pub     = p_pub;

    reg [3:0] pend_cnt_r;
    always @* begin
        pend_cnt_r = 4'd0;
        for (h = 0; h < PEND_DEPTH; h = h + 1)
            pend_cnt_r = pend_cnt_r + {3'd0, p_valid[h]};
    end
    assign pending_count = pend_cnt_r;

    genvar g;
    generate
        for (g = 0; g < PEND_DEPTH; g = g + 1) begin : g_flat
            assign pend_src_flat[g*2 +: 2]         = p_src[g];
            assign pend_gen_flat[g*GEN_W +: GEN_W] = p_gen[g];
            assign pend_lo_flat [g*SEQ_W +: SEQ_W] = p_lo[g];
            assign pend_hi_flat [g*SEQ_W +: SEQ_W] = p_hi[g];
            assign pend_cnt_flat[g*CNT_W +: CNT_W] = p_cnt[g];
            assign pend_ser_flat[g*SER_W +: SER_W] = p_ser[g];
        end
    endgenerate

    // ---- main sequential ----------------------------------------------------
    integer k;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p_valid     <= {PEND_DEPTH{1'b0}};
            p_pub       <= {PEND_DEPTH{1'b0}};
            fault_total <= {(CNT_W+1){1'b0}};
            panel_total <= {(CNT_W+1){1'b0}};
            clear_base  <= {(CNT_W+1){1'b0}};
            src_busy    <= {NSRC{1'b0}};
            src_ack     <= {NSRC{1'b0}};
            rr          <= 2'd0;
            rel_tgl     <= {NSRC*NS{1'b0}};
            for (k = 0; k < PEND_DEPTH; k = k + 1) begin
                p_src[k] <= 2'd0;
                p_gen[k] <= {GEN_W{1'b0}};
                p_lo[k]  <= {SEQ_W{1'b0}};
                p_hi[k]  <= {SEQ_W{1'b0}};
                p_cnt[k] <= {CNT_W{1'b0}};
                p_ser[k] <= {SER_W{1'b0}};
            end
        end else begin
            // -- manual clear: advance the baseline, restart the panel count --
            // The pending table is not modified: an unconfirmed summary is kept.
            if (clear_pulse) begin
                clear_base  <= fault_total;
                panel_total <= {(CNT_W+1){1'b0}};
            end

            // -- accept one offered summary into a free slot ------------------
            if (accept) begin
                for (k = 0; k < PEND_DEPTH; k = k + 1) begin
                    if (free_one[k]) begin
                        p_src[k] <= pick;
                        p_gen[k] <= in_gen;
                        p_lo[k]  <= in_lo;
                        p_hi[k]  <= in_hi;
                        p_cnt[k] <= in_cnt;
                        p_ser[k] <= in_ser;
                    end
                end
                p_valid     <= p_valid | free_one;
                fault_total <= fault_total + {{(CNT_W+1-CNT_W){1'b0}}, in_cnt};
                // clear and accept together: accept is ordered after the clear,
                // so the new fault belongs to the new baseline
                panel_total <= (clear_pulse ? {(CNT_W+1){1'b0}} : panel_total) +
                               {{(CNT_W+1-CNT_W){1'b0}}, in_cnt};
                src_busy[pick] <= 1'b1;
                src_ack[pick]  <= 1'b1;
                rr <= (pick == 2'd2) ? 2'd0 : pick + 2'd1;
            end

            // -- ack phase: the source saw the ack and dropped valid ----------
            if (src_busy[0] && !src_valid[0]) begin src_busy[0] <= 1'b0; src_ack[0] <= 1'b0; end
            if (src_busy[1] && !src_valid[1]) begin src_busy[1] <= 1'b0; src_ack[1] <= 1'b0; end
            if (src_busy[2] && !src_valid[2]) begin src_busy[2] <= 1'b0; src_ack[2] <= 1'b0; end

            // -- publish one record -------------------------------------------
            if (pub_go)
                p_pub[head] <= 1'b1;

            // -- confirmation: free exactly that entry, never touch the totals -
            if (cnf_ok) begin
                p_valid[cnf_idx] <= 1'b0;
                p_pub[cnf_idx]   <= 1'b0;
                rel_tgl[p_src[cnf_idx]*NS + p_gen[cnf_idx]] <=
                    ~rel_tgl[p_src[cnf_idx]*NS + p_gen[cnf_idx]];
            end
        end
    end

endmodule
`default_nettype wire
