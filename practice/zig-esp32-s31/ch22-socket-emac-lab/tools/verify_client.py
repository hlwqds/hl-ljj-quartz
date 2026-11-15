#!/usr/bin/env python3
"""ch22-socket-emac-lab 的主机侧客户端：连到板子，收 64 KiB，逐字节校验。

板子是**服务端**（`Table.listen`），所以这里必须主动 connect——ch21 的
`recv_bulk.py` 是监听器，方向正好相反，不能复用。

用法：
    python3 verify_client.py [--host 10.42.0.240] [--port 40000] [--bytes 65536]

校验函数与固件 `src/main.zig` 的 `appByte()` 必须一致：
    (i * 37 + 11) ^ (i >> 8) ^ 0x5A   （取低 8 位）
"""
import argparse
import socket
import sys
import time


def app_byte(i: int) -> int:
    return ((i * 37 + 11) ^ (i >> 8) ^ 0x5A) & 0xFF


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="10.42.0.240")
    ap.add_argument("--port", type=int, default=40000)
    ap.add_argument("--bytes", type=int, default=64 * 1024)
    ap.add_argument("--timeout", type=float, default=20.0)
    args = ap.parse_args()

    t0 = time.monotonic()
    s = socket.create_connection((args.host, args.port), timeout=args.timeout)
    peer = s.getpeername()
    print(f"connected {peer} local={s.getsockname()}", flush=True)

    got = 0
    mismatches = 0
    first_bad = None
    buf = bytearray()
    while got < args.bytes:
        chunk = s.recv(min(65536, args.bytes - got))
        if not chunk:
            break
        for k, b in enumerate(chunk):
            if b != app_byte(got + k):
                mismatches += 1
                if first_bad is None:
                    first_bad = (got + k, b, app_byte(got + k))
        buf += chunk
        got += len(chunk)

    elapsed = time.monotonic() - t0
    rate = got / elapsed if elapsed else 0.0
    print(f"received={got} expected={args.bytes} mismatches={mismatches} "
          f"elapsed_s={elapsed:.3f} rate_Bps={rate:.0f}", flush=True)
    if first_bad is not None:
        off, got_b, want_b = first_bad
        print(f"first_bad offset={off} got=0x{got_b:02x} want=0x{want_b:02x}", flush=True)

    try:
        s.shutdown(socket.SHUT_WR)
    except OSError:
        pass
    s.close()
    print("closed", flush=True)
    return 0 if (got == args.bytes and mismatches == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
