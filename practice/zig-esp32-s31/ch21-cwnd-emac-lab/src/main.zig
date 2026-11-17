//! ch21-cwnd-emac-lab：把 ch21 的拥塞控制律接到真实 EMAC 链路上。
//!
//! 与 ch20 的 lab 共用同一条链路（ch17 驱动 + ARP + `tcp.Conn`），区别是**真的发数据**：
//!
//!   - 板侧 10.42.0.240/24 → 主机 10.42.0.1:9000，主动打开；
//!   - 握手完成后发送 `total_bytes` 字节的确定性图案（`sender.pattern`），
//!     载荷不落 RAM，重传时按 offset 现算；
//!   - 在途上限 = `min(cwnd, rwnd)`（`cong.Cwnd.inFlightLimit`），
//!     `Conn` 再按它自己的 8 槽队列封顶；
//!   - 每收到一个推进 `snd_una` 的 ACK 打一行 `cwnd/ssthresh/srtt/inflight`，
//!     这就是本章要的 cwnd 曲线（§21.11.1 第 4 条）；
//!   - 全部确认后打一行总量/耗时/吞吐，发 FIN 就 `halt`——**不等 2MSL**：
//!     TIME_WAIT 是 ch20 的判据，不是本章的。
//!
//! 主循环里所有逻辑都在 `sender.zig`（纯逻辑，主机侧有用例）与 `tcp.zig`
//! （状态机）里，本文件只做“Action → 以太网帧”和日志。

const std = @import("std");
const build_options = @import("build_options");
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
const cong = @import("cong.zig");
const sender = @import("sender.zig");
const data_frame = @import("frame.zig");

const local_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x21, 0x01 };
const board_ip: [4]u8 = .{ 10, 42, 0, 240 };
const host_ip: [4]u8 = .{ 10, 42, 0, 1 };
const host_port: u16 = 9000;
const local_port: u16 = 40000;
const mdio_timeout_us: u32 = 2_000;
const dma_reset_timeout_us: u32 = 100_000;
/// 本章要发的总字节数：8 槽窗口（≈11.7 KiB）× 约 5 个窗口，
/// 够慢启动把 cwnd 从 1 MSS 涨到队列上限并再跑几轮拥塞避免。
const total_bytes: usize = 64 * 1024;
const iss: u32 = 0x2026_2222;
/// 初始 ssthresh 取 64 KiB（与 `cong.Cwnd` 的默认一致），让慢启动跑得动。
const initial_ssthresh: u32 = 64 * 1024;

var host_mac: ?[6]u8 = null;
var arp_logged = false;

/// 时间戳计数器：把“770 µs/段”拆成能判读的四块。
/// 只打一行（`complete`），不进热路径日志——理由同 trace 缓冲。
const Stats = struct {
    sends: u32 = 0,
    build_cyc: u64 = 0, // buildTestFrame：payload 拷贝进 tx_buf
    tx_cyc: u64 = 0, // txFrame：踢 DMA + 等 OWN 位清零
    poll_cyc: u64 = 0, // rxPollCopy 累计
    poll_idle: u32 = 0, // rxPollCopy 返回 null 的次数（= 空转等 ACK）
    fill_cyc: u64 = 0, // sender.fill：按 offset 现算图案（零拷贝路径已含在 asm_cyc 里）
    cksum_cyc: u64 = 0, // checksum.fillTcp：伪首部 + 段校验和
    action_cyc: u64 = 0, // 整个 sendAction（含组帧、校验和、TX）
    asm_cyc: u64 = 0, // 零拷贝路径：在 tx_buf 里组帧（ETH+IP+TCP 头 + 图案 + 校验和）
    handle_cyc: u64 = 0, // 整个 handleFrame（RX 校验 + 状态机 + 回包）
    rx_verify_cyc: u64 = 0, // 其中：IPv4/TCP 解析 + 校验和验证
    rx_state_cyc: u64 = 0, // 其中：conn.onSegment + snd.onAck + cwnd.onAck + record
    loops: u32 = 0,
    /// 主循环体的总周期数（mcycle 差值，自由运行、无 MMIO）。
    cyc_total: u64 = 0,
    /// 窗口内（首段发出 → 完成）的分段：tick / fillWindow / 尾部检查 / 回环
    tick_cyc: u64 = 0,
    /// c1 → fillWindow 入口：状态日志 + `data start` 行 + 完成检查（窗口前的 UART 都在这里）
    pre_cyc: u64 = 0,
    win_cyc: u64 = 0,
    tail_cyc: u64 = 0,
    back_cyc: u64 = 0,
};

