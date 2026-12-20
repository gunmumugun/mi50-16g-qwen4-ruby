#!/usr/bin/env bash
# Converts only the two verified benthecarman inputs. All paths stay on the host.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="${1:-$root/models}"
mkdir -p -- "$dir"
dir="$(cd "$dir" && pwd)"
main=Qwen4-35B-A3B-uncensored-IQ3_XXS-no-ple.gguf
ple=ple-Qwen4-35B-A3B-uncensored-IQ4_NL.gguf
out=Qwen4-35B-A3B-uncensored-IQ3_XXS-ruby-no-ple.gguf
url=https://huggingface.co/benthecarman/Qwen4-35B-A3B-uncensored-GGUF/resolve/1ed97fb673601c5435008a3602231362153a6417
fetch() {
    local file="$dir/$2" sha="$3"
    if [[ ! -e "$file" ]]; then
        echo "下载 $2"
        curl --retry 3 -fL -C - "$url/$1/$2" -o "$file.part"
        echo "$sha  $file.part" | sha256sum -c -
        mv -n -- "$file.part" "$file"
    else
        echo "$sha  $file" | sha256sum -c -
    fi
}
if [[ -e "$dir/$out" || -L "$dir/$out" ]]; then
    echo "输出已存在，避免覆盖：$out" >&2
    exit 1
fi
fetch no-ple "$main" 7559812c00f725aa7533ee3dfd4052375bfd4c976ac5263eb0d8e4cde73d90b7
fetch ple "$ple" 91283d432c64ba8dd1f8eaecdb0cf6cd63eb2e3d81520cdfcebf9bb7d41fa7d8
[[ "$(df -B1 --output=avail "$dir" | tail -1)" -ge 15376296864 ]] || { echo '输出空间不足，需要至少 15.38 GB。' >&2; exit 1; }
"$root/tools/build-converter.sh"
tmp="$(mktemp "$dir/.ruby-gguf.XXXXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
# Stream the new file from an isolated container. It has read-only access to the input.
docker run --rm --network none --user "$(id -u):$(id -g)" \
    -v "$dir/$main:/input.gguf:ro" -v "$root/bin/ruby-convert:/ruby-convert:ro" \
    --entrypoint /ruby-convert ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993 \
    /input.gguf > "$tmp"
[[ "$(stat -c %s "$tmp")" == 15376296864 ]] || { echo 'GGUF 输出大小异常。' >&2; exit 1; }
# Link, then unlink the temporary name, so even a concurrent run cannot replace a file.
ln -- "$tmp" "$dir/$out"
sha256sum "$dir/$out"
