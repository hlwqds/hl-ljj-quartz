//! ch22-socket-emac-lab：把生产 socket 层（`components/net-sockets` 快照）接到真实 EMAC 链路上。
//!
//! 分工（R2.2b 的架构决定，写在这里免得下一个人重新发明）：
//!
//!   - **线上真相**：`tcp.Conn` —— 它才管 `snd_nxt/rcv_nxt/RTO/重传/状态机`；
//!   - **API 表面**：`Table`/`Socket` —— fd 表、`tx_buf/rx_buf`、`send/recv` 的 EAGAIN 语义；
//!   - **翻译**：`wire.fromTcp(seg, Bases)`，两套序号空间用 `Bases` 换算。
//!
//! 本文件只做三件接线的事：
//!
//!   1. RX：真实段 → `conn.onSegment`（线上真相）→ 同一段经 `wire.fromTcp` 镜像进
//!      `Table.deliver`（API 表面）。**镜像必须去重**：socket 层的 `.data` 分支不看
//!      `seg.seq`（按序到达假设），重传段再投递一次会把字节塞两遍、`rcv_nxt` 多算。
//!   2. TX：从 `Socket.txPeek()` 取应用字节（先线性化到栈上暂存区），交给
//!      `frame.buildDataFrame(.bytes)` 在 `emac.tx_buf` 里零拷贝组帧。
//!   3. ACK：`snd_una` 推进多少，就 `drainTx` 多少 —— `tx_buf` 是应用数据的唯一副本，
//!      提前消费掉就没法重传了。
//!
//! 场景：板侧 static 10.42.0.240，`listen` 40000 端口；主机作**客户端**连进来，
//! 板侧通过 socket API 发 64 KiB，主机逐字节校验后回 `close`。
const std = @import("std");
const hw = @import("hw.zig");
const log = @import("log.zig");
const trap = @import("trap.zig");
const regs = @import("regs.zig");
const descs = @import("descs.zig");
const emac = @import("emac.zig");
const pins = @import("pins.zig");
const apll = @import("apll.zig");
const phy = @import("phy.zig");
const inet = @import("inet.zig");
const ipv4 = @import("ipv4.zig");
const icmp = @import("icmp.zig");
const arp = @import("arp.zig");
const tcp = @import("tcp.zig");
const checksum = @import("checksum.zig");
const data_frame = @import("frame.zig");
const build_options = @import("build_options");
const netstub = @import("netstub.zig");
const wire = @import("wire.zig");
const socket = @import("socket.zig");
const rng = @import("rng.zig");

const local_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x22, 0x01 };
const board_ip: [4]u8 = .{ 10, 42, 0, 240 };
const host_ip: [4]u8 = .{ 10, 42, 0, 1 };
const listen_port: u16 = 40000;
const mdio_timeout_us: u32 = 2_000;
const dma_reset_timeout_us: u32 = 100_000;
/// 本章要发多少应用字节（主机按同一个生成函数逐字节校验）。
const total_bytes: usize = 64 * 1024;
const iss: u32 = 0x2026_2222;

/// 应用数据的确定性生成：主机侧 `tools/verify_client.py` 用同一个公式重算。
/// 不用常数填充：只为“能验”，也要能暴露“段边界错一位”这类错位。
fn appByte(i: usize) u8 {
    return @truncate((i * 37 + 11) ^ (i >> 8) ^ 0x5A);
}

var host_mac: ?[6]u8 = null;
var host_port: u16 = 0;
var arp_logged = false;

