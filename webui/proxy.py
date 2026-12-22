#!/usr/bin/env python3
"""Lightweight reverse proxy + WebUI + 1s telemetry monitor for Ruby (g9-server).
Serves:
  /              -> Chat WebUI (index.html)
  /monitor       -> Real-time 1s GPU/CPU/Decode monitor (monitor.html)
  /api/telemetry -> JSON live snapshot + rolling 90s history
  /ui-config     -> Launcher-configured default reasoning_effort
  /*             -> Transparently proxied to g9-server on 127.0.0.1:8081
"""
import collections
import glob
import http.client
import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM_HOST = os.environ.get("RUBY_UPSTREAM_HOST", "127.0.0.1")
UPSTREAM_PORT = int(os.environ.get("RUBY_UPSTREAM_PORT", "8081"))
LISTEN_HOST = os.environ.get("RUBY_PROXY_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("RUBY_PROXY_PORT", "8080"))
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
INDEX_PATH = os.path.join(BASE_DIR, "index.html")
MONITOR_PATH = os.path.join(BASE_DIR, "monitor.html")
EFFORT_OVERRIDE_FILE = "/tmp/.ruby_reasoning_effort"

HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "proxy-connection",
}


def get_default_effort() -> str:
    try:
        with open(EFFORT_OVERRIDE_FILE, "r", encoding="utf-8") as f:
            val = f.read().strip().lower()
            if val:
                return val
    except OSError:
        pass
    val = os.environ.get("RUBY_DEFAULT_REASONING_EFFORT", "default").strip().lower()
    return val or "default"


def maybe_inject_effort(path_only: str, body: bytes | None) -> bytes | None:
    if not body or path_only != "/v1/chat/completions":
        return body
    effort = get_default_effort()
    if effort in ("", "default"):
        return body
    try:
        data = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return body
    if not isinstance(data, dict):
        return body

    ctk = data.get("chat_template_kwargs")
    ctk_dict = ctk if isinstance(ctk, dict) else {}

    if data.get("reasoning_effort") is not None or ctk_dict.get("reasoning_effort") is not None:
        return body

    et = None
    if "enable_thinking" in data:
        et = data.get("enable_thinking")
    elif "enable_thinking" in ctk_dict:
        et = ctk_dict.get("enable_thinking")

    is_off = effort in ("off", "none")
    if et is False:
        return body
    if et is True and is_off:
        return body

    data["reasoning_effort"] = effort
    return json.dumps(data, ensure_ascii=False).encode("utf-8")


def _read_text(path: str) -> str | None:
    try:
        with open(path, "r", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return None


def _read_int(path: str) -> int | None:
    s = _read_text(path)
    if s is None:
        return None
    try:
        return int(s)
    except ValueError:
        return None


def _discover_amd_gpu() -> tuple[str | None, str | None]:
    cards = sorted(glob.glob("/sys/class/drm/card[0-9]*/device"))
    picked = None
    for c in cards:
        vendor = _read_text(os.path.join(c, "vendor"))
        if vendor == "0x1002" and os.path.exists(os.path.join(c, "gpu_busy_percent")):
            picked = c
            break
    if not picked:
        for c in cards:
            if os.path.exists(os.path.join(c, "mem_info_vram_total")):
                picked = c
                break
    if not picked:
        return None, None
    hwmon = None
    for h in sorted(glob.glob(os.path.join(picked, "hwmon", "hwmon*"))):
        if _read_text(os.path.join(h, "name")) == "amdgpu":
            hwmon = h
            break
    if not hwmon:
        hs = sorted(glob.glob(os.path.join(picked, "hwmon", "hwmon*")))
        hwmon = hs[0] if hs else None
    return picked, hwmon


def _read_cpu_times() -> tuple[int, int, int, int, int] | None:
    txt = _read_text("/proc/stat")
    if not txt:
        return None
    first = txt.splitlines()[0].split()
    if len(first) < 8 or first[0] != "cpu":
        return None
    vals = [int(x) for x in first[1:11]]
    user = vals[0] + vals[1]
    system = vals[2] + (vals[5] if len(vals) > 5 else 0) + (vals[6] if len(vals) > 6 else 0)
    idle = vals[3]
    iowait = vals[4]
    steal = vals[7] if len(vals) > 7 else 0
    total = user + system + idle + iowait + steal
    return total, user, system, idle + iowait, iowait


def _read_meminfo() -> tuple[int, int]:
    txt = _read_text("/proc/meminfo")
    if not txt:
        return 0, 0
    kv = {}
    for line in txt.splitlines():
        parts = line.split(":")
        if len(parts) == 2:
            num = parts[1].strip().split()[0]
            try:
                kv[parts[0]] = int(num) * 1024
            except ValueError:
                pass
    tot = kv.get("MemTotal", 0)
    avail = kv.get("MemAvailable", kv.get("MemFree", 0))
    return max(0, tot - avail), tot


def _fetch_ruby_metrics() -> dict:
    out = {}
    conn = None
    try:
        conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=0.8)
        conn.request("GET", "/metrics")
        resp = conn.getresponse()
        if resp.status == 200:
            raw = resp.read().decode("utf-8", errors="ignore")
            for line in raw.splitlines():
                if not line or line.startswith("#"):
                    continue
                parts = line.split()
                if len(parts) >= 2:
                    try:
                        out[parts[0]] = float(parts[1])
                    except ValueError:
                        pass
    except Exception:
        pass
    finally:
        if conn:
            try:
                conn.close()
            except Exception:
                pass
    return out


