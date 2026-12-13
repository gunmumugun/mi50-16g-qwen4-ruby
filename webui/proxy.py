#!/usr/bin/env python3
"""Lightweight reverse proxy + WebUI server for Ruby (g9-server).
Serves / as the built-in Chat WebUI and transparently streams all other routes
(/v1/*, /health, /metrics, etc.) to upstream g9-server on 127.0.0.1:8081.
"""
import http.client
import os
import socket
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM_HOST = os.environ.get("RUBY_UPSTREAM_HOST", "127.0.0.1")
UPSTREAM_PORT = int(os.environ.get("RUBY_UPSTREAM_PORT", "8081"))
LISTEN_HOST = os.environ.get("RUBY_PROXY_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("RUBY_PROXY_PORT", "8080"))
INDEX_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")

HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "proxy-connection",
}


class RubyProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # Keep container logs clean; only log errors
        pass

    def _serve_index(self, head_only=False):
        try:
            with open(INDEX_PATH, "rb") as f:
                data = f.read()
        except OSError as e:
            msg = f"WebUI index.html not found: {e}".encode("utf-8")
            self.send_response(500)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if not head_only:
            self.wfile.write(data)

    def _proxy(self):
        content_length = int(self.headers.get("Content-Length", "0") or "0")
        body = self.rfile.read(content_length) if content_length > 0 else None

        fwd_headers = {}
        for k, v in self.headers.items():
            kl = k.lower()
            if kl in HOP_BY_HOP or kl == "host":
                continue
            fwd_headers[k] = v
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

        try:
            ctype = resp.getheader("Content-Type", "")
            is_sse = "text/event-stream" in ctype.lower()
            resp_clen = resp.getheader("Content-Length")

            if self.command == "HEAD":
                # HEAD: forward status + headers only, never a body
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
                # Stream raw bytes immediately using HTTP/1.1 chunked framing
                while True:
                    chunk = resp.read1(4096) if hasattr(resp, "read1") else resp.read(1024)
                    if not chunk:
                        break
                    self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                    self.wfile.write(chunk)
                    self.wfile.write(b"\r\n")
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            else:
                remaining = int(resp_clen)
                while remaining > 0:
                    chunk = resp.read(min(65536, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, socket.timeout, OSError):
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def do_GET(self):
        path_only = self.path.split("?", 1)[0]
        if path_only in ("/", "/index.html"):
            self._serve_index()
            return
        self._proxy()

    def do_POST(self):
        self._proxy()

    def do_HEAD(self):
        path_only = self.path.split("?", 1)[0]
        if path_only in ("/", "/index.html"):
            self._serve_index(head_only=True)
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
