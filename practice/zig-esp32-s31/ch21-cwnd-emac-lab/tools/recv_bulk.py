#!/usr/bin/env python3
"""ch21-cwnd-emac-lab 的主机侧接收端：收满 64 KiB 并按公式校验内容。

板侧发送的是**确定性图案**（`src/sender.zig` 的 `pattern`）：

    byte(offset) = (offset & 0xFF) ^ ((offset >> 8) & 0xFF) ^ ((offset >> 16) & 0x0F)

所以接收端不只数字节，还要**逐字节**比对：段错位、重传重复、漏发都会让
offset 与内容的对应关系坏掉，字节数却可能刚好对上。

用法：
    python3 tools/recv_bulk.py [port]

输出（stdout，便于重定向成日志）：
    listening
    accepted ('10.42.0.240', 40000)
    progress bytes=...
    done bytes=65536 elapsed_ms=12.3 bps=5328... mismatches=0 first_bad=none sum8=0x..
"""

import socket
import struct
import sys
import time

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 9000
EXPECT_BYTES = 64 * 1024


def pattern(offset: int) -> int:
    return (offset & 0xFF) ^ ((offset >> 8) & 0xFF) ^ ((offset >> 16) & 0x0F)


def main() -> int:
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", PORT))
    s.listen(1)
    print("listening", flush=True)

    c, addr = s.accept()
    print("accepted", addr, flush=True)
    c.settimeout(10.0)
    # 关掉延迟 ACK：Linux 默认最多攒 40 ms 才回一个 ACK，会把板侧采到的 RTT
    # 撑到几十毫秒（实测 srtt 33 ms），吞吐也被 ACK 节奏卡住。TCP_QUICKACK 是
    # 一次性标志，每收一次都要重新武装，所以放在循环里。
    if hasattr(socket, "TCP_QUICKACK"):
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_QUICKACK, 1)

    expect = bytes(pattern(i) for i in range(EXPECT_BYTES))
    got = bytearray()
    mismatches = 0
    first_bad = None
    sum8 = 0
    t0 = None
    t_last = None
    try:
        while True:
            chunk = c.recv(65536)
            if hasattr(socket, "TCP_QUICKACK"):
                c.setsockopt(socket.IPPROTO_TCP, socket.TCP_QUICKACK, 1)
            if not chunk:
                break
            if t0 is None:
                t0 = time.monotonic()
            t_last = time.monotonic()
            base = len(got)
            # 快路径：整块切片比较（C 速度）。逐字节 Python 循环要几千万条
            # 指令，会把接收端自己的 recv 卡住 ~30 ms，测出来的“吞吐”其实是
            # Python 的速度，不是链路/板子的速度。
            if chunk == expect[base : base + len(chunk)]:
                pass
            else:
                # 慢路径：只在不等时定位第一个坏字节（错位/重复/漏发）。
                for i, b in enumerate(chunk):
                    off = base + i
                    if off < EXPECT_BYTES and b != expect[off]:
                        mismatches += 1
                        if first_bad is None:
                            first_bad = off
            sum8 = (sum8 + sum(chunk)) & 0xFFFFFFFF
            got.extend(chunk)
            if len(got) % (16 * 1024) < len(chunk):
                print("progress bytes=%d" % len(got), flush=True)
    except socket.timeout:
        print("recv-timeout after %d bytes" % len(got), flush=True)
    finally:
        # 用 RST 关闭：本 lab 不验 FIN（那是 ch20 的判据），而 TIME_WAIT 留在主机侧
        # 会让**下一次**板子的 SYN（同一四元组 10.42.0.240:40000 → 10.42.0.1:9000）
        # 只收到 challenge ACK，表现为“板子一直 RTO、主机 accept 不返回”。
        try:
            c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        except OSError:
            pass
        c.close()
        s.close()

    elapsed = (t_last - t0) if (t0 is not None and t_last is not None) else 0.0
    bps = int(len(got) / elapsed) if elapsed > 0 else 0
    print(
        "done bytes=%d expected=%d elapsed_ms=%.2f bps=%d mismatches=%d first_bad=%s sum8=0x%08x"
        % (
            len(got),
            EXPECT_BYTES,
            elapsed * 1000.0,
            bps,
            mismatches,
            "none" if first_bad is None else first_bad,
            sum8,
        ),
        flush=True,
    )
    ok = len(got) == EXPECT_BYTES and mismatches == 0
    print("verdict=%s" % ("pass" if ok else "fail"), flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