var tbl: socket.Table = .{};
var lfd: i8 = -1;
var cfd: ?u8 = null;
var conn: tcp.Conn = .{};
var bases: wire.Bases = .{ .local_iss = iss +% 1, .peer_iss = 0 };
var peer_iss_known = false;
/// 已经镜像给 socket 层的偏移（期望值就是 `Socket.rcv_nxt`）。
var mirrored: u32 = 0;
/// 已 `drainTx` 掉的字节数（= 对端已确认的应用字节）。
var drained: usize = 0;
/// 已经交给 `Socket.send` 的应用字节数。
var queued: usize = 0;
/// 接收阶段：主机先发这么多字节，板侧 `recv` 逐字节校验。
/// 4096 ≫ `rx_cap`(256)，所以主机**必须**被通告窗口卡住才能真正发完——
/// 这就是背压在真实链路上的判据（板侧 drain 后窗口才重新打开）。
const rx_expect: usize = 4096;
var rx_got: usize = 0;
var rx_mismatch: u32 = 0;
var rx_again: u32 = 0;
var rx_phase_done = false;
/// 最近一次真正送到对端的通告窗口（`socketWindow()` 的返回值）。
/// 只在窗口变大时补发 ACK，避免每个循环都灌一个纯 ACK。
var last_window_advertised: usize = 0;
/// 已组好的数据段计数（含重传），`-Ddrop-tx` 用它定位要丢掉的那一段。
var tx_data_seen: usize = 0;
var app_done = false;
var fin_sent = false;
/// 对端 RST：连接被强行拆掉，既没有 FIN 也不该进 TIME_WAIT。
var peer_rst = false;
var first_send_us: u64 = 0;
var last_state: tcp.State = .closed;
var arp_refresh_us: u64 = 0;
/// 已经完整服务过的客户端数（`-Dserves=N` 时 >1）。
var served: usize = 0;
/// 上一个连接用过的 fd：下一次 accept 拿到的 fd 若与它相同，就是槽位复用。
var last_fd: ?u8 = null;
var last_remote_port: u16 = 0;
var last_iss: u32 = iss;
/// 不属于任何已 accept 连接的段（上一条连接的残留 RST 等）：只计数，不逐条打印。
var stray_segments: u32 = 0;

/// 一条连接结束后的状态复位：socket 子 fd 由 socket 层自己置 closed，
/// 驱动这边把 Conn/Bases/阶段标志全部回到初值，然后重新 `listen` 等下一位客户端。
fn resetConnection() void {
    if (cfd) |fd| last_fd = fd;
    last_remote_port = host_port;
    last_iss = conn.iss;
    cfd = null;
    conn = .{};
    bases = .{ .local_iss = 0, .peer_iss = 0 };
    peer_iss_known = false;
    mirrored = 0;
    drained = 0;
    queued = 0;
    rx_got = 0;
    rx_mismatch = 0;
    rx_again = 0;
    rx_phase_done = false;
    last_window_advertised = 0;
    tx_data_seen = 0;
    app_done = false;
    fin_sent = false;
    peer_rst = false;
    first_send_us = 0;
    last_state = .closed;
    host_port = 0;
}

const Stats = struct {
    sends: u32 = 0,
    loops: u32 = 0,
    asm_cyc: u64 = 0,
    tx_cyc: u64 = 0,
    act_cyc: u64 = 0,
    poll_cyc: u64 = 0,
    poll_idle: u32 = 0,
    handle_cyc: u64 = 0,
    mirror_skip: u32 = 0,
    peek_cyc: u64 = 0,
};
var stats: Stats = .{};

/// 一条连接收尾后的去向：还有配额就复位并重新 listen（fd 会被 socket 层释放，
/// 下一次 accept 若拿到同一个编号就是复用），否则停机。
/// 返回 true 表示"继续主循环"。
fn nextOrHalt(reason: []const u8) bool {
    if (cfd == null) {
        // 没有 accept 过任何东西：这不是一条"服务完成的连接"，别消耗配额。
        stray_segments += 1;
        return true;
    }
    served += 1;
    log.line("ch22: connection done n={d} reason={s} fd={?d} port={d} iss=0x{x:0>8}", .{
        served, reason, cfd, host_port, conn.iss,
    });
    if (served >= build_options.serves) return false;
    resetConnection();
    conn.listen(iss +% @as(u32, @intCast(served)) *% 0x1000_0000);
    // 新连接的基址必须跟着新 ISS 走：`bases.local_iss` 是"数据流第一个字节"的序号（ISS+1）。
    bases = .{ .local_iss = conn.iss +% 1, .peer_iss = 0 };
    log.line("ch22: listen again for client {d} (iss=0x{x:0>8})", .{ served + 1, conn.iss });
    sendArpRequest();
    return true;
}

