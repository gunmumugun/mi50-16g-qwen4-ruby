#!/usr/bin/env bash
# Matching projector for the recommended benthecarman Qwen4 model.
set -euo pipefail
dir="${1:-$(cd "$(dirname "$0")/.." && pwd)/models}"
mkdir -p -- "$dir"
cd -- "$dir"
name=mmproj-BF16.gguf
sha=440b01e88804b1e0b3063383347ab1c602248ea56974235c5b11f7d6cc2e6696
if [[ ! -e "$name" && ! -L "$name" ]]; then
    tmp="$(mktemp .vision.XXXXXXXX)"
    trap 'rm -f -- "$tmp"' EXIT
    curl -fL --retry 3 "https://huggingface.co/benthecarman/Qwen4-35B-A3B-uncensored-GGUF/resolve/1ed97fb673601c5435008a3602231362153a6417/$name" -o "$tmp"
    echo "$sha  $tmp" | sha256sum -c -
    ln -- "$tmp" "$name"
fi
echo "$sha  $name" | sha256sum -c -
echo '在推荐配置中设置 MMPROJ="mmproj-BF16.gguf"，预检通过后重启。'
