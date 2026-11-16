#!/usr/bin/env python3
"""对 ch22 lab 发一个真实 RST：connect 之后用 SO_LINGER(0) 关闭。

    python3 tools/rst_client.py [--host 10.42.0.240] [--port 40000] [--read 64]

为什么要单独一个工具：正常的 `close()` 发 FIN，板侧走 FIN_WAIT/TIME_WAIT（60 s）；
只有 SO_LINGER(l_onoff=1, l_linger=0) 才会让内核直接发 RST，用来验证
"对端强拆" 路径：socket/Conn 立即回 CLOSED、不进 TIME_WAIT、不 panic。
"""

from __future__ import annotations

import argparse
import socket
import struct
import sys


def app_byte(i: int) -> int:
    """与板侧 `appByte(i)`、`verify_client.py` 同一公式：校验的是内容，不是长度。"""
    return ((i * 37 + 11) ^ (i >> 8) ^ 0x5A) & 0xFF


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="10.42.0.240")
    ap.add_argument("--port", type=int, default=40000)
    ap.add_argument("--read", type=int, default=64, help="先读多少字节再强拆（0 = 立刻 RST）")
    ap.add_argument("--send-bytes", type=int, default=4096,
                    help="先发多少字节：lab 要先收完这批才进入发送阶段（0 = 不发）")
    ap.add_argument("--timeout", type=float, default=10.0)
    args = ap.parse_args()

    s = socket.create_connection((args.host, args.port), timeout=args.timeout)
    print(f"connected {s.getpeername()} local={s.getsockname()}", flush=True)

    if args.send_bytes:
        # lab 的流程是"先收 4096 B 再发 64 KiB"；不发的话板侧一直等，读不到任何字节。
        payload = bytes(app_byte(i) for i in range(args.send_bytes))
        s.sendall(payload)
        print(f"sent={args.send_bytes}", flush=True)

    got = 0
    if args.read:
        try:
            chunk = s.recv(args.read)
            got = len(chunk)
        except OSError as e:
            print(f"recv failed: {e}", flush=True)
    print(f"read={got}", flush=True)

    # l_onoff=1, l_linger=0 → close() 直接发 RST，不发 FIN。
    s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    s.close()
    print("rst sent", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