/// 读 `mcycle` 低 32 位。CSR 读，**不走 APB 总线**——DMA 忙时也不会被拖慢，
/// 所以计时用它，而不是 `hw.nowUs()`（后者要写 T0UPDATE 再自旋等闩锁位）。
/// 80 MHz 下 53.7 s 才回绕，单次传输窗口远小于它。
fn cycNow() u32 {
    return asm volatile ("csrr %[ret], mcycle"
        : [ret] "=r" (-> u32),
    );
}

/// 周期 → 微秒（本板 80 MHz）。
fn cycToUs(c: u64) u64 {
    return c / 80;
}
var stats: Stats = .{};
var conn: tcp.Conn = .{};
var cwnd: cong.Cwnd = .{};
var snd: sender.Sender = .{};
var syn_sent = false;
var data_started = false;
var fin_sent = false;
var first_send_us: u64 = 0;
var last_state: tcp.State = .closed;

fn sendFrame(dst: [6]u8, ethertype: u16, payload: []const u8) void {
    const t0 = cycNow();
    const f = emac.buildTestFrame(dst, local_mac, ethertype, payload);
    const t1 = cycNow();
    stats.build_cyc += t1 -% t0;
    _ = emac.txFrame(f.len, 10_000) catch |e| log.line("tx: {s}", .{@errorName(e)});
    stats.tx_cyc += cycNow() -% t1;
    stats.sends += 1;
}

/// 零拷贝路径：帧已经在 `emac.tx_buf` 里组好，只踢 DMA 并等 OWN。
fn txInPlace(len: usize) void {
    const t0 = cycNow();
    _ = emac.txFrame(len, 10_000) catch |e| log.line("tx: {s}", .{@errorName(e)});
    stats.tx_cyc += cycNow() -% t0;
    stats.sends += 1;
}

/// 把 `tcp.Action` 编成帧。载荷段（`payload_len > 0`）按 `seq - first_seq`
/// 现算图案；重复段、快重传与 RTO 都走这里，所以“重传的字节”与首发逐字节相同。
fn sendAction(a: tcp.Action) void {
    if (!a.send) return;
    const w0 = cycNow();
    sendActionInner(a);
    stats.action_cyc += cycNow() -% w0;
}

