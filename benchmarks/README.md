# Ruby v1.3.0 测试

[新版结果](v1.3.0.md) · [首段与吞吐排查](../docs/PERFORMANCE.md) · [图文切换测试](../docs/VISION.md)

# 复测 v1.2.0

[性能表和测试环境](README-performance.md) · [CSV](results.csv) · [JSON Lines](results.jsonl)

先按[首页](../README.md)启动推荐配置，确认服务就绪并等预热结束。使用 Python 3 标准库，默认直连本机 18082，可用 RUBY_URL 指定服务根地址。测试期间避免并发请求。

在仓库根目录运行 256K 主表和短测。200K 一项预填充约 401 秒，请留足超时时间。

```bash
python3 benchmarks/benchmark.py > my-deep.jsonl
python3 benchmarks/suite.py > my-256k.jsonl
```

128K 和 64K 各自切换预设、重启并等预热结束后，只跑 pp 和 chat。以 128K 为例，预设会写入所选配置，重启会中断服务。

```bash
./scripts/ruby-qwen4-launcher.sh 128k
./scripts/ruby-qwen4-launcher.sh restart
# 预热完成后
python3 benchmarks/suite.py pp chat > my-128k.jsonl
```

64K 余量很小，可跳过。测试结束后用同样步骤切回 256k。比较全新输入时检查 cache_n 为零。pp 是预填充速度，predicted_per_second 是生成速度，均以 tok/s 计。
