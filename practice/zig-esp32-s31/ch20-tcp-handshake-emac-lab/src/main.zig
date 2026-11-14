//! ch20-tcp-handshake-emac-lab：在 ch18 ping lab 的 EMAC 链路上做真实 TCP 三次握手。
//!
//! 板侧静态 10.42.0.240/24，向主机 10.42.0.1:9000 发 SYN；收到 SYN-ACK 后
//! 回 ACK，打印 ESTABLISHED，再用 RST 关闭。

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

const local_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x20, 0x01 };
const board_ip: [4]u8 = .{ 10, 42, 0, 240 };
const host_ip: [4]u8 = .{ 10, 42, 0, 1 };
const host_port: u16 = 9000;
const local_port: u16 = 40000;
const mdio_timeout_us: u32 = 2_000;
const dma_reset_timeout_us: u32 = 100_000;

var host_mac: ?[6]u8 = null;
var syn_seq: u32 = 0x2026_1111;
var server_seq: u32 = 0;
var established = false;

fn printMac(prefix: []const u8, mac: [6]u8) void {
    var buf: [18]u8 = undefined;
    const s = arp.formatMac(mac, &buf) catch return;
    log.line("{s}{s}", .{ prefix, s });
}

fn sendFrame(dst: [6]u8, ethertype: u16, payload: []const u8) void {
    const f = emac.buildTestFrame(dst, local_mac, ethertype, payload);
    _ = emac.txFrame(f.len, 10_000) catch |e| log.line("tx: {s}", .{@errorName(e)});
}

fn sendTcp(dst_mac: [6]u8, flags: tcp.Flags, seq: u32, ack: u32, opts: tcp.Options) void {
    var seg: [64]u8 = undefined;
    const hdr = tcp.Header{
        .src_port = local_port,
        .dst_port = host_port,
        .seq = seq,
        .ack = ack,
        .flags = flags,
        .window = 65535,
    };
    const n = tcp.encode(hdr, opts, "", &seg) catch return;
    _ = checksum.fillTcp(board_ip, host_ip, seg[0..n]);
    var pkt: [128]u8 = undefined;
    var ih = ipv4.Header{
        .total_len = @intCast(20 + n),
        .id = 0x2001,
        .ttl = 64,
        .protocol = 6,
        .src = board_ip,
        .dst = host_ip,
    };
    const hlen = ih.write(pkt[0..20]) catch return;
    @memcpy(pkt[hlen .. hlen + n], seg[0..n]);
    sendFrame(dst_mac, 0x0800, pkt[0 .. hlen + n]);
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

fn handleTcp(l4: []const u8) void {
    const seg = tcp.parse(l4) catch return;
    if (seg.hdr.dst_port != local_port or seg.hdr.src_port != host_port) return;
    const f = seg.hdr.flags;
    if (f.syn and f.ack and !established) {
        server_seq = seg.hdr.seq;
        if (seg.hdr.ack != syn_seq +% 1) return;
        log.line("tcp: SYN-ACK seq=0x{x:0>8} ack=0x{x:0>8}", .{ server_seq, seg.hdr.ack });
        sendTcp(host_mac.?, .{ .ack = true }, syn_seq +% 1, server_seq +% 1, .{});
        established = true;
        log.raw("tcp: ESTABLISHED\n");
        hw.delayUs(200_000);
        sendTcp(host_mac.?, .{ .rst = true, .ack = true }, syn_seq +% 1, server_seq +% 1, .{});
        log.raw("tcp: RST sent\n");
    } else if (f.rst) {
        log.raw("tcp: RST from peer (is nc listening?)\n");
    }
}

fn handleIpv4(src_mac: [6]u8, payload: []const u8) void {
    const h = ipv4.Header.parseChecked(payload) catch return;
    const dst_ok = inet.eql(h.dst, board_ip) or inet.eql(h.dst, inet.broadcast);
    if (!dst_ok) return;
    const l4 = h.payload(payload) catch return;
    switch (h.protocol) {
        6 => {
            if (!checksum.verifyTcp(h.src, h.dst, l4)) {
                log.line("tcp: bad checksum from {d}.{d}.{d}.{d}", .{ h.src[0], h.src[1], h.src[2], h.src[3] });
                return;
            }
            handleTcp(l4);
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

fn handleFrame(frame: []const u8) void {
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
                log.raw("arp: host mac learned\n");
            }
        },
        0x0800 => handleIpv4(frame[6..12].*, frame[14..]),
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
    log.raw("ch20-tcp-handshake-emac-lab | form B (EMAC + TCP)\n");
    bringup();
    log.line("tcp: connect {d}.{d}.{d}.{d}:{d} from :{d}", .{ host_ip[0], host_ip[1], host_ip[2], host_ip[3], host_port, local_port });
    sendArpRequest();
    var frame: [1600]u8 = undefined;
    var waited: u32 = 0;
    var syn_sent = false;
    while (true) {
        if (host_mac != null and !syn_sent) {
            syn_sent = true;
            log.raw("tcp: SYN sent\n");
            sendTcp(host_mac.?, .{ .syn = true }, syn_seq, 0, .{ .mss = 1460 });
        }
        if (!syn_sent and waited < 2_000) {
            waited += 20;
        }
        const r = emac.rxPollCopy(20_000, &frame) catch |e| {
            if (e == error.RxError) log.line("rx: error des0=0x{x:0>8}", .{emac.last_rx_err_des0});
            continue;
        };
        if (r) |len| if (len <= frame.len) handleFrame(frame[0..len]);
        if (!syn_sent) sendArpRequest();
    }
}
