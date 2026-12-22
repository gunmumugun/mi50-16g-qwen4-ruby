# 排查首段延迟和 Prefill 波动

先确认在比较同一种任务。首页的 1000 tok/s 来自约 1K 至数千个全新 token 的特定任务。256K 是可用上下文上限。聊天可能只补算几十个 token，也可能在几十万 token 的历史上追加，两种情况都可能明显低于 1000。

## 先看单次请求

打开 /monitor 的最近请求记录。上方平均 Prefill 是服务启动以来的累计指标。v1.2.0 的「首字」显示的是 prompt_ms；v1.3.0 分开显示下列指标。

| 字段 | 含义 |
| --- | --- |
| 新读 prompt_n | 此次需要计算的 token 数 |
| 复用 cache_n | 从历史状态或检查点复用的 token 数 |
| 预填充 prompt_ms | 引擎读取新增提示的耗时 |
| Prefill | 1000 × prompt_n / prompt_ms |
| 流式首段 | 代理收到请求到首个非空思考、正文或工具增量的耗时。非流式请求没有此值 |
| 网页首段 | 从网页发起请求到收到非空思考或正文的耗时，不包括页面绘制 |

例如新读 20 个 token 用 100 毫秒相当于 200 tok/s，新读 1,000 个用 1 秒相当于 1,000 tok/s。前者更早开始输出。若客户端隐藏思考过程，看到答案还要等待思考完成。

## 同机复测

在仓库根目录运行。诊断只读，两个测试会更换当前会话缓存，请避开正在使用的对话。测试默认直连 127.0.0.1:18082，其他地址请先设置 RUBY_URL。测试脚本默认假定本机无 API 密钥。

```bash
./scripts/ruby-qwen4-launcher.sh diagnose
python3 benchmarks/first-token.py
python3 benchmarks/suite.py pp > my-pp.jsonl
```

- **首轮慢**　/health 成功表示可以推理，PLE 此时可能仍在预热。用 diagnose 看缓存，必要时执行 `./scripts/ruby-qwen4-launcher.sh prewarm`，等日志报告任务完成后再看驻留量。预热只读文件、不会锁住页面，其他程序或内存压力可以再次驱逐它。优先使用本地 SSD。
- **每轮越来越慢**　检查 prompt_n 是否接近全部历史长度。固定模型、系统提示、工具定义及顺序、思考档位。客户端应回传完整 assistant 消息，包括已有 reasoning_content，避免清洗或改写历史。有些聊天前端会自动生成标题或建议，单槽下这些请求可能替换当前会话。先用直连接口验证。
- **所有档位都慢**　先对照 diagnose 的运行参数与[推荐配置](../ruby-qwen4.conf.example)。重点核对模型文件、独立 PLE、调优表、G9_PCHUNK=512、G9_KV_SLOTS=1024、G9_QSA_QG=16、G9_ATTN_NCH=32、G9_SYS_CHECKPOINT=1 和单槽。旧配置文件优先于新模板，修改后需重启。再检查同卡负载、频率、功耗限制、温度、磁盘读等待和内存压力。编译和推理同时进行也会干扰结果。
- **反馈时**　附上显卡、CPU、内存、磁盘、版本、客户端、diagnose 输出和两份合成任务结果。分享前检查模型名称和路径，勿公开 API 密钥、私人对话、截图或完整 docker 命令。

[历史数据与复测条件](../benchmarks/README-performance.md) · [图片场景](VISION.md)
