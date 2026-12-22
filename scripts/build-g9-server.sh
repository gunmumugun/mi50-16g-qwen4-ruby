#!/usr/bin/env bash
# ============================================================
# 下载并校验 Ruby v2.2.0 源码，打入
# patches/*.patch（fit-16gb + vision-whole + vision-z-logging + vram-reclaim + weight-cache-drop），并在容器内用
# ROCm 7.14 + Ninja 编译出 bin/g9-server（无需宿主机安装 ROCm）。
#
# 可选环境变量：
#   RUBY_PORTABLE=OFF  (默认，针对本机 CPU -march=native 优化，推荐自用)
#   RUBY_PORTABLE=ON   (通用 x86-64 AVX，推荐用于发布跨机器 Release 二进制)
#   IMAGE=...          (默认锁定为实测通过的镜像 digest，见下方 DEFAULT_IMAGE；
#                       设 IMAGE=ghcr.io/g0ldd1/ruby-gfx906:latest 可尝试上游最新版，但补丁可能无法应用)
# ============================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 实测通过的上游镜像（2026-12-13 构建）。g9-server 动态链接镜像内 ROCm/LLVM 的精确版本，
# 运行时镜像必须与编译时镜像一致，因此默认锁定 digest，而不是浮动的 :latest。
DEFAULT_IMAGE="ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993"
IMAGE="${IMAGE:-$DEFAULT_IMAGE}"
RUBY_PORTABLE="${RUBY_PORTABLE:-OFF}"
PATCH_DIR="$REPO_DIR/patches"
OUT_DIR="$REPO_DIR/bin"
mkdir -p "$OUT_DIR" "$REPO_DIR/tmp"
WORK_DIR="$(mktemp -d "$REPO_DIR/tmp/ruby-src.XXXXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "[1/4] 检查镜像 $IMAGE ..."
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker pull "$IMAGE"
fi

echo "[2/4] 下载 Ruby v2.2.0，镜像只提供编译和运行环境..."
(
    cd "$WORK_DIR"
    curl -fsSL --retry 3 https://codeload.github.com/G0ldd1/ruby-gfx906/tar.gz/refs/tags/v2.2.0 -o upstream.tgz
    echo '785481111ec3a9bcc37f13d8ca2127ae76e86680c4fa1757a11218cc8a71dd38  upstream.tgz' | sha256sum -c -
    tar xzf upstream.tgz --strip-components=1
)
echo "[3/4] 应用补丁 ($PATCH_DIR/*.patch)..."
# 在容器内打补丁（镜像自带 patch，宿主机无需安装）；先 dry-run，上游源码变化时给出明确提示
docker run --rm --entrypoint bash \
    -v "$WORK_DIR:/work" \
    -v "$PATCH_DIR:/patches:ro" \
    -w /work \
    "$IMAGE" -c "
      set -e
      shopt -s nullglob
      patches=(/patches/*.patch)
      if (( \${#patches[@]} == 0 )); then
        echo '✖ 未找到任何补丁文件：/patches/*.patch' >&2
        exit 1
      fi
      for pf in \"\${patches[@]}\"; do
        echo \"  -> dry-run \$(basename \"\$pf\")\"
        if ! patch --fuzz=0 -p1 --dry-run < \"\$pf\" >/dev/null; then
          echo \"✖ 补丁无法应用：上游源码与 \$(basename \"\$pf\") 基线不一致（上游可能已更新）。\" >&2
          echo '  请使用默认锁定的镜像 digest，或手动适配 patches/。' >&2
          exit 1
        fi
        patch --fuzz=0 -p1 < \"\$pf\"
      done
      chown -R $(id -u):$(id -g) /work
    "

echo "[4/4] 在容器内编译 g9-server (RUBY_PORTABLE=$RUBY_PORTABLE)..."
echo "      注：前 329 个文件多核约 2-3 分钟；最后 mv.hip 为单文件 HIP 模板，单核约需 10-20 分钟，请耐心等待。"
docker run --rm --entrypoint bash \
    -v "$WORK_DIR:/work" \
    -v "$OUT_DIR:/out" \
    -w /work \
    "$IMAGE" -c "
      set -e
      # 容器内以 root 编译：无论成功失败都把产物归还给宿主机用户，避免宿主机无法清理 tmp/
      trap 'chown -R $(id -u):$(id -g) /work /out 2>/dev/null || true' EXIT
      cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_COMPILER=/opt/rocm/llvm/bin/clang \
        -DCMAKE_CXX_COMPILER=/opt/rocm/llvm/bin/clang++ \
        -DCMAKE_HIP_COMPILER=/opt/rocm/llvm/bin/clang++ \
        -DCMAKE_PREFIX_PATH=/opt/rocm \
        -DRUBY_PORTABLE=${RUBY_PORTABLE} \
        -DGGML_HIP=ON -DAMDGPU_TARGETS=gfx906 -DGPU_TARGETS=gfx906
      ninja -C build -j12 g9-server
      cp -f build/bin/g9-server /out/g9-server
      chown $(id -u):$(id -g) /out/g9-server
    "

chmod +x "$OUT_DIR/g9-server"
echo
echo "✔ 编译完成："
ls -lh "$OUT_DIR/g9-server"
sha256sum "$OUT_DIR/g9-server"
