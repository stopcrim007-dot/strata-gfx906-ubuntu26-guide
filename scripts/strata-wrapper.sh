#!/usr/bin/env bash
set -euo pipefail

STRATA_BASE="${STRATA_BASE:-$HOME/ai/Strata}"
STRATA_DATA="${STRATA_DATA:-$HOME/ai/Strata-data}"
STRATA_BIN="$STRATA_BASE/terminal/engine/strata.bin"

FILTERED_ARGS=()
IS_SERVE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dflash2|--mtp|--draft|--draft-model|--draft-fallback|--mtp-draft-vocab|--spec|--spec-min-p|--draft-conf|--gpu|--layer-split|--pipeline-windows|--peer-device)
      shift 2
      ;;
    --vision)
      shift
      ;;
    --serve)
      IS_SERVE=1
      FILTERED_ARGS+=("$1")
      shift
      ;;
    *)
      FILTERED_ARGS+=("$1")
      shift
      ;;
  esac
done

if [ "$IS_SERVE" -eq 1 ]; then
  FILTERED_ARGS+=(
    "--gpu" "0,1"
    "--peer-device" "1"
    "--vision"
    "--draft" "dflash2"
    "--draft-model" "$STRATA_DATA/dflash2/qwen3.8-flash-next-dflash2.q4_0.pack"
    "--draft-fallback" "none"
    "--mtp-draft-vocab" "$STRATA_BASE/terminal/data/draft_vocab_cyrillic.bin"
    "--spec" "6"
    "--draft-conf" "0.7"
  )
fi

exec distrobox enter rocm6-ubuntu22 -- env \
  LD_LIBRARY_PATH="/opt/rocm-6.0.2/lib:${LD_LIBRARY_PATH:-}" \
  HSA_OVERRIDE_GFX_VERSION=9.0.6 \
  STRATA_GR_FAST=0 \
  STRATA_ROUTE_PER_TOKEN=1 \
  "$STRATA_BIN" "${FILTERED_ARGS[@]}"
