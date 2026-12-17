#!/usr/bin/env bash
# Merge a trained LoRA adapter into the base model (full-weight HF checkpoint).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

BASE_MODEL="${BASE_MODEL:-XHToken/Spark-X2.6-4B}"
ADAPTER="${ADAPTER:-outputs/chen-lora}"
MERGED="${MERGED:-outputs/chen-merged}"
TEMPLATE="${TEMPLATE:-spark}"

if [ ! -d "$ADAPTER" ]; then
  echo "[ERROR] Adapter directory not found: $ADAPTER" >&2
  exit 1
fi

if ! command -v llamafactory-cli >/dev/null 2>&1; then
  echo "[ERROR] llamafactory-cli not found. Install the XHToken/LlamaFactory fork first." >&2
  exit 1
fi

echo "[merge] $BASE_MODEL + $ADAPTER -> $MERGED"
llamafactory-cli export \
  model_name_or_path="$BASE_MODEL" \
  adapter_name_or_path="$ADAPTER" \
  template="$TEMPLATE" \
  finetuning_type=lora \
  trust_remote_code=true \
  export_dir="$MERGED" \
  export_size=2 "$@"

echo "[merge] Done: $MERGED"