fn cycNow() u32 {
    return asm volatile ("csrr %[ret], mcycle"
        : [ret] "=r" (-> u32),
    );
}

fn cycToUs(c: u64) u64 {
    return c / 80;
}

fn sendFrame(dst: [6]u8, ethertype: u16, payload: []const u8) void {
    const f = emac.buildTestFrame(dst, local_mac, ethertype, payload);
    _ = emac.txFrame(f.len, 10_000) catch |e| log.line("tx: {s}", .{@errorName(e)});
    stats.sends += 1;
}

fn txInPlace(len: usize) void {
    const t0 = cycNow();
    _ = emac.txFrame(len, 10_000) catch |e| log.line("tx: {s}", .{@errorName(e)});
    stats.tx_cyc += cycNow() -% t0;
    stats.sends += 1;
}

/// 把 `tcp.Action` 编成帧：数据段的应用字节来自 socket 的待发区。
fn sendAction(a: tcp.Action) void {
    if (!a.send) return;
    // 主机可能在板子学到它的 MAC 之前就发 SYN（它先 ARP 到板子、再立刻握手）：
    // 那时组不出帧，丢掉即可——RTO 会重发 SYN-ACK，而那时 MAC 一定已学到。
    if (host_mac == null) return;
    const w0 = cycNow();
    defer stats.act_cyc += cycNow() -% w0;

    const hdr = tcp.Header{
        .src_port = listen_port,
        .dst_port = host_port,
        .seq = a.seq,
        .ack = a.ack,
        .flags = a.flags,
        .window = socketWindow(),
    };
    // 记下真正送出去的窗口：之后的窗口更新只在这个值变大时才需要补发。
    last_window_advertised = hdr.window;
    const opts: tcp.Options = if (a.flags.syn) .{ .mss = tcp.MSS_ETHERNET } else .{};

    if (a.payload_len > 0) {
        const s = &tbl.socks[cfd.?];
        // 应用数据先线性化：环形 `tx_buf` 折返时原始切片中间一段是旧数据。
        var scratch: [tcp.MSS_ETHERNET * 2]u8 = undefined;
        const p0 = cycNow();
        const n = s.txPeek(&scratch).n;
        stats.peek_cyc += cycNow() -% p0;
        const want: usize = @intCast(a.seq -% bases.local_iss); // socket 偏移
        const base = s.txSeqBase();
        if (want < base or want - base + a.payload_len > n) {
            log.line("tx: peek miss want={d} base={d} n={d} len={d}", .{ want, base, n, a.payload_len });
            return;
        }
        const at = want - base;
        const asm_t0 = cycNow();
        const flen = data_frame.buildDataFrame(emac.tx_buf[0..], .{ .bytes = scratch[at..][0..a.payload_len] }, .{
            .src_mac = local_mac,
            .dst_mac = host_mac.?,
            .src_ip = board_ip,
            .dst_ip = host_ip,
            .hdr = hdr,
            .offset = 0,
            .payload_len = a.payload_len,
            .total = a.payload_len,
            .ip_id = 0x2200,
        }) catch |e| {
            log.line("tx: frame {s}", .{@errorName(e)});
            return;
        };
        stats.asm_cyc += cycNow() -% asm_t0;
        // 确定性丢包（`-Ddrop-tx=N`）：帧已经组好，但故意不交给 DMA。
        // Conn 把它当在途，主机 dup-ACK / RTO 会触发重传；重传的字节仍从 tx_buf 取，
        // 因为 drainTx 只在 ACK 之后调 —— 这一步就是在验证那条契约。
        tx_data_seen += 1;
        if (build_options.drop_tx != 0 and tx_data_seen == build_options.drop_tx) {
            log.line("ch22: tx drop n={d} seq=0x{x:0>8} len={d}", .{ tx_data_seen, a.seq, a.payload_len });
            return;
        }
        txInPlace(flen);
        return;
    }

    var tseg: [tcp.MAX_HEADER]u8 = undefined;
    const hlen = tcp.encode(hdr, opts, "", &tseg) catch return;
    _ = checksum.fillTcp(board_ip, host_ip, tseg[0..hlen]);
    var pkt: [data_frame.ip_len + tcp.MAX_HEADER]u8 = undefined;
    var ih = ipv4.Header{ .total_len = @intCast(data_frame.ip_len + hlen), .id = 0x2200, .ttl = 64, .protocol = 6, .src = board_ip, .dst = host_ip };
    const ihl = ih.write(pkt[0..data_frame.ip_len]) catch return;
    @memcpy(pkt[ihl .. ihl + hlen], tseg[0..hlen]);
    sendFrame(host_mac.?, 0x0800, pkt[0 .. ihl + hlen]);
}

