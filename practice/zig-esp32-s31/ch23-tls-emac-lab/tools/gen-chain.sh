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
"$@" x509 -in "$OUT/rogue-root.pem" -outform DER -out "$OUT/rogue-root.der"

# CRL：吊销 leaf 的那张（负例）与空 CRL（正例对照）。用 openssl ca -gencrl 生成。
mkdir -p "$OUT/ca"
: > "$OUT/ca/index.txt"
printf '1000\n' > "$OUT/ca/crlnumber"
cat > "$OUT/ca/openssl.cnf" <<EOF
[ ca ]
default_ca = CA_default
[ CA_default ]
dir = $OUT/ca
database = \$dir/index.txt
crlnumber = \$dir/crlnumber
certificate = $OUT/mid.pem
private_key = $OUT/mid-key.pem
default_md = sha256
default_crl_days = 365
[ req ]
distinguished_name = dn
[ dn ]
EOF
LEAF_SERIAL=$(env -u LD_LIBRARY_PATH "$OS" x509 -in "$OUT/leaf.pem" -noout -serial | cut -d= -f2)
printf 'R\t360101000000Z\t260101000000Z\t%s\tunknown\t/CN=ch23-stub.local\n' "$LEAF_SERIAL" >> "$OUT/ca/index.txt"
env -u LD_LIBRARY_PATH "$OS" ca -config "$OUT/ca/openssl.cnf" -gencrl -out "$OUT/revoked.crl.pem" >/dev/null 2>&1
env -u LD_LIBRARY_PATH "$OS" crl -in "$OUT/revoked.crl.pem" -outform DER -out "$OUT/revoked.crl.der"
: > "$OUT/ca/index.txt"
env -u LD_LIBRARY_PATH "$OS" ca -config "$OUT/ca/openssl.cnf" -gencrl -out "$OUT/empty.crl.pem" >/dev/null 2>&1
env -u LD_LIBRARY_PATH "$OS" crl -in "$OUT/empty.crl.pem" -outform DER -out "$OUT/empty.crl.der"

echo "generated: certs/{root.der,chain.pem,leaf-key.pem,rogue-chain.pem,revoked.crl.der,empty.crl.der}"
echo "anchor hex: -Dpin-cert-hex=$(od -An -v -tx1 certs/root.der | tr -d ' \n')"

# 三级链：root → mid1 → mid2 → leaf3（验证 >1 层中间证书的路径搜索）。
"$@" ecparam -name prime256v1 -genkey -noout -out "$OUT/mid2-key.pem"
"$@" req -new -key "$OUT/mid2-key.pem" -out "$OUT/mid2.csr" -subj "/CN=ch23-mid2"
"$@" x509 -req -in "$OUT/mid2.csr" -CA "$OUT/mid.pem" -CAkey "$OUT/mid-key.pem" -CAcreateserial \
  -days 1825 -sha256 -extfile "$OUT/mid.ext" -out "$OUT/mid2.pem"
"$@" ecparam -name prime256v1 -genkey -noout -out "$OUT/leaf3-key.pem"
"$@" req -new -key "$OUT/leaf3-key.pem" -out "$OUT/leaf3.csr" -subj "/CN=ch23-stub.local"
"$@" x509 -req -in "$OUT/leaf3.csr" -CA "$OUT/mid2.pem" -CAkey "$OUT/mid2-key.pem" -CAcreateserial \
  -days 3650 -sha256 -extfile "$OUT/leaf.ext" -out "$OUT/leaf3.pem"
cat "$OUT/leaf3.pem" "$OUT/mid2.pem" "$OUT/mid.pem" > "$OUT/chain3.pem"
echo "generated: certs/chain3.pem (leaf3 ← mid2 ← mid1 ← root)"
