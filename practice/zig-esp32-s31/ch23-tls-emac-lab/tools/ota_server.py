#!/usr/bin/env python3
"""给 ch23 的 OTA 模式用的 TLS 1.3 服务端：GET /firmware.bin -> 确定性镜像体。

两个必须遵守的约束（都来自板侧实现，不是可选优化）：

1. **响应体要分块发**。板侧 TLS 记录重组缓冲是 4096 字节（`tls_in`），
   而 `sendall(16 KiB)` 会变成一条 16 KiB 的 TLS 记录，板子直接报
   `tls: record too big` 并丢弃。这里按 3000 字节分块，每块一条记录。
2. **Content-Length 或 chunked 二选一（板侧两种都收；chunked 的原始缓冲上限 8192 字节，`--bytes` 别超 ~8000）**。板侧按它决定"收完了"，也按它截断回读校验；
   没有它会在 `ota: response header ... content_length=0` 处报错。

用法：python3 tools/ota_server.py [--port 4433] [--bytes 16384]
"""
import argparse
import hashlib
import socket
import ssl
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHUNK = 3000


def payload(n: int) -> bytes:
    return bytes((i * 31 + 7) & 0xFF for i in range(n))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=4433)
    ap.add_argument("--bytes", type=int, default=16384)
    ap.add_argument("--file", help="serve this file instead of the synthetic payload")
    ap.add_argument("--chunked", action="store_true", help="send the body with Transfer-Encoding: chunked")
    ap.add_argument("--bad-chunk-size", action="store_true", help="corrupt the first chunk size line (expect BadChunkSize)")
    ap.add_argument("--cert", default="certs/server-cert.pem", help="server chain (PEM)")
    ap.add_argument("--key", default="certs/server-key.pem", help="leaf private key (PEM)")
    args = ap.parse_args()

    if args.file:
        body = Path(args.file).read_bytes()
    else:
        body = payload(args.bytes)
    digest = hashlib.sha256(body).hexdigest()
    src = args.file or f"synthetic {args.bytes} B"
    print(f"ota-server: payload {len(body)} bytes ({src}) sha256={digest}", flush=True)

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_cert_chain(ROOT / args.cert, ROOT / args.key)

    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", args.port))
    ls.listen(1)
    print(f"ota-server: listening {args.port} (tls1.3)", flush=True)

    raw, peer = ls.accept()
    print(f"ota-server: accepted {peer}", flush=True)
    with ctx.wrap_socket(raw, server_side=True) as s:
        req = b""
        while b"\r\n\r\n" not in req:
            got = s.recv(1024)
            if not got:
                break
            req += got
        line = req.split(b"\r\n", 1)[0].decode(errors="replace")
        print(f"ota-server: request {line}", flush=True)

        if args.chunked:
            hdr = (
                "HTTP/1.1 200 OK\r\n"
                "Transfer-Encoding: chunked\r\n"
                "Content-Type: application/octet-stream\r\n"
                "Connection: close\r\n\r\n"
            ).encode()
            s.sendall(hdr)
            for idx, off in enumerate(range(0, len(body), 1024)):
                piece = body[off : off + 1024]
                size_line = b"zz\r\n" if (args.bad_chunk_size and idx == 0) else f"{len(piece):x}\r\n".encode()
                s.sendall(size_line + piece + b"\r\n")
            s.sendall(b"0\r\n\r\n")
            print(f"ota-server: sent {len(body)} bytes chunked ({len(range(0, len(body), 1024))} chunks)", flush=True)
            s.settimeout(5)
            try:
                s.recv(1)
            except Exception:
                pass
            print("ota-server: done", flush=True)
            return 0
        hdr = (
            "HTTP/1.1 200 OK\r\n"
            f"Content-Length: {len(body)}\r\n"
            "Content-Type: application/octet-stream\r\n"
            "Connection: close\r\n\r\n"
        ).encode()
        s.sendall(hdr)
        sent = 0
        for off in range(0, len(body), CHUNK):
            s.sendall(body[off : off + CHUNK])
            sent += min(CHUNK, len(body) - off)
        print(f"ota-server: sent {sent} bytes in {-(-len(body) // CHUNK)} chunk(s)", flush=True)
        # 让板侧把最后一条记录读完再关：TLS close_notify 会额外占一条记录。
        s.settimeout(5)
        try:
            s.recv(1)
        except Exception:
            pass
    print("ota-server: done", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
