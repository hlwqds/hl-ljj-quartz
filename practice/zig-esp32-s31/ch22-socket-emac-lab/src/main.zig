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
//!   1. RX：真实段 → `ctx.conn.onSegment`（线上真相）→ 同一段经 `wire.fromTcp` 镜像进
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
/// 接收阶段：主机先发这么多字节，板侧 `recv` 逐字节校验。
/// 4096 ≫ `rx_cap`(256)，所以主机**必须**被通告窗口卡住才能真正发完。
const rx_expect: usize = 4096;
const iss: u32 = 0x2026_2222;

/// 应用数据的确定性生成：主机侧 `tools/verify_client.py` 用同一个公式重算。
/// 不用常数填充：只为“能验”，也要能暴露“段边界错一位”这类错位。
fn appByte(i: usize) u8 {
    return @truncate((i * 37 + 11) ^ (i >> 8) ^ 0x5A);
}

var host_mac: ?[6]u8 = null;
var arp_logged = false;
var arp_refresh_us: u64 = 0;

var tbl: socket.Table = .{};
var lfd: i8 = -1;

/// 一条连接的全部驱动状态。`-Dchildren=1` 时只有 `ctxs[0]` 被用到，
/// 行为与单连接版本一致；>1 时按对端端口路由，轮转服务（公平性的判据见 README）。
const Ctx = struct {
    fd: ?u8 = null,
    conn: tcp.Conn = .{},
    bases: wire.Bases = .{ .local_iss = 0, .peer_iss = 0 },
    peer_iss_known: bool = false,
    /// 已经镜像给 socket 层的偏移（期望值就是 `Socket.rcv_nxt`）。
    mirrored: u32 = 0,
    /// 已 `drainTx` 掉的字节数（= 对端已确认的应用字节）。
    drained: usize = 0,
    /// 已经交给 `Socket.send` 的应用字节数。
    queued: usize = 0,
    rx_got: usize = 0,
    rx_mismatch: u32 = 0,
    rx_again: u32 = 0,
    rx_phase_done: bool = false,
    /// 最近一次真正送到对端的通告窗口（只在窗口变大时补发 ACK）。
    last_window_advertised: usize = 0,
    tx_data_seen: usize = 0,
    app_done: bool = false,
    fin_sent: bool = false,
    /// 对端 RST：连接被强行拆掉，既没有 FIN 也不该进 TIME_WAIT。
    peer_rst: bool = false,
    first_send_us: u64 = 0,
    last_state: tcp.State = .closed,
    /// 对端端口：路由键（socket 层不存端口，路由只能由驱动做）。
    remote_port: u16 = 0,
    /// SYN 时 `spawnChild` 建出来的子 socket fd（backlog 尾）。RX 必须投给它，
    /// 不能投 `backlog[0]`——并发握手时两个子 socket 同时在队列里，投错就串线。
    child_fd: ?u8 = null,
    /// 已 accept（fd 有值）：握手 ACK 到达前它是 false，那时只能投 backlog。
    active: bool = false,
    /// 每连接的服务量计数，用来算公平性（段数与字节）。
    segs_in: u32 = 0,
    segs_out: u32 = 0,
    done: bool = false,
};

const max_children: usize = build_options.children;
var ctxs: [max_children]Ctx = @splat(.{});
/// 下一条连接用的 ISS 序号：单调递增，保证**每条连接**（含槽位复用）的 ISS 都不同。
var iss_seq: u32 = 0;
/// 已经完整服务过的客户端数（`-Dserves=N` 时 >1）。
var served: usize = 0;
/// 上一个连接用过的 fd：下一次 accept 拿到的 fd 若与它相同，就是槽位复用。
var last_fd: ?u8 = null;
var last_remote_port: u16 = 0;
/// 不属于任何已 accept 连接的段（上一条连接的残留 RST 等）：只计数，不逐条打印。
/// 未知端口的段（没有归属连接）。
var stray_unknown_port: u32 = 0;
/// 属于已结束连接、被主动丢弃的段（典型是强拆后的 RST 重发）。
var stray_ignored: u32 = 0;
/// 没有 accept 过 fd 就走到收尾的段。
var stray_no_fd: u32 = 0;
/// 有 ≥2 条连接同时处于 established 的循环数：并发服务的直接证据。
var both_active_loops: u32 = 0;
/// `takeReady` 取出的子 fd 暂存区：由各 ctx 按 `child_fd` 认领，避免并发握手串线。
var ready_fds: [max_children]?u8 = @splat(null);

