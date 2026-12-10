#!/usr/bin/env sh
# Generic synthesis + latch check (Yosys). Unix mirror of run_synth.bat.
set -e
cd "$(dirname "$0")/.."
command -v yosys >/dev/null 2>&1 || { echo "[SKIP] yosys not found"; exit 2; }
mkdir -p synth
yosys -s synth/synth.ys
