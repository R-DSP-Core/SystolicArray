#!/usr/bin/env bash
set -u

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
DESIGNS=(
  cpu npu_compute npu_infra accelerator_ctl systolic_array systolic_controller
  pe scratchpad obi_mem_arbiter spm_write_router spm_adapter
)

mkdir -p "$ROOT_DIR/synthesis/results"
: > "$ROOT_DIR/synthesis/results/status.tsv"
for design in "${DESIGNS[@]}"; do
  echo "[synth] $design"
  if "$ROOT_DIR/synthesis/run_synth.sh" "$design"; then
    printf '%s\tPASS\n' "$design" >> "$ROOT_DIR/synthesis/results/status.tsv"
  else
    printf '%s\tFAIL\n' "$design" >> "$ROOT_DIR/synthesis/results/status.tsv"
  fi
done

cat "$ROOT_DIR/synthesis/results/status.tsv"
