# MI50 16GB · 换用 Qwen4 Uncensored IQ3_XXS，Ruby 定向量化后 Prefill 达 1000 tok/s

**[v1.3.0 推荐 / Recommended](https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/tag/v1.3.0)**　单卡 gfx906，默认 256K Host-KV，带离线 WebUI、监控和 OpenAI 兼容接口。

| 模型方案 | 需要的文件 | 部署入口 |
| --- | --- | --- |
| **Qwen4-35B-A3B Uncensored · 推荐 / Recommended** | 本地转换的 IQ3_XXS 主模型 + 独立 IQ4_NL PLE 查找表 | [快速安装](#快速安装) · [配置](ruby-qwen4.conf.example) |
| **GSQ-RCO · 保留支持** | 原两分片方案，沿用 Q8_0 Engram 和原 MTP 配置 | [下载与切换说明](docs/GSQ-RCO.md) · [独立配置](ruby-qwen4.gsq-rco.conf.example) · [v1.1.1](https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/tag/v1.1.1) |

## Ruby 2.2.0 与图片输入

**[开启视觉](docs/VISION.md) · [排查首段延迟和 Prefill 波动](docs/PERFORMANCE.md) · [本版验证](benchmarks/v1.3.0.md)**

- 引擎更新到 [Ruby v2.2.0](https://github.com/G0ldd1/ruby-gfx906/releases/tag/v2.2.0)，包含 [#48 工具调用回放修复](https://github.com/G0ldd1/ruby-gfx906/issues/48)。另外应用 [#54 社区补丁](https://github.com/G0ldd1/ruby-gfx906/issues/54)，对齐纯文本与图文路径的分词，减少插图及下一轮重读。
- **默认纯文本**。推荐模型可额外运行 `./scripts/prepare-vision.sh`，在配置中设置 `MMPROJ="mmproj-BF16.gguf"` 并重启。内置网页支持上传图片，API 支持 image_url。图片编码走 CPU。
- 网页回传已有思考内容，监控分开显示流式首段和预填充耗时。用 `./scripts/ruby-qwen4-launcher.sh diagnose` 核对运行参数、程序哈希和 PLE 缓存。
- 从 [v1.2.0](https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/tag/v1.2.0) 升级可沿用已转换的主模型、PLE 和配置，更新启动器、WebUI 和完整二进制。镜像仍锁定原运行环境，服务程序由新版源码单独编译。

## v1.2.0 推荐模型的历史实测速度

单张 Radeon Pro VII 16GB（gfx906），Xeon E5-2698B v3，32 GB DDR4，Ubuntu 24.04.4。以下为 256K Host-KV、MTP=2、GAP=4 的新输入测试，速度单位为 tok/s。256K 是上下文容量。

| 任务 | 实际输入 token | Prefill | Decode |
| --- | ---: | ---: | ---: |
| 英文技术段落 pp1024 | 1,105 | **1003.78** | — |
| 英文技术段落 pp4096 | 4,177 | 995.04 | — |
| 单词循环，回复 OK | 701 | **1005.94** | — |
| 单词循环，回复 OK | 5,631 | **1008.48** | — |
| 合成日志 4K | 4,217 | 962.60 | 141.90 |
| 合成日志 64K | 65,640 | 603.98 | 124.24 |
| 合成日志 200K | 205,048 | 511.11 | 108.71 |

短输入取两次平均，日志每档一次。5,631 token 单词任务比 v1.1.1 的 759.5 tok/s 提高约 **32.8%**。模型、量化和分块等同时变化，无法拆出单项贡献。长输入速度随长度下降。日常推荐 128K 或 256K Host-KV，64K 纯显存档实测最低只剩 10.5 MB。

[完整性能对照表](benchmarks/README-performance.md) · [53 条原始记录](benchmarks/results.csv) · [复测方法](benchmarks/README.md)

## 如何让模型适配 Ruby

从 [benthecarman 的固定版本](https://huggingface.co/benthecarman/Qwen4-35B-A3B-uncensored-GGUF/tree/1ed97fb673601c5435008a3602231362153a6417) 取 **no-ple** 目录下的 IQ3_XXS 和 **ple** 目录下的 IQ4_NL。使用独立查找表可以让 Ruby 直接在主机侧映射并预热它。无需下载合并版，也无需给这套模型套用 GSQ-RCO 的 MTP 补丁。

[转换器](tools/convert.cpp) 按张量名、原类型和行宽选择格式，经 FP32 中间值重新量化。主模型共 911 个张量，改变 392 个，其余 519 个按原格式复制。

| 处理范围 | 数量 | 原格式 → Ruby 版 | 目的 |
| --- | ---: | --- | --- |
| indexer 的 Q、K | 22 | BF16 → Q8_0 | 压缩索引矩阵并保留 8 位精度 |
| hc_ffn_down_inject、hc_ffn_up、输出与 nextn 的 HC 头 | 86 | BF16 → Q6_K | 降低常驻权重占用 |
| 主干 0–39 层部分注意力投影、SSM 输出、HC 注意力、共享专家和 output.weight | 281 | Q8_0 → Q6_K | 减少稠密矩阵的存储和读取量 |
| 第 40 层内置 MTP 的 gate、up、down 专家 | 3 | Q4_0 → Q4_K | 匹配 Ruby 的 Q4_K 专家计算路径，字节数不变 |

主干路由专家仍用 IQ3_XXS，词嵌入、注意力 K/V 和 PLE 键值投影保留 Q8_0。主文件从 16,103,494,304 缩至 15,376,296,864 字节，节省约 **727 MB** 磁盘空间。重新量化有损，模型对照只测速度，未做系统精度评测。

**运行时配套调整**　128K 和 256K 采用 q8_0 Host-KV、PCHUNK=512、KV_SLOTS=1024、CKPT_VRAM=0、ATTN_NCH=32、QSA_QG=16。将 QSA 环形缓冲下限从 2048 调至 1040，并同步显存预估。加载后释放已拷入显存的权重页，后台预热独立 PLE。解码使用[实测调优表](tune/qwen4-iq3xxs.tune)，将 IQ3_XXS 512×2048 专家矩阵的 S 设为 8，MTP 词表设为 131072，深度阈值为 0.70/0.60。

## 快速安装

准备 Linux x86-64、可用的 amdgpu 驱动、/dev/kfd 和 /dev/dri 访问权限、Docker、Git、Bash、curl、Python 3、coreutils 和 util-linux。建议 32 GB 内存、SSD。两份输入加转换产物约 43 GB，建议模型目录至少留 50 GB，Docker 镜像和编译另留空间。本版附件面向实测的 AVX2 主机，CPU 指令集不同可在目标机重新编译。请先确认接受上游模型许可。Release 提供完整服务程序，模型单独下载。

在新目录安装，以下命令按顺序执行，校验失败请停止。

```bash
git clone --branch v1.3.0 https://github.com/gunmumugun/mi50-16g-qwen4-ruby.git ruby-130
cd ruby-130
chmod +x scripts/*.sh tools/*.sh webui/entrypoint.sh webui/proxy.py
docker pull ghcr.io/g0ldd1/ruby-gfx906@sha256:ac0454c9943185e5dc241c3e108701298e715657cad98b790fab84ac00f6b993
mkdir -p bin
url=https://github.com/gunmumugun/mi50-16g-qwen4-ruby/releases/download/v1.3.0
curl -fL --retry 3 "$url/g9-server" -o bin/g9-server
curl -fL --retry 3 "$url/SHA256SUMS" -o bin/SHA256SUMS
(cd bin && sha256sum -c SHA256SUMS && chmod +x g9-server)
```

也可下载 Release 的 Source code 解压并进入根目录，从 chmod 开始执行。自行编译服务可用 [build-g9-server.sh](scripts/build-g9-server.sh) 替代附件下载。该脚本会下载并校验 Ruby v2.2.0 源码，再在锁定镜像中应用五个补丁。

```bash
./scripts/prepare-ruby-model.sh
cp -n ruby-qwen4.conf.example ruby-qwen4.conf
./scripts/ruby-qwen4-launcher.sh check && ./scripts/ruby-qwen4-launcher.sh start
```

[准备脚本](scripts/prepare-ruby-model.sh) 会校验两个原文件的 SHA256，在锁定镜像内编译转换器，保留原件并拒绝覆盖已有输出。默认使用仓库的 models 目录，也可将绝对目录作为脚本第一个参数，并同步修改配置里的 MODEL_DIR。已有下列输入文件可直接放入该目录。若已有转换产物和配套 PLE，可跳过准备脚本，核对文件后直接配置。

| 文件 | 本次实测 SHA256 |
| --- | --- |
| Qwen4-35B-A3B-uncensored-IQ3_XXS-no-ple.gguf | `7559812c00f725aa7533ee3dfd4052375bfd4c976ac5263eb0d8e4cde73d90b7` |
| ple-Qwen4-35B-A3B-uncensored-IQ4_NL.gguf | `91283d432c64ba8dd1f8eaecdb0cf6cd63eb2e3d81520cdfcebf9bb7d41fa7d8` |
| Qwen4-35B-A3B-uncensored-IQ3_XXS-ruby-no-ple.gguf | `4e6459898fbeeca374eea5bcecce25b59e2188fec4457f0c533a1fc522584946` |

默认仅本机监听。等待 [健康检查](http://127.0.0.1:18082/health) 正常，打开 [WebUI](http://127.0.0.1:18082/) 或 [监控](http://127.0.0.1:18082/monitor)。API 基址为 `http://127.0.0.1:18082/v1`。后台预热完成后再测速。启动器支持 status、logs、prewarm、stop 和 restart。

## 升级和切换

现有 GSQ-RCO 用户可以继续使用原配置和分片。请保留旧目录，在新目录完成模型准备和预检。两个方案共用默认容器名，切换会中断请求。若同一目录已有旧配置，使用独立文件，后续命令在同一终端执行。

```bash
cp -n ruby-qwen4.conf.example ruby-qwen4.recommended.conf
export RUBY_QWEN4_CONF="$PWD/ruby-qwen4.recommended.conf"
./scripts/ruby-qwen4-launcher.sh check && ./scripts/ruby-qwen4-launcher.sh restart
```

返回默认配置可执行 `unset RUBY_QWEN4_CONF`，再预检并重启。[切回 GSQ-RCO](docs/GSQ-RCO.md) · [更新记录](CHANGELOG.md) · [Ruby 引擎上游](https://github.com/G0ldd1/ruby-gfx906) · [第三方说明](NOTICE)
