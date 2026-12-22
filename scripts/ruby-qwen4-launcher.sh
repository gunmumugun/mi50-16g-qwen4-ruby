#!/usr/bin/env bash
# ============================================================
# AMD MI50 / Radeon Pro VII 16GB (gfx906) —— Qwen4-35B-A3B Ruby 启动器
#
# 特性：
#   - 复用下方 IMAGE 指定的镜像
#   - 挂载 16GB 解封定制版 bin/g9-server + 容器内置离线 WebUI (同端口聊天+API)
#   - 默认 256K 内存 KV（推荐版 PCHUNK=512，GSQ-RCO PCHUNK=768）
#
# 用法：
#   ./scripts/ruby-qwen4-launcher.sh                          # 交互式菜单
#   ./scripts/ruby-qwen4-launcher.sh start|stop|restart       # 启动 / 停止 / 重启
#   ./scripts/ruby-qwen4-launcher.sh status|logs|cmd          # 状态 / 日志 / 完整命令
#   ./scripts/ruby-qwen4-launcher.sh 64k|80k|128k|256k|512k   # 切换预设并保存
#   ./scripts/ruby-qwen4-launcher.sh check                    # 环境预检（不启动）
#   ./scripts/ruby-qwen4-launcher.sh prewarm                  # 后台预热 Engram 表进系统内存
#   ./scripts/ruby-qwen4-launcher.sh effort <default|off|low|high|xhigh>  # 切换思考深度档位（支持热更新）
# ============================================================

set -u

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONF="${RUBY_QWEN4_CONF:-$REPO_DIR/ruby-qwen4.conf}"

CONTAINER_NAME="ruby-qwen4"
# 默认锁定实测通过的上游镜像 digest：bin/g9-server 动态链接镜像内 ROCm/LLVM 的精确版本，
# 浮动的 :latest 一旦更新就可能出现 .so 找不到 / 行为不一致。
IMAGE="${IMAGE:-ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993}"
CUSTOM_BIN="${CUSTOM_BIN:-$REPO_DIR/bin/g9-server}"
WEBUI_DIR="${WEBUI_DIR:-$REPO_DIR/webui}"

MODEL_OVERRIDE="${MODEL:-}"
MODEL_DIR="${MODEL_DIR:-$REPO_DIR/models}"
MODEL="${MODEL:-Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf}"

HOST="0.0.0.0"
PORT="18082"

CTX="262144"
KV="q8_0"
KV_HOST="1"
KV_SLOTS="4096"
PCHUNK="768"
CKPT_VRAM="0"
ATTN_NCH="65"
QSA_QG="64"
FIT_SPARE_MB="128"
FIT_EXTRA_MB="128"
R4="0"
GEMM_V3="0"
MMQ_NC="8"
PREWARM_NGRAM="1"
SYS_CHECKPOINT="1"
MTP="2"
MTP_GAP="0"
REASONING_EFFORT="default"
SLOTS="1"
API_KEY=""
EXTRA_ENV=""
EXTRA_ARGS=""

MMPROJ=""
PLE_FILE=""
TUNE_FILE=""
if [[ -f "$CONF" ]]; then
    # shellcheck disable=SC1090
    . "$CONF"
elif [[ -n "${RUBY_QWEN4_CONF:-}" ]]; then
    echo "指定的配置不存在：$CONF" >&2
    exit 1
elif [[ -z "${MODEL_OVERRIDE:-}" ]]; then
    . "$REPO_DIR/ruby-qwen4.conf.example" || exit 1
fi

MODEL_DIR="${MODEL_DIR:-$REPO_DIR/models}"
MODEL="${MODEL:-Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf}"
HOST="${HOST:-0.0.0.0}"
PORT="${PORT:-18082}"
CTX="${CTX:-262144}"
KV="${KV:-q8_0}"
KV_HOST="${KV_HOST:-1}"
KV_SLOTS="${KV_SLOTS:-4096}"
PCHUNK="${PCHUNK:-768}"
CKPT_VRAM="${CKPT_VRAM:-0}"
ATTN_NCH="${ATTN_NCH:-65}"
QSA_QG="${QSA_QG:-64}"
FIT_SPARE_MB="${FIT_SPARE_MB:-128}"
FIT_EXTRA_MB="${FIT_EXTRA_MB:-128}"
R4="${R4:-0}"
GEMM_V3="${GEMM_V3:-0}"
MMQ_NC="${MMQ_NC:-8}"
PREWARM_NGRAM="${PREWARM_NGRAM:-1}"
SYS_CHECKPOINT="${SYS_CHECKPOINT:-1}"
MTP="${MTP:-2}"
MTP_GAP="${MTP_GAP:-0}"
REASONING_EFFORT="${REASONING_EFFORT:-default}"
SLOTS="${SLOTS:-1}"
API_KEY="${API_KEY:-}"
EXTRA_ENV="${EXTRA_ENV:-}"
EXTRA_ARGS="${EXTRA_ARGS:-}"

pause_screen() { echo; read -r -p "按 Enter 继续..." _ || true; }

ask() {
    local prompt="$1" default="$2" val=""
    read -r -p "$prompt [$default]: " val || true
    [[ -z "$val" ]] && printf "%s" "$default" || printf "%s" "$val"
}

ask_num() {
    local prompt="$1" default="$2" val
    while true; do
        val="$(ask "$prompt" "$default")"
        if [[ "$val" =~ ^[0-9]+$ ]]; then printf "%s" "$val"; return; fi
        echo "请输入数字" >&2
    done
}

vram_line() {
    local used=0 total=0 free=0 p
    for p in /sys/class/drm/card*/device/mem_info_vram_used; do
        [[ -r "$p" ]] || continue
        used="$(cat "$p" 2>/dev/null || echo 0)"
        total="$(cat "${p%_used}_total" 2>/dev/null || echo 0)"
        break
    done
    if [[ "$total" == "0" ]]; then echo "  VRAM    : 无法读取 sysfs"; return; fi
    free=$(( total - used ))
    awk -v u="$used" -v f="$free" -v t="$total" 'BEGIN {
        printf "  VRAM    : 已用 %.2f GiB / %.2f GiB（余 %.2f GiB）\n", u/1073741824, t/1073741824, f/1073741824
    }'
}

