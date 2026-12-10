@echo off
REM ---------------------------------------------------------------------------
REM Generate the annotated waveform (tb_wave.vcd, view with GTKWave).
REM Usage: scripts\run_wave.bat
REM ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0\.."

where iverilog >nul 2>nul
if errorlevel 1 (
    echo [SKIP] iverilog not found on PATH -- waveform not generated.
    exit /b 2
)
if not exist build mkdir build

iverilog -g2012 -o build\tb_wave.vvp -s tb_wave ^
    rtl\fault_cdc_sync.sv rtl\fault_async_fifo.sv rtl\fault_source.sv ^
    rtl\fault_mgr.sv rtl\fault_ack_domain.sv rtl\fault_collector_top.sv ^
    tb\tb_wave.sv
if errorlevel 1 exit /b 1

pushd build
vvp tb_wave.vvp
if errorlevel 1 (popd & exit /b 1)
popd

echo Wrote build\tb_wave.vcd
where gtkwave >nul 2>nul
if not errorlevel 1 (
    echo GTKWave found -- open build\tb_wave.vcd and add the signals listed in docs\WAVEFORMS.md
)
exit /b 0