fn sendActionInner(a: tcp.Action) void {
    const hdr = tcp.Header{
        .src_port = local_port,
        .dst_port = host_port,
        .seq = a.seq,
        .ack = a.ack,
        .flags = a.flags,
        .window = 65535,
    };
    // 选项只在握手时有：SYN / SYN-ACK 固定带 MSS=1460，其余动作为空。
    const opts: tcp.Options = if (a.flags.syn) .{ .mss = tcp.MSS_ETHERNET } else .{};

    // 数据段走零拷贝：直接在 `emac.tx_buf` 里组帧（不变量由 `frame.zig` 的主机用例钉住：
    // TCP 校验和、`ipv4.total_len`、以太网最小帧 60 字节、载荷按 offset 现算）。
    if (a.payload_len > 0 and data_started) {
        const offset: usize = @intCast(a.seq -% snd.first_seq);
        const asm_t0 = cycNow();
        const flen = data_frame.buildDataFrame(emac.tx_buf[0..], &snd, .{
            .src_mac = local_mac,
            .dst_mac = host_mac.?,
            .src_ip = board_ip,
            .dst_ip = host_ip,
            .hdr = hdr,
            .offset = offset,
            .payload_len = a.payload_len,
            .total = snd.total,
            .ip_id = 0x2100,
        }) catch return;
        stats.asm_cyc += cycNow() -% asm_t0;
        txInPlace(flen);
        return;
    }

    // 小帧（SYN / 纯 ACK / FIN / RST）：沿用 `buildTestFrame`。
    var tseg: [tcp.MAX_HEADER + 1460]u8 = undefined;
    const hlen = tcp.encode(hdr, opts, "", &tseg) catch return;
    const total = hlen;
    const c0 = cycNow();
    _ = checksum.fillTcp(board_ip, host_ip, tseg[0..total]);
    stats.cksum_cyc += cycNow() -% c0;
    var pkt: [data_frame.ip_len + tcp.MAX_HEADER]u8 = undefined;
    var ih = ipv4.Header{ .total_len = @intCast(data_frame.ip_len + total), .id = 0x2100, .ttl = 64, .protocol = 6, .src = board_ip, .dst = host_ip };
    const ihl = ih.write(pkt[0..data_frame.ip_len]) catch return;
    @memcpy(pkt[ihl .. ihl + total], tseg[0..total]);
    sendFrame(host_mac.?, 0x0800, pkt[0 .. ihl + total]);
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

fn rwnd() u32 {
    return @as(u32, conn.snd_wnd);
}

/// 在窗口内把能发的段都发出去。返回发出的字节数。
/// 段由 `Conn` 分配（它管 `snd_nxt`/`snd_max`、8 槽队列与窗口门控），
/// `sender` 只跟着它的 `(seq, len)` 记账——自己拼 Action 会让 `Conn` 的序号原地不动。
fn fillWindow(now_us: u64) usize {
    if (!data_started) return 0;
    var sent: usize = 0;
    while (true) {
        const cap: usize = @intCast(cwnd.inFlightLimit(rwnd()));
        const a = conn.sendData(snd.remaining(), cap, now_us);
        if (!a.send) break;
        if (first_send_us == 0) first_send_us = now_us; // 第一段数据的发送时刻
        snd.noteSent(a.seq, a.payload_len, now_us);
        sendAction(a);
        sent += a.payload_len;
    }
    return sent;
}

/// 事件先攒在 RAM，传完再一次性打印。
///
/// 这不是洁癖：115200 8N1 一行 ≈90 B ≈ **7.9 ms**，44 行就是 350 ms，正好与
/// 实测总耗时同量级；更糟的是它把“ACK 到达 → 处理下一个 ACK”的间隔撑开，
/// `srtt` 会一路从 985 µs 涨到 33 ms（那是 UART 排队延迟，不是网络 RTT）。
/// 所以热路径里只写内存，`complete` 之后再 dump——顺序也保留下来，
/// 丢包那一轮的 `dupack3 → fast-retx → cwnd 膨胀/回落` 才能按真实时序读。
const EvKind = enum(u8) { ack, dupack3, fast_retx, rto, retx, start };

const TraceRow = struct {
    kind: EvKind = .ack,
    seq: u32 = 0,
    acked: usize = 0,
    cwnd: u32 = 0,
    ssthresh: u32 = 0,
    srtt_us: u64 = 0,
    inflight: usize = 0,
};
const trace_max: usize = 128;
var trace: [trace_max]TraceRow = undefined;
var trace_len: usize = 0;

fn record(kind: EvKind, seq: u32) void {
    if (trace_len >= trace_max) return;
    trace[trace_len] = .{
        .kind = kind,
        .seq = seq,
        .acked = snd.acked,
        .cwnd = cwnd.cwnd,
        .ssthresh = cwnd.ssthresh,
        .srtt_us = conn.rto.srtt_us,
        .inflight = conn.flightSize(),
    };
    trace_len += 1;
}

fn dumpTrace() void {
    var i: usize = 0;
    while (i < trace_len) : (i += 1) {
        const r = trace[i];
        const tag: []const u8 = switch (r.kind) {
            .ack => "ack",
            .dupack3 => "dupack3",
            .fast_retx => "fast-retx",
            .rto => "rto",
            .retx => "retx",
            .start => "data-start",
        };
        log.line("ch21: {s} seq=0x{x:0>8} acked={d} cwnd={d}({d}MSS) ssthresh={d} srtt={d}us inflight={d}", .{
            tag,
            r.seq,
            r.acked,
            r.cwnd,
            r.cwnd / @as(u32, conn.mss),
            r.ssthresh,
            r.srtt_us,
            r.inflight,
        });
    }
}

fn handleTcp(l4: []const u8, now_us: u64) void {
    const seg = tcp.parse(l4) catch return;
    const s0 = cycNow();
    defer stats.rx_state_cyc += cycNow() -% s0;
    if (seg.hdr.dst_port != local_port or seg.hdr.src_port != host_port) return;

    const prev_una = conn.snd_una;
    const prev_max = conn.snd_max;
    const a = conn.onSegment(seg, now_us);

    if (data_started and seg.hdr.flags.ack) {
        const advanced = conn.snd_una != prev_una;
        // 重复 ACK：Conn 自己数 3 个触发快重传，`cong.Cwnd` 需要单独计数
        // （它的 ssthresh 取 FlightSize/2，与 Conn 的重传判决互不依赖）。
        if (!advanced and conn.snd_una == prev_una and prev_una != prev_max) {
            const dup_action = cwnd.onDupAck(rwnd());
            if (dup_action == .retransmit_now) record(.dupack3, conn.snd_una);
        }
        // FIN 也占一个序号：发完 FIN 之后的 ACK 不代表新的应用数据，别喂给记账。
        if (advanced and !fin_sent) {
            const acked = snd.onAck(conn.snd_una, now_us);
            if (acked.bytes > 0) {
                cwnd.onAck(@intCast(acked.bytes));
                // 先取样再记账：采样时刻不受任何 I/O 影响。
                record(.ack, conn.snd_una);
            }
            if (acked.rtt_us) |rtt| _ = conn.sampleRtt(rtt);
        }
    }
    if (a.retransmit) {
        record(if (a.payload_len > 0) .fast_retx else .retx, a.seq);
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
            const v0 = cycNow();
            const ok = checksum.verifyTcp(h.src, h.dst, l4);
            stats.rx_verify_cyc += cycNow() -% v0;
            if (!ok) {
                log.line("tcp: bad checksum from {d}.{d}.{d}.{d}", .{ h.src[0], h.src[1], h.src[2], h.src[3] });
                return;
            }
            handleTcp(l4, now_us);
        },
        ipv4.proto.icmp => {
            // 留一个 echo 响应：§21.11.1 第 5 条要拿 RTT 与 ping 比量级。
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
                // 只打一次：这行在 `handleFrame` 里，落在数据阶段的计时窗口内时
                // 每行 ≈2 ms 的 UART（25 B @115200）会直接算进 `handle_us`。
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

pub export fn main() noreturn {
    log.raw("ch21-cwnd-emac-lab | form B (EMAC + TCP data plane, cong.Cwnd)\n");
    // `-Dbench`：只跑组帧的分项基准（不需要主机/网线），跑完停机。
    if (build_options.bench) {
        const bench = @import("bench.zig");
        bench.runAndLog(.{});
        hw.halt();
    }
    bringup();
    cwnd = cong.Cwnd.init(tcp.MSS_ETHERNET, initial_ssthresh);
    // RFC 6928：MSS ≥ 1460 时初始窗口取 10 个 SMSS（而不是 RFC 5681 的 1～2 个）。
    // 慢启动按 RTT 翻倍，45 段从 1 MSS 起步要 6~10 轮才铺满；从 10 MSS 起步只要 2~3 轮。
    cwnd.cwnd = 10 * cwnd.mss;
    log.line("ch21: connect {d}.{d}.{d}.{d}:{d} from :{d} plan bytes={d} mss_init={d}", .{
        host_ip[0], host_ip[1], host_ip[2], host_ip[3], host_port, local_port, total_bytes, cwnd.mss,
    });
    sendArpRequest();

    var frame: [1600]u8 = undefined;
    const start_us = hw.nowUs();
    var prev_end: u32 = 0;
    var prev_in_window = false;
    while (true) {
        const cyc0 = cycNow();
        // 回环：上一轮 handle 结束 → 本轮循环体开始
        if (prev_end != 0 and prev_in_window) stats.back_cyc += cyc0 -% prev_end;
        const now_us = hw.nowUs();

        if (host_mac != null and !syn_sent) {
            syn_sent = true;
            log.raw("tcp: SYN sent\n");
            sendAction(conn.activeOpen(iss, now_us));
        }

        // RTO 重传（数据段也走这里：Action 带 seq/len，载荷按 offset 现算）。
        const tick = conn.tick(now_us);
        if (tick.retransmit) {
            cwnd.onTimeout(rwnd());
            record(.rto, tick.seq);
        }
        sendAction(tick);
        const c1 = cycNow();

        // 状态迁移先打印：这行 UART 只有 ~25 B，但仍必须排在计时窗口之前。
        if (conn.state != last_state) {
            log.line("tcp: state={s}", .{conn.state.name()});
            last_state = conn.state;
        }

        // 握手完成：开始数据阶段。
        if (conn.state == .established and !data_started) {
            data_started = true;
            snd = sender.Sender.init(total_bytes, conn.snd_nxt);
            cwnd.mss = @as(u32, conn.mss);
            // 这行也进 trace 环：它 ~110 B ≈ 9.6 ms 的 UART 虽然落在窗口之前，
            // 但会拖长每一次上板循环，而且 `pre` 桶会把它算成“窗口内开销”。
            record(.start, conn.snd_nxt);
        }

        if (data_started) stats.pre_cyc += cycNow() -% c1;
        if (data_started and !fin_sent) {
            const f0 = cycNow();
            _ = fillWindow(now_us);
            stats.win_cyc += cycNow() -% f0;
            if (snd.done() and conn.allAcked()) {
                fin_sent = true;
                const elapsed = hw.elapsedUs(first_send_us);
                const bytes_per_s: u64 = if (elapsed == 0) 0 else (@as(u64, snd.acked) * 1_000_000) / elapsed;
                log.line("ch21: complete bytes={d} elapsed_us={d} throughput_Bps={d} cwnd={d} ssthresh={d} srtt={d}us samples={d} fast_retx={d} timeouts={d}", .{
                    snd.acked,
                    elapsed,
                    bytes_per_s,
                    cwnd.cwnd,
                    cwnd.ssthresh,
                    conn.rto.srtt_us,
                    snd.samples,
                    cwnd.fast_retx,
                    cwnd.timeouts,
                });
                log.line("ch21: cost sends={d} loops={d} build_us={d} tx_us={d} poll_us={d} poll_idle={d} fill_us={d} cksum_us={d} asm_us={d} action_us={d} handle_us={d} rx_verify_us={d} rx_state_us={d}", .{
                    stats.sends,     stats.loops,           cycToUs(stats.build_cyc), cycToUs(stats.tx_cyc),
                    cycToUs(stats.poll_cyc), stats.poll_idle, cycToUs(stats.fill_cyc), cycToUs(stats.cksum_cyc),
                    cycToUs(stats.asm_cyc),  cycToUs(stats.action_cyc), cycToUs(stats.handle_cyc),
                    cycToUs(stats.rx_verify_cyc), cycToUs(stats.rx_state_cyc),
                });
                log.line("ch21: cyc total_cyc={d} body_us={d} tick_us={d} pre_us={d} win_us={d} tail_us={d} back_us={d}", .{
                    stats.cyc_total,    cycToUs(stats.cyc_total), cycToUs(stats.tick_cyc),
                    cycToUs(stats.pre_cyc), cycToUs(stats.win_cyc), cycToUs(stats.tail_cyc), cycToUs(stats.back_cyc),
                });
                dumpTrace();
                sendAction(conn.appClose(now_us));
                log.raw("ch21: FIN sent (no 2MSL wait in this lab)\n");
            }
        }

        const c2 = cycNow();
        if (data_started) stats.tick_cyc += c1 -% cyc0;

        // 收完 FIN 的 ACK 就收工：本章不验 2MSL。
        if (fin_sent and (conn.state == .time_wait or conn.state == .closed or conn.state == .fin_wait_2)) {
            log.line("ch21: halt state={s} elapsed_us={d}", .{ conn.state.name(), hw.elapsedUs(start_us) });
            hw.halt();
        }

        if (hw.elapsedUs(start_us) > 30_000_000) {
            log.line("ch21: timeout state={s} acked={d}/{d} cwnd={d} inflight={d}", .{
                conn.state.name(), snd.acked, total_bytes, cwnd.cwnd, conn.flightSize(),
            });
            hw.halt();
        }

        // ACK 密集：轮询超时要小，否则 RTT 采样会被 20 ms 的轮询粒度污染。
        const c3 = cycNow();
        if (data_started) stats.tail_cyc += c3 -% c2;
        stats.loops += 1;
        stats.cyc_total += cycNow() -% cyc0;
        // 注：曾试过在这里再包一层 `loop_us`，但它与 `handle_us`/`poll_us` 相加后
        // 超过 `elapsed_us`（`now_us` 取自循环顶、`elapsed` 取自首段发出），口径不闭合，
        // 所以撤掉——宁可少一个数，也不留一个读不懂的数。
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
        prev_end = cycNow();
        prev_in_window = data_started and !fin_sent;
        if (!syn_sent) sendArpRequest();
    }
}