/// 通告窗口 = socket 的剩余接收空间（该层没有接收背压：超出就丢并计数）。
///
/// 握手阶段（`cfd == null`）也必须按 `rx_cap` 通告，不能图省事给 65535：
/// SYN-ACK 一旦许诺大窗口，主机就会在板侧还没 `accept`（甚至还没建 socket）时
/// 把整块数据灌进来，`rxPush` 只留 256 B、其余计 `rx_dropped`，而 TCP 层认为
/// 数据已收下——之后既不会重传也无法补齐，表现为“主机 `send` 秒成功、板侧
/// 永远等不到第 257 个字节”。
fn socketWindow() u16 {
    if (cfd) |fd| {
        const s = &tbl.socks[fd];
        return @intCast(@min(s.rxFree(), 65535));
    }
    return @intCast(@min(socket.rx_cap, 65535));
}

fn sendArpRequest() void {
    var buf: [arp.packet_len]u8 = undefined;
    const p = (arp.Packet{
        .op = arp.Op.request,
        .sha = local_mac,
        .spa = board_ip,
        .tpa = host_ip,
    }).write(&buf) catch return;
    sendFrame(.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, 0x0806, p);
}

fn answerArp(p: arp.Packet) void {
    if (p.op != arp.Op.request or !inet.eql(p.tpa, board_ip)) return;
    var buf: [arp.packet_len]u8 = undefined;
    const r = (arp.Packet{
        .op = arp.Op.reply,
        .sha = local_mac,
        .spa = board_ip,
        .tha = p.sha,
        .tpa = p.spa,
    }).write(&buf) catch return;
    sendFrame(p.sha, 0x0806, r);
}

/// 把应用数据灌进 socket 的发送缓冲（能灌多少灌多少）。
fn feedApp() void {
    while (queued < total_bytes) {
        const s = &tbl.socks[cfd.?];
        if (s.txFree() == 0) return;
        var chunk: [512]u8 = undefined;
        const want = @min(chunk.len, total_bytes - queued);
        const n = @min(want, s.txFree());
        for (0..n) |i| chunk[i] = appByte(queued + i);
        const io = s.send(chunk[0..n]);
        if (io.n == 0) return;
        queued += io.n;
    }
}

/// 在窗口内把待发字节都发出去。段由 `Conn` 分配序号（它管 `snd_nxt`/队列/窗口门控）。
fn fillWindow(now_us: u64) usize {
    if (cfd == null) return 0;
    var sent: usize = 0;
    while (true) {
        const s = &tbl.socks[cfd.?];
        const pend = s.txPending();
        if (pend == 0) break;
        // 待发区里“下一个该发”的位置：Conn 的绝对 seq 换成 socket 偏移。
        const want: usize = @intCast(conn.snd_nxt -% bases.local_iss);
        const base = s.txSeqBase();
        if (want < base) break;
        const avail = pend - (want - base);
        if (avail == 0) break;
        const cap: usize = @intCast(cwnd.inFlightLimit(conn.snd_wnd));
        const a = conn.sendData(@min(avail, conn.mss), cap, now_us);
        if (!a.send) break;
        if (first_send_us == 0) first_send_us = now_us;
        sendAction(a);
        sent += a.payload_len;
    }
    return sent;
}

