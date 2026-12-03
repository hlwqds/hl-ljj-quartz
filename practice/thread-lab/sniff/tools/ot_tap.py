#!/usr/bin/env python3
"""Record the OT-TAP lines of one to four thread-lab nodes into a pcapng for Wireshark.

Each tapped node runs firmware built with CONFIG_LAB_OT_TAP=y and prints one line per
802.15.4 frame it sends or receives:

    OT-TAP <T|R> <time_us> <len> <rssi|-> <hex PSDU, with two FCS placeholder bytes>

While recording, the nodes can be reset or driven over their consoles, so a flow
(attach, ping, leader change) is reproduced on demand:

    ot_tap.py --out attach.pcapng --seconds 40 \
        --node s31=/dev/ttyUSB0 --node c6=/dev/ttyUSB1 --raw-dir logs/attach \
        --step wait:3 --step mark:C6-reset --step reset:c6 --step wait:30

Steps run in the given order after the capture starts:
    wait:<seconds>       sleep
    mark:<text>          attach a comment to the next captured frame (Wireshark shows it)
    reset:<node>         reset that board through its serial DTR/RTS lines
    cmd:<node>:<ot-cli>  send one line to that board's console
    until:<node>:<text>:<seconds>  go on once that node printed a line containing <text>

What ends up in the file
------------------------
* One tap: every frame the node sent or received, in the order its own clock saw
  it (device timestamps, so serial latency does not distort the spacing; the host
  clock only fixes where the axis starts). Frames the node sent are stored as
  plaintext (see below); frames it received are stored as they came off the air.
* Two or more taps: one entry per transmission attempt. The sender's copy becomes
  the packet; what the other taps logged is folded into its comment, separated by
  semicolons: "received by c6, rssi -10 dBm" for an attempt that tap logged, "repeat
  transmission, the c6 tap logged another copy" for a retry it did not log while it
  logged another attempt of the same frame, "not seen by the c6 tap" for a frame it
  never logged. Broadcast attempts name every other tap; unicast ones only the tap
  the destination address belongs to. The device clocks are aligned on matched
  pairs. This is the complete record of the network except for ACK frames, which
  the MAC layer never hands to the tap.

A tap with transmit results also reports how every attempt ended (OT-TAP D lines):
OK, NOACK (on air, not acknowledged: the MAC retries or gives up) or CCA (channel
busy, nothing went on air). CCA starts are not frames, so they are not written as
packets; the attempt that follows says "channel busy Nx before this attempt". The
retry statistics printed at the end (and written with --stats) count a frame once
however many times it was sent.

Sent frames and security: the tap fires before the radio applies MAC-layer security
(key id mode 1), so a sent frame is the plaintext payload followed by a reserved
MIC placeholder. ot_tap.py removes the auxiliary security header and the placeholder
and clears the security bit, so Wireshark shows the payload directly. MLE frames
(key id mode 2) are secured in software before the tap and stay as on air; they
decrypt in Wireshark with the Thread key (see README.md).

The file uses link type 230 (802.15.4 without FCS) and absolute UTC timestamps.

Console logs saved with --raw-dir can be rebuilt without the hardware:
    ot_tap.py --from-log logs/attach --node s31 --node c6 --out attach.pcapng
"""

import argparse
import collections
import gzip
import os
import queue
import re
import statistics
import struct
import sys
import threading
import time

LINKTYPE_IEEE802_15_4_NOFCS = 230
TAP_LINE = re.compile(rb"OT-TAP (T|R) (\d+) (\d+) (-?\d+|-) ([0-9a-f]+)\r?$")
DROP_LINE = re.compile(rb"OT-TAP DROP (\d+)\r?$")

