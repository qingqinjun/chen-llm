#!/usr/bin/env bash
# Convert the merged HF checkpoint to an f16 GGUF file using llama.cpp.
# Set LLAMA_CPP to your llama.cpp checkout if it is not at ./llama.cpp.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

LLAMA_CPP="${LLAMA_CPP:-$REPO_ROOT/llama.cpp}"
MERGED="${MERGED:-outputs/chen-merged}"
OUT="${OUT:-outputs/chen-f16.gguf}"
PYTHON="${PYTHON:-python3}"

if [ ! -f "$LLAMA_CPP/convert_hf_to_gguf.py" ]; then
  echo "[ERROR] convert_hf_to_gguf.py not found under $LLAMA_CPP" >&2
  echo "        Clone llama.cpp: git clone https://github.com/ggml-org/llama.cpp" >&2
  echo "        or set LLAMA_CPP=/path/to/llama.cpp" >&2
  exit 1
fi
if [ ! -d "$MERGED" ]; then
  echo "[ERROR] Merged model directory not found: $MERGED (run scripts/merge_lora.sh first)" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT")"
echo "[gguf] $MERGED -> $OUT (outtype=f16)"
"$PYTHON" "$LLAMA_CPP/convert_hf_to_gguf.py" "$MERGED" \
  --outtype f16 \
  --outfile "$OUT" "$@"

echo "[gguf] Done: $OUT"