var cwnd: struct {
    cwnd: u32 = 10 * tcp.MSS_ETHERNET,
    fn inFlightLimit(self: *const @This(), rwnd_: u32) u32 {
        return @min(self.cwnd, rwnd_);
    }
    fn onAck(self: *@This(), acked: u32) void {
        // RFC 5681 慢启动：每个 ACK 涨 min(N, SMSS)。本 lab 不画曲线，
        // 只保证初期不把窗口压成 1 MSS（那会让 64 KiB 走成 45 个 RTT）。
        self.cwnd +|= @min(acked, tcp.MSS_ETHERNET);
    }
} = .{};

/// 该把“非 SYN”的段投给谁：已 accept 的子 socket，或 backlog 里的第一个子 socket。
/// 后者只在握手窗口内出现（ACK 到达时 `accept` 还没成功），但不能因此丢掉这个 ACK。
fn targetFd() ?u8 {
    if (cfd) |fd| return fd;
    const l = &tbl.socks[@intCast(lfd)];
    if (l.backlog_len == 0) return null;
    return @intCast(l.backlog[0]);
}

/// 把接收缓冲里的字节读空并逐字节校验（应用数据的生成函数与主机侧一致）。
fn drainRecv() void {
    const fd = cfd orelse return;
    const s = &tbl.socks[fd];
    var buf: [64]u8 = undefined;
    while (true) {
        const io = s.recv(&buf);
        if (io.err == .again) {
            rx_again += 1;
            return;
        }
        if (io.err != .ok) return;
        if (io.n == 0) return; // EOF
        for (buf[0..io.n], 0..) |b, i| {
            if (b != appByte(rx_got + i)) rx_mismatch += 1;
        }
        rx_got += io.n;
        if (rx_got >= rx_expect) {
            rx_phase_done = true;
            return;
        }
    }
}

fn handleTcp(l4: []const u8, now_us: u64) void {
    const seg = tcp.parse(l4) catch return;
    if (seg.hdr.dst_port != listen_port) return;

    const is_syn = seg.hdr.flags.syn and !seg.hdr.flags.ack;
    if (!is_syn and host_port != 0 and seg.hdr.src_port != host_port) {
        // 上一条连接的残留段（例如强拆后的 RST 重发）：不属于当前连接，丢掉。
        return;
    }
    if (!is_syn and cfd == null) {
        if (seg.hdr.flags.rst or seg.hdr.flags.fin or seg.payload.len > 0) {
            stray_segments += 1;
            return;
        }
    }
    if (is_syn) {
        host_port = seg.hdr.src_port;
        // 对端 ISS + 1 = 对端数据流第一个字节（SYN 不占这个偏移）
        bases.peer_iss = seg.hdr.seq +% 1;
        peer_iss_known = true;
        log.line("tcp: SYN from :{d} seq=0x{x:0>8}", .{ host_port, seg.hdr.seq });
    }

    if (peer_iss_known) {
        const lfd_u: u8 = @intCast(lfd);
        const rs = wire.fromTcp(seg, bases);
        if (seg.hdr.flags.syn and !seg.hdr.flags.ack) {
            // listener 的 SYN：`spawnChild` 建子 socket 并挂进 backlog
            tbl.deliver(lfd_u, rs);
        } else if (targetFd()) |fd| {
            // 去重：socket 层的 `.data` 不校验 seq，重传段再投递一次会重复入账。
            // 控制段（RST/FIN/SYN）必须无条件投递：它们的 seq 与"已收字节数"不是一回事，
            // 靠 `rs.seq == mirrored` 判等于把"RST 被去重吃掉"变成对端内核实现的运气。
            const control = seg.hdr.flags.rst or seg.hdr.flags.fin or seg.hdr.flags.syn;
            const dup = seg.hdr.flags.ack and seg.payload.len == 0;
            if (control or dup or rs.seq == mirrored) {
                if (seg.payload.len > 0) mirrored +%= @intCast(seg.payload.len);
                tbl.deliver(fd, rs);
            } else {
                stats.mirror_skip += 1;
            }
        }
        // 子 socket 收到握手 ACK 才变 `established`，那时 `takeReady` 才能出队。
        // 注意：上面**必须先**把 ACK 投给 backlog 里的子 socket（`targetFd`），
        // 否则“要 established 才能 accept / 要 accept 才能投递”会互相等死。
        if (cfd == null) {
            if (tbl.takeReady(lfd_u)) |fd| {
                cfd = fd;
                log.line("tcp: accepted fd={d}", .{fd});
            }
        }
    }

    const prev_una = conn.snd_una;
    if (seg.hdr.flags.rst) {
        peer_rst = true;
        log.line("ch22: peer RST seq=0x{x:0>8} state_before={s}", .{ seg.hdr.seq, conn.state.name() });
    }
    const a = conn.onSegment(seg, now_us);
    if (seg.hdr.flags.ack and conn.snd_una != prev_una and cfd != null) {
        const acked_now: usize = @intCast(conn.snd_una -% bases.local_iss);
        if (acked_now > drained) {
            const n = acked_now - drained;
            _ = tbl.socks[cfd.?].drainTx(n);
            drained = acked_now;
            cwnd.onAck(@intCast(n));
        }
    }
    sendAction(a);
}