# How the driver reported the end of a transmission attempt; names the attempt by
# MAC sequence number and MAC frame counter.
DONE_LINE = re.compile(rb"OT-TAP D (\d+) (OK|NOACK|CCA|ABORT|ERR) ([0-9a-f]{2}) ([0-9a-f]{8})\r?$")
MIC_LEN = {0: 0, 1: 4, 2: 8, 3: 16, 4: 0, 5: 4, 6: 8, 7: 16}
KEY_ID_LEN = {0: 0, 1: 1, 2: 5, 3: 9}
# From transmit start to the receiver's "receive done" there is the CSMA backoff (at
# most 31 units of 320 µs with OpenThread's default macMaxBE) and the frame itself.
MAX_BACKOFF = 31 * 320
# How far the aligned clocks are trusted when telling byte-identical retries apart.
RETRY_CLOCK_TOLERANCE = 2_000
# Most taps ot_tap.py merges; every tap is paired with every other.
MAX_NODES = 4
# Attempts of one frame follow each other within milliseconds; MAC sequence numbers
# wrap every 256 frames, so a later frame can carry the same number.
FRAME_GAP_US = 500_000


def option(code, data):
    pad = (-len(data)) % 4
    return struct.pack("<HH", code, len(data)) + data + b"\0" * pad


def block(block_type, body):
    total = 12 + len(body)
    return struct.pack("<II", block_type, total) + body + struct.pack("<I", total)


class Pcapng:
    def __init__(self, path):
        self.file = open(path, "wb")
        self.file.write(block(
            0x0A0D0D0A,
            b"\x4d\x3c\x2b\x1a" + struct.pack("<HHq", 1, 0, -1)
            + option(4, b"ot_tap.py") + option(0, b""),
        ))
        self.file.write(block(
            1,
            struct.pack("<HHI", LINKTYPE_IEEE802_15_4_NOFCS, 0, 0)
            + option(2, b"ot-tap") + option(9, bytes([6])) + option(0, b""),
        ))

    def frame(self, when_us, is_tx, psdu, comments):
        # A pcapng timestamp is one 64-bit count of microseconds since the epoch, kept
        # as two 32-bit words.
        units = max(when_us, 0)
        pad = b"\0" * ((-len(psdu)) % 4)
        opts = option(2, struct.pack("<I", 2 if is_tx else 1))
        for text in comments:
            opts += option(1, text.encode("utf-8"))
        self.file.write(block(
            6,
            struct.pack("<IIIII", 0, units >> 32, units & 0xFFFFFFFF, len(psdu), len(psdu))
            + psdu + pad + opts + option(0, b""),
        ))

    def close(self):
        self.file.close()


def parse_security(frame):
    """Return (payload_start, key_id_mode, level) or None when the frame is not secured."""
    fcf = struct.unpack_from("<H", frame, 0)[0]
    if not fcf & 0x0008:
        return None
    dam = (fcf >> 10) & 3
    sam = (fcf >> 14) & 3
    addr_len = {0: 0, 1: 0, 2: 2, 3: 8}
    pos = 3 + 2 + addr_len[dam] + addr_len[sam]
    level = frame[pos] & 7
    kim = (frame[pos] >> 3) & 3
    return pos + 1 + 4 + KEY_ID_LEN[kim], kim, level


def plaintext_copy(frame):
    """Turn the pre-security copy of a sent frame into the unsecured frame Wireshark can read."""
    info = parse_security(frame)
    if info is None:
        return frame
    payload_start, kim, level = info
    if kim != 1:
        return frame
    mic_len = MIC_LEN[level]
    end = len(frame) - mic_len if mic_len else len(frame)
    return bytes([frame[0] & ~0x08, frame[1]]) + frame[2:payload_start - 1 - 4 - KEY_ID_LEN[kim]] + frame[payload_start:end]


def pair_key(frame):
    """Identifies one transmission in both taps: MAC header and auxiliary security header."""
    info = parse_security(frame)
    if info is None:
        return frame
    return frame[:info[0]]



def family_key(frame):
    """`pair_key` with the MAC frame counter blanked. A frame secured by the MAC (key id
    mode 1) may get a new counter on a retry, so its retries can differ in `pair_key`;
    they always share this key. Other frames are byte-identical across retries."""
    info = parse_security(frame)
    if info is None or info[1] != 1:
        return pair_key(frame)
    counter = info[0] - KEY_ID_LEN[1] - 4
    return frame[:counter] + b"\0" * 4 + frame[counter + 4:info[0]]


