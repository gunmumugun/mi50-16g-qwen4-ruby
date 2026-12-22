# Qwen4 图片输入和缓存复用

适用于 v1.3.0 推荐的 Qwen4-35B-A3B Uncensored IQ3_XXS。保留原来的主模型与 IQ4_NL PLE。视觉是可选项，默认关闭。投影文件来自[模型同一版本](https://huggingface.co/benthecarman/Qwen4-35B-A3B-uncensored-GGUF/blob/1ed97fb673601c5435008a3602231362153a6417/mmproj-BF16.gguf)，约 903 MB，不要把这份投影文件套用到其他架构。

## 启用

按[首页](../README.md)安装 v1.3.0 源码与匹配的 g9-server，完成推荐模型准备。在仓库根目录执行下列命令。若使用自定义模型目录，给准备脚本传入同一绝对目录，并确认配置中的 MODEL_DIR 指向该目录。

```bash
./scripts/prepare-vision.sh
cp -n ruby-qwen4.conf.example ruby-qwen4.conf
```

在正在使用的配置文件里将 MMPROJ 改成下列文件名。使用 RUBY_QWEN4_CONF 时，编辑它指向的文件。

```bash
MMPROJ="mmproj-BF16.gguf"
```

```bash
./scripts/ruby-qwen4-launcher.sh check && ./scripts/ruby-qwen4-launcher.sh restart
curl -fsS http://127.0.0.1:18082/ui-config
```

看到 `"vision": true` 后刷新 [WebUI](http://127.0.0.1:18082/)，点「图片」选一张 PNG 或 JPEG（最多 4 MiB），输入问题后发送。图片只在当前标签页内存中保存，后续消息继续携带图片，刷新后旧图用文字占位，需要重新上传才能再次识图。关掉视觉时把 MMPROJ 改回空字符串并重启。重启会打断当前请求。

**显存与延迟**　启动器设定 G9_VISION_GPU=0，CPU 负责编码图片，GPU 负责语言模型。初次识图还要解码图片、运行视觉编码器和处理新增图像 token。缓存命中也会有这些开销。16 GB 卡不建议强制 GPU 编码。图片可能包含敏感信息，建议只在本机监听。

## 通过 API 发图

使用 OpenAI 兼容的 /v1/chat/completions。图片用 base64 data URL 发送。以下示例在当前目录读取 test.png，使用 Python 3 标准库。

```python
import base64, json, pathlib, urllib.request

url = "http://127.0.0.1:18082/v1/chat/completions"
png = base64.b64encode(pathlib.Path("test.png").read_bytes()).decode()
parts = [
    {"type": "text", "text": "请描述图片。"},
    {"type": "image_url", "image_url": {"url": "data:image/png;base64," + png}},
]
body = {"messages": [{"role": "user", "content": parts}],
        "max_tokens": 512, "reasoning_effort": "off", "stream": False}
req = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json"})
with urllib.request.urlopen(req, timeout=180) as res:
    result = json.load(res)
print(result["choices"][0]["message"]["content"])
print(result["timings"])
```

## 检查插图前后的缓存

[上游 Ruby 2.2.0](https://github.com/G0ldd1/ruby-gfx906/releases/tag/v2.2.0) 修复了 [#48](https://github.com/G0ldd1/ruby-gfx906/issues/48) 中的工具历史分词问题。纯文本现在把连续文本一起分词，旧视觉路径仍按模板片段分词，即使思考档位相同也可能从第 9 个 token 左右就不匹配。本项目集成了 Nequrim 在 [#54](https://github.com/G0ldd1/ruby-gfx906/issues/54) 提供的[补丁](../patches/vision-whole.patch)，让图片边界之间的文本也使用连续分词。含特殊标记的用户输入保持独立处理。该补丁由本项目单独应用。

```bash
python3 benchmarks/vision.py
```

测试会占用一个会话槽，使用合成蓝色图片。先发纯文本，再加图片，第三轮把图片改成占位文本。关注后两轮的 cached 和 read_ms。替换图片后允许从差异处或更早的检查点重读，无法复用已改变的内容。多槽调度、其他请求、思考档位或工具列表改变也会影响复用。合成色块只验证图像传入与缓存，不代表 OCR、定位或视频的准确率。

要对照原版 2.2.0 分词行为，可在配置末尾加一行 `EXTRA_ENV="$EXTRA_ENV G9_VISION_WHOLE=0"` 再重启。测试完去掉这一行并重启。不要关闭 G9_PROMPT_WHOLE。
