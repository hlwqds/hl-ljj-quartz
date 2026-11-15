#!/bin/sh
# 生成本 lab 用的自签证书（ECDSA P-256）与 **本机测试私钥**。
#
# 产物落在 certs/（已 gitignore）：证书提交进仓库没有意义，私钥更不应该进仓库；
# 固件通过 `-Dpin-cert=certs/server-cert.der` 在构建期把证书嵌进去作 PIN。
#
# 用法：sh tools/gen-cert.sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
OUT="$ROOT/certs"

OS=${OPENSSL:-$(ls -d /nix/store/*openssl-3*/bin/openssl 2>/dev/null | head -1)}
[ -n "$OS" ] || { echo "找不到 openssl；设 OPENSSL=/path/to/openssl" >&2; exit 1; }

mkdir -p "$OUT"
"$OS" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$OUT/server-key.pem" -out "$OUT/server-cert.pem" -days 3650 \
  -subj "/CN=ch23-stub.local" -addext "subjectAltName=DNS:ch23-stub.local"
"$OS" x509 -in "$OUT/server-cert.pem" -outform DER -out "$OUT/server-cert.der"
chmod 600 "$OUT/server-key.pem"
echo "generated: $OUT/server-cert.{pem,der} $OUT/server-key.pem"
echo "build with: zig build ... -Dpin-cert=certs/server-cert.der"
echo "fingerprint:"; "$OS" x509 -in "$OUT/server-cert.pem" -noout -fingerprint -sha256