ram_line() {
    free -h 2>/dev/null | awk 'NR==2 { printf "  RAM     : 已用 %s / %s（可用 %s）\n", $3, $2, $7 }'
}

is_running() {
    [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || echo false)" == "true" ]]
}

save_conf() {
    cat > "$CONF" <<EOF
# ruby-qwen4-launcher 配置 ($(date '+%F %T'))
MODEL_DIR="$MODEL_DIR"
MODEL="$MODEL"
MMPROJ="$MMPROJ"
PLE_FILE="$PLE_FILE"
TUNE_FILE="$TUNE_FILE"
HOST="$HOST"
PORT="$PORT"
CTX="$CTX"
KV="$KV"
KV_HOST="$KV_HOST"
KV_SLOTS="$KV_SLOTS"
PCHUNK="$PCHUNK"
CKPT_VRAM="$CKPT_VRAM"
ATTN_NCH="$ATTN_NCH"
QSA_QG="$QSA_QG"
FIT_SPARE_MB="$FIT_SPARE_MB"
FIT_EXTRA_MB="$FIT_EXTRA_MB"
R4="$R4"
GEMM_V3="$GEMM_V3"
MMQ_NC="$MMQ_NC"
PREWARM_NGRAM="$PREWARM_NGRAM"
SYS_CHECKPOINT="$SYS_CHECKPOINT"
MTP="$MTP"
MTP_GAP="$MTP_GAP"
REASONING_EFFORT="$REASONING_EFFORT"
SLOTS="$SLOTS"
API_KEY="$API_KEY"
EXTRA_ENV="$EXTRA_ENV"
EXTRA_ARGS="$EXTRA_ARGS"
EOF
    chmod 600 "$CONF" 2>/dev/null || true
}

apply_preset() {
    case "$1" in
        64k|65536)   CTX="65536";  KV="q8_0"; KV_HOST="0"; PCHUNK="256"; CKPT_VRAM="0"; ATTN_NCH="65"; FIT_SPARE_MB="128"; FIT_EXTRA_MB="128" ;;
        80k|81920)   CTX="81920";  KV="q8_0"; KV_HOST="0"; PCHUNK="128"; CKPT_VRAM="0"; ATTN_NCH="65"; FIT_SPARE_MB="96";  FIT_EXTRA_MB="96"  ;;
        128k|131072) CTX="131072"; KV="q8_0"; KV_HOST="1"; KV_SLOTS="4096"; PCHUNK="768"; CKPT_VRAM="0"; ATTN_NCH="65"; QSA_QG="64"; FIT_SPARE_MB="128"; FIT_EXTRA_MB="128" ;;
        256k|262144) CTX="262144"; KV="q8_0"; KV_HOST="1"; KV_SLOTS="4096"; PCHUNK="768"; CKPT_VRAM="0"; ATTN_NCH="65"; QSA_QG="64"; FIT_SPARE_MB="128"; FIT_EXTRA_MB="128" ;;
        512k|524288) CTX="524288"; KV="q8_0"; KV_HOST="1"; KV_SLOTS="4096"; PCHUNK="256"; CKPT_VRAM="0"; ATTN_NCH="65"; QSA_QG="64"; FIT_SPARE_MB="128"; FIT_EXTRA_MB="128" ;;
        *) echo "未知预设：$1（可选：64k | 80k | 128k | 256k | 512k）" >&2; return 1 ;;
    esac
    if [[ -n "$PLE_FILE" ]]; then
        KV_SLOTS=1024; CKPT_VRAM=0; ATTN_NCH=32; QSA_QG=16
        FIT_SPARE_MB=64; FIT_EXTRA_MB=64
        case "$CTX" in
            131072|262144) PCHUNK=512 ;;
            65536) echo "提示：64K 纯显存模式余量极小，可换 128K Host-KV。" >&2 ;;
            *) echo "提示：推荐模型未验证此档位，请留意显存和内存。" >&2 ;;
        esac
    fi
    save_conf
    echo "✔ 已切换预设：$1 (CTX=$CTX, KV=$KV, KV_HOST=$KV_HOST, PCHUNK=$PCHUNK, V3=$GEMM_V3, NC=$MMQ_NC, SYS_CKPT=$SYS_CHECKPOINT, MTP=$MTP, GAP=$MTP_GAP)"
}

apply_effort() {
    local val
    val="$(printf "%s" "${1:-}" | tr '[:upper:]' '[:lower:]')"
    case "$val" in
        default|off|none|minimal|low|medium|high|xhigh|max) ;;
        *)
            echo "未知思考深度：$val（可选：default | off | low | high | xhigh | minimal | medium | max）" >&2
            return 1
            ;;
    esac
    REASONING_EFFORT="$val"
    save_conf
    if is_running; then
        if docker exec "$CONTAINER_NAME" sh -c 'printf "%s\n" "$1" > /tmp/.ruby_reasoning_effort' _ "$REASONING_EFFORT" >/dev/null 2>&1; then
            echo "✔ 思考深度已切换为：$REASONING_EFFORT（已热更新至运行中的容器，立即生效）"
            return 0
        fi
    fi
    echo "✔ 思考深度已保存为：$REASONING_EFFORT（将在下次启动时生效）"
}