fn drainAccepts() void {
    const lfd_u: u8 = @intCast(lfd);
    while (tbl.takeReady(lfd_u)) |fd| {
        for (&ready_fds) |*slot| {
            if (slot.* == null) {
                slot.* = fd;
                break;
            }
        }
    }
}

fn bindAccepted(ctx: *Ctx) void {
    if (ctx.fd != null) return;
    const want = ctx.child_fd orelse return;
    for (&ready_fds) |*slot| {
        if (slot.* == want) {
            ctx.fd = want;
            slot.* = null;
            ctx.active = true;
            log.line("tcp: accepted fd={d}", .{want});
            return;
        }
    }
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

/// 一条连接结束后的状态复位：socket 子 fd 由 socket 层自己置 closed，
/// 按对端端口找上下文；没有就按 SYN 顺序分配一个（与 listener 的 backlog FIFO 对齐）。
fn ctxForPort(port: u16) ?*Ctx {
    for (ctxs[0..max_children]) |*c| {
        if (c.remote_port == port) return c;
    }
    // 复用空闲槽位（`resetConnection` 会把 remote_port 清 0）。
    for (ctxs[0..max_children]) |*c| {
        if (c.remote_port != 0) continue;
        const my_iss = iss +% iss_seq *% 0x1000_0000;
        iss_seq += 1;
        c.* = .{ .remote_port = port };
        c.conn.listen(my_iss);
        c.conn.mss = tcp.MSS_ETHERNET;
        c.bases = .{ .local_iss = my_iss +% 1, .peer_iss = 0 };
        return c;
    }
    return null;
}

/// 一条连接结束后的状态复位：socket 子 fd 由 socket 层自己置 closed，
/// 驱动这边把 Conn/Bases/阶段标志全部回到初值，然后重新 `listen` 等下一位客户端。
fn resetConnection(ctx: *Ctx) void {
    if (ctx.fd) |fd| last_fd = fd;
    last_remote_port = ctx.remote_port;
    ctx.* = .{};
}

/// 一条连接收尾后的去向：还有配额就复位并重新 listen（fd 会被 socket 层释放，
/// 下一次 accept 若拿到同一个编号就是复用），否则停机。
/// 返回 true 表示"继续主循环"。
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
fn sendAction(ctx: *Ctx, a: tcp.Action) void {
    if (!a.send) return;
    // 主机可能在板子学到它的 MAC 之前就发 SYN（它先 ARP 到板子、再立刻握手）：
    // 那时组不出帧，丢掉即可——RTO 会重发 SYN-ACK，而那时 MAC 一定已学到。
    if (host_mac == null) return;
    const w0 = cycNow();
    defer stats.act_cyc += cycNow() -% w0;

    const hdr = tcp.Header{
        .src_port = listen_port,
        .dst_port = ctx.remote_port,
        .seq = a.seq,
        .ack = a.ack,
        .flags = a.flags,
        .window = socketWindow(ctx),
    };
    // 记下真正送出去的窗口：之后的窗口更新只在这个值变大时才需要补发。
    ctx.last_window_advertised = hdr.window;
    const opts: tcp.Options = if (a.flags.syn) .{ .mss = tcp.MSS_ETHERNET } else .{};

    if (a.payload_len > 0) {
        const s = &tbl.socks[ctx.fd.?];
        // 应用数据先线性化：环形 `tx_buf` 折返时原始切片中间一段是旧数据。
        var scratch: [tcp.MSS_ETHERNET * 2]u8 = undefined;
        const p0 = cycNow();
        const n = s.txPeek(&scratch).n;
        stats.peek_cyc += cycNow() -% p0;
        const want: usize = @intCast(a.seq -% ctx.bases.local_iss); // socket 偏移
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
        ctx.tx_data_seen += 1;
        ctx.segs_out += 1;
        if (build_options.drop_tx != 0 and ctx.tx_data_seen == build_options.drop_tx) {
            log.line("ch22: tx drop n={d} seq=0x{x:0>8} len={d}", .{ ctx.tx_data_seen, a.seq, a.payload_len });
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
/// 握手阶段（`ctx.fd == null`）也必须按 `rx_cap` 通告，不能图省事给 65535：
/// SYN-ACK 一旦许诺大窗口，主机就会在板侧还没 `accept`（甚至还没建 socket）时
/// 把整块数据灌进来，`rxPush` 只留 256 B、其余计 `rx_dropped`，而 TCP 层认为
/// 数据已收下——之后既不会重传也无法补齐，表现为“主机 `send` 秒成功、板侧
/// 永远等不到第 257 个字节”。
fn socketWindow(ctx: *Ctx) u16 {
    if (ctx.fd) |fd| {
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
fn feedApp(ctx: *Ctx) void {
    while (ctx.queued < total_bytes) {
        const s = &tbl.socks[ctx.fd.?];
        if (s.txFree() == 0) return;
        var chunk: [512]u8 = undefined;
        const want = @min(chunk.len, total_bytes - ctx.queued);
        const n = @min(want, s.txFree());
        for (0..n) |i| chunk[i] = appByte(ctx.queued + i);
        const io = s.send(chunk[0..n]);
        if (io.n == 0) return;
        ctx.queued += io.n;
    }
}

/// 在窗口内把待发字节都发出去。段由 `Conn` 分配序号（它管 `snd_nxt`/队列/窗口门控）。
fn fillWindow(ctx: *Ctx, now_us: u64) usize {
    if (ctx.fd == null) return 0;
    var sent: usize = 0;
    while (true) {
        const s = &tbl.socks[ctx.fd.?];
        const pend = s.txPending();
        if (pend == 0) break;
        // 待发区里“下一个该发”的位置：Conn 的绝对 seq 换成 socket 偏移。
        const want: usize = @intCast(ctx.conn.snd_nxt -% ctx.bases.local_iss);
        const base = s.txSeqBase();
        if (want < base) break;
        const avail = pend - (want - base);
        if (avail == 0) break;
        const cap: usize = @intCast(cwnd.inFlightLimit(ctx.conn.snd_wnd));
        const a = ctx.conn.sendData(@min(avail, ctx.conn.mss), cap, now_us);
        if (!a.send) break;
        if (ctx.first_send_us == 0) ctx.first_send_us = now_us;
        sendAction(ctx, a);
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

/// 把接收缓冲里的字节读空并逐字节校验（应用数据的生成函数与主机侧一致）。
fn drainRecv(ctx: *Ctx) void {
    const fd = ctx.fd orelse return;
    const s = &tbl.socks[fd];
    var buf: [64]u8 = undefined;
    while (true) {
        const io = s.recv(&buf);
        if (io.err == .again) {
            ctx.rx_again += 1;
            return;
        }
        if (io.err != .ok) return;
        if (io.n == 0) return; // EOF
        for (buf[0..io.n], 0..) |b, i| {
            if (b != appByte(ctx.rx_got + i)) ctx.rx_mismatch += 1;
        }
        ctx.rx_got += io.n;
        if (ctx.rx_got >= rx_expect) {
            ctx.rx_phase_done = true;
            return;
        }
    }
}

/// RX 路由：socket 层不存端口，所以「哪个段属于哪条连接」只能由驱动按 src_port 判定。
fn routeTcp(l4: []const u8, now_us: u64) void {
    const seg = tcp.parse(l4) catch return;
    if (seg.hdr.dst_port != listen_port) return;
    const is_syn = seg.hdr.flags.syn and !seg.hdr.flags.ack;
    if (is_syn) {
        const c = ctxForPort(seg.hdr.src_port) orelse {
            stray_unknown_port += 1;
            return;
        };
        handleTcp(c, l4, now_us);
        return;
    }
    for (ctxs[0..max_children]) |*c| {
        if (c.remote_port == seg.hdr.src_port) {
            handleTcp(c, l4, now_us);
            return;
        }
    }
    stray_unknown_port += 1;
}

fn handleTcp(ctx: *Ctx, l4: []const u8, now_us: u64) void {
    const seg = tcp.parse(l4) catch return;
    if (seg.hdr.dst_port != listen_port) return;

    const is_syn = seg.hdr.flags.syn and !seg.hdr.flags.ack;
    if (!is_syn and ctx.remote_port != 0 and seg.hdr.src_port != ctx.remote_port) {
        // 上一条连接的残留段（例如强拆后的 RST 重发）：不属于当前连接，丢掉。
        return;
    }
    if (!is_syn and ctx.fd == null) {
        if (seg.hdr.flags.rst or seg.hdr.flags.fin or seg.payload.len > 0) {
            stray_ignored += 1;
            return;
        }
    }
    if (is_syn) {
        // 对端 ISS + 1 = 对端数据流第一个字节（SYN 不占这个偏移）
        ctx.bases.peer_iss = seg.hdr.seq +% 1;
        ctx.peer_iss_known = true;
        log.line("tcp: SYN from :{d} seq=0x{x:0>8}", .{ ctx.remote_port, seg.hdr.seq });
    }

    const first_syn = is_syn and ctx.peer_iss_known and ctx.child_fd == null;
    if (first_syn) {
        // 首次 SYN：投给 listener，`spawnChild` 把新子 socket 追加到 backlog 尾部。
        const lfd_u: u8 = @intCast(lfd);
        const rs = wire.fromTcp(seg, ctx.bases);
        tbl.deliver(lfd_u, rs);
        const l = &tbl.socks[lfd_u];
        if (l.backlog_len > 0) ctx.child_fd = @intCast(l.backlog[l.backlog_len - 1]);
    } else if (!is_syn) {
        // 非 SYN 段只投给**本连接自己的**子 socket（并发握手时 backlog[0] 可能是别人）。
        if (ctx.child_fd) |fd| {
            const rs = wire.fromTcp(seg, ctx.bases);
            // 去重：socket 层的 `.data` 不校验 seq，重传段再投递一次会重复入账。
            // 控制段（RST/FIN/SYN）必须无条件投递：它们的 seq 与"已收字节数"不是一回事，
            // 靠 `rs.seq == ctx.mirrored` 判等于把"RST 被去重吃掉"变成对端内核实现的运气。
            const control = seg.hdr.flags.rst or seg.hdr.flags.fin or seg.hdr.flags.syn;
            const dup = seg.hdr.flags.ack and seg.payload.len == 0;
            if (control or dup or rs.seq == ctx.mirrored) {
                if (seg.payload.len > 0) ctx.mirrored +%= @intCast(seg.payload.len);
                tbl.deliver(fd, rs);
            } else {
                stats.mirror_skip += 1;
            }
        }
    }

    const prev_una = ctx.conn.snd_una;
    if (seg.hdr.flags.rst) {
        ctx.peer_rst = true;
        log.line("ch22: peer RST seq=0x{x:0>8} state_before={s}", .{ seg.hdr.seq, ctx.conn.state.name() });
    }
    ctx.segs_in += 1;
    const a = ctx.conn.onSegment(seg, now_us);
    if (seg.hdr.flags.ack and ctx.conn.snd_una != prev_una and ctx.fd != null) {
        const acked_now: usize = @intCast(ctx.conn.snd_una -% ctx.bases.local_iss);
        if (acked_now > ctx.drained) {
            const n = acked_now - ctx.drained;
            _ = tbl.socks[ctx.fd.?].drainTx(n);
            ctx.drained = acked_now;
            cwnd.onAck(@intCast(n));
        }
    }
    sendAction(ctx, a);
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
            routeTcp(l4, now_us);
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

/// 多连接时日志要能区分是谁：单连接保持原样，便于和既有证据逐行对照。
fn tag(c: *const Ctx) []const u8 {
    _ = c;
    return if (max_children == 1) "" else " ";
}

pub export fn main() noreturn {
    log.raw("ch22-socket-emac-lab | form B (socket layer on a real EMAC link)\n");
    if (build_options.rng_smoke) rngSmoke();
    bringup();
    lfd = tbl.listen();
    if (lfd < 0) trap.panic("no fd for listen", .{});
    log.line("ch22: listen :{d} (fd={d}) iss=0x{x:0>8} plan bytes={d} children={d}", .{
        listen_port, lfd, iss, total_bytes, max_children,
    });
    sendArpRequest();

    var frame: [1600]u8 = undefined;
    const start_us = hw.nowUs();
    while (true) {
        const now_us = hw.nowUs();
        var active_now: usize = 0;
        drainAccepts();

        for (ctxs[0..max_children]) |*ctx| {
            if (ctx.conn.state == .closed and ctx.remote_port == 0) continue;
            if (ctx.done) continue;
            bindAccepted(ctx);

            // 状态迁移（握手/关闭）先打印；多连接带端口前缀。
            if (ctx.conn.state != ctx.last_state) {
                if (max_children == 1) {
                    log.line("tcp: state={s}", .{ctx.conn.state.name()});
                } else {
                    log.line("tcp: state={s} port={d}", .{ ctx.conn.state.name(), ctx.remote_port });
                }
                ctx.last_state = ctx.conn.state;
            }

            if (ctx.conn.state == .established and ctx.fd != null) {
                active_now += 1;
                if (!ctx.rx_phase_done) {
                    const free_before = tbl.socks[ctx.fd.?].rxFree();
                    drainRecv(ctx);
                    const free_after = tbl.socks[ctx.fd.?].rxFree();
                    // 窗口不会因为应用读走数据就自动变大：必须补一个纯 ACK 把新窗口送出去，
                    // 否则对端永远停在我们上次通告的 0 窗口上。
                    if (free_after > free_before and free_after > ctx.last_window_advertised) {
                        sendAction(ctx, ctx.conn.windowUpdate());
                        ctx.last_window_advertised = free_after;
                        if (max_children == 1) {
                            log.line("ch22: rx window update free={d} rx_got={d}", .{ free_after, ctx.rx_got });
                        }
                    }
                }
            }

            if (ctx.conn.state == .established and ctx.fd != null and !ctx.app_done) {
                if (ctx.rx_phase_done) {
                    feedApp(ctx);
                    _ = fillWindow(ctx, now_us);
                }
                if (ctx.rx_phase_done and ctx.queued == total_bytes and ctx.conn.allAcked()) {
                    ctx.app_done = true;
                    const elapsed = hw.elapsedUs(ctx.first_send_us);
                    const bytes_per_s: u64 = if (elapsed == 0) 0 else (@as(u64, ctx.drained) * 1_000_000) / elapsed;
                    log.line("ch22: socket complete bytes={d} queued={d} elapsed_us={d} throughput_Bps={d}{s}", .{
                        ctx.drained, ctx.queued, elapsed, bytes_per_s, if (max_children == 1) "" else " ",
                    });
                    if (max_children > 1) {
                        log.line("ch22: conn port={d} rx={d} tx={d} segs_in={d} segs_out={d} again={d}", .{
                            ctx.remote_port, ctx.rx_got, ctx.drained, ctx.segs_in, ctx.segs_out, ctx.rx_again,
                        });
                    } else {
                        log.line("ch22: socket recv bytes={d}/{d} mismatches={d} again={d} rx_free_after={d}", .{
                            ctx.rx_got, rx_expect, ctx.rx_mismatch, ctx.rx_again, tbl.socks[ctx.fd.?].rxFree(),
                        });
                    }
                    ctx.fin_sent = true;
                    sendAction(ctx, ctx.conn.appClose(now_us));
                    log.raw("ch22: FIN sent\n");
                }
            }

            const tick = ctx.conn.tick(now_us);
            if (tick.retransmit) log.line("ch22: retransmit seq=0x{x:0>8} len={d} rto_retries={d} fast={d}", .{
                tick.seq, tick.payload_len, ctx.conn.timer.retries, ctx.conn.fast_retransmits,
            });
            sendAction(ctx, tick);

            if (ctx.peer_rst and ctx.conn.state == .closed) {
                log.line("ch22: peer RST -> closed mirrored={d} drained={d} sock_state={s} rx_len={d}", .{
                    ctx.mirrored,
                    ctx.drained,
                    if (ctx.fd) |fd| tbl.socks[fd].state.name() else "none",
                    if (ctx.fd) |fd| tbl.socks[fd].rx_len else 0,
                });
                if (!finishConn(ctx, "rst")) hw.halt();
                continue;
            }

            if (ctx.fin_sent and (ctx.conn.state == .time_wait or ctx.conn.state == .closed)) {
                if (!finishConn(ctx, "fin")) hw.halt();
                continue;
            }
        }

        if (active_now >= 2) both_active_loops += 1;

        if (allDone()) {
            log.line("ch22: cost sends={d} loops={d} asm_us={d} tx_us={d} act_us={d} peek_us={d} poll_us={d} poll_idle={d} handle_us={d}", .{
                stats.sends,               stats.loops,             cycToUs(stats.asm_cyc),  cycToUs(stats.tx_cyc),
                cycToUs(stats.act_cyc),    cycToUs(stats.peek_cyc), cycToUs(stats.poll_cyc), stats.poll_idle,
                cycToUs(stats.handle_cyc),
            });
            if (max_children > 1) {
                var min_segs: u32 = std.math.maxInt(u32);
                var max_segs: u32 = 0;
                for (ctxs[0..max_children]) |*c| {
                    if (c.remote_port == 0) continue;
                    min_segs = @min(min_segs, c.segs_out);
                    max_segs = @max(max_segs, c.segs_out);
                }
                const spread_pct: u32 = if (max_segs == 0) 0 else (max_segs - min_segs) * 100 / max_segs;
                log.line("ch22: fairness children={d} both_active_loops={d} segs_out min={d} max={d} spread={d}% stray(port={d},ignored={d},nofd={d})", .{
                    max_children,       both_active_loops, min_segs,    max_segs, spread_pct,
                    stray_unknown_port, stray_ignored,     stray_no_fd,
                });
            }
            hw.halt();
        }

        if (hw.elapsedUs(start_us) > 90_000_000) {
            log.line("ch22: timeout children={d} stray(port={d},ignored={d},nofd={d})", .{ max_children, stray_unknown_port, stray_ignored, stray_no_fd });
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

        // ARP 每 1 s 刷新一次，直到学到主机 MAC。
        if (host_mac == null and hw.elapsedUs(arp_refresh_us) > 1_000_000) {
            arp_refresh_us = now_us;
            sendArpRequest();
        }
    }
}

/// 一条连接收尾：记账、复位；返回 true 表示还可以继续服务下一位（单连接 `-Dserves` 用）。
fn finishConn(ctx: *Ctx, reason: []const u8) bool {
    if (ctx.fd == null) {
        stray_no_fd += 1;
        return true;
    }
    ctx.done = true;
    served += 1;
    log.line("ch22: connection done n={d} reason={s} fd={?d} port={d} iss=0x{x:0>8}", .{
        served, reason, ctx.fd, ctx.remote_port, ctx.conn.iss,
    });
    // 多连接：所有上下文都完成就收工（公平性场景不重连）。
    if (max_children > 1) return true;
    if (served >= build_options.serves) return false;
    resetConnection(ctx);
    const next_iss = iss +% iss_seq *% 0x1000_0000;
    iss_seq += 1;
    ctx.conn.listen(next_iss);
    ctx.conn.mss = tcp.MSS_ETHERNET;
    ctx.bases = .{ .local_iss = next_iss +% 1, .peer_iss = 0 };
    log.line("ch22: listen again for client {d} (iss=0x{x:0>8})", .{ served + 1, ctx.conn.iss });
    sendArpRequest();
    return true;
}

fn allDone() bool {
    // 多连接必须**每个槽位都用过并收尾**才算完：只等"当前已分配的"会让先完成的连接
    // 把板子提前 halt，后一个客户端的 SYN 直接撞上 No route to host。
    var used: usize = 0;
    for (ctxs[0..max_children]) |*c| {
        if (c.remote_port == 0) return false;
        used += 1;
        if (!c.done) return false;
    }
    return used > 0;
}