class TelemetryCollector:
    def __init__(self):
        self.lock = threading.Lock()
        self.gpu_dir, self.hwmon_dir = _discover_amd_gpu()
        self.prev_cpu = _read_cpu_times()
        self.prev_gen_toks = None
        self.prev_gen_secs = None

        self.req_seq = 0
        self.active_streams: dict[int, dict] = {}
        self.est_tokens_per_chunk = 1.9
        self.est_chars_per_token = 3.2
        self.last_req: dict | None = None
        self.recent_reqs: collections.deque = collections.deque(maxlen=15)
        self.burst_until_ts = 0.0
        self.burst_tps = 0.0

        self.history: collections.deque = collections.deque(maxlen=90)
        self.latest: dict | None = None
        self._stop = False
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def start_stream(self, request_start) -> int:
        with self.lock:
            self.req_seq += 1
            rid = self.req_seq
            self.active_streams[rid] = {
                "start_ts": request_start,
                "first_delta_ts": None,
                "chunks": 0,
                "chars": 0,
                "events": collections.deque(),
            }
            return rid

    def end_stream(self, rid: int):
        with self.lock:
            self.active_streams.pop(rid, None)

    def _record_timings_locked(self, timings: dict, chunks: int, chars: int, first_ms=None):
        tps = float(timings.get("predicted_per_second") or 0.0)
        pn = int(timings.get("predicted_n") or 0)
        pt = int(timings.get("prompt_n") or 0)
        cn = int(timings.get("cache_n") or 0)
        pms = float(timings.get("prompt_ms") or 0.0)
        gms = float(timings.get("predicted_ms") or 0.0)
        mtp = timings.get("draft_accepted_per_cycle")
        ptps = (pt / (pms / 1000.0)) if (pt > 0 and pms > 0) else 0.0

        if chunks >= 4 and pn >= 8:
            ratio_tpc = pn / chunks
            if 0.5 <= ratio_tpc <= 8.0:
                self.est_tokens_per_chunk = 0.65 * self.est_tokens_per_chunk + 0.35 * ratio_tpc
        if chars >= 16 and pn >= 8:
            ratio_cpt = chars / pn
            if 1.0 <= ratio_cpt <= 12.0:
                self.est_chars_per_token = 0.65 * self.est_chars_per_token + 0.35 * ratio_cpt

        rec = {
            "ts": time.time(),
            "tps": round(tps, 2),
            "prompt_tps": round(ptps, 1),
            "predicted_n": pn,
            "prompt_n": pt,
            "cache_n": cn,
            "prompt_ms": round(pms, 1),
            "first_ms": first_ms,
            "predicted_ms": round(gms, 1),
            "mtp_acc": round(float(mtp), 3) if mtp is not None else None,
        }
        self.last_req = rec
        self.recent_reqs.appendleft(rec)
        if tps > 0:
            self.burst_tps = tps
            self.burst_until_ts = time.monotonic() + 1.25

    def observe_sse_line(self, rid: int, line: str):
        line = line.strip()
        if not line.startswith("data:"):
            return
        payload = line[5:].strip()
        if not payload or payload == "[DONE]":
            return
        try:
            obj = json.loads(payload)
        except Exception:
            return
        if not isinstance(obj, dict):
            return
        now = time.monotonic()
        with self.lock:
            st = self.active_streams.get(rid)
            if st is not None:
                choices = obj.get("choices")
                if isinstance(choices, list) and choices:
                    delta = choices[0].get("delta") or {}
                    nch = 0
                    if delta.get("reasoning_content"):
                        nch += len(delta["reasoning_content"])
                    if delta.get("content"):
                        nch += len(delta["content"])
                    if delta.get("tool_calls"):
                        nch += 8
                    if nch > 0:
                        if st["first_delta_ts"] is None:
                            st["first_delta_ts"] = now
                        st["chunks"] += 1
                        st["chars"] += nch
                        st["events"].append((now, nch))
                        while st["events"] and now - st["events"][0][0] > 1.8:
                            st["events"].popleft()
            timings = obj.get("timings")
            if isinstance(timings, dict) and (timings.get("predicted_n") or 0) > 0:
                chunks = st["chunks"] if st else 0
                chars = st["chars"] if st else 0
                first = st.get("first_delta_ts") if st else None
                ms = round(1000 * (first - st["start_ts"]), 1) if first is not None else None
                self._record_timings_locked(timings, chunks, chars, ms)

    def observe_nonstream_json(self, raw: bytes):
        try:
            obj = json.loads(raw.decode("utf-8", errors="ignore"))
        except Exception:
            return
        if not isinstance(obj, dict):
            return
        timings = obj.get("timings")
        if isinstance(timings, dict) and (timings.get("predicted_n") or 0) > 0:
            with self.lock:
                self._record_timings_locked(timings, 0, 0)

    def _compute_live_stream_tps_locked(self, now: float) -> float:
        total_tps = 0.0
        for st in self.active_streams.values():
            ev = st["events"]
            while ev and now - ev[0][0] > 1.8:
                ev.popleft()
            if len(ev) < 2:
                continue
            span = max(0.25, now - ev[0][0])
            c_rate = len(ev) / span
            ch_rate = sum(x[1] for x in ev) / span
            tps_chunk = c_rate * self.est_tokens_per_chunk
            tps_char = ch_rate / self.est_chars_per_token
            total_tps += 0.55 * tps_chunk + 0.45 * tps_char
        return total_tps

    def _sample_once(self) -> dict:
        now_wall = time.time()
        now_mono = time.monotonic()

        # 1. CPU & RAM
        cpu_pct = 0.0
        cpu_user = 0.0
        cpu_sys = 0.0
        cpu_iowait = 0.0
        cur_cpu = _read_cpu_times()
        if cur_cpu and self.prev_cpu:
            dt = cur_cpu[0] - self.prev_cpu[0]
            if dt > 0:
                cpu_pct = 100.0 * (dt - (cur_cpu[3] - self.prev_cpu[3])) / dt
                cpu_user = 100.0 * (cur_cpu[1] - self.prev_cpu[1]) / dt
                cpu_sys = 100.0 * (cur_cpu[2] - self.prev_cpu[2]) / dt
                cpu_iowait = 100.0 * (cur_cpu[4] - self.prev_cpu[4]) / dt
        self.prev_cpu = cur_cpu

        ram_used, ram_total = _read_meminfo()
        load_str = _read_text("/proc/loadavg") or ""
        loads = load_str.split()[:3]

        # 2. GPU sysfs
        if not self.gpu_dir:
            self.gpu_dir, self.hwmon_dir = _discover_amd_gpu()
        gpu_busy = _read_int(os.path.join(self.gpu_dir, "gpu_busy_percent")) if self.gpu_dir else None
        mem_busy = _read_int(os.path.join(self.gpu_dir, "mem_busy_percent")) if self.gpu_dir else None
        vram_used_hw = _read_int(os.path.join(self.gpu_dir, "mem_info_vram_used")) if self.gpu_dir else None
        vram_total_hw = _read_int(os.path.join(self.gpu_dir, "mem_info_vram_total")) if self.gpu_dir else None

        temps = {}
        power_w = None
        power_cap_w = None
        sclk_mhz = None
        mclk_mhz = None
        fan_rpm = None
        if self.hwmon_dir:
            for tp in sorted(glob.glob(os.path.join(self.hwmon_dir, "temp*_input"))):
                val = _read_int(tp)
                if val is None:
                    continue
                lbl_path = tp[:-6] + "_label"
                lbl = _read_text(lbl_path) or os.path.basename(tp)[:-6]
                temps[lbl] = round(val / 1000.0, 1)
            pw = _read_int(os.path.join(self.hwmon_dir, "power1_input"))
            if pw is None:
                pw = _read_int(os.path.join(self.hwmon_dir, "power1_average"))
            if pw is not None:
                power_w = round(pw / 1e6, 1)
            pcap = _read_int(os.path.join(self.hwmon_dir, "power1_cap"))
            if pcap is not None:
                power_cap_w = round(pcap / 1e6, 1)
            sclk = _read_int(os.path.join(self.hwmon_dir, "freq1_input"))
            mclk = _read_int(os.path.join(self.hwmon_dir, "freq2_input"))
            if sclk is not None:
                sclk_mhz = round(sclk / 1e6)
            if mclk is not None:
                mclk_mhz = round(mclk / 1e6)
            fan_rpm = _read_int(os.path.join(self.hwmon_dir, "fan1_input"))

        # 3. Ruby /metrics
        met = _fetch_ruby_metrics()
        avg_decode_tps = met.get("llamacpp:predicted_tokens_seconds", 0.0)
        avg_prompt_tps = met.get("llamacpp:prompt_tokens_seconds", 0.0)
        tot_pred = met.get("llamacpp:tokens_predicted_total")
        tot_sec = met.get("llamacpp:tokens_predicted_seconds_total")
        req_proc = int(met.get("llamacpp:requests_processing", 0))
        ctx_tokens = int(met.get("ruby_ctx_tokens", 0))
        kv_host = int(met.get("ruby_kv_host", 0))
        vram_ruby_used = met.get("ruby_vram_used_bytes")
        vram_ruby_total = met.get("ruby_vram_total_bytes")
        req_total = int(met.get("ruby_requests_total", 0))

        delta_tps = 0.0
        if tot_pred is not None and tot_sec is not None:
            if self.prev_gen_toks is not None and self.prev_gen_secs is not None:
                dg = tot_pred - self.prev_gen_toks
                ds = tot_sec - self.prev_gen_secs
                if dg > 0 and ds > 0.01:
                    delta_tps = dg / ds
            self.prev_gen_toks = tot_pred
            self.prev_gen_secs = tot_sec

        with self.lock:
            live_stream_tps = self._compute_live_stream_tps_locked(now_mono)
            n_streams = len(self.active_streams)
            if live_stream_tps > 0:
                live_tps = round(live_stream_tps, 1)
                decode_mode = "live"
            elif delta_tps > 0:
                live_tps = round(delta_tps, 1)
                decode_mode = "delta"
            elif now_mono < self.burst_until_ts and self.burst_tps > 0:
                live_tps = round(self.burst_tps, 1)
                decode_mode = "exact"
            else:
                live_tps = 0.0
                decode_mode = "idle"
            last_req = dict(self.last_req) if self.last_req else None
            recent = list(self.recent_reqs)

        temp_main = temps.get("junction") or temps.get("edge") or (next(iter(temps.values())) if temps else None)
        snap = {
            "ts": now_wall,
            "online": bool(met),
            "decode": {
                "live_tps": live_tps,
                "mode": decode_mode,
                "active_streams": n_streams,
                "requests_processing": req_proc,
                "requests_total": req_total,
                "avg_tps": round(avg_decode_tps, 2),
                "avg_prompt_tps": round(avg_prompt_tps, 1),
                "total_tokens": int(tot_pred or 0),
                "last": last_req,
            },
            "gpu": {
                "busy_pct": gpu_busy,
                "mem_busy_pct": mem_busy,
                "temp_c": temp_main,
                "temps": temps,
                "power_w": power_w,
                "power_cap_w": power_cap_w,
                "sclk_mhz": sclk_mhz,
                "mclk_mhz": mclk_mhz,
                "fan_rpm": fan_rpm,
            },
            "vram": {
                "used_bytes": vram_used_hw if vram_used_hw is not None else vram_ruby_used,
                "total_bytes": vram_total_hw if vram_total_hw is not None else vram_ruby_total,
                "ruby_used_bytes": vram_ruby_used,
                "ruby_total_bytes": vram_ruby_total,
            },
            "cpu": {
                "pct": round(max(0.0, min(100.0, cpu_pct)), 1),
                "user_pct": round(max(0.0, cpu_user), 1),
                "sys_pct": round(max(0.0, cpu_sys), 1),
                "iowait_pct": round(max(0.0, cpu_iowait), 1),
                "loadavg": loads,
                "ram_used_bytes": ram_used,
                "ram_total_bytes": ram_total,
            },
            "config": {
                "ctx_tokens": ctx_tokens,
                "kv_host": kv_host,
                "reasoning_effort": get_default_effort(),
            },
        }
        hist_pt = {
            "ts": now_wall,
            "tps": live_tps,
            "gpu": gpu_busy if gpu_busy is not None else 0,
            "cpu": snap["cpu"]["pct"],
            "temp_edge": temps.get("edge"),
            "temp_junc": temps.get("junction"),
            "power": power_w,
            "vram_gb": round((snap["vram"]["used_bytes"] or 0) / (1024 ** 3), 2),
        }
        with self.lock:
            self.history.append(hist_pt)
            self.latest = (snap, recent)
        return snap

    def _loop(self):
        while not self._stop:
            t0 = time.monotonic()
            try:
                self._sample_once()
            except Exception:
                pass
            dt = time.monotonic() - t0
            time.sleep(max(0.1, 1.0 - dt))

    def snapshot(self) -> dict:
        with self.lock:
            latest = self.latest
            hist = list(self.history)
        if latest is None:
            snap = self._sample_once()
            with self.lock:
                hist = list(self.history)
                recent = list(self.recent_reqs)
        else:
            snap, recent = latest
        return {"current": snap, "history": hist, "recent": recent}