def airtime(psdu_length):
    """Microseconds a frame spends on air at 250 kbit/s: preamble, SFD and header,
    then 32 µs per byte including the FCS."""
    return 192 + 32 * (psdu_length + 2)


def mac_dst(frame):
    """Destination address of a data frame as (kind, value): ('s', short address) or
    ('x', extended address bytes as on air). None when the frame has none."""
    fcf = struct.unpack_from("<H", frame, 0)[0]
    mode = (fcf >> 10) & 3
    pos = 3 + 2  # frame control, sequence number, destination PAN ID
    if mode == 2:
        return ("s", struct.unpack_from("<H", frame, pos)[0])
    if mode == 3:
        return ("x", frame[pos:pos + 8])
    return None


def is_broadcast(frame):
    return mac_dst(frame) in (None, ("s", 0xffff))


def mac_identity(frame):
    """What a D line names a transmission by: (MAC sequence number, MAC frame
    counter, 0 when the frame is not secured)."""
    info = parse_security(frame)
    if info is None:
        return frame[2], 0
    pos = info[0] - KEY_ID_LEN[info[1]] - 4
    return frame[2], int.from_bytes(frame[pos:pos + 4], "little")

class PortReader(threading.Thread):
    """Reads lines from a serial port; every line goes to `sink`, raw bytes to `raw`."""

    def __init__(self, port, sink, raw, baud=115200):
        super().__init__(daemon=True)
        import serial  # pyserial: the ESP-IDF python environment already has it

        self.serial = serial.Serial(port, baud, timeout=0.1)
        self.sink = sink
        self.raw = raw
        self.buffer = b""
        self.stop = threading.Event()

    def run(self):
        while not self.stop.is_set():
            data = self.serial.read(4096)
            if not data:
                continue
            self.raw(data)
            self.buffer += data
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                self.sink(line.rstrip(b"\r"))

    def reset_board(self):
        self.serial.setDTR(False)
        self.serial.setRTS(True)
        time.sleep(0.1)
        self.serial.setRTS(False)

    def send(self, line):
        self.serial.write(line.encode("utf-8") + b"\r\n")


class Frame:
    __slots__ = ("node", "time_us", "is_tx", "rssi", "data", "htime_us", "seg", "done")

    def __init__(self, node, time_us, is_tx, rssi, data, htime_us):
        self.node = node
        self.time_us = time_us
        self.is_tx = is_tx
        self.rssi = rssi
        self.data = data
        self.htime_us = htime_us  # host clock when the line had arrived
        self.seg = None           # (node, segment): a reset starts a new device clock
        self.done = None         # how the attempt ended ("OK", "NOACK", "CCA", ...), from a D line


