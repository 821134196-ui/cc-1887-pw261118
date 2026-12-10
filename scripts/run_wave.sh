#!/usr/bin/env sh
# Generate the annotated waveform (tb_wave.vcd). Unix mirror of run_wave.bat.
set -e
cd "$(dirname "$0")/.."
command -v iverilog >/dev/null 2>&1 || { echo "[SKIP] iverilog not found"; exit 2; }
mkdir -p build
iverilog -g2012 -o build/tb_wave.vvp -s tb_wave \
    rtl/fault_cdc_sync.sv rtl/fault_async_fifo.sv rtl/fault_source.sv \
    rtl/fault_mgr.sv rtl/fault_ack_domain.sv rtl/fault_collector_top.sv \
    tb/tb_wave.sv
( cd build && vvp tb_wave.vvp )
echo "Wrote build/tb_wave.vcd"
