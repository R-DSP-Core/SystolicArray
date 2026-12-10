#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/../.." && pwd)
BUILD_DIR="$ROOT_DIR/build/verilator_axi_vip"
SEEDS=${AXI_VIP_SEEDS:-"1 2 3735928559 305419896"}
AW_STALL_PCT=${AXI_AW_STALL_PCT:-35}
W_STALL_PCT=${AXI_W_STALL_PCT:-45}
B_STALL_PCT=${AXI_B_STALL_PCT:-30}
AR_STALL_PCT=${AXI_AR_STALL_PCT:-40}
R_STALL_PCT=${AXI_R_STALL_PCT:-50}

make -C "$ROOT_DIR/test_program" PROGRAM=npu_full all

for seed in $SEEDS; do
  echo "[AXI VIP REGRESSION] seed=$seed"
  rm -rf "$BUILD_DIR"
  verilator --cc --exe "$ROOT_DIR/tb/verilator/sim_main.cpp" --build -j 0 \
    -Wno-fatal -Wno-BLKANDNBLK -Wno-COMBDLY -Wno-IMPLICIT \
    -Wno-UNOPTFLAT -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
    -DCOREV_ASSERT_OFF \
    --top-module cv32e40x_axi_vip_top \
    --prefix Vcv32e40x_verilator_top \
    -GAXI_SEED="$seed" -GAW_STALL_PCT="$AW_STALL_PCT" \
    -GW_STALL_PCT="$W_STALL_PCT" -GB_STALL_PCT="$B_STALL_PCT" \
    -GAR_STALL_PCT="$AR_STALL_PCT" -GR_STALL_PCT="$R_STALL_PCT" \
    --Mdir "$BUILD_DIR" \
    -f "$ROOT_DIR/tb/verilator/cv32e40x_axi_vip.flist"
  "$BUILD_DIR/Vcv32e40x_verilator_top" \
    +firmware="$ROOT_DIR/test_program/bin/npu_full.hex" \
    +timeout_cycles=1500000
done