build_cmd() {
    local render_gid
    render_gid="$(getent group render | cut -d: -f3)"
    DOCKER_CMD=(
        docker run -d --name "$CONTAINER_NAME"
        --device=/dev/kfd --device=/dev/dri
        --group-add video
    )
    # 部分发行版没有 render 组（老内核 / 非 Ubuntu），此时只加 video 组
    [[ -n "$render_gid" ]] && DOCKER_CMD+=( --group-add "$render_gid" )
    DOCKER_CMD+=(
        --security-opt seccomp=unconfined
        -p "${HOST}:${PORT}:8080"
        -v "${MODEL_DIR}:/models:ro"
        -v "${CUSTOM_BIN}:/usr/local/bin/g9-server:ro"
        -v "${WEBUI_DIR}:/opt/ruby-webui:ro"
        --entrypoint /bin/bash
        -e "MODEL=${MODEL}"
        -e "CTX=${CTX}"
        -e "KV=${KV}"
        -e "SLOTS=${SLOTS}"
        -e "MTP=${MTP}"
        -e "G9_MTP_GAP=${MTP_GAP}"
        -e "RUBY_DEFAULT_REASONING_EFFORT=${REASONING_EFFORT}"
        -e "G9_R4=${R4}"
        -e "G9_PCHUNK=${PCHUNK}"
        -e "G9_CKPT_VRAM=${CKPT_VRAM}"
        -e "G9_ATTN_NCH=${ATTN_NCH}"
        -e "G9_QSA_QG=${QSA_QG}"
        -e "G9_GEMM_V3=${GEMM_V3}"
        -e "G9_MMQ_NC=${MMQ_NC}"
        -e "G9_SYS_CHECKPOINT=${SYS_CHECKPOINT}"
        -e "G9_FIT_SPARE_MB=${FIT_SPARE_MB}"
        -e "G9_FIT_EXTRA_MB=${FIT_EXTRA_MB}"
    )
    [[ "$KV_HOST" == "1" ]] && DOCKER_CMD+=( -e "G9_KV_HOST=1" -e "G9_KV_SLOTS=${KV_SLOTS}" )
    if [[ -n "$MMPROJ" ]]; then
        DOCKER_CMD+=( -v "$MODEL_DIR/$MMPROJ:/tmp/ruby-mmproj.gguf:ro" -e MMPROJ=/tmp/ruby-mmproj.gguf -e G9_VISION_GPU=0 -e G9_VISION_WHOLE=1 )
    fi
    [[ -z "$PLE_FILE" ]] || DOCKER_CMD+=( -e "G9_PLE=/models/$PLE_FILE" )
    [[ -z "$TUNE_FILE" ]] || DOCKER_CMD+=( -v "$TUNE_FILE:/tmp/ruby.tune:ro" -e "G9_TUNE=/tmp/ruby.tune" )
    [[ -n "$EXTRA_ARGS" ]]  && DOCKER_CMD+=( -e "ARGS=${EXTRA_ARGS}" )
    [[ -n "$API_KEY" ]]     && DOCKER_CMD+=( -e "API_KEY=${API_KEY}" )
    if [[ -n "$EXTRA_ENV" ]]; then
        local -a _ee=()
        read -r -a _ee <<< "$EXTRA_ENV"
        for kv in "${_ee[@]}"; do DOCKER_CMD+=( -e "$kv" ); done
    fi
    DOCKER_CMD+=( "$IMAGE" /opt/ruby-webui/entrypoint.sh )
}

# 检查文件在容器内是否可见：容器只挂载 MODEL_DIR，绝对路径软链接或指向目录外的软链接在容器内会失效
check_in_model_dir() {
    local f="$1" tgt real mdir
    [[ -L "$f" ]] || return 0
    tgt="$(readlink "$f")"
    real="$(readlink -f "$f")"
    mdir="$(readlink -f "$MODEL_DIR")"
    if [[ "$tgt" == /* ]]; then
        echo "✖ $f 是绝对路径软链接（-> $tgt），容器内无法解析。" >&2
        echo "  请在模型目录内改用相对软链接：cd \"$MODEL_DIR\" && ln -sf <文件名> $(basename "$f")" >&2
        return 1
    fi
    if [[ "$real" != "$mdir"/* ]]; then
        echo "✖ $f 指向模型目录之外（-> $real），容器内不可见；请把目标文件移入 $MODEL_DIR。" >&2
        return 1
    fi
}

readable_file() {
    [[ -f "$1" && -r "$1" && -s "$1" ]]
}

preflight() {
    local rc=0 i n base part asset
    if ! command -v docker >/dev/null 2>&1; then
        echo "✖ 未安装 Docker（安装方法见 README 安装说明）" >&2; return 1
    fi
    if ! docker info >/dev/null 2>&1; then
        echo "✖ 当前用户无法访问 Docker 守护进程（是否已执行 usermod -aG docker 并重新登录？）" >&2; return 1
    fi
    if ! compgen -G '/dev/dri/renderD*' >/dev/null; then
        echo "✖ 未找到 /dev/dri/renderD*，请检查 GPU 和 amdgpu 驱动。" >&2; rc=1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        echo "✖ 健康检查需要 curl，请先安装。" >&2; rc=1
    fi
    if [[ ! -e /dev/kfd ]]; then
        echo "✖ 未找到 /dev/kfd：amdgpu 内核驱动未加载，或机器上没有 AMD GPU" >&2; rc=1
    fi
    if [[ ! -f "$CUSTOM_BIN" || ! -s "$CUSTOM_BIN" || ! -x "$CUSTOM_BIN" ]]; then
        echo "✖ 定制二进制缺失、为空或不可执行：$CUSTOM_BIN" >&2
        echo "  请从 GitHub Releases 下载 g9-server，放入 $CUSTOM_BIN 并用 chmod +x 赋予执行权限，或运行 ./scripts/build-g9-server.sh 编译。" >&2
        rc=1
    fi
    for asset in entrypoint.sh proxy.py index.html monitor.html; do
        if ! readable_file "$WEBUI_DIR/$asset"; then
            echo "✖ WebUI 文件缺失、为空或不可读：$WEBUI_DIR/$asset" >&2
            rc=1
        fi
    done
    if ! readable_file "${MODEL_DIR}/${MODEL}"; then
        echo "✖ 模型文件缺失、为空或不可读：${MODEL_DIR}/${MODEL}" >&2
        echo "  请在 $CONF 中配置 MODEL_DIR 与 MODEL，或通过菜单 5 选择模型。" >&2
        return 1
    fi
    check_in_model_dir "${MODEL_DIR}/${MODEL}" || rc=1
    if [[ -n "$MMPROJ" ]]; then
        if [[ "$MMPROJ" == */* || "$MMPROJ" != mmproj*.gguf ]] || ! readable_file "$MODEL_DIR/$MMPROJ"; then
            echo "缺少视觉投影文件，请检查 MODEL_DIR 和 MMPROJ。" >&2; rc=1
        else
            check_in_model_dir "$MODEL_DIR/$MMPROJ" || rc=1
        fi
    fi
    if [[ "$MODEL" == *-no-ple.gguf && -z "$PLE_FILE" ]]; then
        echo "独立 PLE 模型需要配置 PLE_FILE。" >&2; rc=1
    fi
    if [[ "$MODEL" == *-00001-of-* && -n "$PLE_FILE" ]]; then
        echo "请使用 GSQ-RCO 配置，勿混用独立 PLE 和分片。" >&2; rc=1
    fi
    if [[ -n "$PLE_FILE" ]]; then
        if [[ "$PLE_FILE" == */* || "$PLE_FILE" == "$MODEL" ]] || ! readable_file "$MODEL_DIR/$PLE_FILE"; then
            echo "请检查 MODEL_DIR 下的独立 PLE 文件名：$PLE_FILE" >&2; rc=1
        else
            check_in_model_dir "$MODEL_DIR/$PLE_FILE" || rc=1
        fi
    fi
    if [[ -n "$TUNE_FILE" ]] && { [[ "$TUNE_FILE" != /* ]] || ! readable_file "$TUNE_FILE"; }; then
        echo "调优表需要可读的绝对路径：$TUNE_FILE" >&2; rc=1
    fi
    if [[ "$MODEL" == Qwen4-35B-A3B-uncensored-IQ3_XXS-no-ple.gguf ]]; then
        echo "请先按 README 转换原始权重。" >&2; rc=1
    fi
    # 分片模型（Qwen4 的第 2 片是 Engram / n-gram 表）必须全部存在于同目录
    if [[ "$MODEL" =~ ^(.*)-00001-of-([0-9]{5})\.gguf$ ]]; then
        base="${BASH_REMATCH[1]}"; n=$((10#${BASH_REMATCH[2]}))
        for ((i=2; i<=n; i++)); do
            part="$(printf '%s-%05d-of-%05d.gguf' "$base" "$i" "$n")"
            if ! readable_file "${MODEL_DIR}/${part}"; then
                echo "✖ 分片缺失、为空或不可读：${MODEL_DIR}/${part}" >&2
                echo "  Qwen4 的第 2 片为 Engram（ngram）表，请下载后在模型目录内建立相对软链接（docs/GSQ-RCO.md）。" >&2
                rc=1
            else
                check_in_model_dir "${MODEL_DIR}/${part}" || rc=1
            fi
        done
    fi
    if [[ -z "$API_KEY" && "$HOST" != "127.0.0.1" && "$HOST" != "localhost" ]]; then
        echo "⚠ 正在监听 ${HOST}:${PORT} 且未设置 API_KEY，局域网内任何人都可调用。仅本机使用可在配置中设 HOST=\"127.0.0.1\"。" >&2
    fi
    return $rc
}

PREWARM_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/$CONTAINER_NAME"
PREWARM_PID_FILE="$PREWARM_DIR/prewarm.pid"
PREWARM_LOG_FILE="$PREWARM_DIR/prewarm.log"

resolve_ngram_path() {
    local part
    if [[ -n "$PLE_FILE" ]]; then
        [[ "$PLE_FILE" != */* ]] || return 1
        part="$MODEL_DIR/$PLE_FILE"
        [[ -f "$part" && -r "$part" && -s "$part" ]] || return 1
        check_in_model_dir "$part" || return 1
        readlink -f -- "$part"
        return 0
    fi
    [[ "$MODEL" =~ ^(.*)-00001-of-00002\.gguf$ ]] || return 1
    part="$MODEL_DIR/${BASH_REMATCH[1]}-00002-of-00002.gguf"
    [[ -f "$part" && -r "$part" && -s "$part" ]] || return 1
    readlink -f -- "$part"
}

