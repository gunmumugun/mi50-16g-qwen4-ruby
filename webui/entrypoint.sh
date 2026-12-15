#!/usr/bin/env bash
set -e

# 启动 WebUI + 透明反代（监听容器内 0.0.0.0:8080 -> 反代到 127.0.0.1:8081）
RUBY_PROXY_HOST=0.0.0.0 RUBY_PROXY_PORT=8080 \
RUBY_UPSTREAM_HOST=127.0.0.1 RUBY_UPSTREAM_PORT=8081 \
  python3 /opt/ruby-webui/proxy.py &
PROXY_PID=$!

cleanup() {
    kill "$PROXY_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Ruby g9-server 监听容器内 8081，由官方 ruby-entrypoint 正常拉起
export PORT=8081
exec /usr/local/bin/ruby-entrypoint "$@"
