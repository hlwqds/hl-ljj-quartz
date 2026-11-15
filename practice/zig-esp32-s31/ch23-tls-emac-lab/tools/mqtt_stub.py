#!/usr/bin/env python3
"""最小 MQTT-over-TLS 服务端桩：只为了让板侧的 CONNECT/PUBLISH 有对端可验收。

- TLS 1.3，证书用 certs/server-cert.pem（与固件里的 PIN/锚同一份）；
- 读到 CONNECT 回 CONNACK(accepted)，读到 PUBLISH 打印 topic/payload 后退出。

用法：python3 tools/mqtt_stub.py [--port 8883]
"""
import argparse
import ssl
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def read_packet(sock):
    hdr = sock.recv(1)
    if not hdr:
        return None
    mult, value, n = 1, 0, 0
    while True:
        b = sock.recv(1)
        if not b:
            return None
        value += (b[0] & 0x7F) * mult
        n += 1
        if not b[0] & 0x80:
            break
        mult *= 128
        if n > 3:
            raise ValueError("remaining length too long")
    body = b""
    while len(body) < value:
        chunk = sock.recv(value - len(body))
        if not chunk:
            raise EOFError("short body")
        body += chunk
    return hdr[0], body


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8883)
    args = ap.parse_args()

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_cert_chain(ROOT / "certs/server-cert.pem", ROOT / "certs/server-key.pem")

    import socket
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", args.port))
    ls.listen(1)
    print(f"mqtt-stub: listening {args.port} (tls1.3)", flush=True)
    raw, _ = ls.accept()
    with ctx.wrap_socket(raw, server_side=True) as s:
        print("mqtt-stub: tls established", flush=True)
        while True:
            pkt = read_packet(s)
            if pkt is None:
                break
            hdr, body = pkt
            ptype = hdr >> 4
            if ptype == 1:  # CONNECT
                client_id_len = struct.unpack(">H", body[10:12])[0]
                cid = body[12:12 + client_id_len].decode(errors="replace")
                print(f"mqtt-stub: CONNECT client_id={cid!r}", flush=True)
                s.sendall(b"\x20\x02\x00\x00")  # CONNACK: session_present=0, accepted
            elif ptype == 3:  # PUBLISH (QoS0)
                tlen = struct.unpack(">H", body[0:2])[0]
                topic = body[2:2 + tlen].decode(errors="replace")
                payload = body[2 + tlen:]
                print(f"mqtt-stub: PUBLISH topic={topic!r} payload={payload!r}", flush=True)
                break
            elif ptype == 14:  # DISCONNECT
                print("mqtt-stub: DISCONNECT", flush=True)
                break
    return 0


if __name__ == "__main__":
    sys.exit(main())