PREWARM_UNIT="${CONTAINER_NAME}-engram.service"
stop_prewarm() {
    if command -v systemctl >/dev/null && systemctl --user is-active --quiet "$PREWARM_UNIT" 2>/dev/null; then
        systemctl --user stop "$PREWARM_UNIT" 2>/dev/null || true
    fi
    local pid
    if [[ -f "$PREWARM_PID_FILE" ]]; then
        read -r pid < "$PREWARM_PID_FILE" || pid=""
        if [[ "$pid" =~ ^[1-9][0-9]*$ && -r /proc/$pid/cmdline ]] &&
           grep -zFxq -- '--ruby-engram' "/proc/$pid/cmdline" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
        fi
        rm -f -- "$PREWARM_PID_FILE"
    fi
}

prewarm_ngram() {
    local force="${1:-0}" ng
    [[ "$force" == stats || "$force" == "1" || "$PREWARM_NGRAM" == "1" ]] || return 0
    if ! ng="$(resolve_ngram_path)" || ! command -v python3 >/dev/null 2>&1; then
        echo "跳过预热，请检查 Python 3 和独立 PLE 或第 2 分片。" >&2
        [[ "$force" != "1" ]]
        return
    fi
    if [[ "$force" != stats ]]; then
        mkdir -p -m 700 "$PREWARM_DIR" || return 1
        stop_prewarm
    fi
    local -a prio=()
    command -v ionice >/dev/null 2>&1 && prio+=( ionice -c 3 )
    command -v nice >/dev/null 2>&1 && prio+=( nice -n 19 )
    local worker
    worker="$(cat <<'PY'
#!/usr/bin/env python3
"""Linux 上按缺页数预热一个可读的本地 Engram 文件。用法见 --help。"""
import argparse
import ctypes
import mmap
import os
import time
from pathlib import Path

GiB = 1024**3
MiB = 1024**2
PAGE = mmap.PAGESIZE
CHUNK = 4 * MiB
libc = ctypes.CDLL(None, use_errno=True)
libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]
libc.mincore.restype = ctypes.c_int

def memory():
    with open('/proc/meminfo') as f:
        info = {v[0][:-1]: int(v[1])*1024 for v in map(str.split, f) if len(v) >= 2}
    return info['MemAvailable'], info['MemFree']

def pages(addr, size):
    buf = (ctypes.c_ubyte * ((size + PAGE - 1) // PAGE))()
    if libc.mincore(addr, size, buf):
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))
    return bytes(buf).translate(bytes(i & 1 for i in range(256)))