fn handleIpv4(src_mac: [6]u8, payload: []const u8, now_us: u64) void {
    const h = ipv4.Header.parseChecked(payload) catch return;
    const dst_ok = inet.eql(h.dst, board_ip) or inet.eql(h.dst, inet.broadcast);
    if (!dst_ok) return;
    const l4 = h.payload(payload) catch return;
    switch (h.protocol) {
        6 => {
            if (!checksum.verifyTcp(h.src, h.dst, l4)) {
                log.line("tcp: bad checksum", .{});
                return;
            }
            handleTcp(l4, now_us);
        },
        ipv4.proto.icmp => {
            if (!inet.eql(h.dst, board_ip) or h.isFragmented()) return;
            if (l4.len < icmp.header_len or l4[0] != icmp.typ.echo_request) return;
            var reply_icmp: [1400]u8 = undefined;
            const reply = icmp.echoReplyFrom(l4, &reply_icmp) catch return;
            var packet: [ipv4.min_header_len + 1400]u8 = undefined;
            var rh = ipv4.Header{ .total_len = @intCast(20 + reply.len), .ttl = 64, .protocol = ipv4.proto.icmp, .src = board_ip, .dst = h.src };
            const hlen = rh.write(packet[0..20]) catch return;
            @memcpy(packet[hlen .. hlen + reply.len], reply);
            sendFrame(src_mac, 0x0800, packet[0 .. hlen + reply.len]);
        },
        else => {},
    }
}

fn handleFrame(frame: []const u8, now_us: u64) void {
    const w0 = cycNow();
    handleFrameInner(frame, now_us);
    stats.handle_cyc += cycNow() -% w0;
}

fn handleFrameInner(frame: []const u8, now_us: u64) void {
    if (frame.len < 14) return;
    const dst = frame[0..6].*;
    if (!std.mem.eql(u8, dst[0..], local_mac[0..]) and !arp.isBroadcastMac(dst)) return;
    const etype = std.mem.readInt(u16, frame[12..14], .big);
    switch (etype) {
        0x0806 => {
            const p = arp.Packet.parse(frame[14..]) catch return;
            answerArp(p);
            if (p.op == arp.Op.reply and inet.eql(p.spa, host_ip)) {
                host_mac = p.sha;
                if (!arp_logged) {
                    arp_logged = true;
                    log.raw("arp: host mac learned\n");
                }
            }
        },
        0x0800 => handleIpv4(frame[6..12].*, frame[14..], now_us),
        else => {},
    }
}

