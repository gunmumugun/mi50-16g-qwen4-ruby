# GSQ-RCO 旧模型部署与切换

v1.3.0 保留原模型的两分片加载方式。已安装旧模型可直接使用原配置。首次使用请按下文第三节准备原模型、Engram 和对应的 MTP，按[新版首页](../README.md)安装镜像与 v1.3.0 附件，跳过推荐版模型转换。在 v1.3.0 仓库根目录执行下列命令。

```bash
cp -n ruby-qwen4.gsq-rco.conf.example ruby-qwen4.gsq.conf
# 编辑 ruby-qwen4.gsq.conf，填写 MODEL_DIR 和第一分片名。仅本机使用请设置 HOST="127.0.0.1"。
export RUBY_QWEN4_CONF="$PWD/ruby-qwen4.gsq.conf"
./scripts/ruby-qwen4-launcher.sh check && ./scripts/ruby-qwen4-launcher.sh restart
```

请在同一终端使用此配置。切换会中断当前请求。不要混用独立 PLE、推荐版调优表和 GSQ-RCO 分片。

---

**以下为 [v1.1.1](https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/tag/v1.1.1) 历史部署手册。第四节起的命令与默认配置文件名仅适用于 v1.1.1 源码目录。**

# MI50 16GB (gfx906) 运行 Qwen4-35B-A3B：Ruby 16GB 解封版 + 内置 WebUI

> **首次安装**　下载 [v1.1.1 源码包、g9-server 和 SHA256SUMS](https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/tag/v1.1.1)。按第三节准备锁定的镜像和两个模型分片，按第四节安装。详见[更新记录](../CHANGELOG.md)。
>
> **旧版升级**　保留模型和原有 `ruby-qwen4.conf`，更新源码和 **v1.1.1 的 g9-server**，按第四节校验附件并设置执行权限。旧配置中的分块值会覆盖默认值。使用 256K 内存 KV 时，先备份配置，再运行 `./scripts/ruby-qwen4-launcher.sh 256k` 写入新预设，或手动修改第一节列出的五项。运行 `./scripts/ruby-qwen4-launcher.sh check` 通过后再执行 `./scripts/ruby-qwen4-launcher.sh restart`。

在**单张 16GB AMD Instinct MI50 / Radeon Pro VII / Radeon VII（`gfx906`）** 上，以 **256K 上下文** 流畅跑通 **Qwen4-35B-A3B (`GSQ-RCO-IQ3_XXS`)**，实测解码速度 **120–136 tok/s**（对比优化后的 Vulkan `llama.cpp` 提升 **2.0–2.4×**），并集成单端口离线 WebUI + OpenAI 兼容 API（浏览器直达对话 + 支持 Open WebUI / IDE 插件接入）。