def warm(path, reserve, free_floor, dry_run):
    t0 = time.monotonic()
    with path.open('rb') as f:
        size = os.fstat(f.fileno()).st_size
        if size <= 0 or not path.is_file():
            raise ValueError('请指定有效的 Engram 文件')
        # ACCESS_COPY 仅用于 ctypes 获取地址。全程只读，不写入文件或映射。
        with mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_COPY) as mm:
            addr = ctypes.addressof(ctypes.c_char.from_buffer(mm))
            before = min(size, pages(addr,size).count(1)*PAGE)
            avail, free = memory()
            budget = max(0, min(size, avail-reserve) - before)
            if dry_run:
                print(f'查找表缓存 {before/1e9:.2f}/{size/1e9:.2f} GB ({100*before/size:.1f}%)')
                return
            print(f'预热前 {before/1e9:.2f}/{size/1e9:.2f} GB，计划最多触及 {budget/1e9:.2f} GB 缺页',flush=True)
            if budget < PAGE:
                print('无需继续预热或可用预算不足。')
                return
            count = 0
            for off in range(0,size,CHUNK):
                if count*PAGE + PAGE > budget:
                    break
                length = min(CHUNK, size-off)
                vec = pages(addr+off, length)
                if 0 not in vec:
                    continue
                avail, free = memory()
                # MemFree excludes reclaimable file cache. Under low free RAM,
                # only proceed if the entire table plus reserve still fits.
                if avail < reserve+CHUNK or (free < free_floor+CHUNK and avail < reserve+size+CHUNK):
                    print('达到内存保留阈值，停止预热。')
                    break
                if (count + vec.count(0))*PAGE <= budget:
                    mm.madvise(mmap.MADV_WILLNEED,off,length)
                pos = vec.find(b'\x00')
                while pos >= 0 and (count+1)*PAGE <= budget:
                    _ = mm[off+pos*PAGE]
                    count += 1
                    pos = vec.find(b'\x00',pos+1)
            after = min(size, pages(addr,size).count(1)*PAGE)
            print(f'触及 {count*PAGE/1e9:.2f} GB 缺页，预热后 {after/1e9:.2f}/{size/1e9:.2f} GB ({100*after/size:.1f}%)，耗时 {time.monotonic()-t0:.1f}s')

            # 限制为一次小规模补读，避免内存紧张时反复驱逐其他缓存。
            missing = size - after
            available, free = memory()
            return (PAGE <= missing <= 512*MiB and
                    available >= reserve + size + CHUNK)

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ruby-engram', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('file', type=Path,help='Engram 表或指向它的第二分片软链接')
    parser.add_argument('--dry-run',action='store_true',help='只统计页缓存')
    parser.add_argument('--reserve-gib',default=2.5,type=float,help='MemAvailable 保留量，默认 2.5 GiB')
    parser.add_argument('--free-gib',default=1.25,type=float,help='MemFree 保留量，默认 1.25 GiB')
    args = parser.parse_args()
    if not (args.reserve_gib>=args.free_gib>=0):
        parser.error('要求 reserve-gib >= free-gib >= 0')
    params = (args.file, int(args.reserve_gib*GiB), int(args.free_gib*GiB), args.dry_run)
    if warm(*params):
        time.sleep(1)
        print('复查并补预热一次。')
        warm(*params)
    if not args.dry_run: print("预热任务完成。")
PY
)"
    local -a job=( "${prio[@]}" python3 -u -c "$worker" --ruby-engram "$ng" )
    if [[ "$force" == stats ]]; then
        "${job[@]}" --dry-run
        return
    fi
    if command -v systemd-run >/dev/null &&
       systemd-run --user --quiet --collect --expand-environment=no --unit="$PREWARM_UNIT" \
         -p "StandardOutput=truncate:$PREWARM_LOG_FILE" -p StandardError=inherit \
         -- "${job[@]}"; then
        echo "  Engram 后台预热已启动，日志位于 $PREWARM_LOG_FILE"
        return 0
    fi
    nohup "${job[@]}" </dev/null >"$PREWARM_LOG_FILE" 2>&1 &
    echo $! > "$PREWARM_PID_FILE"
    echo "  Engram 后台预热已启动，日志位于 $PREWARM_LOG_FILE"
}

start_server() {
    preflight || return 1
    stop_prewarm
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    build_cmd
    if ! "${DOCKER_CMD[@]}" >/dev/null; then
        echo "✖ docker run 启动失败" >&2
        return 1
    fi
    echo "✔ 已启动容器 $CONTAINER_NAME (CTX=$CTX, KV=$KV, KV_HOST=$KV_HOST, MTP=$MTP, GAP=$MTP_GAP, 思考=$REASONING_EFFORT)"
    echo "  等待模型加载就绪..."
    local i st
    for ((i=1; i<=180; i++)); do
        st="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo gone)"
        if [[ "$st" != "running" ]]; then
            echo; echo "✖ 容器异常退出，日志如下："
            docker logs "$CONTAINER_NAME" 2>&1 | tail -n 30
            return 1
        fi
        if curl -sf --noproxy '*' --max-time 2 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
            echo
            echo "✔ Ruby 接口已就绪。后台预热完成前，首字和吞吐可能波动。可用 diagnose 检查缓存。"
            echo "  WebUI 直达：http://127.0.0.1:${PORT}/"
            echo "  实时监控  ：http://127.0.0.1:${PORT}/monitor"
            echo "  API 接口  ：http://127.0.0.1:${PORT}/v1 (Open WebUI: http://host.docker.internal:${PORT}/v1)"
            docker logs "$CONTAINER_NAME" 2>&1 | grep -E "fit:|host KV:|VRAM |on http://" || true
            prewarm_ngram
            return 0
        fi
        printf "\r  加载中... %3d s" "$i"
        sleep 1
    done
    echo; echo "⚠ 等待超时，请查看日志：docker logs $CONTAINER_NAME"
    return 1
}

stop_server() {
    stop_prewarm
    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER_NAME"; then
        docker rm -f "$CONTAINER_NAME" >/dev/null
        echo "✔ 已停止并移除 $CONTAINER_NAME"
    else
        echo "容器 $CONTAINER_NAME 当前未运行"
    fi
}

