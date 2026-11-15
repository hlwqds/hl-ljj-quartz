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
env -u LD_LIBRARY_PATH "$OS" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout "$OUT/server-key.pem" -out "$OUT/server-cert.pem" -days 3650 \
  -subj "/CN=ch23-stub.local" -addext "subjectAltName=DNS:ch23-stub.local"
env -u LD_LIBRARY_PATH "$OS" x509 -in "$OUT/server-cert.pem" -outform DER -out "$OUT/server-cert.der"
chmod 600 "$OUT/server-key.pem"
echo "generated: $OUT/server-cert.{pem,der} $OUT/server-key.pem"
echo "build with: zig build ... -Dpin-cert=certs/server-cert.der"
echo "fingerprint:"; env -u LD_LIBRARY_PATH "$OS" x509 -in "$OUT/server-cert.pem" -noout -fingerprint -sha256

# 有效期检查的两个 epoch：正例取窗口内（今天），反例取 notAfter 次日。
# 不要写死年份——证书换了，写死的年份可能正好落在窗口内，负例就静默失效了。
NOTAFTER=$(env -u LD_LIBRARY_PATH "$OS" x509 -in "$OUT/server-cert.pem" -noout -enddate | cut -d= -f2)
EXPIRED_EPOCH=$(python3 - "$NOTAFTER" <<'PY2'
import sys, datetime
s = sys.argv[1].strip()
# 例：Nov 12 11:59:00 2036 GMT
dt = datetime.datetime.strptime(s, "%b %d %H:%M:%S %Y %Z").replace(tzinfo=datetime.timezone.utc)
print(int((dt + datetime.timedelta(days=1)).timestamp()))
PY2
)
NOW_EPOCH=$(date +%s)
printf 'valid_epoch=%s\nexpired_epoch=%s\n' "$NOW_EPOCH" "$EXPIRED_EPOCH" > "$OUT/epochs.txt"
echo "generated: $OUT/server-cert.{pem,der} $OUT/server-key.pem"
echo "pin:  -Dpin-cert-hex=\$(od -An -v -tx1 certs/server-cert.der | tr -d ' \\n')"
echo "clock: -Depoch=$NOW_EPOCH        (positive, inside the window)"
echo "       -Depoch=$EXPIRED_EPOCH   (negative, notAfter + 1 day)"
