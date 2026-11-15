#!/usr/bin/env python3
"""最小 MQTT-over-TLS 服务端桩：只为了让板侧的 CONNECT/PUBLISH 有对端可验收。

- TLS 1.3，证书用 certs/server-cert.pem（与固件里的 PIN/锚同一份）；
- 读到 CONNECT 回 CONNACK(accepted)，读到 PUBLISH 打印 topic/payload 后退出。

用法：python3 tools/mqtt_stub.py [--port 8883]
"""
import argparse
import socket
import ssl
import struct
import sys
import time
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


def serve(ctx, raw, drop_pingresp: bool = False, retained: dict | None = None, session: int = 1, state: dict | None = None, dup_qos2: bool = False, drop_first_puback: bool = False, coalesce: bool = False, split: bool = False, split_bytes: int = 0) -> None:
    if retained is None:
        retained = {}
    if state is None:
        state = {"established": False, "queue": []}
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
                connect_flags = body[7]
                clean = bool(connect_flags & 0x02)
                print(f"mqtt-stub: CONNECT client_id={cid!r} clean_session={clean}", flush=True)
                state["persistent"] = not clean
                if clean:
                    state["established"] = False
                    state["queue"].clear()
                    present = 0
                else:
                    present = 1 if state["established"] else 0
                    state["established"] = True
                s.sendall(bytes([0x20, 0x02, present, 0x00]))
                print(f"mqtt-stub: CONNACK session_present={present}", flush=True)
            elif ptype == 8:  # SUBSCRIBE
                packet_id = struct.unpack(">H", body[0:2])[0]
                tlen = struct.unpack(">H", body[2:4])[0]
                filt = body[4:4 + tlen].decode(errors="replace")
                print(f"mqtt-stub: SUBSCRIBE id={packet_id} filter={filt!r}", flush=True)
                # SUBACK: 90 03 <id> <granted qos0>
                s.sendall(b"\x90\x03" + struct.pack(">H", packet_id) + b"\x00")
                print("mqtt-stub: SUBACK", flush=True)
                if session == 1:
                    # 第一轮：发布一条 retained 消息（QoS2, id=21），同时存进 retained 字典。
                    topic = b"s31/cmd"
                    payload = b"retained-qos2"
                    retained[topic] = payload
                    body = struct.pack(">H", len(topic)) + topic + struct.pack(">H", 21) + payload
                    flags = 0x05  # qos=2 (bits 2:1 = 10) | retain=1
                    s.sendall(bytes([0x30 | flags, len(body)]) + body)
                    print("mqtt-stub: PUBLISH qos2 retain id=21 sent (stored)", flush=True)
                    if dup_qos2:
                        # 同一个 packet id 再发一次：生产 session 的去重表应当只回 PUBREC、不再上抛。
                        s.sendall(bytes([0x30 | flags, len(body)]) + body)
                        print("mqtt-stub: PUBLISH qos2 retain id=21 sent (duplicate of the same id)", flush=True)
                for topic, payload in state["queue"]:
                    body = struct.pack(">H", len(topic)) + topic + payload
                    s.sendall(bytes([0x30, len(body)]) + body)
                    print("mqtt-stub: PUBLISH qos0 sent (delivered from session queue)", flush=True)
                state["queue"].clear()
                if session == 2:
                    # 第二轮：不再 fresh publish，只从存储投递——这才是 retained 的语义。
                    for topic, payload in retained.items():
                        body = struct.pack(">H", len(topic)) + topic + struct.pack(">H", 21) + payload
                        flags = 0x05
                        s.sendall(bytes([0x30 | flags, len(body)]) + body)
                        print(f"mqtt-stub: PUBLISH qos2 retain id=21 sent (delivered from retained store)", flush=True)
                # 主动推一条下行 PUBLISH(qos0)，验证服务端→板侧方向
                topic = b"s31/cmd"
                payload = b"hello-board"
                one = b"\x30" + bytes([2 + len(topic) + len(payload)]) + struct.pack(">H", len(topic)) + topic + payload
                if split_bytes > 0:
                    # 极端分片：把整包按 N 字节切成多条 record，考验缓冲逻辑。
                    for off in range(0, len(one), split_bytes):
                        s.sendall(one[off:off + split_bytes])
                        time.sleep(0.02)
                    print(f"mqtt-stub: PUBLISH dripped in {-(-len(one)//split_bytes)} record(s) of {split_bytes} B", flush=True)
                elif split:
                    # 一个 MQTT 报文拆成两条 TLS record：板侧必须先缓冲半个包。
                    cut = len(one) // 2
                    s.sendall(one[:cut])
                    print("mqtt-stub: PUBLISH split part 1 sent", flush=True)
                    time.sleep(0.05)
                    s.sendall(one[cut:])
                    print("mqtt-stub: PUBLISH split part 2 sent", flush=True)
                elif coalesce:
                    payload2 = b"second-in-one-record"
                    two = b"\x30" + bytes([2 + len(topic) + len(payload2)]) + struct.pack(">H", len(topic)) + topic + payload2
                    s.sendall(one + two)  # 两个 MQTT 报文 = 一条 TLS record
                    print("mqtt-stub: PUBLISH x2 coalesced into one record", flush=True)
                else:
                    s.sendall(one)
                    print("mqtt-stub: PUBLISH downstream topic='s31/cmd' payload=b'hello-board'", flush=True)
            elif ptype == 3:  # PUBLISH
                pflags = hdr
                qos = (hdr >> 1) & 0x3
                tlen = struct.unpack(">H", body[0:2])[0]
                topic = body[2:2 + tlen].decode(errors="replace")
                if qos == 0:
                    payload = body[2 + tlen:]
                    print(f"mqtt-stub: PUBLISH qos0 topic={topic!r} payload={payload!r}", flush=True)
                    continue
                packet_id = struct.unpack(">H", body[2 + tlen:4 + tlen])[0]
                payload = body[4 + tlen:]
                dup = bool(pflags & 0x08)
                print(f"mqtt-stub: PUBLISH qos{qos} id={packet_id} dup={int(dup)} topic={topic!r} payload={payload!r}", flush=True)
                if drop_first_puback and qos == 1 and not dup:
                    print("mqtt-stub: PUBACK suppressed (waiting for the retransmission)", flush=True)
                    continue
                if qos == 2:
                    s.sendall(b"\x50\x02" + struct.pack(">H", packet_id))  # PUBREC
                    print(f"mqtt-stub: PUBREC id={packet_id} sent", flush=True)
                else:
                    s.sendall(b"\x40\x02" + struct.pack(">H", packet_id))
                    print(f"mqtt-stub: PUBACK id={packet_id} sent", flush=True)
            elif ptype == 5:  # PUBREC（板子收到我们的 QoS2 PUBLISH）
                pid = struct.unpack(">H", body)[0]
                print(f"mqtt-stub: PUBREC id={pid} recv", flush=True)
                s.sendall(b"\x62\x02" + struct.pack(">H", pid))  # PUBREL
                print(f"mqtt-stub: PUBREL id={pid} sent", flush=True)
            elif ptype == 6:  # PUBREL（板子确认我们的 QoS2 下推）
                pid = struct.unpack(">H", body)[0]
                print(f"mqtt-stub: PUBREL id={pid} recv", flush=True)
                s.sendall(b"\x70\x02" + struct.pack(">H", pid))  # PUBCOMP
                print(f"mqtt-stub: PUBCOMP id={pid} sent", flush=True)
            elif ptype == 7:  # PUBCOMP（板子对我们下推的 QoS2 完成）
                pid = struct.unpack(">H", body)[0]
                print(f"mqtt-stub: PUBCOMP id={pid} recv", flush=True)
            elif ptype == 12:  # PINGREQ
                if drop_pingresp:
                    # 保持连接打开但不回 PINGRESP：证明板侧是**计时器**超时，
                    # 不是对端 FIN 触发的重连。板子 2 s 后自己断开，这里最多等 6 s。
                    print("mqtt-stub: PINGREQ (silent: no PINGRESP, connection held open)", flush=True)
                    s.settimeout(6)
                    try:
                        s.recv(1)
                    except Exception:
                        pass
                    break
                print("mqtt-stub: PINGREQ", flush=True)
                s.sendall(b"\xD0\x00")  # PINGRESP
                print("mqtt-stub: PINGRESP", flush=True)
            elif ptype == 14:  # DISCONNECT
                print("mqtt-stub: DISCONNECT", flush=True)
                if state.get("persistent", False):
                    state["queue"].append((b"s31/cmd", b"queued-while-offline"))
                    print("mqtt-stub: queued a message for the offline period", flush=True)
                break


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8883)
    ap.add_argument("--accepts", type=int, default=1, help="how many connections to serve (reconnect test uses 2)")
    ap.add_argument("--dup-qos2", action="store_true", help="send the same QoS2 publish twice (dedupe test)")
    ap.add_argument("--drop-first-puback", action="store_true", help="ignore the first QoS1 PUBLISH, ack the retransmission")
    ap.add_argument("--coalesce", action="store_true", help="send two MQTT packets inside one TLS record")
    ap.add_argument("--split", action="store_true", help="send one MQTT packet across two TLS records")
    ap.add_argument("--split-bytes", type=int, default=0, help="drip the downstream publish N bytes per TLS record")
    ap.add_argument("--drop-pingresp-on", type=int, nargs="*", default=[],
                    help="1-based session indexes that never answer PINGREQ (keepalive-timeout test)")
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
    retained: dict[bytes, bytes] = {}
    session_state = {"established": False, "queue": []}
    for sess in range(args.accepts):
        raw, _ = ls.accept()
        print(f"mqtt-stub: accepted session {sess + 1}/{args.accepts}", flush=True)
        serve(ctx, raw, drop_pingresp=(sess + 1) in args.drop_pingresp_on, retained=retained, session=sess + 1, state=session_state, dup_qos2=args.dup_qos2, drop_first_puback=args.drop_first_puback, coalesce=args.coalesce, split=args.split, split_bytes=args.split_bytes)
    return 0


if __name__ == "__main__":
    sys.exit(main())