fn bringup() void {
    hw.initTimer();
    _ = hw.disableRtcWdt();
    emac.enableApmForDma();
    emac.enableBusClock();
    emac.resetRegisters();
    pins.initRgmii();
    pins.initPhyReset();
    _ = apll.ensure125(50_000);
    emac.enableRgmiiClocks();
    emac.resetDma(dma_reset_timeout_us) catch |e| trap.panic("dma reset: {s}", .{@errorName(e)});
    pins.initMdio(5, 6);
    emac.setCsrDiv(regs.csr_div_safest);
    _ = emac.scanPhy(mdio_timeout_us) orelse trap.panic("no PHY", .{});
    const yt = emac.yt8531RgmiiInit();
    log.line("yt8531: rgmii 0x{x:0>4}->0x{x:0>4}", .{ yt.cfg0, yt.cfg1 });
    emac.restartAutoneg(0, mdio_timeout_us) catch {};
    var t: u32 = 0;
    var bmsr: u16 = 0;
    while (t < 5_000) : (t += 100) {
        hw.delayUs(100_000);
        bmsr = emac.mdioRead(0, 0x01, mdio_timeout_us) catch 0;
        if ((bmsr & phy.bmsr.link_up) != 0) break;
    }
    const ssr = emac.mdioRead(0, 0x11, mdio_timeout_us) catch 0;
    log.line("link: t={d}ms bmsr=0x{x:0>4} ssr=0x{x:0>4}", .{ t, bmsr, ssr });
    const speed: emac.Speed = switch ((ssr >> 14) & 3) {
        1 => .m100,
        2 => .m1000,
        else => .m10,
    };
    _ = emac.initMacConfig(speed, true);
    emac.setMacAddress(local_mac);
    _ = emac.initDmaDefaults();
    emac.initTxRing();
    emac.initRxRing(true);
    emac.setRingAddresses();
    emac.startDma();
    hw.delayUs(1_000_000);
}

fn rngSmoke() noreturn {
    rng.enable();
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    rng.fill(&a);
    rng.fill(&b);
    var ha: [64]u8 = undefined;
    var hb: [64]u8 = undefined;
    for (a, 0..) |v, i| _ = std.fmt.bufPrint(ha[i * 2 ..][0..2], "{x:0>2}", .{v}) catch {};
    for (b, 0..) |v, i| _ = std.fmt.bufPrint(hb[i * 2 ..][0..2], "{x:0>2}", .{v}) catch {};
    log.line("rng: a={s}", .{ha});
    log.line("rng: b={s}", .{hb});
    log.line("rng: distinct={d}", .{@intFromBool(!std.mem.eql(u8, &a, &b))});
    hw.halt();
}

