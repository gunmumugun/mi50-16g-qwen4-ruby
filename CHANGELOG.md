# 更新记录

## v1.3.0 · Ruby 2.2.0 与可选视觉

- 采用 Ruby v2.2.0 的工具调用回放修复，适配 16 GB 显存、检查点和权重页释放补丁。
- 单独合入 Nequrim 提交在上游 #54 的 vision-whole.patch，新增[图片输入](docs/VISION.md)、CPU 投影和三轮回归测试。
- 网页保留历史思考，收到首个增量立即刷新。监控区分实际流式首段与引擎预填充。
- 调整预热内存判断，新增 diagnose 与[测速说明](docs/PERFORMANCE.md)。纯文本仍为默认，保留 GSQ-RCO 独立配置。
- [验证结果与范围](benchmarks/v1.3.0.md)

## v1.2.0 (2026-12-21) · 推荐 / Recommended

- 新装默认使用 Qwen4 Uncensored IQ3_XXS 和独立 IQ4_NL PLE。新增固定输入校验、转换工具和解码调优表。
- 256K Host-KV 下 pp1024 平均 1003.78 tok/s，5,631 token 单词测试平均 1008.48 tok/s。[性能表及限制](benchmarks/README-performance.md)
- 保留 [GSQ-RCO 配置和旧版手册](docs/GSQ-RCO.md)，支持 RUBY_QWEN4_CONF 切换配置。升级时请勿覆盖原配置。
- QSA 环形缓冲下限调至 1040，显存预估同步更新。独立 PLE 和旧分片均支持预热，增加文件预检。推荐档采用 PCHUNK=512、MTP=2、GAP=4。

## v1.1.1 (2026-12-16)

128K 和 256K 内存 KV 预设采用 `PCHUNK=768`、`CKPT_VRAM=0`、`ATTN_NCH=65`、`QSA_QG=64`、`KV_SLOTS=4096`。64K、80K、512K 的分块大小保持不变。

本机 256K Host-KV 对照结果如下。两组同时调整了分块与显存配置，其他机器的可用显存会随桌面负载变化。

| 指标 | 原配置 512 | 新配置 768 |
| --- | ---: | ---: |
| 701 token 预填充 | 674.2 tok/s | 733.2 tok/s（+8.8%） |
| 5,631 token 预填充 | 720.8 tok/s | 759.5 tok/s（+5.4%） |
| 整卡空闲显存 | 105.1 MB | 205.0 MB |

新版将检查点转存到主机锁页内存，增加主机内存占用。将 `CKPT_VRAM` 设为 1 可在每个槽位保留一份显存快照。q8_0 KV 跳过未使用的 scores 缓冲，Host-KV 的 `KV_SLOTS` 下限降至 1024。显存紧张时可将 `PCHUNK` 调回 512。

保留模型和原有 `ruby-qwen4.conf`，更新源码和 **v1.1.1 的 g9-server**，按第四节校验附件并设置执行权限。旧配置中的分块值会覆盖默认值。使用 256K 内存 KV 时，先备份配置，再运行 `./scripts/ruby-qwen4-launcher.sh 256k` 写入新预设，或手动修改上述五项。运行 `./scripts/ruby-qwen4-launcher.sh check` 通过后再执行 `./scripts/ruby-qwen4-launcher.sh restart`。

新版 g9-server 的 SHA256 为 `8f90b9c220292c4bcd335c50cb5ab79ae8203f7d846979d10e480e0eca1ed1dc`。

## v1.1.0 (2026-12-16)

- **新输入预填充**　五档预设分别采用 256、128、512、512、256 的 `PCHUNK`，增加 `GEMM_V3=0`、`MMQ_NC=8`。256K Host-KV 的 pp4096 从 533.5 提升到 710.2 tok/s，显存用量从 16.26 增至 16.56 GB。
- **重复系统提示**　默认启用 `SYS_CHECKPOINT=1`。两次更换问题均复用 5,255 个 token，预填充从约 7.4 秒降至约 0.1 秒。首次请求仍需完整计算。测试组还修改了专家分组与 MTP 阈值，发布版沿用原有解码策略。详见 [README](README.md)。
- **权重页缓存**　加入 [weight-cache-drop.patch](patches/weight-cache-drop.patch)。本机主分片页缓存从约 14.46 GB 降至 0.04–0.06 GB。设 `EXTRA_ENV="G9_KEEP_WEIGHT_CACHE=1"` 可保留。构建脚本会依次检查并应用 `patches/*.patch`。
- **Engram 预热**　启动就绪后自动预热，也可以运行 `./scripts/ruby-qwen4-launcher.sh prewarm`。使用 `mincore` 跳过已驻留页，按缺页计算预算，并检查可用和空闲内存。本机重启后原脚本将 21.76 GB 表的驻留量从 12.32 提至 15.55 GB，随后按缺页补预热达到 20.51 GB（94.3%）。这是连续测量，起始状态不同。
- **升级**　保留模型与个人配置，更新源码和 Release 二进制。旧配置如已指定 `PCHUNK`，请按当前预设调整。新版 `g9-server` 的 SHA256 为 `587f6a229beb63d7fcd3fcd3fc0c65da771817d26d253dab94857360889bc229`。

## v1.0.1 (2026-12-15)

- 加入每秒刷新的监控面板、思考深度切换和更完整的环境预检，补充分片软链接及原版模型配置说明。
- 新配置使用 `MTP=2` 和 `MTP_GAP=0`，沿用 v1.0.0 二进制。

## v1.0.0 (2026-12-14) — 初始发布

- 新增 [`patches/fit-16gb.patch`](patches/fit-16gb.patch)，让 `fit.cpp` 读取 `G9_PCHUNK` / `G9_FIT_SPARE_MB` / `G9_FIT_EXTRA_MB`，突破 16GB `gfx906` 显卡运行 `Qwen4-35B-A3B` 的 12K 上下文限制。
- 支持 `64K / 80K` 纯显存 KV 与 `128K / 256K / 512K` Host-KV（`G9_KV_HOST=1`）。
- 集成零依赖离线单文件 WebUI（`/`）与流式 SSE 透明反代（`18082` 端口）。
- 实测 `MTP=2, MTP_GAP=0`，256K 上下文解码达 120–136 tok/s。
