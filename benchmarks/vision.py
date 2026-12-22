"""Single-slot Qwen4 regression test for Ruby issue #54. No image files needed."""
import base64
import json
import os
import struct
import time
import urllib.request
import zlib

base = os.getenv("RUBY_URL", "http://127.0.0.1:18082").rstrip("/")
http = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def chunk(name, data):
    return (struct.pack(">I", len(data)) + name + data
            + struct.pack(">I", zlib.crc32(name + data)))


def blue_png():
    header = struct.pack(">IIBBBBB", 224, 224, 8, 2, 0, 0, 0)
    pixels = (b"\0" + bytes((0, 0, 255)) * 224) * 224
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def turn(label, messages):
    payload = dict(messages=messages, stream=False, temperature=0, max_tokens=128,
                   chat_template_kwargs=dict(enable_thinking=True, reasoning_effort="high"))
    req = urllib.request.Request(base + "/v1/chat/completions", json.dumps(payload).encode(),
                                 {"Content-Type": "application/json"})
    start = time.monotonic()
    with http.open(req, timeout=240) as response:
        data = json.load(response)
    timing = data["timings"]
    answer = data["choices"][0]["message"]
    print(label, "new", timing["prompt_n"], "cached", timing["cache_n"],
          "read_ms", round(timing["prompt_ms"], 1),
          "wall_ms", round((time.monotonic()-start)*1000),
          "answer", (answer.get("content") or "")[:80], flush=True)
    messages.append({k: answer[k] for k in ("role", "content", "reasoning_content") if k in answer})
    return timing


def main():
    png = "data:image/png;base64," + base64.b64encode(blue_png()).decode()
    prefix = "Keep answers short.\n" + "".join(
        f"Reference entry {i}: return only the requested word.\n" for i in range(400))
    turns = [dict(role="system", content=prefix), dict(role="user", content="Reply only OK.")]
    initial = turn("text", turns)
    question = "Name the main colour in English. One word."
    picture = dict(role="user", content=[dict(type="text", text=question),
                                         dict(type="image_url", image_url=dict(url=png))])
    turns.append(picture)
    second = turn("image", turns)
    picture["content"] = question + " [image omitted]"
    turns.append(dict(role="user", content="Reply only END."))
    third = turn("text again", turns)
    expected = initial["prompt_n"] + initial["cache_n"] - 64
    if min(second["cache_n"], third["cache_n"]) < expected:
        raise SystemExit("Prefix cache miss. Check G9_VISION_WHOLE and single-slot isolation.")


if __name__ == "__main__":
    main()
