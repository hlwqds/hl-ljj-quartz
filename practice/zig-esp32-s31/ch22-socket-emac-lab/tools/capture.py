#!/usr/bin/env python3
"""板侧串口抓取：自己复位板子，避免“抓取进程占着口、esptool 打不开”的竞态。

用法：
    python3 tools/capture.py --port /dev/ttyUSB1 --seconds 20 --out /tmp/run.log

复位用 CP2102N 的 DTR/RTS → EN/BOOT 时序（与 esptool 的 classic reset 相同），
所以**不要**同时跑别的东西占这个口（包括 `cat`/miniterm）。
"""
import argparse
import sys
import time

try:
    import serial
except ImportError:
    sys.exit("需要 pyserial：本机用 /nix/store/...-python3.14-pyserial-3.5 的解释器")


def classic_reset(port: "serial.Serial") -> None:
    port.setDTR(False)
    port.setRTS(True)   # EN = low ⇒ 复位
    time.sleep(0.15)
    port.setRTS(False)  # 释放复位
    time.sleep(0.05)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB1")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--seconds", type=float, default=20.0)
    ap.add_argument("--out", default="/tmp/board.log")
    ap.add_argument("--no-reset", action="store_true")
    args = ap.parse_args()

    with serial.Serial(args.port, args.baud, timeout=0.2) as p:
        if not args.no_reset:
            classic_reset(p)
        t0 = time.monotonic()
        with open(args.out, "wb") as f:
            while time.monotonic() - t0 < args.seconds:
                chunk = p.read(4096)
                if chunk:
                    f.write(chunk)
                    f.flush()
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