pub export fn main() noreturn {
    log.raw("ch22-socket-emac-lab | form B (socket layer on a real EMAC link)\n");
    if (build_options.rng_smoke) rngSmoke();
    bringup();
    lfd = tbl.listen();
    if (lfd < 0) trap.panic("no fd for listen", .{});
    conn.listen(iss);
    conn.mss = tcp.MSS_ETHERNET;
    log.line("ch22: listen :{d} (fd={d}) iss=0x{x:0>8} plan bytes={d}", .{ listen_port, lfd, iss, total_bytes });
    sendArpRequest();

    var frame: [1600]u8 = undefined;
    const start_us = hw.nowUs();
    while (true) {
        const cyc0 = cycNow();
        const now_us = hw.nowUs();

        // 状态迁移（握手/关闭）先打印。
        if (conn.state != last_state) {
            log.line("tcp: state={s}", .{conn.state.name()});
            last_state = conn.state;
        }

        if (conn.state == .established and cfd != null) {
            if (!rx_phase_done) {
                const free_before = tbl.socks[cfd.?].rxFree();
                drainRecv();
                const free_after = tbl.socks[cfd.?].rxFree();
                // 窗口不会因为应用读走数据就自动变大：必须补一个纯 ACK 把新窗口送出去，
                // 否则对端永远停在我们上次通告的 0 窗口上。
                if (free_after > free_before and free_after > last_window_advertised) {
                    sendAction(conn.windowUpdate());
                    last_window_advertised = free_after;
                    log.line("ch22: rx window update free={d} rx_got={d}", .{ free_after, rx_got });
                }
            }
        }

        if (conn.state == .established and cfd != null and !app_done) {
            if (!rx_phase_done) {
                // 方向错开：先把主机发来的 4096 B 收完并校验，再开始发 64 KiB。
                // 单向发的时候窗口从未被真正卡住过，这一步才是背压的证据。
            } else {
                feedApp();
                _ = fillWindow(now_us);
            }
            if (rx_phase_done and queued == total_bytes and conn.allAcked()) {
                app_done = true;
                const elapsed = hw.elapsedUs(first_send_us);
                const bytes_per_s: u64 = if (elapsed == 0) 0 else (@as(u64, drained) * 1_000_000) / elapsed;
                log.line("ch22: socket complete bytes={d} queued={d} elapsed_us={d} throughput_Bps={d}", .{
                    drained, queued, elapsed, bytes_per_s,
                });
                log.line("ch22: socket recv bytes={d}/{d} mismatches={d} again={d} rx_free_after={d}", .{
                    rx_got, rx_expect, rx_mismatch, rx_again, tbl.socks[cfd.?].rxFree(),
                });
                fin_sent = true;
                sendAction(conn.appClose(now_us));
                log.raw("ch22: FIN sent\n");
            }
        }

        const tick = conn.tick(now_us);
        if (tick.retransmit) log.line("ch22: retransmit seq=0x{x:0>8} len={d} rto_retries={d} fast={d}", .{
            tick.seq, tick.payload_len, conn.timer.retries, conn.fast_retransmits,
        });
        sendAction(tick);

        if (peer_rst and conn.state == .closed) {
            log.line("ch22: peer RST -> closed mirrored={d} drained={d} sock_state={s} rx_len={d}", .{
                mirrored,
                drained,
                if (cfd) |fd| tbl.socks[fd].state.name() else "none",
                if (cfd) |fd| tbl.socks[fd].rx_len else 0,
            });
            if (nextOrHalt("rst")) continue else hw.halt();
        }

        if (fin_sent and (conn.state == .time_wait or conn.state == .closed)) {
            log.line("ch22: halt state={s} mirrored={d} drained={d} skip_dup={d}", .{
                conn.state.name(), mirrored, drained, stats.mirror_skip,
            });
            log.line("ch22: cost sends={d} loops={d} asm_us={d} tx_us={d} act_us={d} peek_us={d} poll_us={d} poll_idle={d} handle_us={d}", .{
                stats.sends,               stats.loops,             cycToUs(stats.asm_cyc),  cycToUs(stats.tx_cyc),
                cycToUs(stats.act_cyc),    cycToUs(stats.peek_cyc), cycToUs(stats.poll_cyc), stats.poll_idle,
                cycToUs(stats.handle_cyc),
            });
            if (nextOrHalt("fin")) continue else hw.halt();
        }

        if (hw.elapsedUs(start_us) > 90_000_000) {
            log.line("ch22: timeout state={s} cfd={?d} queued={d} drained={d}", .{
                conn.state.name(), cfd, queued, drained,
            });
            hw.halt();
        }

        stats.loops += 1;
        const p0 = cycNow();
        const r = emac.rxPollCopy(200, &frame) catch |e| {
            stats.poll_cyc += cycNow() -% p0;
            if (e == error.RxError) log.line("rx: error des0=0x{x:0>8}", .{emac.last_rx_err_des0});
            continue;
        };
        stats.poll_cyc += cycNow() -% p0;
        if (r) |len| {
            if (len <= frame.len) handleFrame(frame[0..len], now_us);
        } else stats.poll_idle += 1;

        _ = cyc0;
        // ARP 每 1 s 刷新一次，直到学到主机 MAC（主机侧可能先起来再插线）。
        if (host_mac == null and hw.elapsedUs(arp_refresh_us) > 1_000_000) {
            arp_refresh_us = now_us;
            sendArpRequest();
        }
    }
}
