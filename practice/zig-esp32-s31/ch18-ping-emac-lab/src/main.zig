//! ch18-ping-emac-lab：用 ch17 的 EMAC 驱动，真机回应 ARP 与 ICMP echo。
//!
//! 协议逻辑（IPv4/ARP/ICMP）来自 `ch18-ipv4-icmp-arp-routing`，链路层来自
//! `ch17-ethernet-mac-phy-driver`。板侧静态地址 10.42.0.240/24，与主机
//! enp0s31f6 的 10.42.0.1/24 同网段；只回应发往本机地址的 ARP 请求与 ICMP echo。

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

const local_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x18, 0x02 };
const board_ip: inet.Addr = .{ 10, 42, 0, 240 };
const mdio_timeout_us: u32 = 2_000;
const dma_reset_timeout_us: u32 = 100_000;
const phy_addr: u5 = 0;

fn printMac(prefix: []const u8, mac: [6]u8) void {
    var buf: [18]u8 = undefined;
    const s = arp.formatMac(mac, &buf) catch return;
    log.line("{s}{s}", .{ prefix, s });
}

fn sendFrame(dst: [6]u8, ethertype: u16, payload: []const u8) void {
    const frame = emac.buildTestFrame(dst, local_mac, ethertype, payload);
    _ = emac.txFrame(frame.len, 10_000) catch |e| {
        log.line("tx: failed err={s}", .{@errorName(e)});
        return;
    };
}

fn bringup() void {
    hw.initTimer();
    const wdt = hw.disableRtcWdt();
    log.line("wdt: rtc before=0x{x} after=0x{x}", .{ wdt.before, wdt.after });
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
    const found = emac.scanPhy(mdio_timeout_us) orelse trap.panic("no PHY", .{});
    const snap = emac.readPhy(phy_addr, mdio_timeout_us) catch |e| trap.panic("read PHY: {s}", .{@errorName(e)});
    log.line("mdio: phy={d} ident=0x{x:0>8} vendor={s}", .{ found, snap.ident.raw, snap.ident.vendor() });

    const yt = emac.yt8531RgmiiInit();
    log.line("yt8531: a000=0x{x:0>4} chip=0x{x:0>4} rgmii 0x{x:0>4}->0x{x:0>4}", .{
        yt.a000, yt.chip1, yt.cfg0, yt.cfg1,
    });
    emac.restartAutoneg(phy_addr, mdio_timeout_us) catch |e| log.line("link: restart failed {s}", .{@errorName(e)});
    var waited: u32 = 0;
    var bmsr: u16 = 0;
    while (waited < 5_000) : (waited += 100) {
        hw.delayUs(100_000);
        bmsr = emac.mdioRead(phy_addr, 0x01, mdio_timeout_us) catch 0;
        if ((bmsr & phy.bmsr.link_up) != 0) break;
    }
    const ssr = emac.mdioRead(phy_addr, 0x11, mdio_timeout_us) catch 0;
    log.line("link: t={d}ms bmsr=0x{x:0>4} link={d} ssr=0x{x:0>4} speed_bits={d}", .{
        waited, bmsr, @intFromBool((bmsr & phy.bmsr.link_up) != 0), ssr, (ssr >> 14) & 0x3,
    });
    const speed: emac.Speed = switch ((ssr >> 14) & 0x3) {
        1 => .m100,
        2 => .m1000,
        else => .m10,
    };
    _ = emac.initMacConfig(speed, true);
    log.line("mac: speed={s}", .{@tagName(speed)});
    emac.setMacAddress(local_mac);
    _ = emac.initDmaDefaults();
    emac.initTxRing();
    emac.initRxRing(true);
    emac.setRingAddresses();
    emac.startDma();
    printMac("mac: addr0=", emac.readMacAddress());
    log.line("ip: {d}.{d}.{d}.{d}/24", .{ board_ip[0], board_ip[1], board_ip[2], board_ip[3] });

    // 首帧偶尔撞上主机 carrier 恢复：给对端 1 s 稳定窗口（取证用，非协议要求）。
    hw.delayUs(1_000_000);
    log.raw("ping: ready (answer ARP + ICMP echo)\n");
}

fn handleArp(payload: []const u8) void {
    const p = arp.Packet.parse(payload) catch return;
    if (p.op != arp.Op.request or !inet.eql(p.tpa, board_ip)) return;
    var buf: [arp.packet_len]u8 = undefined;
    const reply = (arp.Packet{
        .op = arp.Op.reply,
        .sha = local_mac,
        .spa = board_ip,
        .tha = p.sha,
        .tpa = p.spa,
    }).write(&buf) catch return;
    sendFrame(p.sha, 0x0806, reply);
    printMac("arp: reply to ", p.sha);
}

fn handleIpv4(src_mac: [6]u8, payload: []const u8) void {
    const h = ipv4.Header.parseChecked(payload) catch return;
    if (!inet.eql(h.dst, board_ip)) return;
    if (h.protocol != ipv4.proto.icmp or h.isFragmented()) return;
    const req = h.payload(payload) catch return;
    if (req.len < icmp.header_len or req[0] != icmp.typ.echo_request) return;

    var reply_icmp: [1400]u8 = undefined;
    const reply = icmp.echoReplyFrom(req, &reply_icmp) catch return;
    var packet: [ipv4.min_header_len + 1400]u8 = undefined;
    var rh = ipv4.Header{
        .total_len = @intCast(ipv4.min_header_len + reply.len),
        .ttl = 64,
        .protocol = ipv4.proto.icmp,
        .src = board_ip,
        .dst = h.src,
    };
    const hlen = rh.write(packet[0..ipv4.min_header_len]) catch return;
    @memcpy(packet[hlen .. hlen + reply.len], reply);
    sendFrame(src_mac, 0x0800, packet[0 .. hlen + reply.len]);
    log.line("icmp: echo reply -> {d}.{d}.{d}.{d}", .{ h.src[0], h.src[1], h.src[2], h.src[3] });
}

fn handleFrame(frame: []const u8) void {
    if (frame.len < 14) return;
    const dst = frame[0..6].*;
    if (!std.mem.eql(u8, dst[0..], local_mac[0..]) and !arp.isBroadcastMac(dst)) return;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    switch (ethertype) {
        0x0806 => handleArp(frame[14..]),
        0x0800 => handleIpv4(frame[6..12].*, frame[14..]),
        else => {},
    }
}

pub export fn main() noreturn {
    log.raw("ch18-ping-emac-lab | form B (EMAC + ARP/ICMP)\n");
    bringup();
    var frame: [1600]u8 = undefined;
    while (true) {
        const n = emac.rxPollCopy(20_000, &frame) catch |e| {
            if (e == error.RxError) {
                log.line("rx: error des0=0x{x:0>8}", .{emac.last_rx_err_des0});
            }
            continue;
        };
        if (n) |len| if (len <= frame.len) handleFrame(frame[0..len]);
    }
}