show_status_banner() {
    echo
    if is_running; then
        local code
        code="$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 1 "http://127.0.0.1:${PORT}/health" 2>/dev/null || true)"
        if [[ "$code" == "200" ]]; then
            echo "状态：● 运行中 [已就绪 HTTP 200] (容器: $CONTAINER_NAME)"
        else
            echo "状态：● 运行中 [加载中 HTTP ${code:-000}] (容器: $CONTAINER_NAME)"
        fi
        echo "WebUI 直达：http://127.0.0.1:${PORT}/"
        echo "实时监控  ：http://127.0.0.1:${PORT}/monitor"
        echo "OpenAI API：http://127.0.0.1:${PORT}/v1 (容器内 http://host.docker.internal:${PORT}/v1)"
    else
        echo "状态：○ 已停止 (容器: $CONTAINER_NAME)"
    fi
    echo
}

show_status() {
    echo "════════════ Ruby Qwen4 状态 ════════════"
    docker ps -a --filter "name=^/${CONTAINER_NAME}$" --format '容器: {{.Names}} | 状态: {{.Status}} | 端口: {{.Ports}}' || true
    echo "配置: CTX=$CTX | KV=$KV | KV_HOST=$KV_HOST | PCHUNK=$PCHUNK | V3=$GEMM_V3 | NC=$MMQ_NC | MTP=$MTP(gap=$MTP_GAP) | 思考=$REASONING_EFFORT"
    vram_line
    ram_line
    if curl -sf --noproxy '*' --max-time 2 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
        echo "健康: ● HTTP 200 就绪 (WebUI: http://127.0.0.1:${PORT}/)"
        curl -sS --noproxy '*' --max-time 2 "http://127.0.0.1:${PORT}/metrics" 2>/dev/null \
            | grep -E '^(ruby_ctx_tokens|ruby_kv_host|ruby_vram_used_bytes|ruby_vram_total_bytes) ' || true
    else
        echo "健康: ○ 未就绪"
    fi
}

open_webui() {
    if command -v xdg-open >/dev/null 2>&1; then
        xdg-open "http://127.0.0.1:${PORT}/" >/dev/null 2>&1 &
        echo "✔ 已尝试打开内置 WebUI：http://127.0.0.1:${PORT}/"
    else
        echo "请手动打开：http://127.0.0.1:${PORT}/"
    fi
}

open_monitor() {
    if command -v xdg-open >/dev/null 2>&1; then
        xdg-open "http://127.0.0.1:${PORT}/monitor" >/dev/null 2>&1 &
        echo "✔ 已尝试打开 1s 实时监控面板：http://127.0.0.1:${PORT}/monitor"
    else
        echo "请手动打开：http://127.0.0.1:${PORT}/monitor"
    fi
}

select_file() {
    local f="$1" bn="${1##*/}"
    if [[ "$bn" == ple-* || "$bn" == *-ngram-* || "$bn" == *-00002-of-* ]] ||
       [[ -n "$PLE_FILE" && "$bn" != *-ruby-no-ple.gguf ]] ||
       [[ -z "$PLE_FILE" && "$bn" == *-no-ple.gguf ]]; then
        echo "请使用对应的配置文件切换模型系列，详见 README。" >&2
        return 1
    fi
    MODEL_DIR="$(dirname "$f")"; MODEL="$bn"; save_conf
}

select_model_menu() {
    local -a dirs=( "$MODEL_DIR" "$REPO_DIR/models" "$HOME/models" )
    local -a files=()
    local -A seen=()
    local d f bn choice i
    for d in "${dirs[@]}"; do
        [[ -d "$d" ]] || continue
        while IFS= read -r f; do
            [[ -n "${seen[$f]:-}" ]] && continue
            seen["$f"]=1
            bn="${f##*/}"
            [[ "$bn" =~ -([0-9]{5})-of-[0-9]{5}\.gguf$ ]] && [[ "${BASH_REMATCH[1]}" != "00001" ]] && continue
            [[ "$bn" =~ -ngram-.*\.gguf$ ]] && continue
            [[ "$bn" == ple-* || "$bn" == *-IQ3_XXS-no-ple.gguf ]] && continue
            files+=( "$f" )
        done < <(find "$d" -maxdepth 2 -type f -iname "*.gguf" 2>/dev/null | sort)
    done
    echo
    echo "════════════ 选择模型 ════════════"
    for i in "${!files[@]}"; do echo " $((i + 1))) ${files[$i]}"; done
    echo " m) 手动输入模型完整路径"
    echo " 0) 返回"
    printf "请选择: "
    IFS= read -r choice || return
    [[ "$choice" == "0" ]] && return
    if [[ "$choice" == "m" || "$choice" == "M" ]]; then
        f="$(ask "输入 GGUF 完整路径" "${MODEL_DIR}/${MODEL}")"
        if [[ -f "$f" ]]; then
            select_file "$f" || return 1
            echo "✔ 已选择：$MODEL_DIR/$MODEL"
        else
            echo "✖ 文件不存在：$f"
        fi
    elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#files[@]} )); then
        f="${files[$((choice - 1))]}"
        select_file "$f" || return 1
        echo "✔ 已选择：$MODEL_DIR/$MODEL"
    else
        echo "⚠ 无效选择"
    fi
}

preset_menu() {
    local p
    echo
    echo "════════════ 上下文预设 ════════════"
    if [[ -n "$PLE_FILE" ]]; then
        echo " 1) 64K 显存 KV，PCHUNK=256，显存余量极小"
        echo " 2) 80K 显存 KV，未验证"
        echo " 3) 128K Host-KV，PCHUNK=512"
        echo " 4) 256K Host-KV，PCHUNK=512，推荐"
        echo " 5) 512K Host-KV，未验证"
    else
    echo " 1)  64K  纯显存 KV (KV=q8_0, KV_HOST=0, PCHUNK=256, 显存 ~16.87/17.16 GB)"
    echo " 2)  80K  纯显存 KV (KV=q8_0, KV_HOST=0, PCHUNK=128, 显存极限 ~17.0/17.16 GB)"
    echo " 3) 128K  内存 KV   (KV=q8_0, KV_HOST=1, PCHUNK=768, 内存KV 1.9 GB)"
    echo " 4) 256K  内存 KV   (KV=q8_0, KV_HOST=1, PCHUNK=768, 内存KV 3.9 GB) ← 推荐默认"
    echo " 5) 512K  内存 KV   (KV=q8_0, KV_HOST=1, PCHUNK=256, 显存 ~16.53 GB / 内存KV 7.8 GB)"
    fi
    echo " 6) 自定义 CTX 数值"
    echo " 0) 返回"
    printf "请选择: "
    IFS= read -r p || return
    case "$p" in
        1) apply_preset 64k ;;
        2) apply_preset 80k ;;
        3) apply_preset 128k ;;
        4) apply_preset 256k ;;
        5) apply_preset 512k ;;
        6) CTX="$(ask_num "输入上下文大小 (CTX)" "$CTX")"; save_conf; echo "✔ CTX=$CTX" ;;
        0) return ;;
        *) echo "⚠ 无效选择" ;;
    esac
}

