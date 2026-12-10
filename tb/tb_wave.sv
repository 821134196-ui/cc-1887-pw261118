// -----------------------------------------------------------------------------
// tb_wave.sv  --  waveform scenario generator
//
// A short, deterministic scenario (all clocks integer-related so the trace is
// easy to read) that exercises exactly the three points the design must show:
//
//   1. source attribution is preserved across the clock crossing
//   2. the clear boundary behaves correctly with an unconfirmed summary
//   3. the unconfirmed range is visible while the table is full
//
// It produces tb_wave.vcd; the annotations (tables in docs/WAVEFORMS.md) refer
// to the cycle markers printed below.  This testbench is not self-checking --
// the checks live in tb_fault_collector.sv; this one exists to document the
// timing.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
`default_nettype none

module tb_wave;

    reg s0c = 0, s1c = 0, s2c = 0, mc = 0, ac = 0;
    reg s0r = 1, s1r = 1, s2r = 1, mr = 1, ar = 1;
    reg f0 = 0, f1 = 0, f2 = 0, clr = 0;
    reg cnf_hold = 0, pub_hold = 0;
    reg inj_v = 0; reg [1:0] inj_s = 0, inj_g = 0; reg [7:0] inj_ser = 0;

    wire [10:0] ft, pt, cb, htot, ftall;
    wire [3:0]  pcnt, pmask;
    wire [2:0]  stall;
    wire [11:0] slo, shi;
    wire        ovl;
    wire [29:0] sev, scf;
    wire [11:0] schi;
    wire [9:0]  ack_rx, ack_cnf;
    wire [2:0]  pv_o, ack_o, busy_o;
    wire [5:0]  outq;

    fault_collector_top #(.SEQ_W(4), .GEN_W(2), .CNT_W(10), .SER_W(8),
        .FIFO_AW(2), .SYNC_STAGES(2), .ACK_LAT(3)) dut (
        .src0_clk(s0c), .src0_rst_n(s0r), .src0_fault(f0),
        .src1_clk(s1c), .src1_rst_n(s1r), .src1_fault(f1),
        .src2_clk(s2c), .src2_rst_n(s2r), .src2_fault(f2),
        .mgr_clk(mc), .mgr_rst_n(mr), .ack_clk(ac), .ack_rst_n(ar),
        .clear_pulse(clr), .cnf_hold(cnf_hold), .pub_hold(pub_hold),
        .cnf_inj_valid(inj_v), .cnf_inj_src(inj_s), .cnf_inj_gen(inj_g),
        .cnf_inj_ser(inj_ser),
        .fault_total(ft), .panel_total(pt), .clear_base(cb),
        .pending_count(pcnt), .pending_mask(pmask),
        .stall_mask(stall), .stall_lo(slo), .stall_hi(shi), .overload(ovl),
        .held_total(htot), .fault_total_all(ftall),
        .source_evt_count(sev), .source_conf_count(scf), .source_conf_hi(schi),
        .ack_rx_count(ack_rx), .ack_cnf_count(ack_cnf),
        .src_pub_valid_o(pv_o), .src_ack_o(ack_o),
        .src_busy_o(busy_o), .src_out_cnt_o(outq));

    // clocks: 10 / 14 / 22 ns periods, manager 8 ns, ack 12 ns
    always #5  s0c = ~s0c;
    always #7  s1c = ~s1c;
    always #11 s2c = ~s2c;
    always #4  mc  = ~mc;
    always #6  ac  = ~ac;

    task automatic p0; begin @(negedge s0c); f0 = 1; @(negedge s0c); f0 = 0; end endtask
    task automatic p1; begin @(negedge s1c); f1 = 1; @(negedge s1c); f1 = 0; end endtask
    task automatic p2; begin @(negedge s2c); f2 = 1; @(negedge s2c); f2 = 0; end endtask

    integer i;

    initial begin
        $dumpfile("tb_wave.vcd");
        $dumpvars(0, tb_wave);

        s0r = 0; s1r = 0; s2r = 0; mr = 0; ar = 0;
        repeat (20) @(posedge mc);
        s0r = 1; s1r = 1; s2r = 1; mr = 1; ar = 1;
        repeat (40) @(posedge mc);

        // ------------------------------------------------------------------
        // W1: attribution -- src0 x3, src1 x2, src2 x1, different clocks
        // ------------------------------------------------------------------
        $display("W1 t=%0t  attribution", $time);
        p0; p0; p0;
        p1; p1;
        p2;
        repeat (600) @(posedge mc);
        $display("W1 end: fault_total=%0d evt=(%0d,%0d,%0d) cnf=(%0d,%0d,%0d)",
                 ft, sev[9:0], sev[19:10], sev[29:20],
                 scf[9:0], scf[19:10], scf[29:20]);

        // ------------------------------------------------------------------
        // W2: clear boundary with an unconfirmed summary
        //     hold confirms, one src0 summary pending, then clear while a
        //     new src1 event is accepted in the same cycle
        // ------------------------------------------------------------------
        $display("W2 t=%0t  clear boundary", $time);
        cnf_hold = 1;
        repeat (20) @(posedge ac);
        p0;
        repeat (200) @(posedge mc);

        p1;
        @(negedge mc);
        while (!(dut.mgr_valid[1] === 1'b1 && dut.u_mgr.src_busy[1] === 1'b0))
            @(negedge mc);
        clr = 1; cnf_hold = 0;
        @(negedge mc);
        clr = 0;
        repeat (600) @(posedge mc);
        $display("W2 end: clear_base=%0d panel_total=%0d fault_total=%0d pending=%0d",
                 cb, pt, ft, pcnt);

        // ------------------------------------------------------------------
        // W3: full table -- four unconfirmed, fifth held at its source
        // ------------------------------------------------------------------
        $display("W3 t=%0t  full table", $time);
        cnf_hold = 1;
        repeat (20) @(posedge ac);
        p0; repeat (150) @(posedge mc);
        p1; repeat (150) @(posedge mc);
        p2; repeat (150) @(posedge mc);
        p0; repeat (150) @(posedge mc);
        p1; repeat (150) @(posedge mc);
        $display("W3 full: pending=%0d mask=%b stall=%b lo=%b hi=%b held=%0d all=%0d",
                 pcnt, pmask, stall, slo, shi, htot, ftall);
        cnf_hold = 0;
        repeat (800) @(posedge mc);
        $display("W3 end: pending=%0d fault_total=%0d conf=(%0d,%0d,%0d)",
                 pcnt, ft, scf[9:0], scf[19:10], scf[29:20]);

        // ------------------------------------------------------------------
        // W4: burst -- hold publication, fill, release, back-to-back publish
        // ------------------------------------------------------------------
        $display("W4 t=%0t  publication burst", $time);
        pub_hold = 1; cnf_hold = 1;
        repeat (10) @(posedge mc);
        p0; repeat (120) @(posedge mc);
        p1; repeat (120) @(posedge mc);
        p2; repeat (120) @(posedge mc);
        p0; repeat (120) @(posedge mc);
        pub_hold = 0; cnf_hold = 0;
        repeat (800) @(posedge mc);
        $display("W4 end: pending=%0d fault_total=%0d", pcnt, ft);

        repeat (100) @(posedge mc);
        $display("WAVE DONE");
        $finish;
    end

endmodule
`default_nettype wire
