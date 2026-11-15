#!/bin/sh
# 起一个与 PIN 匹配的本机 TLS 1.3 服务端。每次测试前重启（s_server 单线程，
# 一次 SSL_accept 卡住就不再 accept()，后续连接只会在内核队列里排队）。
#
# 用法：sh tools/serve-tls.sh [port]
set -eu
PORT=${1:-4433}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)

# openssl 不在本会话的 PATH 上，按 store 路径找
OS=${OPENSSL:-$(ls -d /nix/store/*openssl-3*/bin/openssl 2>/dev/null | head -1)}
[ -n "$OS" ] || { echo "找不到 openssl；设 OPENSSL=/path/to/openssl" >&2; exit 1; }

exec env -u LD_LIBRARY_PATH "$OS" s_server -tls1_3 \
  -cert "$ROOT/certs/server-cert.pem" -key "$ROOT/certs/server-key.pem" \
  -accept "$PORT" -www -naccept 1
