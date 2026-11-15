#!/usr/bin/env python3
"""可信时钟切片的对端：TLS 1.3，两条连接。

第 1 条连接回一个带 `X-Unix-Time: <epoch>` 的小响应，板子把它写进 RTC；
第 2 条连接用来验证"运行期 epoch 能不能让有效期检查真的发生"——同一张证书，
`now` 来自 RTC 时 `expiry_checked=true`，把 epoch 拨到 notAfter 之后必须
`CertificateExpired` 且不发 GET。

用法：python3 tools/time_server.py [--port 4433] [--accepts 2] [--epoch N]
"""
import argparse
import socket
import ssl
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=4433)
    ap.add_argument("--accepts", type=int, default=2)
    ap.add_argument("--epoch", type=int, default=0, help="override the epoch sent to the board")
    ap.add_argument("--cert", default="certs/server-cert.pem", help="server chain (PEM)")
    ap.add_argument("--key", default="certs/server-key.pem", help="leaf private key (PEM)")
    args = ap.parse_args()

    epoch = args.epoch or int(time.time())
    print(f"time-server: serving X-Unix-Time: {epoch} for {args.accepts} connection(s)", flush=True)

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_cert_chain(ROOT / args.cert, ROOT / args.key)

    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", args.port))
    ls.listen(args.accepts)
    print(f"time-server: listening {args.port}", flush=True)

    for i in range(args.accepts):
        raw, peer = ls.accept()
        print(f"time-server: accepted session {i + 1}/{args.accepts} {peer}", flush=True)
        try:
            with ctx.wrap_socket(raw, server_side=True) as s:
                req = b""
                while b"\r\n\r\n" not in req:
                    got = s.recv(1024)
                    if not got:
                        break
                    req += got
                print(f"time-server: request {req.split(b'\r\n', 1)[0].decode(errors='replace')}", flush=True)
                body = b"ok"
                hdr = (
                    "HTTP/1.1 200 OK\r\n"
                    f"Content-Length: {len(body)}\r\n"
                    f"X-Unix-Time: {epoch}\r\n"
                    "Connection: close\r\n\r\n"
                ).encode()
                s.sendall(hdr + body)
                s.settimeout(3)
                try:
                    s.recv(1)
                except Exception:
                    pass
        except Exception as e:  # 第 2 条连接可能被板子的证书校验提前中止
            print(f"time-server: session {i + 1} ended: {type(e).__name__}: {e}", flush=True)
    print("time-server: done", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
