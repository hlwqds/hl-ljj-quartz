#!/usr/bin/env python3
"""给 ch23 的生产 OTA 模块造清单（S31O + Ed25519），并输出 manifest||image。

清单 108 B：magic "S31O" + version(LE32) + image_len(LE32) + sha256(32) + sig(64)，
签名覆盖前 44 B（magic..sha256）。用 RFC 8032 §7.1 TEST 1 的种子，与
s31-firmware/components/app-mqtt-ota/src/ota.zig 的 `trust_seed`/`trusted_key` 对应
——**公开测试向量，不是产品密钥**。

用法：
  python3 tools/sign_manifest.py --in image.bin --version 3 --out blob.bin
  python3 tools/sign_manifest.py --in image.bin --version 3 --tamper-version 2 --out bad.bin
  python3 tools/sign_manifest.py --in image.bin --version 3 --tamper-image --out bad2.bin
"""
import argparse
import hashlib
import struct
import subprocess
import tempfile
from pathlib import Path

MAGIC = b"S31O"
SEED = bytes([
    0x9D, 0x61, 0xB1, 0x9D, 0xEF, 0xFD, 0x5A, 0x60, 0xBA, 0x84, 0x4A, 0xF4,
    0x92, 0xEC, 0x2C, 0xC4, 0x44, 0x49, 0xC5, 0x69, 0x7B, 0x32, 0x69, 0x19,
    0x70, 0x3B, 0xAC, 0x03, 0x1C, 0xAE, 0x7F, 0x60,
])
PKCS8_PREFIX = bytes.fromhex("302e020100300506032b657004220420")


def openssl() -> str:
    import glob
    c = sorted(glob.glob("/nix/store/*openssl-3*/bin/openssl"))
    if not c:
        raise SystemExit("找不到 openssl")
    return c[-1]


def sign(body: bytes) -> bytes:
    der_key = PKCS8_PREFIX + SEED
    with tempfile.TemporaryDirectory() as d:
        key = Path(d, "k.der")
        key.write_bytes(der_key)
        msg = Path(d, "m.bin")
        msg.write_bytes(body)
        out = Path(d, "s.bin")
        subprocess.run(
            [openssl(), "pkeyutl", "-sign", "-inkey", str(key), "-keyform", "DER", "-rawin",
             "-in", str(msg), "-out", str(out)],
            check=True,
        )
        return out.read_bytes()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--in", dest="src", type=Path, required=True)
    ap.add_argument("--version", type=int, default=3)
    ap.add_argument("--tamper-version", type=int, help="sign v, then patch the manifest to this version")
    ap.add_argument("--tamper-image", action="store_true", help="flip one image byte after signing")
    ap.add_argument("--out", dest="dst", type=Path, required=True)
    a = ap.parse_args()

    image = bytearray(a.src.read_bytes())
    digest = hashlib.sha256(image).digest()
    body = MAGIC + struct.pack("<I", a.version) + struct.pack("<I", len(image)) + digest
    sig = sign(body)
    manifest = bytearray(body + sig)
    if a.tamper_version is not None:
        struct.pack_into("<I", manifest, 4, a.tamper_version)
    if a.tamper_image:
        image[0] ^= 0xFF
    a.dst.write_bytes(bytes(manifest) + bytes(image))
    print(f"sign_manifest: v{a.version} image={len(image)} B -> {a.dst} ({len(manifest)+len(image)} B)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