mtp_menu() {
    local p
    echo
    echo "════════════ MTP 投机解码设置 ════════════"
    echo "当前：MTP=$MTP（0=关闭, 2/3 推荐），G9_MTP_GAP=$MTP_GAP（0=关闭差值阈值，4=自适应）"
    echo " 1) 设置 MTP 深度 ($MTP)"
    echo " 2) 设置 G9_MTP_GAP ($MTP_GAP)"
    echo " 3) 推荐组合：MTP=2，独立 PLE 用 GAP=4，GSQ-RCO 用 GAP=0"
    echo " 4) 关闭 MTP (MTP=0)"
    echo " 0) 返回"
    printf "请选择: "
    IFS= read -r p || return
    case "$p" in
        1) MTP="$(ask_num "MTP 深度 (0..4)" "$MTP")" ;;
        2) MTP_GAP="$(ask_num "G9_MTP_GAP (0=关闭差值阈值, 4=按差值限制)" "$MTP_GAP")" ;;
        3) MTP="2"; MTP_GAP="0"; [[ -z "$PLE_FILE" ]] || MTP_GAP="4" ;;
        4) MTP="0"; MTP_GAP="0" ;;
        0) return ;;
        *) echo "⚠ 无效选择"; return ;;
    esac
    save_conf
    echo "✔ 已保存：MTP=$MTP, G9_MTP_GAP=$MTP_GAP（重启服务生效）"
}

effort_menu() {
    local p
    echo
    echo "════════════ 思考深度档位 (reasoning_effort) ════════════"
    echo "当前：$REASONING_EFFORT"
    echo "说明：Qwen4 模板原生支持 off / low / high / xhigh（default 等同模型默认 high）。"
    echo "      若容器正在运行，切换后将立即热生效，无需重启模型。"
    echo
    echo " 1) default  (模型默认，不强制注入，等同 high)"
    echo " 2) off      (关闭思考，直接输出正文)"
    echo " 3) low      (低思考深度，轻度快速推理)"
    echo " 4) high     (高思考深度，标准深度推理)"
    echo " 5) xhigh    (极高思考深度，复杂难题长推理)"
    echo " 6) 自定义   (minimal / medium / max 等，自动映射最近档位)"
    echo " 0) 返回"
    printf "请选择: "
    IFS= read -r p || return
    case "$p" in
        1) apply_effort "default" ;;
        2) apply_effort "off" ;;
        3) apply_effort "low" ;;
        4) apply_effort "high" ;;
        5) apply_effort "xhigh" ;;
        6) apply_effort "$(ask "输入思考深度" "$REASONING_EFFORT")" ;;
        0) return ;;
        *) echo "⚠ 无效选择" ;;
    esac
}

edit_params_menu() {
    echo
    echo "════════════ 高级参数编辑（回车保持当前值） ════════════"
    HOST="$(ask "监听地址 [HOST]" "$HOST")"
    PORT="$(ask_num "监听端口 [PORT]" "$PORT")"
    CTX="$(ask_num "上下文 [CTX]" "$CTX")"
    KV="$(ask "KV 类型 [q8_0 / f16]" "$KV")"
    KV_HOST="$(ask "内存 KV 开关 [G9_KV_HOST: 1=开 / 0=关]" "$KV_HOST")"
    KV_SLOTS="$(ask_num "内存 KV 显存热点块数 [G9_KV_SLOTS >= 1024]" "$KV_SLOTS")"
    PCHUNK="$(ask_num "预填充块大小 [G9_PCHUNK]" "$PCHUNK")"
    CKPT_VRAM="$(ask_num "显存 Checkpoint 槽数 [G9_CKPT_VRAM: 0=全内存 / 1..4]" "$CKPT_VRAM")"
    ATTN_NCH="$(ask_num "稠密注意力分块数 [G9_ATTN_NCH: 65省显存 / 256]" "$ATTN_NCH")"
    QSA_QG="$(ask_num "QSA 批分组 [G9_QSA_QG: 64默认 / 32省显存]" "$QSA_QG")"
    GEMM_V3="$(ask "密集 GEMM V3 路径 [G9_GEMM_V3: 0=更快k_mmq / 1=默认]" "$GEMM_V3")"
    MMQ_NC="$(ask_num "MoE MMQ 列宽 [G9_MMQ_NC: 8推荐 / 16]" "$MMQ_NC")"
    PREWARM_NGRAM="$(ask "启动后后台预热 Engram 表 [PREWARM_NGRAM: 1=开 / 0=关]" "$PREWARM_NGRAM")"
    SYS_CHECKPOINT="$(ask "系统提示检查点 [SYS_CHECKPOINT: 1=开 / 0=关]" "$SYS_CHECKPOINT")"
    FIT_SPARE_MB="$(ask_num "预检安全余量 MB [G9_FIT_SPARE_MB]" "$FIT_SPARE_MB")"
    FIT_EXTRA_MB="$(ask_num "预检额外余量 MB [G9_FIT_EXTRA_MB]" "$FIT_EXTRA_MB")"
    R4="$(ask "2D 权重 4-bit 重排 [G9_R4: 0=关 / 1=开]" "$R4")"
    REASONING_EFFORT="$(ask "默认思考深度 [default/off/low/high/xhigh]" "$REASONING_EFFORT")"
    SLOTS="$(ask_num "并发槽位 [SLOTS]" "$SLOTS")"
    save_conf
    if is_running; then
        docker exec "$CONTAINER_NAME" sh -c 'printf "%s\n" "$1" > /tmp/.ruby_reasoning_effort' _ "$REASONING_EFFORT" >/dev/null 2>&1 || true
    fi
    echo "✔ 配置已保存到 $CONF（除思考深度可热生效外，其余参数重启服务生效）"
}

