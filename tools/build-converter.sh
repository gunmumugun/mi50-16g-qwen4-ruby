#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
img=ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993
mkdir -p bin
docker run --rm --user "$(id -u):$(id -g)" --entrypoint bash -v "$PWD/tools:/in:ro" -v "$PWD/bin:/out" "$img" -ec '
  cd /tmp
  root=/opt/ruby/third_party/llama.cpp
  cmake -S "$root" -B build -G Ninja -DGGML_HIP=OFF -DGGML_CUDA=OFF -DGGML_NATIVE=ON -DGGML_CCACHE=OFF -DBUILD_SHARED_LIBS=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_CURL=OFF -DCMAKE_BUILD_TYPE=Release
  cmake --build build --target ggml-base -j4
  g++ -std=c++17 -O2 -I"$root/ggml/include" /in/convert.cpp build/ggml/src/libggml-base.a -fopenmp -pthread -ldl -o /tmp/ruby-convert
  cp /tmp/ruby-convert /out/ruby-convert
'