class Capture:
    """Collects frames from the taps; `write()` aligns the clocks and emits the pcapng."""

    def __init__(self):
        self.frames = queue.Queue()
        self.pending_marks = []   # (host time, text); each goes on the first frame that follows
        self.recent_lines = {}   # node -> its last console lines that are not tap output, for `until` steps
        self.stats = {"bad": 0, "drop": 0}
        self.retry_stats = {}
        self.pending_tx = {}     # node -> the sent copy the next D line belongs to
        self.retry_frames = []

    def on_line(self, node):
        def sink(line):
            if b"OT-TAP " not in line:
                self.recent_lines.setdefault(node, collections.deque(maxlen=30)).append(line)
            start = line.find(b"OT-TAP ")  # console prompts may be printed in front
            if start < 0:
                return
            line = line[start:]
            drop = DROP_LINE.match(line)
            if drop:
                self.stats["drop"] = max(self.stats["drop"], int(drop.group(1)))
                return
            done = DONE_LINE.match(line)
            if done:
                time_us, result, seq, counter = done.groups()
                frame = self.pending_tx.get(node)
                if (frame is not None and frame.done is None
                        and (int(seq, 16), int(counter, 16)) == mac_identity(frame.data)):
                    frame.done = result.decode()
                return
            match = TAP_LINE.match(line)
            if not match:
                self.stats["bad"] += 1
                return
            is_tx, time_us, length, rssi, hexdata = match.groups()
            psdu = bytes.fromhex(hexdata.decode())
            if len(psdu) != int(length):
                self.stats["bad"] += 1
                return
            frame = Frame(node, int(time_us), is_tx == b"T", rssi.decode(), psdu[:-2], time.time() * 1e6)
            if frame.is_tx:
                self.pending_tx[node] = frame
            self.frames.put(frame)
        return sink

    def drain(self, deadline):
        out = []
        while True:
            try:
                out.append(self.frames.get(timeout=0.2))
            except queue.Empty:
                if time.time() >= deadline:
                    return out
            if self.frames.empty() and time.time() >= deadline:
                return out

    def write(self, out_path, collected):
        if not collected:
            Pcapng(out_path).close()
            return 0, ["no frames"]

        # A reset restarts a node's clock: split its records into segments (arrival order).
        segments, prev = {}, {}
        for f in collected:
            if f.node in prev and f.time_us < prev[f.node] - 1_000_000:
                segments[f.node] = segments.get(f.node, 0) + 1
            prev[f.node] = f.time_us
            f.seg = (f.node, segments.get(f.node, 0))
        nodes = sorted({f.node for f in collected})

        by_seg = {}
        for f in collected:
            by_seg.setdefault(f.seg, []).append(f)
        host_off = {s: statistics.median(f.time_us - f.htime_us for f in fs) for s, fs in by_seg.items()}
        reference = min(by_seg, key=lambda s: min(f.htime_us for f in by_seg[s]))
        others = {node: [n for n in nodes if n != node] for node in nodes}

        def align(pairs):
            """`rel[s]`: device clock of segment s minus the reference clock. The copy a
            receiver logs comes between one frame time on air and that plus the CSMA
            backoff after the transmit start it belongs to, so every pair brackets the
            difference of the two clocks. Pairs of byte-identical retries are only a
            first guess (see `pair_up`) and serve a segment only when it has no other
            pair; a segment without any pair falls back to the host arrival clock."""
            def settle(rel, exact_only):
                while True:
                    votes = {}
                    for tx, rx in pairs:
                        if exact_only and (pair_key(tx.data), tx.node) in identical:
                            continue
                        difference = rx.time_us - tx.time_us
                        if tx.seg in rel and rx.seg not in rel:
                            # the receiver's clock = v - (backoff + frame time)
                            votes.setdefault(rx.seg, []).append((difference + rel[tx.seg], False, airtime(len(tx.data))))
                        elif rx.seg in rel and tx.seg not in rel:
                            # the sender's clock = v + (backoff + frame time)
                            votes.setdefault(tx.seg, []).append((rel[rx.seg] - difference, True, airtime(len(tx.data))))
                    if not votes:
                        return rel
                    for seg, values in votes.items():
                        low = max(v + (a if sender else -a - MAX_BACKOFF) for v, sender, a in values)
                        high = min(v + (a + MAX_BACKOFF if sender else -a) for v, sender, a in values)
                        rel[seg] = (low + high) / 2

            rel = settle({reference: 0}, True)
            rel = settle(rel, False)
            for seg in by_seg:
                rel.setdefault(seg, host_off[seg] - host_off[reference])
            return rel

        def pair_up(rel):
            """One (sent copy, received copy) pair per copy a receiver logged. A frame
            secured by the MAC gets a fresh frame counter on every attempt, so its copies
            pair up exactly. Byte-identical retries (MLE frames) pair in arrival order
            while `rel` is None, by time once the clocks are aligned."""
            pairs = []
            for (key, node), tx_list in sent.items():
                for receiver in others[node]:
                    rx_list = seen.get((key, receiver), [])
                    if rel is not None and (key, node) in identical:
                        pairs += timed(tx_list, rx_list, rel)
                    else:
                        pairs += list(zip(tx_list, rx_list))
            return pairs

        def timed(tx_list, rx_list, rel):
            """The copy a receiver logged follows the attempt it heard by the frame time
            plus the CSMA backoff. Attempts are further apart than that, so the latest
            attempt that fits is the one; a copy that fits no attempt keeps its
            arrival-order match."""
            def at(f):
                return f.time_us - rel[f.seg]

            left = sorted(tx_list, key=at)
            out, used = [], set()
            for rx in sorted(rx_list, key=at):
                span = airtime(len(rx.data))
                candidates = [tx for tx in left if id(tx) not in used
                              and span - RETRY_CLOCK_TOLERANCE <= at(rx) - at(tx)
                              <= span + MAX_BACKOFF + RETRY_CLOCK_TOLERANCE]
                if candidates:
                    out.append((candidates[-1], rx))
                    used.add(id(candidates[-1]))
            logged = {id(rx) for _, rx in out}
            return out + list(zip([tx for tx in tx_list if id(tx) not in used],
                                  [rx for rx in rx_list if id(rx) not in logged]))

        # A start the driver ended with CCA never went on air: it is not an attempt.
        # Logs from firmware without D lines count every start as an attempt.
        sent, seen = {}, {}
        for f in collected:
            if f.is_tx and f.done == "CCA":
                continue
            (sent if f.is_tx else seen).setdefault((pair_key(f.data), f.node), []).append(f)
        identical = {(key, node) for (key, node), tx_list in sent.items()
                     if len(set(f.data for f in tx_list)) < len(tx_list)}
        deferred = [f for f in collected if f.is_tx and f.done == "CCA"]

        pairs = pair_up(None)
        for _ in range(2):
            rel = align(pairs)
            pairs = pair_up(rel)

        received = {}  # sent copy -> the copies its receivers logged, at most one per tap
        for tx, rx in pairs:
            received.setdefault(id(tx), []).append(rx)
        paired_rx = {id(rx) for _, rx in pairs}
        logged_families = {(family_key(f.data), f.node) for f in collected if not f.is_tx}

        def adjusted(f):
            return f.time_us - rel[f.seg]

        # Every frame is placed from the same integer origin (the earliest frame, on the
        # host clock of the reference segment), so the spacing between frames is exact
        # to the microsecond whatever the wall-clock anchor of a rebuild.
        origin_us = round(min(adjusted(f) for f in collected))
        base_us = round(min(f.htime_us for f in by_seg[reference]))

        def stamp(f):
            return base_us + round(adjusted(f)) - origin_us

        # Which tap sits behind a unicast destination: the radio only hands a node
        # frames addressed to it, so a logged copy names the destination. An address
        # belongs to the latest tap that received it before a given frame.
        dest_log = sorted((adjusted(tx), mac_dst(tx.data), rx.node) for tx, rx in pairs
                          if not is_broadcast(tx.data))

        def destination(f):
            """The node a sent copy is addressed to; None for broadcast or unknown."""
            if is_broadcast(f.data):
                return None
            addr, node, later = mac_dst(f.data), None, None
            for when, candidate, receiver in dest_log:
                if candidate == addr:
                    if when <= adjusted(f):
                        node = receiver
                    elif later is None:
                        later = receiver
            return node or later

        emitted = []
        if len(nodes) >= 2:
            pending_busy = {}
            for f in sorted(collected, key=adjusted):
                if f.is_tx and f.done == "CCA":
                    # Never on air, so not a frame; the count goes on the attempt that follows.
                    key = (f.node, family_key(f.data))
                    pending_busy[key] = pending_busy.get(key, 0) + 1
                    continue
                busy = pending_busy.pop((f.node, family_key(f.data)), 0) if f.is_tx else 0
                if f.is_tx:
                    logged = received.get(id(f), [])
                    expected = others[f.node] if is_broadcast(f.data) else [destination(f)]
                    parts = [f"received by the {rx.node} tap, rssi {rx.rssi} dBm" for rx in logged]
                    for y in expected:
                        if y is None or any(rx.node == y for rx in logged):
                            continue
                        if (family_key(f.data), y) in logged_families:
                            parts.append(f"repeat transmission, the {y} tap logged another copy")
                        else:
                            parts.append(f"not seen by the {y} tap")
                    if not parts:
                        parts = [f"not seen by the {others[f.node][0]} tap" if len(nodes) == 2
                                 else "not seen by any other tap"]
                    note = "; ".join(parts)
                    if busy:
                        note += f"; channel busy {busy}x before this attempt"
                elif id(f) not in paired_rx:
                    note = ("no matching sent copy on the other tap" if len(nodes) == 2
                            else "no matching sent copy on any other tap")
                else:
                    continue
                emitted.append((stamp(f), f, note))
        else:
            emitted = [(stamp(f), f, "tx" if f.is_tx else f"rx, rssi {f.rssi} dBm") for f in collected]
        emitted.sort(key=lambda e: e[0])

        marks, placed = sorted(self.pending_marks), 0
        del self.pending_marks[:]
        writer = Pcapng(out_path)
        for when, f, note in emitted:
            # A mark belongs to the first frame that reached the host after it.
            comments = []
            while placed < len(marks) and marks[placed][0] * 1e6 <= when:
                comments.append(marks[placed][1])
                placed += 1
            extra = ""
            data = f.data
            if f.is_tx:
                fixed = plaintext_copy(f.data)
                if fixed is not f.data:
                    data = fixed
                    extra = ", sent copy: security header removed, payload as handed to the radio"
            writer.frame(when, f.is_tx, data, comments + [f"{f.node} {note}{extra}"])
        writer.close()
        paired_segments = {s for pair in pairs for s in (pair[0].seg, pair[1].seg)}
        report = [
            f"{node} clock segment {index}: {rel[(node, index)] / 1e6:+.6f} s against "
            f"{reference[0]} segment {reference[1]} "
            f"({'matched pairs' if (node, index) in paired_segments else 'host clock'})"
            for (node, index) in sorted(by_seg)
        ]
        # Retry statistics: one frame however many times it was sent, per link.
        by_family = {}
        for f in collected:
            if f.is_tx and f.done != "CCA":
                by_family.setdefault((family_key(f.data), f.node), []).append(f)
        families = []
        for key, tx_list in sorted(by_family.items(), key=lambda item: adjusted(item[1][0])):
            for f in sorted(tx_list, key=adjusted):
                if not families or families[-1][0] != key or adjusted(f) - adjusted(families[-1][1][-1]) > FRAME_GAP_US:
                    families.append((key, [f]))
                else:
                    families[-1][1].append(f)
        self.retry_stats = {}
        self.retry_frames = []
        for _, attempts in families:
            node = attempts[0].node
            broadcast = is_broadcast(attempts[0].data)
            dest = None if broadcast else destination(attempts[0])
            heard_by = {y: [i for i, a in enumerate(attempts)
                            if any(rx.node == y for rx in received.get(id(a), []))]
                        for y in (others[node] if broadcast else [dest])}
            self.retry_frames.append({
                "t": round((adjusted(attempts[0]) - origin_us) / 1e6, 6), "from": node,
                "to": None if broadcast else dest, "broadcast": broadcast,
                "attempts": len(attempts), "heard": {y or "no tap": h[0] for y, h in heard_by.items() if h},
                "done": [a.done or "unknown" for a in attempts]})
            for y, heard in heard_by.items():
                link = self.retry_stats.setdefault(f"{node} -> {y or 'no tap'}", empty_link())
                link["frames"] += 1
                link["broadcast_frames"] += broadcast
                link["attempts"] += len(attempts)
                link["driver_ok"] += attempts[-1].done == "OK"
                link["driver_gave_up"] += attempts[-1].done == "NOACK"
                link["no_ack_attempts"] += sum(a.done == "NOACK" for a in attempts)
                link["unknown_attempts"] += sum(a.done is None for a in attempts)
                if heard:
                    key = str(heard[0])
                    link["retries_before_heard"][key] = link["retries_before_heard"].get(key, 0) + 1
                    link["attempts_after_first_heard"] += len(attempts) - heard[0] - 1
                else:
                    link["exhausted"] += 1
        for f in deferred:
            dest = None if is_broadcast(f.data) else destination(f)
            for y in (others[f.node] if dest is None else [dest]):
                self.retry_stats.setdefault(f"{f.node} -> {y or 'no tap'}", empty_link())["cca_deferrals"] += 1
        return len(emitted), report