main_menu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        echo
        echo "╔══════════════════════════════════════════════════╗"
        echo "║   MI50 16GB  Qwen4-35B-A3B  Ruby 定制版启动器    ║"
        echo "╚══════════════════════════════════════════════════╝"
        show_status_banner
        echo "当前配置："
        echo "  模型    : $MODEL"
        echo "  目录    : $MODEL_DIR"
        echo "  上下文  : $CTX  |  KV=$KV  |  KV_HOST=$KV_HOST (slots=$KV_SLOTS)"
        echo "  MTP     : depth=$MTP  |  gap=$MTP_GAP  |  PCHUNK=$PCHUNK  |  V3=$GEMM_V3  |  NC=$MMQ_NC  |  PREWARM=$PREWARM_NGRAM  |  SYS_CKPT=$SYS_CHECKPOINT"
        echo "  思考深度: $REASONING_EFFORT  (可选: default / off / low / high / xhigh)"
        echo "  监听    : ${HOST}:${PORT}  (本机 http://127.0.0.1:${PORT}/)"
        vram_line
        ram_line
        echo
        echo "────────────────────────────────────────────────────"
        echo " 1) 🎯 切换上下文预设 (64K / 80K / 128K / 256K / 512K)"
        echo " 2) ⚡ MTP 投机解码设置 (depth / gap)"
        echo " 3) 🧠 思考深度档位 ($REASONING_EFFORT: default/off/low/high/xhigh)"
        echo " 4) ⚙️  编辑高级参数"
        echo " 5) 📦 选择模型"
        echo
        echo " 6) 🚀 启动 Ruby 服务"
        echo " 7) 🔄 重启 Ruby 服务"
        echo " 8) 🛑 停止 Ruby 服务"
        echo
        echo " 9) 📜 查看实时日志 (Ctrl+C 返回)"
        echo "10) 📊 查看详细状态与显存指标"
        echo "11) 🔍 查看完整 docker run 命令"
        echo "12) 🌐 打开内置 WebUI (http://127.0.0.1:${PORT}/)"
        echo "13) 📈 打开 1s 实时监控面板 (http://127.0.0.1:${PORT}/monitor)"
        echo "14) 💬 终端内直接试聊 (Ruby 内置 chat)"
        echo
        echo " 0) 退出"
        echo "────────────────────────────────────────────────────"
        printf "请选择: "
        if ! IFS= read -r choice; then echo; echo "再见"; exit 0; fi
        case "$choice" in
            1)  preset_menu;          pause_screen ;;
            2)  mtp_menu;             pause_screen ;;
            3)  effort_menu;          pause_screen ;;
            4)  edit_params_menu;     pause_screen ;;
            5)  select_model_menu;    pause_screen ;;
            6)  start_server || true; pause_screen ;;
            7)  start_server || true; pause_screen ;;
            8)  stop_server;          pause_screen ;;
            9)  echo "按 Ctrl+C 返回菜单..."; docker logs -f --tail 80 "$CONTAINER_NAME" || true; pause_screen ;;
            10) show_status;          pause_screen ;;
            11) build_cmd; echo; printf "%q " "${DOCKER_CMD[@]}"; echo; pause_screen ;;
            12) open_webui;           pause_screen ;;
            13) open_monitor;         pause_screen ;;
            14) docker exec -it "$CONTAINER_NAME" chat || true; pause_screen ;;
            0)  echo "再见"; exit 0 ;;
            *)  echo "⚠ 无效选择"; sleep 1 ;;
        esac
    done
}

if (( $# == 0 )); then
    main_menu
else
    case "$1" in
        start)   start_server ;;
        stop)    stop_server ;;
        restart) start_server ;;
        status)  show_status ;;
        logs)    docker logs -f --tail 80 "$CONTAINER_NAME" ;;
        cmd)     build_cmd; printf "%q " "${DOCKER_CMD[@]}"; echo ;;
        check)   preflight && echo "✔ 预检通过，可执行 start" ;;
        diagnose)
            echo "当前配置 CTX=$CTX PCHUNK=$PCHUNK KV=$KV HOST_KV=$KV_HOST MTP=$MTP GAP=$MTP_GAP PREWARM=$PREWARM_NGRAM"
            grep -E '^(MemAvailable|MemFree|SwapFree):' /proc/meminfo
            prewarm_ngram stats
            if is_running; then
                echo "运行容器实际参数"
                docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER_NAME" |
                  grep -E '^(MODEL|CTX|KV|SLOTS|MTP|MMPROJ|G9_(KV_HOST|KV_SLOTS|PCHUNK|PLE|TUNE|MTP_GAP|MTP_VOCAB|GEMM_V3|MMQ_NC|CKPT_VRAM|SYS_CHECKPOINT|ATTN_NCH|QSA_QG|VISION_GPU|VISION_WHOLE|PF_MIN))=' | sort
                docker exec "$CONTAINER_NAME" sha256sum /usr/local/bin/g9-server
            else
                echo "容器未运行"
            fi ;;
        prewarm) prewarm_ngram 1 ;;
        64k|80k|128k|256k|512k)
            apply_preset "$1" || exit 1
            if [[ "${2:-}" == "restart" || "${2:-}" == "start" ]]; then start_server; fi
            ;;
        effort|think)
            if [[ -z "${2:-}" ]]; then
                echo "用法: $0 effort <default|off|low|high|xhigh>" >&2
                exit 1
            fi
            apply_effort "$2" || exit 1
            if [[ "${3:-}" == "restart" ]]; then start_server; fi
            ;;
        *)
            echo "用法: $0 [start|stop|restart|status|logs|cmd|check|diagnose|prewarm|64k|80k|128k|256k|512k|effort <档位>]"
            echo "不带参数直接运行即可打开交互式菜单。"
            exit 1
            ;;
    esac
fi
