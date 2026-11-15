#!/bin/sh
# 生成两级链：root CA → intermediate CA → leaf（全部 ECDSA P-256）。
#
# 产物（certs/，已 gitignore）：
#   root.der        信任锚（构建期 -Dpin-cert-hex 注入）
#   chain.pem       leaf + intermediate（服务端 load_cert_chain 用）
#   leaf-key.pem    叶证书私钥
#   rogue-chain.pem 反例：中间证书由**另一棵** root 签发
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
OUT="$ROOT/certs"
OS=${OPENSSL:-$(ls -d /nix/store/*openssl-3*/bin/openssl 2>/dev/null | head -1)}
[ -n "$OS" ] || { echo "找不到 openssl" >&2; exit 1; }
export LD_LIBRARY_PATH= ; set -- env -u LD_LIBRARY_PATH "$OS"

mkdir -p "$OUT"
# root
"$@" ecparam -name prime256v1 -genkey -noout -out "$OUT/root-key.pem"
"$@" req -x509 -new -key "$OUT/root-key.pem" -sha256 -days 3650 -out "$OUT/root.pem" \
  -subj "/CN=ch23-root" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
"$@" x509 -in "$OUT/root.pem" -outform DER -out "$OUT/root.der"
# intermediate（由 root 签发）
"$@" ecparam -name prime256v1 -genkey -noout -out "$OUT/mid-key.pem"
"$@" req -new -key "$OUT/mid-key.pem" -out "$OUT/mid.csr" -subj "/CN=ch23-mid"
printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > "$OUT/mid.ext"
"$@" x509 -req -in "$OUT/mid.csr" -CA "$OUT/root.pem" -CAkey "$OUT/root-key.pem" -CAcreateserial \
  -days 1825 -sha256 -extfile "$OUT/mid.ext" -out "$OUT/mid.pem"
# leaf（由 intermediate 签发，带 SAN）
"$@" ecparam -name prime256v1 -genkey -noout -out "$OUT/leaf-key.pem"
"$@" req -new -key "$OUT/leaf-key.pem" -out "$OUT/leaf.csr" -subj "/CN=ch23-stub.local"
printf 'subjectAltName=DNS:ch23-stub.local\nbasicConstraints=critical,CA:FALSE\n' > "$OUT/leaf.ext"
"$@" x509 -req -in "$OUT/leaf.csr" -CA "$OUT/mid.pem" -CAkey "$OUT/mid-key.pem" -CAcreateserial \
  -days 3650 -sha256 -extfile "$OUT/leaf.ext" -out "$OUT/leaf.pem"
cat "$OUT/leaf.pem" "$OUT/mid.pem" > "$OUT/chain.pem"

# 反例：另一棵 root 签发的中间证书 + 同一张 leaf
"$@" ecparam -name prime256v1 -genkey -noout -out "$OUT/rogue-root-key.pem"
"$@" req -x509 -new -key "$OUT/rogue-root-key.pem" -sha256 -days 3650 -out "$OUT/rogue-root.pem" \
  -subj "/CN=ch23-rogue-root" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
"$@" x509 -req -in "$OUT/mid.csr" -CA "$OUT/rogue-root.pem" -CAkey "$OUT/rogue-root-key.pem" -CAcreateserial \
  -days 1825 -sha256 -extfile "$OUT/mid.ext" -out "$OUT/rogue-mid.pem"
cat "$OUT/leaf.pem" "$OUT/rogue-mid.pem" > "$OUT/rogue-chain.pem"

echo "generated: certs/{root.der,chain.pem,leaf-key.pem,rogue-chain.pem}"
echo "anchor hex: -Dpin-cert-hex=\$(od -An -v -tx1 certs/root.der | tr -d ' \\n')"