> **为什么需要这个仓库？**
> - 上游 [`G0ldd1/ruby-gfx906`](https://github.com/G0ldd1/ruby-gfx906) 对 `gfx906` 的 Qwen4 优化极强，但其官方 `src/core/fit.cpp` 启动预检硬编码按 `CHUNK=1024` 预留 `2.4 GB` 显存缓冲，导致官方标注「1×16GB 装不下 Qwen4」，即使强行开 `KV=q8_0` 也被锁死在 `12K` 上下文且无法启用 `G9_KV_HOST=1`。
> - 本项目通过 10 行精准补丁 [`patches/fit-16gb.patch`](../patches/fit-16gb.patch) 让预检对齐各预设的 `G9_PCHUNK`，在 16GB 显存上直接解封 **64K–80K 纯显存 KV** 和 **128K–512K 内存 KV**；同时在容器内附带轻量离线 WebUI + 零缓冲 SSE 反代，解决 Ruby 原生无网页界面的痛点。

---

## 一、实测性能（单卡 16GB Radeon Pro VII / MI50）

实测平台：Ubuntu 24.04.4 LTS（Linux 7.0） · Intel Xeon E5-2698B v3（16C/32T） · 32GB DDR4 · Radeon Pro VII 16GB（`0x1002:0x66a1`, `gfx906`）  
实测模型：`Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated`（已打 `2026-12-07` 新版 MTP 补丁，GPU 权重 14.55 GB + CPU 端 Q8_0 Engram 表 20.27 GiB）

### v1.1.1 显存回收与预填充

128K 和 256K 内存 KV 预设采用 `PCHUNK=768`、`CKPT_VRAM=0`、`ATTN_NCH=65`、`QSA_QG=64`、`KV_SLOTS=4096`。64K、80K、512K 的分块大小保持不变。

本机 256K Host-KV 对照结果如下。两组同时调整了分块与显存配置，其他机器的可用显存会随桌面负载变化。

| 指标 | 原配置 512 | 新配置 768 |
| --- | ---: | ---: |
| 701 token 预填充 | 674.2 tok/s | 733.2 tok/s（+8.8%） |
| 5,631 token 预填充 | 720.8 tok/s | 759.5 tok/s（+5.4%） |
| 整卡空闲显存 | 105.1 MB | 205.0 MB |

新版将检查点转存到主机锁页内存，增加主机内存占用。将 `CKPT_VRAM` 设为 1 可在每个槽位保留一份显存快照。q8_0 KV 跳过未使用的 scores 缓冲，Host-KV 的 `KV_SLOTS` 下限降至 1024。显存紧张时可将 `PCHUNK` 调回 512。

### v1.1.0 新输入的预填充速度

下表比较两套配置，使用 16GB Radeon Pro VII、`q8_0` KV、`MTP=2` 和 `MTP_GAP=4`。pp 表示输入长度档位，聊天模板会增加实际 token 数。256K 是上下文容量。以 pp4096 为例，吞吐提高约 33%，显存多用约 0.30 GB。

| 模式与参数 | `pp128` | `pp512` | `pp1024` | `pp2048` | `pp4096` | 显存占用 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `64k` 基线 (`PCHUNK=128`) | 472.9 t/s | 518.2 t/s | 524.4 t/s | 490.9 t/s | — | 16.76 / 17.16 GB |
| **`64k` 优化 (`PCHUNK=256 + V3=0 + NC=8`)** | **566.0 t/s** | **601.6 t/s** | **634.4 t/s** | **611.2 t/s** | — | 16.87 / 17.16 GB |
| `256k` 基线 (`PCHUNK=128`) | — | 519.9 t/s | 522.2 t/s | 516.9 t/s | 533.5 t/s | 16.26 / 17.16 GB |
| **`256k` 优化 (`PCHUNK=512 + V3=0 + NC=8`)** | **585.6–589.4 t/s** | **672.2–675.1 t/s** | **698.4–702.3 t/s** | **694.2–702.2 t/s** | **710.2 t/s** | **16.56 / 17.16 GB** |

复测时，三条各含 4,220 个新 token 的输入中位数为 **700.52 tok/s**。10,205 和 19,990 个新 token 的单次结果为 712.80 和 713.89 tok/s。实际速度受上下文长度、内容和页缓存影响。

### 重复使用长系统提示

相同的系统提示和工具定义放在开头，每次只改用户提问。默认启用 Ruby 自带的系统检查点。共同前缀至少 256 个 token 且满足引擎条件时，后续请求有机会复用。可在 API 响应中查看 `timings.cache_n`。

本机两组首次预填充都约 7.4 秒。后续换问题两次，对照组未复用，耗时 7,417 和 7,446 毫秒。启用检查点的测试组两次均复用 5,255 个 token，耗时 **97 和 106 毫秒**。该组还调整了 MTP 差值阈值和专家分组，结果仅代表这组请求。分块变化可能影响输出格式。代码、中文说明和数学题的 Decode 对照未显示一致提升，保留原有解码默认值。

### 历史解码对比（调整预填充分块前）

| 运行方案 | 上下文 | 实际显存 | 锁页内存 KV | 思考推理 (`temp=0`) | 代码含思考 (`temp=0`) | 代码关思考 (`temp=0`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `llama.cpp` Vulkan `vk-opt` (`draft=1`) | 96K | 15.83 / 15.98 GiB | — | 62.46 t/s | 55.42 t/s | — |
| `llama.cpp` Vulkan `vk-opt` (`draft=2`) | 96K | 15.85 / 15.98 GiB | — | 64.86 t/s | 64.94 t/s | 66.38 t/s |
| Ruby 官方未改版 (`MTP=3, gap=4`) | 12K | 15.91 / 17.16 GB | 0 | 130.59 t/s | 134.35 t/s | 135.70 t/s |
| **本方案 · 纯显存 KV (`64k`)** | **64K**（最高 **80K**） | 16.76 / 17.16 GB | 0 | 109.19 t/s | — | 117.17 t/s |
| **本方案 · 内存 KV (`128k`)** | **128K** | **16.14 / 17.16 GB** | 1.9 GB | **119.97 t/s** | — | **123.03 t/s** |
| **本方案 · 内存 KV (`256k` 默认)** | **256K** | **16.24 / 17.16 GB** | 3.9 GB | **120.15 t/s** | — | **123.24 t/s** |

> 采样模式实测（`MTP=3, gap=4`）：`temperature=1.0` 思考约 **118.4 t/s**，`temperature=0.7` 代码约 **123.7 t/s**。

### MTP 深度对比（2026-12-14 实测，`256k` 内存 KV，`temperature=0`）

`MTP=2, GAP=0`（最多草拟 2 个 token，关闭差值阈值）在多数深度下反而快于 `MTP=3, GAP=4`，本仓库默认已切换为前者：

| 档位 | 实测输入 (`prompt_n`) | Prefill 速度 | Decode 速度 (`predicted_n`) | MTP 接受数/周期 | 对比 `MTP=3, GAP=4` Decode |
| :--- | ---: | ---: | ---: | ---: | ---: |
| 短代码 | 34 | 171.9 tok/s | **135.4 tok/s** (800) | 1.60 | 134.3 tok/s (+1.1) |
| 4K | 4,217 | 504.0 tok/s | **122.1 tok/s** (256) | 1.32 | 116.6 tok/s (+5.5) |
| 16K | 16,572 | 509.7 tok/s | **125.8 tok/s** (256) | 1.45 | 121.3 tok/s (+4.5) |
| 32K | 33,121 | 486.7 tok/s | **122.3 tok/s** (256) | 1.35 | 121.5 tok/s (+0.8) |
| 64K | 65,640 | 435.3 tok/s | 117.6 tok/s (256) | 1.43 | 118.6 tok/s (-1.0) |
| 128K | 131,310 | 387.8 tok/s | 105.6 tok/s (256) | 0.98 | 112.1 tok/s (-6.5) |
| 200K | 205,048 | 362.8 tok/s | **103.8 tok/s** (256) | 1.15 | 前轮 240K 测得 101.3 tok/s |

> 128K 深度下 `MTP=3, GAP=4` 仍占优；若主要在 128K 附近长上下文使用，可在配置中改回 `MTP="3"`、`MTP_GAP="4"`。

---

## 二、适用环境与硬件要求

| 组件 | 最低要求 | 推荐配置 | 说明 |
| :--- | :--- | :--- | :--- |
| **GPU** | 单张 **16GB `gfx906`**（MI50 16GB / Radeon Pro VII / Radeon VII） | 同左（若 32GB MI50 同样可用，显存更宽裕） | 需 Linux 内核正常加载 `amdgpu` 且存在 `/dev/kfd`、`/dev/dri/renderD*`。**宿主机无需安装 ROCm**（容器自带 ROCm 7.14）。若用作桌面亮机卡，建议桌面显存占用 < 1 GiB。 |
| **CPU** | 支持 **AVX** 的 x86-64 处理器（建议 ≥ 8 核） | 支持 **AVX2** 的 12–16 核 CPU（如 Xeon E5 v3+ / Ryzen） | CPU 负责 `token_embd` 和 20GB/11.5GB Engram 表的按行查表反量化。本仓库 Release 二进制若以 `RUBY_PORTABLE=OFF`（Haswell/AVX2）编译，需 AVX2；老 CPU 请自行用 `RUBY_PORTABLE=ON` 重编。 |
| **内存 (RAM)** | **24 GB**（配 `IQ4_NL` 11.5 GB Engram 表） | **32 GB+**（配 `Q8_0` 20.3 GB Engram 表 + 256K Host KV） | Qwen4 的 n-gram（Engram）表常驻系统内存 page cache。32GB 内存下：配 `Q8_0` 表稳跑 **256K**（锁页 KV 占 3.9 GB）；换 `IQ4_NL` 表（11.5 GB）可稳跑 **512K**。 |
| **硬盘** | **55 GB** 可用空间（SSD 强烈建议） | **NVMe / SATA SSD**（模型 ~35 GB + Docker 镜像 ~10 GB） | 机械硬盘或慢速 U 盘冷启动读取 Engram 表会严重拖慢首轮预填充。 |
| **操作系统** | Ubuntu 22.04 / 24.04 或任意现代 Linux 发行版（Kernel ≥ 6.1） | Ubuntu 24.04 LTS + Docker Engine | 仅需安装 Docker，当前用户加入 `docker`、`video`、`render` 用户组。 |

---

## 三、外部资源下载（仓库不重复上传，请按需下载）

### 1. 基础 Docker 镜像（必需，压缩约 1.92 GiB）
- 上游项目：[G0ldd1/ruby-gfx906](https://github.com/G0ldd1/ruby-gfx906)
- 拉取命令（**已锁定实测通过的镜像 digest**，启动器与编译脚本默认都使用它）：
  ```bash
  docker pull ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993
  ```
> [!IMPORTANT]
> 不要随手换成 `:latest`。`bin/g9-server` 动态链接镜像内 ROCm 7.14 / `libLLVM.so.23.0git` 的精确版本，上游镜像更新后预编译二进制可能找不到 `.so`，`patches/fit-16gb.patch` 也可能因源码变动而无法应用。如确需尝试新版：`IMAGE=ghcr.io/g0ldd1/ruby-gfx906:latest ./scripts/build-g9-server.sh` 重新编译，并以同样的 `IMAGE=` 运行启动器。

下载模型前先装好宿主机基础工具与 HuggingFace 命令行工具（国内网络可加 `export HF_ENDPOINT=https://hf-mirror.com`）。全新 Ubuntu 先补齐依赖：
```bash
sudo apt update && sudo apt install -y git wget curl python3 python3-venv
python3 -m venv ~/.venv-hf && source ~/.venv-hf/bin/activate
pip install -U "huggingface_hub[cli]"
export MODELS=/path/to/your/qwen4-models   # 与 ruby-qwen4.conf 中的 MODEL_DIR 一致
mkdir -p "$MODELS"
```

### 2. Qwen4-35B-A3B 模型本体（选其一，约 14.5 GiB）
- **去审查版（本方案实测款）**：[`SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF`](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF)
  - 下载：`Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf`（14.47 GiB）
    ```bash
    hf download SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF \
      Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf --local-dir "$MODELS"
    ```
- **官方原版量化**：[`ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF`](https://huggingface.co/ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF)
  - 下载：`Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf`

### 3. Engram（Per-Layer Token Embedding）第二分片（必需，与模型放同目录）
> 注意：Ruby 与 `llama.cpp` 会自动查找同目录下对应的 `*-00002-of-00002.gguf`，可将下载好的 ngram 文件软链接成对应的 `00002` 文件名！
- **高精度 `Q8_0` 版（20.27 GiB，推荐 32GB+ 内存）**：  
  [`ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF`](https://huggingface.co/ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF) → `ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf`
- **省内存 `IQ4_NL` 版（11.5 GB，推荐 24GB 内存或想跑 512K 上下文）**：  
  [`Abiray/Qwen4-35B-A3B-GSQ-RCO-Uncensored-abliterated-GGUF`](https://huggingface.co/Abiray/Qwen4-35B-A3B-GSQ-RCO-Uncensored-abliterated-GGUF) → `ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf`（或 [`unsloth/Qwen4-35B-A3B-GGUF`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) 中的 `engram/`）

创建软链接示例（**必须在模型目录内、用相对路径**）：
```bash
hf download ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf --local-dir "$MODELS"
mv "$MODELS/ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf" "$MODELS/"
cd "$MODELS"
ln -sf Qwen4-35B-A3B-ngram-Q8_0.gguf \
  Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00002-of-00002.gguf
# 若用的是官方原版模型（非 abliterated），第二分片名对应改为：
# ln -sf Qwen4-35B-A3B-ngram-Q8_0.gguf \
#   Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00002-of-00002.gguf
```
> 原则：第二分片文件名 = 第一分片文件名把 `00001` 换成 `00002`，必须与你下载的模型版本（abliterated / 原版）一致，否则找不到第二分片。
> [!WARNING]
> 容器只挂载 `MODEL_DIR`（只读映射为 `/models`）。**绝对路径软链接**（如 `ln -s /data/xxx.gguf ...`）或指向目录外的软链接在容器内会失效，表现为找不到第 2 分片。`./scripts/ruby-qwen4-launcher.sh check` 会自动检测这种情况。

### 4. 2026-12-07 新版 MTP 投机头（强烈推荐，速度提升显著）
Qwen 在 2026-12-07 更新了 MTP 权重（commit `e45bb9529f2e`），老版 GGUF 内置的是旧头。**注意：2026-12-14 后从 SC117 / ISTA-DASLab 新下载的 IQ3_XXS 模型已包含新版 MTP，可直接跳过本节**；只有旧文件才需要下面的补丁。**二选一**：
- **方式 A（推荐，不额外占 16GB 显存）**：给原 GGUF 原地打 465 MB 增量补丁（仍为 Q4_K 464 MiB）
  - 去审查版补丁：[`SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF`](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF) → `mtp_patch/apply_mtp_patch.py` + `mtp_patch/IQ3_XXS-mtp-20261207.bin`
  - 原版补丁：[`ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF`](https://huggingface.co/ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF) → `mtp-patch/patch_mtp.py` + `mtp-patch/mtp-patch-20261207.bin` + `mtp-patch/mtp-patch-20261207.json`（三个文件缺一不可，缺 JSON 补丁脚本会报错）
  - 打补丁命令：
    ```bash
    hf download SC117/Qwen4-35B-A3B-abliterated-GSQ-RCO-GGUF \
      mtp_patch/apply_mtp_patch.py mtp_patch/IQ3_XXS-mtp-20261207.bin --local-dir "$MODELS"
    cd "$MODELS"
    python3 mtp_patch/apply_mtp_patch.py \
      --src Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-abliterated-00001-of-00002.gguf \
      --patch mtp_patch/IQ3_XXS-mtp-20261207.bin \
      --in-place
    ```
    > 建议先备份原 GGUF 或确认磁盘有足够空间；补丁后启动日志应出现 `MTP head: built-in | depth 2`（当前默认深度）。
- **方式 B（免改原文件，但多占 ~410 MiB 显存）**：直接把独立 Q8_0 MTP 文件放到模型同目录，Ruby 会自动识别加载  
  [`Goldd1/Qwen4-35B-A3B-MTP-GGUF`](https://huggingface.co/Goldd1/Qwen4-35B-A3B-MTP-GGUF) → `mtp-Qwen4-35B-A3B-1207-Q8_0.gguf`（873 MiB）

---

## 四、从零开始完整部署步骤

### Step 1：安装 Docker，确认 GPU 驱动与权限
```bash
# 安装 Docker Engine（已安装可跳过；也可按 https://docs.docker.com/engine/install/ubuntu/ 手动安装）
curl -fsSL https://get.docker.com | sudo sh

# 确认 /dev/kfd 存在且显卡厂商为 AMD (0x1002)
ls -l /dev/kfd /dev/dri/renderD*
cat /sys/class/drm/card*/device/vendor

# 将当前用户加入所需用户组（首次设置后需注销并重新登录）
sudo usermod -aG docker,video,render "$USER"
```
> Ubuntu 22.04+/24.04 自带的 `amdgpu` 内核驱动即可，**不需要**在宿主机安装 ROCm 或 `amdgpu-dkms`。

### Step 2：克隆本仓库并拉取 Ruby 基础镜像

如果已解压 v1.1.1 的 **Source code**，进入项目根目录后从 `chmod` 开始。
```bash
git clone --branch v1.1.1 https://github.com/gunmumugun/mi50-16g-qwen4-ruby.git
cd mi50-16g-qwen4-ruby
chmod +x scripts/*.sh webui/entrypoint.sh webui/proxy.py
docker pull ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993
```

### Step 3：获取 16GB 解封定制版 `bin/g9-server`（二选一）
- **方式 A**　下载并校验 v1.1.1 预编译文件。以下命令会在校验通过后替换旧文件。
  ```bash
  (
    set -e
    mkdir -p bin
    tmpdir=$(mktemp -d bin/download.XXXXXX)
    for f in g9-server SHA256SUMS; do
      wget -O "$tmpdir/$f" "https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/download/v1.1.1/$f"
    done
    (cd "$tmpdir" && sha256sum -c SHA256SUMS)
    chmod +x "$tmpdir/g9-server"
    mv -f "$tmpdir/g9-server" "$tmpdir/SHA256SUMS" bin/
    rmdir "$tmpdir"
  )
  ```
  > v1.1.1 的 `g9-server` SHA256 为 `8f90b9c220292c4bcd335c50cb5ab79ae8203f7d846979d10e480e0eca1ed1dc`。
  >
  > 预编译版以 `RUBY_PORTABLE=OFF` 在 Haswell（Xeon E5 v3）上编译，CPU 部分使用 AVX2/FMA 指令：需 Intel Haswell / AMD Zen 及更新的 CPU，并且必须配合上面锁定 digest 的镜像使用。更老的 CPU（如 Ivy Bridge / AMD FX）请用方式 B 并加 `RUBY_PORTABLE=ON`。
- **方式 B（从源码一键复现编译，约 15–20 分钟）**：利用官方镜像内自带的 ROCm 7.14 + Clang + Ninja 自动打补丁并编译（无需宿主机安装 ROCm）：
  ```bash
  ./scripts/build-g9-server.sh
  # 如需兼容无 AVX2 的老 CPU，请改为：
  # RUBY_PORTABLE=ON ./scripts/build-g9-server.sh
  ```
  > 注：前 329 个目标多核约 2–3 分钟完成；第 330 个目标 `src/kernels/mv.hip` 为单文件巨型 HIP 模板，LLVM AMDGPU 后端只能单核编译，约需 10–20 分钟，属正常现象。

### Step 4：准备模型与配置
```bash
test -e ruby-qwen4.conf || cp ruby-qwen4.conf.example ruby-qwen4.conf
# 编辑 ruby-qwen4.conf，将 MODEL_DIR 改成模型所在目录的绝对路径。
# MODEL 必须填实际第 1 分片文件名。使用 ISTA-DASLab 原版时改为
# MODEL="Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf"

# 环境预检（检查 Docker 权限、curl、GPU 设备、bin/g9-server、WebUI 文件、模型与 Engram 分片及软链接）
./scripts/ruby-qwen4-launcher.sh check
```

#### 分块、系统提示和 Engram 缓存

| 预设 | 64K | 80K | 128K | 256K | 512K |
| --- | ---: | ---: | ---: | ---: | ---: |
| `PCHUNK` | 256 | 128 | 768 | 768 | 256 |

- 切换预设时会保存对应的分块大小。默认 `GEMM_V3="0"`、`MMQ_NC="8"`。如果桌面占用较多显存，可先尝试减小 `PCHUNK`。
- `SYS_CHECKPOINT="1"` 对应 `G9_SYS_CHECKPOINT=1`。设为 `"0"` 并重启可关闭系统提示检查点。
- 新二进制会请求 Linux 回收已完整拷入显存的权重页，保留 CPU 查表用的两类嵌入。需要保留原权重缓存时，在 `EXTRA_ENV` 中追加 `G9_KEEP_WEIGHT_CACHE=1`，多个变量用空格分隔。
- `PREWARM_NGRAM="1"` 在服务就绪后低优先级预热第二分片，宿主机需要 Python 3.8+。脚本按 4 MiB 分块检查缺页并按缺页计数。可用内存接近 2.5 GiB 或空闲内存接近 1.25 GiB 时停止，实际驻留率随系统负载变化。
- 设置 `PREWARM_NGRAM="0"` 可关闭自动预热。随时执行 `./scripts/ruby-qwen4-launcher.sh prewarm` 可手动启动，默认日志为 `~/.cache/ruby-qwen4/prewarm.log`。设置了 `XDG_CACHE_HOME` 时使用该目录。启动器的 `stop` 会终止预热。

### Step 5：一键启动并打开 WebUI
```bash
# 命令行直接启动（默认 256K 内存 KV + MTP=2, gap=0，监听 0.0.0.0:18082）
./scripts/ruby-qwen4-launcher.sh start

# 或不带参数运行，打开交互式 TUI 菜单
./scripts/ruby-qwen4-launcher.sh
```

就绪后：
- **浏览器直接对话**：打开 `http://127.0.0.1:18082/`（内置离线 WebUI，支持思考折叠、Markdown/代码块复制、思考深度切换与实时速度/硬件摘要）
- **1 秒实时监控面板**：打开 `http://127.0.0.1:18082/monitor`（每 1 秒刷新 Decode 速度、GPU 占用、显存占用、GPU 温度、功耗、CPU 占用与 90 秒实时折线图）
- **OpenAI API 接口**：`http://127.0.0.1:18082/v1`（Open WebUI 容器内填 `http://host.docker.internal:18082/v1`；**Linux 下**需给 Open WebUI 容器加 `--add-host=host.docker.internal:host-gateway` 才能解析该域名，或直接填宿主机局域网 IP）
- **一键切换上下文档位**：
  ```bash
  ./scripts/ruby-qwen4-launcher.sh 64k restart    # 64K 纯显存 KV
  ./scripts/ruby-qwen4-launcher.sh 80k restart    # 80K 纯显存 KV（16GB 极限）
  ./scripts/ruby-qwen4-launcher.sh 128k restart   # 128K 内存 KV
  ./scripts/ruby-qwen4-launcher.sh 256k restart   # 256K 内存 KV（默认推荐）
  ./scripts/ruby-qwen4-launcher.sh 512k restart   # 512K 内存 KV（建议配 IQ4_NL 表或 48GB+ 内存）

  # 一键热切换思考深度档位（支持 default / off / low / high / xhigh，运行中无需重启立即生效）
  ./scripts/ruby-qwen4-launcher.sh effort low
  ./scripts/ruby-qwen4-launcher.sh effort xhigh
  ./scripts/ruby-qwen4-launcher.sh effort off
  ```

---

## 五、给 AI 助手的一键部署指引（Agent-Friendly Playbook）

如果你把本仓库交给另一个 AI 编程助手（Antigravity / Claude Code / Cursor / Codex）帮你自动部署，AI 可直接按以下确定性流程执行：

1. **环境预检**：
   - 检查 `/dev/kfd`、`/dev/dri/renderD*`、`docker info`、`free -h`、显卡显存 `/sys/class/drm/card*/device/mem_info_vram_total`（应 ≥ 16 GiB）。
   - 确认没有其他进程占用显存（如旧的 `llama-server` / `ollama` / `comfyui`）。
2. **拉取镜像与就位 `bin/g9-server`**：
   - 先给脚本加执行权限：`chmod +x scripts/*.sh webui/entrypoint.sh webui/proxy.py`。
   - 执行 `docker pull ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993`（不要用 `:latest`）。
   - 检查本仓库 GitHub Releases 是否有匹配架构的 `g9-server`；有则下载到 `bin/g9-server` 并用 `SHA256SUMS` 校验 + `chmod +x`；CPU 不支持 AVX2 或无 Release 时运行 `./scripts/build-g9-server.sh` 自动编译（老 CPU 加 `RUBY_PORTABLE=ON`）。
3. **定位或下载模型**：
   - 询问用户已有模型路径，或协助从 HuggingFace 下载 Part 1（`GSQ-RCO-IQ3_XXS`）+ Engram（`Q8_0` 或 `IQ4_NL`）并建好 `*-00002-of-00002.gguf` 软链接。
   - 若原 GGUF 未打 2026-12-07 MTP 补丁，使用 `apply_mtp_patch.py --in-place` 升级（旧头接受率低，可先关闭 MTP 或减小深度）。
4. **写入配置并启动**：
   - 生成 `ruby-qwen4.conf`（设好 `MODEL_DIR`、`MODEL`，16GB 卡默认使用 `256k` 预设：`CTX=262144, KV=q8_0, KV_HOST=1, KV_SLOTS=4096, PCHUNK=768, CKPT_VRAM=0, ATTN_NCH=65, QSA_QG=64, GEMM_V3=0, MMQ_NC=8, PREWARM_NGRAM=1, SYS_CHECKPOINT=1, FIT_SPARE_MB=128, FIT_EXTRA_MB=128, R4=0, MTP=2, MTP_GAP=0`）。
   - 执行 `./scripts/ruby-qwen4-launcher.sh check`，全部通过后执行 `./scripts/ruby-qwen4-launcher.sh start`。
5. **端到端验收**：
   - `curl --noproxy '*' -sf http://127.0.0.1:18082/health` 返回 `{"status":"ok"}`。
   - `curl --noproxy '*' -sI http://127.0.0.1:18082/` 返回 `200 OK` 且 `Content-Type: text/html`。
   - 向 `http://127.0.0.1:18082/v1/chat/completions` 发送一条流式测试请求，确认收到 `data: [DONE]` 与 `timings.predicted_per_second` > 100 tok/s。

---

## 六、常见问题排查

| 现象 | 原因与处理 |
| :--- | :--- |
| `check` 提示无法访问 Docker 守护进程 | 加入 `docker` 组后未重新登录；执行 `newgrp docker` 或注销重登。 |
| 容器立即退出，日志 `no /dev/kfd` / `Permission denied` | 宿主机 `amdgpu` 未加载，或用户不在 `video`/`render` 组。 |
| 日志 `error while loading shared libraries: lib*.so` | 运行镜像与编译 `g9-server` 时的镜像不一致；使用 README 中锁定的 digest，或用当前镜像重新编译。 |
| 启动即崩溃 `Illegal instruction` | CPU 不支持 AVX2/FMA，使用 `RUBY_PORTABLE=ON ./scripts/build-g9-server.sh` 重编。 |
| `fit:` 报显存不足 / 自动降低上下文 | 桌面或其他程序（`ollama`、`comfyui`、旧容器）占用显存；关闭后重试，或切换 `128k` 预设。80K 纯显存档位在亮机卡场景下可能放不下。 |
| 找不到第 2 分片 / n-gram 表 | 软链接为绝对路径或指向目录外，见第三节第 3 步警告。 |
| `curl` 访问 `127.0.0.1` 超时 | 系统设置了 HTTP 代理，加 `--noproxy '*'`。 |
| 速度只有 60–90 tok/s | GGUF 未打 2026-12-07 MTP 补丁（启动日志查看 `MTP head`），或首轮 Engram 表尚未进入 page cache（多跑几轮即恢复）。 |

> [!CAUTION]
> 默认监听 `0.0.0.0:18082` 且无鉴权，同一局域网内任何人都能调用。仅本机使用请在 `ruby-qwen4.conf` 中设 `HOST="127.0.0.1"`；需要局域网访问请设 `API_KEY`（内置 WebUI 不发送密钥，此时请用 Open WebUI 等客户端）。

---

## 七、项目文件结构与原理速览

```text
.
├── README.md                       # 完整文档与 AI 一键部署指引
├── CHANGELOG.md                    # 版本变更与测试说明
├── LICENSE                         # MIT（与上游 ruby-gfx906 一致）
├── NOTICE                          # 第三方声明（上游与模型许可）
├── ruby-qwen4.conf.example         # 配置模板
├── patches/
│   ├── vram-reclaim.patch          # 检查点卸载、注意力缓冲与 Host-KV 槽数
│   ├── weight-cache-drop.patch      # 回收已上传 GPU 的权重页缓存
│   └── fit-16gb.patch              # 核心 10 行补丁：让 fit.cpp 读取 G9_PCHUNK / G9_FIT_SPARE_MB / G9_FIT_EXTRA_MB
├── scripts/
│   ├── build-g9-server.sh          # 一键利用官方容器 ROCm 7.14 重编 bin/g9-server
│   └── ruby-qwen4-launcher.sh      # 交互式菜单 + CLI 启动器（内置 64K~512K 预设 + check 环境预检）
├── webui/
│   ├── index.html                  # 纯离线单文件深色 WebUI（思考折叠、Markdown、思考深度切换、实时摘要）
│   ├── monitor.html                # 纯离线 1s 实时监控面板（Decode速度/GPU/显存/温度/功耗/CPU + 90s 趋势图）
│   ├── proxy.py                    # 零依赖 Python 透明反代 + 1s 硬件/推理遥测采集器（/api/telemetry）
│   └── entrypoint.sh               # 容器入口：同时拉起 proxy.py(:8080) 与 g9-server(:8081)
└── bin/
    └── g9-server                   # [GitHub Releases 产物，不进 git] 编译好的定制二进制
```

### 致谢
- Inference Engine: [`G0ldd1/ruby-gfx906`](https://github.com/G0ldd1/ruby-gfx906) (MIT License)
- Model & Quantization: Alibaba Qwen Team · ISTA-DASLab (GSQ-RCO) · SC117 · Unsloth