def empty_link():
    return {"frames": 0, "broadcast_frames": 0, "attempts": 0, "exhausted": 0,
            "attempts_after_first_heard": 0, "retries_before_heard": {}, "cca_deferrals": 0,
            "driver_ok": 0, "driver_gave_up": 0, "no_ack_attempts": 0, "unknown_attempts": 0}

def retry_table(stats):
    """One line per link, from the air and from the sender's driver. The air says how
    many retries a frame needed before the receiver's tap heard it ("exhausted": never
    heard by that tap). The driver says how often the channel was busy (CCA) and how
    many frames it gave up on after unacknowledged attempts."""
    lines = []
    for link, s in sorted(stats.items()):
        retries = " ".join(f"{k}:{v}" for k, v in sorted(s["retries_before_heard"].items(), key=lambda kv: int(kv[0])))
        lines.append(
            f"{link}: {s['frames']} frames ({s['broadcast_frames']} broadcast), "
            f"{s['attempts']} attempts, retries before heard {retries or 'none'}, "
            f"exhausted {s['exhausted']}, after first heard {s['attempts_after_first_heard']}; "
            + (
                f"driver: CCA deferrals {s['cca_deferrals']}, no-ack attempts {s['no_ack_attempts']}, "
                f"ended OK {s['driver_ok']}, gave up {s['driver_gave_up']}"
                if not s["unknown_attempts"]
                else "driver: no result lines in this log (firmware without them)"
            )
        )
    return lines


