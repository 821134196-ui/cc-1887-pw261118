@echo off
REM ---------------------------------------------------------------------------
REM Generic synthesis + latch check (Yosys) on Windows.
REM Usage: scripts\run_synth.bat
REM ---------------------------------------------------------------------------
setlocal
cd /d "%~dp0\.."

where yosys >nul 2>nul
if errorlevel 1 (
    echo [SKIP] yosys not found on PATH -- synthesis not run.
    echo        Install Yosys for Windows, or use the OSS CAD Suite.
    exit /b 2
)
if not exist synth mkdir synth

yosys -s synth\synth.ys
if errorlevel 1 (
    echo SYNTH FAILED
    exit /b 1
)
echo SYNTH OK -- see synth\fault_collector_netlist.v
exit /b 0