TELEMETRY = TelemetryCollector()


class RubyProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _serve_file(self, path: str, head_only=False):
        try:
            with open(path, "rb") as f:
                data = f.read()
        except OSError as e:
            msg = f"File not found: {e}".encode("utf-8")
            self.send_response(500)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            if not head_only:
                self.wfile.write(msg)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if not head_only:
            self.wfile.write(data)

    def _serve_json(self, obj: dict, head_only=False):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if not head_only:
            self.wfile.write(data)

    def _proxy(self):
        request_start = time.monotonic()
        content_length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(content_length) if content_length > 0 else None
        path_only = self.path.split("?", 1)[0]
        is_chat = (self.command == "POST" and path_only == "/v1/chat/completions")
        if self.command == "POST":
            body = maybe_inject_effort(path_only, body)

        fwd_headers = {}
        for k, v in self.headers.items():
            kl = k.lower()
            if kl in HOP_BY_HOP or kl in ("host", "content-length"):
                continue
            fwd_headers[k] = v
        if body is not None:
            fwd_headers["Content-Length"] = str(len(body))
        fwd_headers["Host"] = f"{UPSTREAM_HOST}:{UPSTREAM_PORT}"
        fwd_headers["Connection"] = "close"

        conn = None
        try:
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=600)
            conn.request(self.command, self.path, body=body, headers=fwd_headers)
            resp = conn.getresponse()
        except (OSError, http.client.HTTPException) as e:
            if conn:
                try:
                    conn.close()
                except Exception:
                    pass
            payload = ('{"error":{"message":"Ruby backend loading or unavailable: ' + str(e).replace('"', '\\"') + '"}}').encode("utf-8")
            self.send_response(503)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                self.wfile.write(payload)
            except OSError:
                pass
            return

        rid = None
        try:
            ctype = resp.getheader("Content-Type", "")
            is_sse = "text/event-stream" in ctype.lower()
            resp_clen = resp.getheader("Content-Length")

            if self.command == "HEAD":
                self.send_response(resp.status, resp.reason)
                for k, v in resp.getheaders():
                    if k.lower() not in HOP_BY_HOP:
                        self.send_header(k, v)
                self.end_headers()
                return

            use_chunked = is_sse or (resp_clen is None)
            self.send_response(resp.status, resp.reason)
            for k, v in resp.getheaders():
                kl = k.lower()
                if kl in HOP_BY_HOP:
                    continue
                if use_chunked and kl == "content-length":
                    continue
                self.send_header(k, v)
            if is_sse:
                self.send_header("Cache-Control", "no-cache")
                self.send_header("X-Accel-Buffering", "no")
            if use_chunked:
                self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()

            if use_chunked:
                if is_chat and is_sse:
                    rid = TELEMETRY.start_stream(request_start)
                sse_buf = b""
                while True:
                    chunk = resp.read1(4096) if hasattr(resp, "read1") else resp.read(1024)
                    if not chunk:
                        break
                    self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                    self.wfile.flush()
                    if rid is not None:
                        sse_buf += chunk
                        while b"\n" in sse_buf:
                            line, sse_buf = sse_buf.split(b"\n", 1)
                            TELEMETRY.observe_sse_line(rid, line.decode("utf-8", "replace"))
                if rid is not None and sse_buf.strip():
                    TELEMETRY.observe_sse_line(rid, sse_buf.decode("utf-8", "replace"))
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            else:
                remaining = int(resp_clen)
                buf_parts = [] if is_chat else None
                while remaining > 0:
                    chunk = resp.read(min(65536, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    if buf_parts is not None:
                        buf_parts.append(chunk)
                    remaining -= len(chunk)
                self.wfile.flush()
                if buf_parts is not None and resp.status == 200:
                    TELEMETRY.observe_nonstream_json(b"".join(buf_parts))
        except (BrokenPipeError, ConnectionResetError, socket.timeout, OSError):
            pass
        finally:
            if rid is not None:
                TELEMETRY.end_stream(rid)
            try:
                conn.close()
            except Exception:
                pass

    def do_GET(self):
        path_only = self.path.split("?", 1)[0]
        if path_only in ("/", "/index.html"):
            self._serve_file(INDEX_PATH)
            return
        if path_only in ("/monitor", "/monitor.html"):
            self._serve_file(MONITOR_PATH)
            return
        if path_only == "/ui-config":
            self._serve_json({"reasoning_effort": get_default_effort(), "vision": bool(os.getenv("MMPROJ"))})
            return
        if path_only == "/api/telemetry":
            self._serve_json(TELEMETRY.snapshot())
            return
        self._proxy()

    def do_POST(self):
        self._proxy()

    def do_HEAD(self):
        path_only = self.path.split("?", 1)[0]
        if path_only in ("/", "/index.html"):
            self._serve_file(INDEX_PATH, head_only=True)
            return
        if path_only in ("/monitor", "/monitor.html"):
            self._serve_file(MONITOR_PATH, head_only=True)
            return
        if path_only == "/ui-config":
            self._serve_json({"reasoning_effort": get_default_effort(), "vision": bool(os.getenv("MMPROJ"))}, head_only=True)
            return
        if path_only == "/api/telemetry":
            self._serve_json(TELEMETRY.snapshot(), head_only=True)
            return
        self._proxy()

    def do_PUT(self):
        self._proxy()

    def do_PATCH(self):
        self._proxy()

    def do_DELETE(self):
        self._proxy()

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, Authorization")
        self.send_header("Content-Length", "0")
        self.end_headers()


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    srv = ReusableThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), RubyProxyHandler)
    sys.stderr.write(
        f"ruby-webui: listening on http://{LISTEN_HOST}:{LISTEN_PORT} -> upstream http://{UPSTREAM_HOST}:{UPSTREAM_PORT}\n"
    )
    sys.stderr.flush()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