def finish(capture, out_path, collected, stats_path=None, records_note=""):
    """Write the pcapng and print the clock alignment and the retry statistics."""
    count, report = capture.write(out_path, collected)
    print(f"wrote {out_path}: {count} frames{records_note}")
    for line in report:
        print("clock alignment:", line)
    for line in retry_table(capture.retry_stats):
        print("retry histogram:", line)
    if stats_path:
        import json

        with open(stats_path, "w") as out:
            json.dump({"links": capture.retry_stats, "frames": capture.retry_frames}, out, indent=1, sort_keys=True)
        print(f"wrote {stats_path}")


def read_log(path):
    """A console log as saved with --raw-dir; `.log.gz` files are read transparently."""
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rb") as log:
        return log.read()


def find_log(directory, name):
    """`<directory>/<name>.log`, or its gzipped form."""
    path = os.path.join(directory, f"{name}.log")
    return path if os.path.exists(path) else path + ".gz"


def convert_logs(logs, out_path, stats_path=None):
    """Offline rebuild of console logs saved with --raw-dir, plain or gzipped. Each
    log's mtime is taken as the arrival time of its last line; a segment that cannot
    be aligned on matched pairs has no better clock than that."""
    capture = Capture()
    collected = []
    for name, path in logs.items():
        sink = capture.on_line(name)
        for raw_line in read_log(path).split(b"\n"):
            sink(raw_line.rstrip(b"\r"))
        drained = capture.drain(deadline=0)
        if drained:
            mtime_us = os.path.getmtime(path) * 1e6
            for f in drained:
                f.htime_us = mtime_us - (drained[-1].time_us - f.time_us)
        collected += drained
    finish(capture, out_path, collected, stats_path)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--node", action="append", default=[],
                        help=f"NAME=SERIALPORT of a tapped node (one to {MAX_NODES})")
    parser.add_argument("--tap", help="shorthand for one tapped node called 'tap'")
    parser.add_argument("--out", required=True, help="output pcapng")
    parser.add_argument("--seconds", type=float, default=20.0, help="capture length from start")
    parser.add_argument("--step", action="append", default=[],
                        help="wait:N | mark:text | reset:<node> | cmd:<node>:<line> | until:<node>:<text>:<sec>")
    parser.add_argument("--raw-dir", help="directory for each node's console verbatim (<node>.log)")
    parser.add_argument("--from-log", help="no hardware: rebuild from <dir>/<node>.log saved with --raw-dir")
    parser.add_argument("--baud", type=int, default=115200,
                        help="console baud of every node (2000000 for the sdkconfig.defaults.tap profile)")
    parser.add_argument("--stats", help="also write the per-link retry statistics to this JSON file")
    args = parser.parse_args()

    if args.from_log:
        if not args.node or len(args.node) > MAX_NODES or any("=" in spec for spec in args.node):
            parser.error(f"--from-log takes one to {MAX_NODES} --node NAME and reads <dir>/<name>.log")
        convert_logs({name: find_log(args.from_log, name) for name in args.node}, args.out, args.stats)
        return
    nodes = {}
    for spec in (args.node + ([f"tap={args.tap}"] if args.tap else [])):
        name, _, port = spec.partition("=")
        if not port:
            parser.error(f"--node expects NAME=SERIALPORT, got {spec!r}")
        nodes[name] = port
    if not nodes or len(nodes) > MAX_NODES:
        parser.error(f"give one to {MAX_NODES} --node")

    capture = Capture()
    readers = {}
    for name, port in nodes.items():
        raw = None
        if args.raw_dir:
            os.makedirs(args.raw_dir, exist_ok=True)
            raw = open(os.path.join(args.raw_dir, f"{name}.log"), "wb")
        reader = PortReader(port, capture.on_line(name), raw.write if raw else (lambda d: None), args.baud)
        reader.start()
        readers[name] = (reader, raw)

    def run_steps():
        for step in args.step:
            kind, _, value = step.partition(":")
            if kind == "wait":
                time.sleep(float(value))
            elif kind == "until":
                # until:<node>:<text>:<seconds>: go on once the node printed a line with <text>.
                target, _, rest = value.partition(":")
                text, _, limit = rest.rpartition(":")
                deadline = time.time() + float(limit)
                if target not in readers:
                    sys.exit(f"--step until: unknown node {target!r}")
                capture.recent_lines.pop(target, None)
                seen = False
                while not seen and time.time() < deadline:
                    seen = any(text.encode() in line for line in capture.recent_lines.get(target, ()))
                    if not seen:
                        time.sleep(0.1)
                print(time.strftime("%H:%M:%S"), target, "until", repr(text),
                      "seen" if seen else "timed out", flush=True)
            elif kind == "mark":
                capture.pending_marks.append((time.time(), value))
                print(time.strftime("%H:%M:%S"), "mark:", value, flush=True)
            elif kind in ("reset", "cmd"):
                target, _, command = value.partition(":")
                if target not in readers:
                    sys.exit(f"--step {kind}: unknown node {target!r}")
                capture.pending_marks.append((time.time(), f"{target} {kind}: {command or ''}".rstrip()))
                print(time.strftime("%H:%M:%S"), target, kind, command, flush=True)
                if kind == "reset":
                    readers[target][0].reset_board()
                else:
                    readers[target][0].send(command)
            else:
                sys.exit(f"unknown step {step!r}")

    threading.Thread(target=run_steps, daemon=True).start()

    started = time.time()
    collected = []
    while time.time() - started < args.seconds:
        collected += capture.drain(deadline=started + args.seconds)
    for reader, raw in readers.values():
        reader.stop.set()
        if raw is not None:
            raw.close()
    rx_records = sum(1 for f in collected if not f.is_tx)
    finish(capture, args.out, collected, args.stats,
           f" from {len(collected)} tap records (tx {len(collected) - rx_records}, rx {rx_records});"
           f" malformed lines {capture.stats['bad']}")
    if capture.stats["drop"]:
        print(f"NOTE: a node dropped {capture.stats['drop']} frame(s) (tap queue full)")


if __name__ == "__main__":
    main()
