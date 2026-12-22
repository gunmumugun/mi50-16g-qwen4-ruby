"""Local SSE timing probe. Starts new prompts and displaces the active slot."""
import json
import os
import time
import urllib.request

base = os.getenv("RUBY_URL", "http://127.0.0.1:18082").rstrip("/")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def run(label, text, effort):
    body = dict(messages=[dict(role="user", content=text)], temperature=0,
                stream=True, max_tokens=32, reasoning_effort=effort)
    request = urllib.request.Request(base + "/v1/chat/completions", json.dumps(body).encode(),
                                     {"Content-Type": "application/json"})
    start = time.monotonic()
    first, timings = None, {}
    with opener.open(request, timeout=180) as response:
        for line in response:
            if not line.startswith(b"data:") or line[5:].strip() == b"[DONE]":
                continue
            event = json.loads(line[5:])
            delta = (event.get("choices") or [{}])[0].get("delta") or {}
            if first is None and (delta.get("reasoning_content") or delta.get("content")):
                first = round(1000 * (time.monotonic() - start), 1)
            if event.get("timings"):
                timings = event["timings"]
    if first is None or not timings:
        raise RuntimeError("Expected streamed content and final Ruby timings")
    n, ms = timings["prompt_n"], timings["prompt_ms"]
    print(json.dumps(dict(test=label, effort=effort, first_ms=first, prompt_n=n,
                          cache_n=timings["cache_n"], prompt_ms=round(ms, 1),
                          pp=round(1000*n/ms, 1) if ms else None)), flush=True)


if __name__ == "__main__":
    for i in range(3):
        for size in (0, 16, 106):
            text = f"{i}/{size} " + "This is a benchmark with several words and details. " * size
            run(f"repeat-{size}", text + "Reply OK.", "off" if size else "xhigh")
