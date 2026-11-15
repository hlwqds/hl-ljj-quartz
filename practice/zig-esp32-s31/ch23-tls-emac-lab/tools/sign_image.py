#!/usr/bin/env python3
"""给 ch23 的 OTA 镜像加/验签名块（ECDSA P-256，无 efuse、无 secure boot）。

镜像布局（尾部 80 字节）：

    magic[8]  = "S31SIGN1"
    pad[8]    = 0
    r[32]     = big-endian
    s[32]     = big-endian

签名是对**前面所有字节**的 SHA-256 摘要做 ECDSA（openssl `dgst -sha256 -sign` 的
语义），所以板侧可以边收边算哈希、最后用 `verifyPrehashed` 验签，不必把整镜像驻留内存。

子命令：
  keygen --out DIR                 生成 DIR/sign-key.pem 与 DIR/sign-pub.hex（64 B X||Y）
  sign   --key PEM --in IMG --out IMG.signed
  verify --pub-hex HEX --in IMG    验签（宿主侧自检，不依赖板子）
"""
import argparse
import hashlib
import subprocess
import sys
import tempfile
from pathlib import Path

MAGIC = b"S31SIGN1"
TRAILER = 80


def openssl() -> str:
    import glob
    cands = sorted(glob.glob("/nix/store/*openssl-3*/bin/openssl"))
    if not cands:
        raise SystemExit("找不到 openssl；设 OPENSSL 环境变量")
    return cands[-1]


def der_to_rs(der: bytes) -> bytes:
    """把 ECDSA DER 签名（SEQUENCE{INTEGER r, INTEGER s}）转成 64 字节 r||s。"""
    assert der[0] == 0x30
    i = 2 if der[1] < 0x80 else 3 + (der[1] & 0x7F) - 1
    if der[1] & 0x80:
        i = 2 + (der[1] & 0x7F)
    out = b""
    for _ in range(2):
        assert der[i] == 0x02
        ln = der[i + 1]
        val = der[i + 2 : i + 2 + ln]
        val = val.lstrip(b"\x00").rjust(32, b"\x00")
        out += val
        i += 2 + ln
    assert len(out) == 64
    return out


def rs_to_der(rs: bytes) -> bytes:
    def enc_int(b: bytes) -> bytes:
        b = b.lstrip(b"\x00") or b"\x00"
        if b[0] & 0x80:
            b = b"\x00" + b
        return b"\x02" + bytes([len(b)]) + b

    body = enc_int(rs[:32]) + enc_int(rs[32:])
    return b"\x30" + bytes([len(body)]) + body


def keygen(out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    key = out_dir / "sign-key.pem"
    subprocess.run([openssl(), "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(key)], check=True)
    pub_der = subprocess.run(
        [openssl(), "ec", "-in", str(key), "-pubout", "-outform", "DER"], check=True, capture_output=True
    ).stdout
    # SubjectPublicKeyInfo 里最后 65 字节是 0x04 || X || Y
    point = pub_der[-65:]
    assert point[0] == 0x04
    hexs = point[1:].hex()
    (out_dir / "sign-pub.hex").write_text(hexs + "\n")
    print(f"keygen: {key} / {out_dir/'sign-pub.hex'} (pub={hexs[:16]}…)")


def sign(key: Path, src: Path, dst: Path) -> None:
    img = src.read_bytes()
    with tempfile.NamedTemporaryFile() as tf:
        tf.write(img)
        tf.flush()
        der = subprocess.run([openssl(), "dgst", "-sha256", "-sign", str(key), tf.name], check=True, capture_output=True).stdout
    rs = der_to_rs(der)
    dst.write_bytes(img + MAGIC + b"\x00" * 8 + rs)
    print(f"sign: {src} ({len(img)} B) -> {dst} (+{TRAILER} B trailer)")


def verify(pub_hex: str, src: Path) -> int:
    blob = src.read_bytes()
    if len(blob) <= TRAILER:
        print("verify: image too short")
        return 1
    img, trailer = blob[:-TRAILER], blob[-TRAILER:]
    if trailer[:8] != MAGIC:
        print(f"verify: bad magic {trailer[:8]!r}")
        return 1
    rs = trailer[16:]
    der = rs_to_der(rs)
    # 构造 SPKI：DER 头 + 0x04||X||Y
    spki_prefix = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")
    spki = spki_prefix + b"\x04" + bytes.fromhex(pub_hex)
    with tempfile.TemporaryDirectory() as d:
        Path(d, "pub.der").write_bytes(spki)
        Path(d, "sig.der").write_bytes(der)
        Path(d, "img").write_bytes(img)
        r = subprocess.run(
            [openssl(), "dgst", "-sha256", "-verify", str(Path(d, "pub.der")), "-keyform", "DER",
             "-signature", str(Path(d, "sig.der")), str(Path(d, "img"))],
            capture_output=True,
        )
    ok = r.returncode == 0
    print(f"verify: {'OK' if ok else 'FAIL'}  ({len(img)} B payload, sha256={hashlib.sha256(img).hexdigest()[:16]}…)")
    return 0 if ok else 1


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    k = sub.add_parser("keygen"); k.add_argument("--out", type=Path, required=True)
    s = sub.add_parser("sign"); s.add_argument("--key", type=Path, required=True); s.add_argument("--in", dest="src", type=Path, required=True); s.add_argument("--out", dest="dst", type=Path, required=True)
    v = sub.add_parser("verify"); v.add_argument("--pub-hex", required=True); v.add_argument("--in", dest="src", type=Path, required=True)
    a = ap.parse_args()
    if a.cmd == "keygen":
        keygen(a.out); return 0
    if a.cmd == "sign":
        sign(a.key, a.src, a.dst); return 0
    return verify(a.pub_hex, a.src)


if __name__ == "__main__":
    sys.exit(main())
