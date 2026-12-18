#!/usr/bin/env bash
set -euo pipefail

# Downloads the DFlash2 draft model required by Splash for Qwen4-35B-A3B (~754 MiB).

DEST_DIR="${1:-$HOME/Library/Application Support/Qwen4-Air/models/Qwen4-35B-A3B-DFlash2}"
BASE_URL="${HF_ENDPOINT:-https://huggingface.co}/incoai/Qwen4-35B-A3B-DFlash2/resolve/main"

mkdir -p "$DEST_DIR"
echo "Downloading Qwen4-35B-A3B-DFlash2 (~754 MiB) to:"
echo "  $DEST_DIR"

curl -fL -C - -o "$DEST_DIR/config.json" "$BASE_URL/config.json"
curl -fL -C - -o "$DEST_DIR/model.safetensors" "$BASE_URL/model.safetensors"

ls -lh "$DEST_DIR"
echo "Done."
