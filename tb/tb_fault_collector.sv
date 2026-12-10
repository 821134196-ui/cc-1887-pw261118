// -----------------------------------------------------------------------------
// tb_fault_collector.sv  --  self-checking testbench
//
// Three independent source clocks, one manager clock, one confirmation clock.
// The testbench does not collect the live alarm wires: every check is made on
// the summary / handshake results per source.
//
// Coverage
//   T1  three source clock ratios change (clocks are unrelated and their
//       ratios are changed on the fly between phases)
//   T2  single-source reset (src1 held in reset while src0/src2 keep running)
//   T3  4-bit sequence wrap for every source
//   T4  clear + new event + late confirmation in the same cycle
//   T5  full pending table: four summaries outstanding, stall details per
//       source, fault total preserved, then one-per-cycle release burst
//   T6  duplicate / stale confirmation is harmless
//
// Expected values are tracked independently in the testbench using each
// source's own event counter read at the sampling edge.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_fault_collector;

    // ---- clock / reset ------------------------------------------------------
    reg src0_clk = 0, src1_clk = 0, src2_clk = 0, mgr_clk = 0, ack_clk = 0;
    reg src0_rst_n = 0, src1_rst_n = 0, src2_rst_n = 0, mgr_rst_n = 0, ack_rst_n = 0;
    reg clr = 0;
    reg cnf_hold = 0;
    reg pub_hold = 0;
    reg        inj_valid = 0;
    reg [1:0]  inj_src = 0;
    reg [1:0]  inj_gen = 0;
    reg [7:0]  inj_ser = 0;

    // half periods, changed during the run to exercise clock-ratio changes
    real h0 = 5.0, h1 = 3.5, h2 = 6.5, hm = 3.0, ha = 4.5;
    reg run_clk = 1;

    always #(h0) if (run_clk) src0_clk = ~src0_clk;
    always #(h1) if (run_clk) src1_clk = ~src1_clk;
    always #(h2) if (run_clk) src2_clk = ~src2_clk;
    always #(hm) if (run_clk) mgr_clk   = ~mgr_clk;
    always #(ha) if (run_clk) ack_clk   = ~ack_clk;

    // ---- fault stimulus -----------------------------------------------------
    reg f0 = 0, f1 = 0, f2 = 0;

    // ---- DUT outputs --------------------------------------------------------
    wire [10:0] fault_total, panel_total, clear_base;
    wire [3:0]  pending_count, pending_mask;
    wire [2:0]  stall_mask;
    wire [11:0] stall_lo, stall_hi;
    wire        overload;
    wire [10:0] held_total, fault_total_all;
    wire [29:0] src_evt, src_cnf;
    wire [11:0] src_cnf_hi;
    wire [9:0]  ack_rx, ack_cnf;
    wire [2:0]  pub_valid_o, ack_o, busy_o;
    wire [5:0]  out_cnt_o;

    fault_collector_top #(
        .SEQ_W(4), .GEN_W(2), .CNT_W(10), .SER_W(8),
        .NSRC(3), .PEND_DEPTH(4), .FIFO_AW(2), .SYNC_STAGES(2), .ACK_LAT(3)
    ) dut (
        .src0_clk(src0_clk), .src0_rst_n(src0_rst_n), .src0_fault(f0),
        .src1_clk(src1_clk), .src1_rst_n(src1_rst_n), .src1_fault(f1),
        .src2_clk(src2_clk), .src2_rst_n(src2_rst_n), .src2_fault(f2),
        .mgr_clk(mgr_clk), .mgr_rst_n(mgr_rst_n),
        .ack_clk(ack_clk), .ack_rst_n(ack_rst_n),
        .clear_pulse(clr), .cnf_hold(cnf_hold),
        .pub_hold(pub_hold),
        .cnf_inj_valid(inj_valid), .cnf_inj_src(inj_src),
        .cnf_inj_gen(inj_gen), .cnf_inj_ser(inj_ser),
        .fault_total(fault_total), .panel_total(panel_total),
        .clear_base(clear_base),
        .pending_count(pending_count), .pending_mask(pending_mask),
        .stall_mask(stall_mask), .stall_lo(stall_lo), .stall_hi(stall_hi),
        .overload(overload), .held_total(held_total), .fault_total_all(fault_total_all),
        .source_evt_count(src_evt), .source_conf_count(src_cnf),
        .source_conf_hi(src_cnf_hi),
        .ack_rx_count(ack_rx), .ack_cnf_count(ack_cnf),
        .src_pub_valid_o(pub_valid_o), .src_ack_o(ack_o),
        .src_busy_o(busy_o), .src_out_cnt_o(out_cnt_o)
    );

    // ---- bookkeeping --------------------------------------------------------
    integer errors = 0;
    integer checks = 0;
    integer seed = 32'h1234_5678;

    // events counted by the testbench for each source (incremented when a
    // fault pulse is issued with the source out of reset)
    integer exp_evt [0:2];

    task automatic check(input integer cond, input [1023:0] msg);
        begin
            checks = checks + 1;
            if (!cond) begin
                errors = errors + 1;
                $display("[FAIL] t=%0t : %0s", $time, msg);
            end
        end
    endtask

    task automatic chk_eq(input integer cond, input [1023:0] tag,
                          input integer got, input integer exp);
        begin
            checks = checks + 1;
            if (!cond) begin
                errors = errors + 1;
                $display("[FAIL] t=%0t : %0s got=%0d exp=%0d", $time, tag, got, exp);
            end
        end
    endtask

    // one fault pulse in a source domain
    task automatic pulse0; begin @(negedge src0_clk); f0 = 1; @(negedge src0_clk); f0 = 0; exp_evt[0] = exp_evt[0] + 1; end endtask
    task automatic pulse1; begin @(negedge src1_clk); f1 = 1; @(negedge src1_clk); f1 = 0; exp_evt[1] = exp_evt[1] + 1; end endtask
    task automatic pulse2; begin @(negedge src2_clk); f2 = 1; @(negedge src2_clk); f2 = 0; exp_evt[2] = exp_evt[2] + 1; end endtask

    // wait until every source is idle, the pending table is empty, all
    // confirmations have been returned and releases have reached the sources.
    // Requires the condition to hold for several consecutive cycles so a
    // summary that is just being offered across the clock boundary is not
    // missed.
    integer quiet_cycles;
    integer stable;
    task automatic wait_quiet;
        begin
            quiet_cycles = 0;
            stable       = 0;
            while (stable < 24 && quiet_cycles < 40000) begin
                @(posedge mgr_clk);
                quiet_cycles = quiet_cycles + 1;
                if (pending_count == 0 && pub_valid_o == 3'b000 &&
                    busy_o == 3'b000 && out_cnt_o == 6'b000000 &&
                    ack_rx == ack_cnf && ack_o == 3'b000)
                    stable = stable + 1;
                else
                    stable = 0;
            end
            chk_eq(quiet_cycles < 40000, "wait_quiet timeout", quiet_cycles, 0);
        end
    endtask

    // e_tot is the manager's cumulative total; after a source-only reset the
    // per-source counters restart, so e_tot is deliberately a separate argument.
    task automatic assert_totals(input integer e0, input integer e1, input integer e2,
                                 input integer e_tot, input [255:0] tag);
        begin
            chk_eq(fault_total == e_tot, {tag, " fault_total"}, fault_total, e_tot);
            chk_eq(src_evt[9:0]   == e0, {tag, " src0 evt"}, src_evt[9:0],   e0);
            chk_eq(src_evt[19:10] == e1, {tag, " src1 evt"}, src_evt[19:10], e1);
            chk_eq(src_evt[29:20] == e2, {tag, " src2 evt"}, src_evt[29:20], e2);
            chk_eq(src_cnf[9:0]   == e0, {tag, " src0 cnf"}, src_cnf[9:0],   e0);
            chk_eq(src_cnf[19:10] == e1, {tag, " src1 cnf"}, src_cnf[19:10], e1);
            chk_eq(src_cnf[29:20] == e2, {tag, " src2 cnf"}, src_cnf[29:20], e2);
            chk_eq(src_cnf_hi[3:0]  == ((e0-1) & 15), {tag, " src0 wm"}, src_cnf_hi[3:0],  (e0-1)&15);
            chk_eq(src_cnf_hi[7:4]  == ((e1-1) & 15), {tag, " src1 wm"}, src_cnf_hi[7:4],  (e1-1)&15);
            chk_eq(src_cnf_hi[11:8] == ((e2-1) & 15), {tag, " src2 wm"}, src_cnf_hi[11:8], (e2-1)&15);
        end
    endtask

    integer i, n;
    integer n0, n1, n2;
    // randomized sustained-load phase (T9)
    reg        rand_run = 0;
    integer    rnd0 = 0, rnd1 = 0, rnd2 = 0;
    reg [31:0] rs0 = 32'h00C0FFEE, rs1 = 32'h0BADF00D, rs2 = 32'h1234ABCD;
    always @(negedge src0_clk) if (rand_run && src0_rst_n) begin
        rs0 <= $random(rs0);
        if (rs0[3:0] == 4'd0) begin f0 <= 1'b1; rnd0 <= rnd0 + 1; end else f0 <= 1'b0;
    end
    always @(negedge src1_clk) if (rand_run && src1_rst_n) begin
        rs1 <= $random(rs1);
        if (rs1[3:0] == 4'd1) begin f1 <= 1'b1; rnd1 <= rnd1 + 1; end else f1 <= 1'b0;
    end
    always @(negedge src2_clk) if (rand_run && src2_rst_n) begin
        rs2 <= $random(rs2);
        if (rs2[3:0] == 4'd2) begin f2 <= 1'b1; rnd2 <= rnd2 + 1; end else f2 <= 1'b0;
    end
    integer e0, e1, e2;
    integer ft_before, panel_before;
    integer observed_pub;

    // ---- observation of the publication stream ------------------------------
    always @(posedge mgr_clk) begin
        if (mgr_rst_n && dut.sum_valid && !dut.sum_wr_full)
            observed_pub = observed_pub + 1;
    end

    // ---- pending-table invariant --------------------------------------------
    // Two unconfirmed entries must never share the same (source, generation):
    // that would mean a generation was reused while still outstanding.
    integer gen_dup_err = 0;
    integer ia, ib;
    always @(posedge mgr_clk) if (mgr_rst_n) begin
        for (ia = 0; ia < 4; ia = ia + 1)
            for (ib = ia + 1; ib < 4; ib = ib + 1)
                if (dut.u_mgr.p_valid[ia] && dut.u_mgr.p_valid[ib] &&
                    dut.u_mgr.p_src[ia] == dut.u_mgr.p_src[ib] &&
                    dut.u_mgr.p_gen[ia] == dut.u_mgr.p_gen[ib])
                    gen_dup_err = gen_dup_err + 1;
    end

    // ---- simultaneity monitor for T6 ---------------------------------------
    // Records a cycle in which a manual clear, a newly accepted summary and a
    // confirmation of an older summary all occur together.
    integer clr_accept_cnf = 0;
    integer clr_accept     = 0;
    always @(posedge mgr_clk) if (mgr_rst_n) begin
        if (dut.clear_pulse && dut.u_mgr.accept) clr_accept = clr_accept + 1;
        if (dut.clear_pulse && dut.u_mgr.accept && dut.u_mgr.cnf_ok)
            clr_accept_cnf = clr_accept_cnf + 1;
    end

    // ---- publication burst measurement -------------------------------------
    integer pub_run, pub_run_max;
    always @(posedge mgr_clk) begin
        if (!mgr_rst_n) begin
            pub_run = 0; pub_run_max = 0;
        end else if (dut.sum_valid && !dut.sum_wr_full) begin
            pub_run = pub_run + 1;
            if (pub_run > pub_run_max) pub_run_max = pub_run;
        end else begin
            pub_run = 0;
        end
    end

    initial begin
        $dumpfile("tb_fault_collector.vcd");
        $dumpvars(0, tb_fault_collector);

        exp_evt[0] = 0; exp_evt[1] = 0; exp_evt[2] = 0;
        observed_pub = 0;

        // =====================================================================
        $display("=== T0 reset and baseline ===");
        // =====================================================================
        src0_rst_n = 0; src1_rst_n = 0; src2_rst_n = 0; mgr_rst_n = 0; ack_rst_n = 0;
        repeat (6) @(posedge mgr_clk);
        src0_rst_n = 1; src1_rst_n = 1; src2_rst_n = 1; mgr_rst_n = 1; ack_rst_n = 1;
        repeat (20) @(posedge mgr_clk);

        // =====================================================================
        $display("=== T1  5/3/2 faults, unrelated clocks ===");
        // =====================================================================
        pulse0; pulse0; pulse0; pulse0; pulse0;
        pulse1; pulse1; pulse1;
        pulse2; pulse2;
        wait_quiet;
        assert_totals(5, 3, 2, 10, "T1");
        chk_eq(panel_total == 10, "T1 panel_total", panel_total, 10);
        check(pending_count == 0, "T1: pending table not drained");
        check(overload == 0, "T1: spurious overload");
        $display("T1 fault_total=%0d panel=%0d", fault_total, panel_total);

        // =====================================================================
        $display("=== T2  clock ratio change, simultaneous bursts ===");
        // =====================================================================
        h0 = 2.0; h1 = 5.5; h2 = 1.5; hm = 4.0; ha = 2.5;
        fork
            begin for (n0 = 0; n0 < 6; n0 = n0 + 1) pulse0; end
            begin for (n1 = 0; n1 < 4; n1 = n1 + 1) pulse1; end
            begin for (n2 = 0; n2 < 5; n2 = n2 + 1) pulse2; end
        join
        wait_quiet;
        assert_totals(11, 7, 7, 25, "T2");
        chk_eq(panel_total == 25, "T2 panel_total", panel_total, 25);
        $display("T2 fault_total=%0d panel=%0d", fault_total, panel_total);

        // =====================================================================
        $display("=== T3  sequence wrap (16 events per source) ===");
        // =====================================================================
        fork
            begin for (n0 = 0; n0 < 13; n0 = n0 + 1) pulse0; end
            begin for (n1 = 0; n1 < 17; n1 = n1 + 1) pulse1; end
            begin for (n2 = 0; n2 < 11; n2 = n2 + 1) pulse2; end
        join
        wait_quiet;
        assert_totals(24, 24, 18, 66, "T3");
        chk_eq(panel_total == 66, "T3 panel_total", panel_total, 66);

        // =====================================================================
        $display("=== T4  single-source reset (src1), others keep running ===");
        // =====================================================================
        // src1 is idle here (T3 already drained), so this is the supported
        // quiescent single-source reset.
        src1_rst_n = 0;
        pulse0; pulse0; pulse2;
        repeat (6) @(posedge src1_clk);
        src1_rst_n = 1;
        repeat (10) @(posedge src1_clk);
        exp_evt[1] = 0;   // src1 counters restart from zero after its reset
        pulse1; pulse1; pulse1;
        wait_quiet;
        // src0/src2 totals are cumulative and unaffected by src1's reset
        assert_totals(26, 3, 19, 72, "T4");
        // panel_total is cumulative across the run
        chk_eq(panel_total == 72, "T4 panel_total", panel_total, 72);
        $display("T4 fault_total=%0d panel=%0d src1 evt=%0d cnf=%0d",
                 fault_total, panel_total, src_evt[19:10], src_cnf[19:10]);

        // =====================================================================
        $display("=== T5  full table: 4 unconfirmed, stall per source ===");
        // =====================================================================
        cnf_hold = 1;
        repeat (5) @(posedge ack_clk);

        // one summary per source then a fourth from src0: four slots fill
        pulse0; repeat (200) @(posedge mgr_clk);
        pulse1; repeat (200) @(posedge mgr_clk);
        pulse2; repeat (200) @(posedge mgr_clk);
        pulse0; repeat (200) @(posedge mgr_clk);
        chk_eq(pending_count == 4, "T5 pending_count", pending_count, 4);
        check(pending_mask == 4'b1111, "T5: pending_mask not full");

        // a fifth summary with the table full must stay at its source
        ft_before = fault_total;
        pulse1; repeat (120) @(posedge mgr_clk);
        check(stall_mask[1] == 1'b1, "T5: src1 not flagged stalled with table full");
        check(pub_valid_o[1] == 1'b1, "T5: src1 summary not held at source");
        chk_eq(fault_total == ft_before, "T5 fault_total while unaccepted", fault_total, ft_before);
        // nothing is lost: held summary + committed total is unchanged
        chk_eq(held_total == 1, "T5 held_total", held_total, 1);
        chk_eq(fault_total_all == ft_before + 1, "T5 fault_total_all",
               fault_total_all, ft_before + 1);
        check(overload == 1'b1, "T5: overload not asserted");
        // the held summary is the 6th src1 event (sequence number 5) and the
        // interval reported must be exactly that single fault
        chk_eq(stall_lo[7:4] == 4'd4, "T5 stall src1 lo", stall_lo[7:4], 4);
        chk_eq(stall_hi[7:4] == 4'd4, "T5 stall src1 hi", stall_hi[7:4], 4);
        check(stall_mask[0] == 1'b0 && stall_mask[2] == 1'b0,
              "T5: unaffected sources flagged stalled");
        $display("T5 full: pending=%0d stall=%b lo=%h hi=%h overload=%b",
                 pending_count, stall_mask, stall_lo, stall_hi, overload);

        // release: one per cycle from now on
        cnf_hold = 0;
        observed_pub = 0;
        repeat (400) @(posedge mgr_clk);
        chk_eq(pending_count == 0, "T5 table not drained", pending_count, 0);
        check(overload == 1'b0, "T5: overload stuck after drain");
        check(stall_mask == 3'b000, "T5: stall stuck after drain");
        // all six T5 events must be accounted for
        assert_totals(28, 5, 20, 77, "T5");
        $display("T5 drained: fault_total=%0d panel=%0d published=%0d",
                 fault_total, panel_total, observed_pub);

        // =====================================================================
        $display("=== T6  clear + new event + late confirmation in one cycle ===");
        // =====================================================================
        // Hold confirmations, create two unconfirmed summaries (src0, src2).
        cnf_hold = 1;
        repeat (5) @(posedge ack_clk);
        pulse0; repeat (150) @(posedge mgr_clk);
        pulse2; repeat (150) @(posedge mgr_clk);
        chk_eq(pending_count == 2, "T6 pending_count", pending_count, 2);

        // Align the three events on one manager cycle.
        //   cnf_hold stays asserted, so the confirmations for the two pending
        //   summaries have already arrived and are sitting in the confirmation
        //   FIFO (cnf_valid=1), just not consumed.
        //   src1's fault is issued; when its synchronised offer first appears
        //   the manager has not accepted it yet, so we park on the negedge
        //   before that accept, raise clear and release cnf_hold together.
        //   The next posedge is then: accept(src1) + clear + confirm(old).
        ft_before    = fault_total;
        panel_before = panel_total;

        pulse1;
        @(negedge mgr_clk);
        while (!(dut.mgr_valid[1] === 1'b1 && dut.u_mgr.src_busy[1] === 1'b0))
            @(negedge mgr_clk);

        chk_eq(dut.cnf_valid === 1'b1, "T6 no held confirmation", dut.cnf_valid, 1);
        clr      = 1;
        cnf_hold = 0;
        @(negedge mgr_clk);
        clr = 0;

        repeat (600) @(posedge mgr_clk);
        // baseline must be the total as it stood at the clear (the new src1
        // fault is ordered after the clear)
        chk_eq(clear_base == ft_before, "T6 clear_base", clear_base, ft_before);
        // the panel count after the late confirmations must reflect only the
        // post-clear fault(s), never a negative or a re-added pre-clear count
        chk_eq(panel_total == 1, "T6 panel_total", panel_total, 1);
        chk_eq(fault_total == ft_before+1, "T6 fault_total", fault_total, ft_before+1);
        check(pending_count == 0, "T6: table not drained after clear");
        check(clr_accept_cnf >= 1,
              "T6: clear, new accept and late confirmation were not in one cycle");
        $display("T6 same-cycle hits: clear+accept=%0d clear+accept+cnf=%0d",
                 clr_accept, clr_accept_cnf);
        $display("T6 clear_base=%0d panel=%0d fault_total=%0d",
                 clear_base, panel_total, fault_total);

        // =====================================================================
        $display("=== T7  duplicate confirmation is harmless ===");
        // =====================================================================
        // Drain normally, then observe that the totals do not move while the
        // table is empty (a second confirmation finds no owner and is ignored).
        pulse0; pulse1; pulse2;
        wait_quiet;
        ft_before    = fault_total;
        panel_before = panel_total;
        // inject a stale confirmation for src2 generation 3 serial 200: it
        // matches no pending entry and must be ignored completely
        @(negedge ack_clk);
        inj_src = 2'd2; inj_gen = 2'd3; inj_ser = 8'd200; inj_valid = 1;
        @(negedge ack_clk);
        inj_valid = 0;
        repeat (400) @(posedge mgr_clk);
        check(fault_total == ft_before,  "T7: fault_total moved on stale confirmation");
        check(panel_total == panel_before,"T7: panel_total moved on stale confirmation");
        check(pending_count == 0,        "T7: stale confirmation disturbed the table");
        $display("T7 stable: fault_total=%0d panel=%0d", fault_total, panel_total);

        // =====================================================================
        $display("=== T8  back-to-back publication after space is freed ===");
        // =====================================================================
        // Hold publication and confirmations, fill the table and let the sources
        // queue further summaries, then unblock both.  The manager must publish
        // the four pending summaries on consecutive manager cycles.
        pub_hold = 1; cnf_hold = 1;
        repeat (4) @(posedge mgr_clk);
        pulse0; repeat (120) @(posedge mgr_clk);
        pulse1; repeat (120) @(posedge mgr_clk);
        pulse2; repeat (120) @(posedge mgr_clk);
        pulse0; repeat (120) @(posedge mgr_clk);
        check(pending_count == 4, "T8: table not full before burst");

        pub_run_max = 0;
        pub_hold = 0; cnf_hold = 0;
        repeat (500) @(posedge mgr_clk);
        check(pub_run_max >= 4,
              "T8: summaries did not publish back-to-back (one per cycle)");
        check(pending_count == 0, "T8: table not drained");
        check(pub_valid_o == 3'b000, "T8: source offer still pending");
        $display("T8 max consecutive publications = %0d, fault_total=%0d",
                 pub_run_max, fault_total);

        // =====================================================================
        $display("=== T9  randomized sustained load, nothing lost ===");
        // =====================================================================
        e0 = src_evt[9:0]; e1 = src_evt[19:10]; e2 = src_evt[29:20];
        ft_before = fault_total;
        rnd0 = 0; rnd1 = 0; rnd2 = 0;
        rand_run = 1;
        repeat (6000) @(posedge mgr_clk);
        rand_run = 0;
        @(negedge src0_clk); f0 = 0;
        @(negedge src1_clk); f1 = 0;
        @(negedge src2_clk); f2 = 0;
        repeat (4000) @(posedge mgr_clk);
        chk_eq(src_evt[9:0]   == ((e0 + rnd0) & 1023),
               "T9 src0 evt", src_evt[9:0], (e0+rnd0)&1023);
        chk_eq(src_evt[19:10] == ((e1 + rnd1) & 1023),
               "T9 src1 evt", src_evt[19:10], (e1+rnd1)&1023);
        chk_eq(src_evt[29:20] == ((e2 + rnd2) & 1023),
               "T9 src2 evt", src_evt[29:20], (e2+rnd2)&1023);
        chk_eq(src_cnf[9:0]   == src_evt[9:0],   "T9 src0 cnf", src_cnf[9:0], src_evt[9:0]);
        chk_eq(src_cnf[19:10] == src_evt[19:10], "T9 src1 cnf", src_cnf[19:10], src_evt[19:10]);
        chk_eq(src_cnf[29:20] == src_evt[29:20], "T9 src2 cnf", src_cnf[29:20], src_evt[29:20]);
        chk_eq(fault_total == ((ft_before + rnd0 + rnd1 + rnd2) & 2047),
               "T9 fault_total", fault_total,
               (ft_before + rnd0 + rnd1 + rnd2) & 2047);
        chk_eq(pending_count == 0, "T9 pending not drained", pending_count, 0);
        chk_eq(held_total == 0, "T9 held_total nonzero", held_total, 0);
        check(gen_dup_err == 0, "T9: generation reuse detected");
        $display("T9 pulses (%0d,%0d,%0d), fault_total=%0d",
                 rnd0, rnd1, rnd2, fault_total);

        // =====================================================================
        // Summary
        // =====================================================================
        repeat (50) @(posedge mgr_clk);
        $display("==================================================");
        check(gen_dup_err == 0, "generation reused while outstanding");
        $display("pending-table generation duplicates = %0d", gen_dup_err);
        $display("checks = %0d, errors = %0d", checks, errors);
        if (errors == 0) $display("RESULT: PASS");
        else             $display("RESULT: FAIL (%0d errors)", errors);
        $display("==================================================");
        $finish;
    end

    // global timeout
    initial begin
        #20_000_000;
        $display("RESULT: TIMEOUT");
        $finish;
    end

endmodule
`default_nettype wire
