@echo off
REM Run simulation, waveform and synthesis; report which tools were missing.
setlocal
cd /d "%~dp0\.."

call scripts\run_sim.bat
set "SIM=%errorlevel%"
call scripts\run_wave.bat
set "WAVE=%errorlevel%"
call scripts\run_synth.bat
set "SYNTH=%errorlevel%"

echo.
echo ================= SUMMARY =================
call :status sim   %SIM%
call :status wave  %WAVE%
call :status synth %SYNTH%
echo ===========================================
exit /b 0

:status
if "%2"=="0" (
    echo %1 : PASS
) else if "%2"=="2" (
    echo %1 : NOT RUN - tool missing
) else (
    echo %1 : FAIL
)
exit /b 0
