@echo off
REM ---------------------------------------------------------------------------
REM Self-checking simulation (Icarus Verilog) on Windows.
REM Requires: iverilog + vvp on PATH (Icarus Verilog installer / OSS CAD Suite).
REM Usage: scripts\run_sim.bat
REM ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0\.."

where iverilog >nul 2>nul
if errorlevel 1 (
    echo [SKIP] iverilog not found on PATH -- simulation not run.
    echo        Install Icarus Verilog, or run from a shell where it is on PATH.
    exit /b 2
)
if not exist build mkdir build

echo [1/2] compile
iverilog -g2012 -o build\tb_fault_collector.vvp -s tb_fault_collector ^
    rtl\fault_cdc_sync.sv rtl\fault_async_fifo.sv rtl\fault_source.sv ^
    rtl\fault_mgr.sv rtl\fault_ack_domain.sv rtl\fault_collector_top.sv ^
    tb\tb_fault_collector.sv
if errorlevel 1 goto :fail

echo [2/2] run
vvp build\tb_fault_collector.vvp > build\sim.log 2>&1
type build\sim.log
findstr /C:"RESULT: PASS" build\sim.log >nul
if errorlevel 1 goto :fail

echo SIM OK
exit /b 0

:fail
echo SIM FAILED
exit /b 1
