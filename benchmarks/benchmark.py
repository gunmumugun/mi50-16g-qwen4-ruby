#!/usr/bin/env python3
"""Long-context prefill & decode benchmark for Ruby (g9-server) OpenAI-compatible API."""

import argparse
import json
import random
import sys
import time
import urllib.request
import uuid

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))

TOPICS = [
    "memory hierarchy", "ROCm HIP kernel scheduling", "sparse attention indexing",
    "PCIe host-to-device paging", "quantized matrix multiplication", "KV cache eviction",
    "speculative decoding verification", "token embedding lookup", "stream synchronization",
    "numa affinity tuning", "tensor repack layout", "page cache residency",
]
VERBS = [
    "evaluates", "schedules", "buffers", "quantizes", "prefetches", "compresses",
    "dispatches", "aggregates", "validates", "reorders", "allocates", "streams",
]
UNITS = ["blocks", "rows", "warps", "chunks", "pages", "layers", "slots", "registers"]


def post_json(url: str, payload: dict, timeout: int = 1800):
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url, data=data, headers={"Content-Type": "application/json"}, method="POST"
    )
    return OPENER.open(req, timeout=timeout)


def tokenize(base_url: str, text: str) -> int:
    with post_json(f"{base_url}/tokenize", {"content": text, "add_special": False}) as resp:
        return len(json.loads(resp.read().decode("utf-8"))["tokens"])


def make_chunk(rng: random.Random, idx: int) -> str:
    lines = []
    for sub in range(8):
        topic = rng.choice(TOPICS)
        verb = rng.choice(VERBS)
        unit = rng.choice(UNITS)
        val1 = rng.randint(10, 9999)
        val2 = rng.randint(100, 65535)
        h = f"{rng.getrandbits(32):08x}"
        lines.append(
            f"[seg-{idx:05d}.{sub} id={h}] subsystem {topic} {verb} {val1} {unit} "
            f"across lane {val2 % 64} with threshold {val2 / 100.0:.2f} and checksum {h[::-1]}."
        )
    return "\n".join(lines) + "\n"

from pathlib import Path
import hashlib,threading,os,glob
base=os.environ.get('RUBY_URL','http://127.0.0.1:18082')
def get(path):
    return OPENER.open(base+path,timeout=12).read().decode()
def metrics():
    return {l.split()[0]:float(l.split()[1]) for l in get('/metrics').splitlines() if l and not l.startswith('#')}
def gpu():
    for root in sorted(glob.glob('/sys/class/drm/card[0-9]*/device')):
        try:
            return [(int((Path(root)/('mem_info_vram_'+s)).read_text())) for s in ('total','used')]
        except OSError: pass
    return (0,0)
def call(name,user,n=256,effort='off',system=None,temp=0):
    m=metrics()
    if m['llamacpp:requests_processing'] or m['llamacpp:requests_deferred']: raise RuntimeError('another request is active')
    messages=([dict(role='system',content=system)] if system else [])+[dict(role='user',content=user)]
    payload=dict(messages=messages,model='qwen4',temperature=temp,max_tokens=n,reasoning_effort=effort,stream=False,seed=42)
    samples=[];stop=threading.Event()
    def monitor():
        while not stop.is_set():
            samples.append(gpu())
            stop.wait(.20)
    th=threading.Thread(target=monitor,daemon=True);th.start()
    print(time.strftime('%T'),name,'start',flush=True,file=sys.stderr)
    t0=time.monotonic()
    try:
        with post_json(base+'/v1/chat/completions',payload) as r: result=json.load(r)
    finally:stop.set();th.join()
    t=result['timings']; msg=result['choices'][0]['message']
    rec=dict(name=name,effort=effort,temp=temp,limit=n,wall=round(time.monotonic()-t0,3),ctx=int(m['ruby_ctx_tokens']),host=int(m['ruby_kv_host']),vram=m['ruby_vram_used_bytes'],free_mb=round(min(tot-used for tot,used in samples)/1e6,1),pp=round(1000*t['prompt_n']/t['prompt_ms'],3),**t,answer_sha=hashlib.sha256(json.dumps(msg,sort_keys=True).encode()).hexdigest(),input_sha=hashlib.sha256(json.dumps(messages).encode()).hexdigest())
    if name.startswith('sys'):rec['correct']='391' in (msg.get('content') or '')
    print(json.dumps(rec),flush=True)
    return rec
CODE='Implement a Python LRU cache with comprehensive unit tests.'
def deep():
    r=call('short',CODE,800)
    overhead=r['prompt_n']+r['cache_n']-tokenize(base,CODE)
    for i,target in enumerate([4217,16572,33121,65640,131310,205048]):
        rng=random.Random(42+i*97)
        prefix=f"[BENCH_RUN={rng.getrandbits(48):012x} TARGET={target}]\n"
        suffix=(
            "\n请忽略上面全部日志噪声，只执行下面这个任务：\n"
            "从 1001 开始按递增顺序列出编号、4位十六进制伪校验码和一句简短英文状态（例如 `1001 | 0x4A1F | ok`），"
            "持续输出直到达到最大长度限制，不要输出任何前言、思考或总结。"
        )
        text=prefix+''.join(make_chunk(rng,j) for j in range(target//360+3))
        ids=json.load(post_json(base+'/tokenize',{'content':text,'add_special':False}))['tokens']
        k=target-overhead-tokenize(base,suffix)
        for _ in range(4):
            prompt=json.load(post_json(base+'/detokenize',{'tokens':ids[:k]}))['content']+suffix
            diff=target-overhead-tokenize(base,prompt)
            if not diff:break
            k+=diff
        call(f'depth{target}',prompt)
if __name__=='__main__':deep()
