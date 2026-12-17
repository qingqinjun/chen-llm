#!/usr/bin/env bash
# LoRA fine-tuning entrypoint for "尘" (Chen).
# Put train.jsonl, test.jsonl and code_samples.jsonl under ./data/ before running.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

for f in data/train.jsonl data/code_samples.jsonl; do
  if [ ! -f "$f" ]; then
    echo "[ERROR] Missing $f" >&2
    echo "        Build train.jsonl with scripts/data/build_dataset.py and put your" >&2
    echo "        code dialogue samples in data/code_samples.jsonl (see docs/training_and_export.md)." >&2
    exit 1
  fi
done

if ! command -v llamafactory-cli >/dev/null 2>&1; then
  echo "[ERROR] llamafactory-cli not found. Install the XHToken/LlamaFactory fork first." >&2
  echo "        git clone https://github.com/XHToken/LlamaFactory" >&2
  echo "        cd LlamaFactory && pip install -e '.[torch,metrics]'" >&2
  exit 1
fi

echo "[train] config: configs/train_lora.yaml"
llamafactory-cli train configs/train_lora.yaml "$@"
