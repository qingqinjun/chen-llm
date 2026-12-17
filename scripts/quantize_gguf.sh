#!/usr/bin/env bash
# Quantize a GGUF file, defaulting to Q4_K_M.
# Requires llama-quantize from a built llama.cpp checkout.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

LLAMA_CPP="${LLAMA_CPP:-$REPO_ROOT/llama.cpp}"
QUANT="${QUANT:-Q4_K_M}"
IN="${IN:-outputs/chen-f16.gguf}"
OUT="${OUT:-outputs/chen-${QUANT}.gguf}"

QUANTIZE="${LLAMA_QUANTIZE:-}"
if [ -z "$QUANTIZE" ]; then
  for cand in "$LLAMA_CPP/build/bin/llama-quantize" "$(command -v llama-quantize 2>/dev/null || true)"; do
    if [ -n "$cand" ] && [ -x "$cand" ]; then QUANTIZE="$cand"; break; fi
  done
fi
if [ -z "$QUANTIZE" ]; then
  echo "[ERROR] llama-quantize not found. Build llama.cpp (cmake --build build) or set LLAMA_QUANTIZE." >&2
  exit 1
fi
if [ ! -f "$IN" ]; then
  echo "[ERROR] Input GGUF not found: $IN (run scripts/convert_to_gguf.sh first, or set IN=...)" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT")"
echo "[quantize] $IN -> $OUT ($QUANT)"
"$QUANTIZE" "$IN" "$OUT" "$QUANT" "$@"

echo "[quantize] Done: $OUT"
