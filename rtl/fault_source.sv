// -----------------------------------------------------------------------------
// fault_source.sv
//
// One fault source.  Everything here runs in that source's own clock domain.
//
// Scheme B: per-source generation + sequence watermark.  Individual faults are
// never crossed; a contiguous batch of not-yet-published faults is frozen into
// one summary and offered to the manager:
//
//     { generation, seq_lo, seq_hi, count, serial }
//
//   seq_lo .. seq_hi : inclusive local sequence interval (may wrap)
//   count            : number of faults in the batch (== interval length)
//   serial           : publication counter, distinguishes successive uses of
//                      the same generation value
//
// Four-phase level handshake (all signals asynchronous to this domain):
//
//   source  : pub_valid=1, pub_data stable
//   manager : has room  -> pub_ack=1 (data sampled while valid is high)
//   source  : sees pub_ack after synchroniser -> pub_valid=0
//   manager : sees pub_valid=0 -> pub_ack=0
//   source  : sees pub_ack=0 -> may offer the next summary
//
// If the manager has no room it simply does not raise pub_ack; the frozen
// summary stays at the source (pub_valid high, data stable) and further faults
// accumulate in the next batch.  Nothing is dropped or reordered.
//
// out_v[g] marks a generation as outstanding.  It is set when the summary is
// frozen and cleared only when the manager's release toggle for that
// generation comes back.  A generation is therefore never re-used while a
// summary carrying it is still unacknowledged.  If all four generations are
// outstanding the source stops offering and keeps counting locally.
//
// Single-source reset: supported at a quiescent point (no offer in progress,
// no outstanding generation), which is what the testbench exercises.  After
// reset the release levels are re-armed for a few cycles before the first
// offer, so a stale level cannot be mistaken for a new release.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module fault_source #(
    parameter integer SRC_ID      = 0,
    parameter integer SEQ_W       = 4,
    parameter integer GEN_W       = 2,
    parameter integer CNT_W       = 10,
    parameter integer SER_W       = 8,
    parameter integer SYNC_STAGES = 2
) (
    input  wire                          clk,
    input  wire                          rst_n,

    input  wire                          fault_in,     // one-cycle pulse

    output reg                           pub_valid,
    output wire [GEN_W+2*SEQ_W+CNT_W+SER_W-1:0] pub_data,
    input  wire                          pub_ack,

    input  wire [(1<<GEN_W)-1:0]         rel_tgl,      // per-generation release

    output wire [CNT_W-1:0]              evt_count,
    output wire [CNT_W-1:0]              pub_count,
    output wire [CNT_W-1:0]              confirmed_count,
    output wire [SEQ_W-1:0]              confirmed_hi,
    output wire [SEQ_W-1:0]              last_seq,
    output wire [2:0]                    out_count,
    output wire [CNT_W-1:0]              held_count,
    output wire                          busy
);

    localparam integer NS = (1 << GEN_W);

    // ---- synchronisers into this domain ------------------------------------
    wire         ack_s;
    wire [NS-1:0] rel_s;

    fault_cdc_sync #(.WIDTH(1), .STAGES(SYNC_STAGES)) u_ack_sync (
        .clk(clk), .rst_n(rst_n), .async_in(pub_ack), .sync_out(ack_s));

    fault_cdc_sync #(.WIDTH(NS), .STAGES(SYNC_STAGES)) u_rel_sync (
        .clk(clk), .rst_n(rst_n), .async_in(rel_tgl), .sync_out(rel_s));

    // ---- local accounting ---------------------------------------------------
    reg [SEQ_W-1:0] seq_ctr;
    reg [CNT_W-1:0] evt_cnt;

    reg [SEQ_W-1:0] acc_lo, acc_hi;
    reg [CNT_W-1:0] acc_cnt;

    reg [GEN_W-1:0] pad_gen;
    reg [SEQ_W-1:0] pad_lo, pad_hi;
    reg [CNT_W-1:0] pad_cnt;
    reg [SER_W-1:0] pad_ser;

    reg             wait_low;
    reg [GEN_W-1:0] gen_ctr;
    reg [SER_W-1:0] ser_ctr;
    reg [CNT_W-1:0] pub_cnt;
    reg [CNT_W-1:0] conf_cnt;
    reg [SEQ_W-1:0] conf_hi;

    reg [NS-1:0]    out_v;
    reg [SEQ_W-1:0] out_hi [0:NS-1];
    reg [SER_W-1:0] out_ser[0:NS-1];
    reg [CNT_W-1:0] out_cnt[0:NS-1];
    reg [2:0]       out_q;

    reg [NS-1:0]    rel_seen;
    reg [2:0]       rel_arm;                 // counts 0..3, then armed

    wire rel_armed = (rel_arm == 3'd3);
    wire gen_free  = ~out_v[gen_ctr];

    // offer only when idle, armed, holding faults, and owning a free generation
    wire can_offer = ~pub_valid && ~wait_low && rel_armed &&
                     (acc_cnt != {CNT_W{1'b0}}) && gen_free;

    // Releases this cycle (edges, only after arming).  When more than one
    // generation is released in the same source cycle, the confirmed
    // watermark must follow the *newest* summary, i.e. the one with the
    // greatest serial.  Comparing sequence numbers would be wrong because the
    // sequence field wraps.
    integer r;
    reg [2:0] rel_n;
    reg [SEQ_W-1:0] conf_hi_nxt;
    reg [SER_W-1:0] conf_ser_nxt;
    reg             conf_hi_nxt_valid;
    always @* begin
        rel_n             = 3'd0;
        conf_hi_nxt       = {SEQ_W{1'b0}};
        conf_ser_nxt      = {SER_W{1'b0}};
        conf_hi_nxt_valid = 1'b0;
        for (r = 0; r < NS; r = r + 1) begin
            if (rel_armed && (rel_s[r] ^ rel_seen[r]) && out_v[r]) begin
                rel_n = rel_n + 3'd1;
                if (!conf_hi_nxt_valid || (out_ser[r] - conf_ser_nxt) < (1 << (SER_W-1))) begin
                    conf_hi_nxt       = out_hi[r];
                    conf_ser_nxt      = out_ser[r];
                    conf_hi_nxt_valid = 1'b1;
                end
            end
        end
    end

    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            seq_ctr   <= {SEQ_W{1'b0}};
            evt_cnt   <= {CNT_W{1'b0}};
            acc_lo    <= {SEQ_W{1'b0}};
            acc_hi    <= {SEQ_W{1'b0}};
            acc_cnt   <= {CNT_W{1'b0}};
            pad_gen   <= {GEN_W{1'b0}};
            pad_lo    <= {SEQ_W{1'b0}};
            pad_hi    <= {SEQ_W{1'b0}};
            pad_cnt   <= {CNT_W{1'b0}};
            pad_ser   <= {SER_W{1'b0}};
            pub_valid <= 1'b0;
            wait_low  <= 1'b1;
            gen_ctr   <= {GEN_W{1'b0}};
            ser_ctr   <= {SER_W{1'b0}};
            pub_cnt   <= {CNT_W{1'b0}};
            conf_cnt  <= {CNT_W{1'b0}};
            conf_hi   <= {SEQ_W{1'b0}};
            out_v     <= {NS{1'b0}};
            out_q     <= 3'd0;
            rel_seen  <= {NS{1'b0}};
            rel_arm   <= 3'd0;
            for (i = 0; i < NS; i = i + 1) begin
                out_hi[i]  <= {SEQ_W{1'b0}};
                out_ser[i] <= {SER_W{1'b0}};
                out_cnt[i] <= {CNT_W{1'b0}};
            end
        end else begin
            if (!rel_armed)
                rel_arm <= rel_arm + 3'd1;

            // -- four-phase handshake completion -----------------------------
            if (pub_valid && ack_s) begin
                pub_valid <= 1'b0;
                wait_low  <= 1'b1;
            end
            if (wait_low && !ack_s)
                wait_low <= 1'b0;

            // -- fault intake ------------------------------------------------
            if (fault_in) begin
                seq_ctr <= seq_ctr + {{(SEQ_W-1){1'b0}}, 1'b1};
                evt_cnt <= evt_cnt + {{(CNT_W-1){1'b0}}, 1'b1};
            end

            // -- freeze / offer a summary ------------------------------------
            // A fault in the same cycle starts the *next* batch, so it is not
            // part of the frozen [acc_lo .. acc_hi] interval.
            if (can_offer) begin
                pad_gen   <= gen_ctr;
                pad_lo    <= acc_lo;
                pad_hi    <= acc_hi;
                pad_cnt   <= acc_cnt;
                pad_ser   <= ser_ctr;
                pub_valid <= 1'b1;
                pub_cnt   <= pub_cnt + {{(CNT_W-1){1'b0}}, 1'b1};
                gen_ctr   <= gen_ctr + {{(GEN_W-1){1'b0}}, 1'b1};
                ser_ctr   <= ser_ctr + {{(SER_W-1){1'b0}}, 1'b1};
                out_v[gen_ctr]   <= 1'b1;
                out_hi[gen_ctr]  <= acc_hi;
                out_ser[gen_ctr] <= ser_ctr;
                out_cnt[gen_ctr] <= acc_cnt;
                if (fault_in) begin
                    acc_lo  <= seq_ctr;
                    acc_hi  <= seq_ctr;
                    acc_cnt <= {{(CNT_W-1){1'b0}}, 1'b1};
                end else begin
                    acc_cnt <= {CNT_W{1'b0}};
                end
            end else if (fault_in) begin
                if (acc_cnt == {CNT_W{1'b0}})
                    acc_lo <= seq_ctr;
                acc_hi  <= seq_ctr;
                acc_cnt <= acc_cnt + {{(CNT_W-1){1'b0}}, 1'b1};
            end

            // -- release levels ----------------------------------------------
            // Two generations can be released in the same source cycle when
            // this clock is much slower than the manager clock and the two
            // manager cycles collapse.  conf_hi must then be the highest of
            // the released watermarks, not whichever loop index came last.
            if (!rel_armed) begin
                rel_seen <= rel_s;          // load, do not act
            end else begin
                for (i = 0; i < NS; i = i + 1) begin
                    if (rel_s[i] ^ rel_seen[i]) begin
                        rel_seen[i] <= rel_s[i];
                        if (out_v[i]) begin
                            out_v[i] <= 1'b0;
                            conf_cnt <= conf_cnt + out_cnt[i];
                        end
                    end
                end
                // the watermark reported after this cycle is the one carried by
                // the newest released summary
                if (conf_hi_nxt_valid)
                    conf_hi <= conf_hi_nxt;
            end

            out_q <= out_q + (can_offer ? 3'd1 : 3'd0) - rel_n;
        end
    end

    assign pub_data = {pad_gen, pad_lo, pad_hi, pad_cnt, pad_ser};

    assign evt_count       = evt_cnt;
    assign pub_count       = pub_cnt;
    assign confirmed_count = conf_cnt;
    assign confirmed_hi    = conf_hi;
    assign last_seq        = seq_ctr;
    assign out_count       = out_q;
    assign held_count      = acc_cnt;
    assign busy            = pub_valid | wait_low | ~gen_free;

endmodule
`default_nettype wire
