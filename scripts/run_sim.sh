#!/usr/bin/env sh
# Self-checking simulation (Icarus Verilog). Unix mirror of run_sim.bat.
set -e
cd "$(dirname "$0")/.."
command -v iverilog >/dev/null 2>&1 || { echo "[SKIP] iverilog not found"; exit 2; }
mkdir -p build
iverilog -g2012 -o build/tb_fault_collector.vvp -s tb_fault_collector \
    rtl/fault_cdc_sync.sv rtl/fault_async_fifo.sv rtl/fault_source.sv \
    rtl/fault_mgr.sv rtl/fault_ack_domain.sv rtl/fault_collector_top.sv \
    tb/tb_fault_collector.sv
vvp build/tb_fault_collector.vvp | tee build/sim.log
grep -q "RESULT: PASS" build/sim.log
