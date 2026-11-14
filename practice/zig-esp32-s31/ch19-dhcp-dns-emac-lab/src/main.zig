//! ch19-dhcp-dns-emac-lab：在 ch18 ping lab 的 EMAC 链路上跑 DHCP + DNS。
//!
//! 流程：DHCP DISCOVER → OFFER → REQUEST → ACK，拿到地址/网关/DNS；
//! 再向 DNS 服务器发一条 A 查询（example.com）。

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
const udp = @import("udp.zig");
const dhcp = @import("dhcp.zig");
const dns = @import("dns.zig");

const local_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x18, 0x02 };
const mdio_timeout_us: u32 = 2_000;
const dma_reset_timeout_us: u32 = 100_000;

var board_ip: [4]u8 = .{ 0, 0, 0, 0 };
var dns_mac: ?[6]u8 = null;
var dns_ip: [4]u8 = .{ 0, 0, 0, 0 };
var dhcp_client: dhcp.Client = .{};
var dns_id: u16 = 0x1234;

fn printIp(prefix: []const u8, ip: [4]u8) void {
    log.line("{s}{d}.{d}.{d}.{d}", .{ prefix, ip[0], ip[1], ip[2], ip[3] });
}

fn sendFrame(dst: [6]u8, ethertype: u16, payload: []const u8) void {
    const f = emac.buildTestFrame(dst, local_mac, ethertype, payload);
    _ = emac.txFrame(f.len, 10_000) catch |e| log.line("tx: {s}", .{@errorName(e)});
}

fn sendUdp(dst_mac: [6]u8, src: [4]u8, dst: [4]u8, sport: u16, dport: u16, payload: []const u8) void {
    var dgram: [700]u8 = undefined;
    const uh = udp.Header{ .src_port = sport, .dst_port = dport, .length = @intCast(udp.Header.len + payload.len) };
    _ = uh.write(dgram[0..udp.Header.len]) catch return;
    @memcpy(dgram[udp.Header.len .. udp.Header.len + payload.len], payload);
    const total = udp.Header.len + payload.len;
    udp.seal(src, dst, dgram[0..total]) catch return;

    var pkt: [720]u8 = undefined;
    var ih = ipv4.Header{
        .total_len = @intCast(ipv4.min_header_len + total),
        .id = 0x1900,
        .ttl = 64,
        .protocol = ipv4.proto.udp,
        .src = src,
        .dst = dst,
    };
    const hlen = ih.write(pkt[0..ipv4.min_header_len]) catch return;
    @memcpy(pkt[hlen .. hlen + total], dgram[0..total]);
    if (sport == dhcp.client_port) {}
    sendFrame(dst_mac, 0x0800, pkt[0 .. hlen + total]);
}

fn sendDhcpBootp(msg_type: dhcp.MsgType, requested: ?[4]u8, server: ?[4]u8) void {
    var bootp: [600]u8 = undefined;
    var msg = dhcp.Msg{
        .xid = dhcp_client.xid,
        .flags = .{ .broadcast = true },
    };
    @memcpy(msg.chaddr[0..6], &local_mac);
    var b = dhcp.Builder.init(&bootp, msg) catch return;
    b.option(dhcp.Option.message_type, &.{@backingInt(msg_type)}) catch return;
    if (requested) |ip| b.ip(dhcp.Option.requested_ip, ip) catch return;
    if (server) |ip| b.ip(dhcp.Option.server_id, ip) catch return;
    b.option(dhcp.Option.param_list, &dhcp.default_param_list) catch return;
    var pkt = b.finish() catch return;
    // RFC 2131：DHCP 报文最小 300 字节；短包会被 dnsmasq 直接丢弃。
    if (pkt.len < 300) {
        @memset(bootp[pkt.len..300], 0);
        pkt = bootp[0..300];
    }
    sendUdp(.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, dhcp.client_port, dhcp.server_port, pkt);
}

fn sendArpRequest(target: [4]u8) void {
    var buf: [arp.packet_len]u8 = undefined;
    const p = (arp.Packet{
        .op = arp.Op.request,
        .sha = local_mac,
        .spa = board_ip,
        .tpa = target,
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

fn handleDhcp(payload: []const u8, now_s: u64) void {
    var msg = dhcp.parseFixed(payload) catch return;
    var opts = dhcp.Options{};
    dhcp.parseOptions(payload, &opts) catch return;
    const action = dhcp_client.onReply(&msg, &opts, now_s) catch return;
    switch (action) {
        .send_request => {
            log.line("dhcp: OFFER ip={d}.{d}.{d}.{d} server={d}.{d}.{d}.{d}", .{
                msg.yiaddr[0],            msg.yiaddr[1],            msg.yiaddr[2],            msg.yiaddr[3],
                dhcp_client.server_id[0], dhcp_client.server_id[1], dhcp_client.server_id[2], dhcp_client.server_id[3],
            });
            sendDhcpBootp(.request, dhcp_client.offered_ip, dhcp_client.server_id);
        },
        else => {
            if (opts.message_type == .ack) {
                _ = &msg;
                board_ip = dhcp_client.lease.ip;
                dns_ip = dhcp_client.lease.dns;
                log.line("dhcp: ACK ip={d}.{d}.{d}.{d} mask={d}.{d}.{d}.{d} gw={d}.{d}.{d}.{d} dns={d}.{d}.{d}.{d}", .{
                    board_ip[0],                 board_ip[1],                 board_ip[2],                 board_ip[3],
                    dhcp_client.lease.mask[0],   dhcp_client.lease.mask[1],   dhcp_client.lease.mask[2],   dhcp_client.lease.mask[3],
                    dhcp_client.lease.router[0], dhcp_client.lease.router[1], dhcp_client.lease.router[2], dhcp_client.lease.router[3],
                    dhcp_client.lease.dns[0],    dhcp_client.lease.dns[1],    dhcp_client.lease.dns[2],    dhcp_client.lease.dns[3],
                });
                sendArpRequest(dhcp_client.lease.dns);
            }
        },
    }
}

fn handleDns(payload: []const u8) void {
    var name_scratch: [dns.max_name_wire]u8 = undefined;
    const ans = dns.findAnswer(payload, dns_id, &name_scratch) catch |e| {
        log.line("dns: parse failed {s}", .{@errorName(e)});
        return;
    };
    log.line("dns: example.com -> {d}.{d}.{d}.{d} ttl={d}", .{ ans.addr[0], ans.addr[1], ans.addr[2], ans.addr[3], ans.ttl });
}

fn handleIpv4(src_mac: [6]u8, payload: []const u8, now_s: u64) void {
    const h = ipv4.Header.parseChecked(payload) catch return;
    const l4 = h.payload(payload) catch return;
    if (h.protocol == ipv4.proto.udp) {
        const uh = udp.Header.parse(l4) catch return;
        const data = uh.payload(l4) catch return;
        // DHCP OFFER/ACK 可能单播到 offered IP（此时板子还没有这个地址），
        // 因此 DHCP 阶段不能先按本机 dst IP 过滤。
        if (uh.dst_port == dhcp.client_port and dhcp_client.state != .bound) {
            handleDhcp(data, now_s);
            return;
        }
        const dst_ok = inet.eql(h.dst, board_ip) or inet.eql(h.dst, inet.broadcast);
        if (!dst_ok) return;
        if (uh.src_port == 53 and dns_mac != null) handleDns(data);
        return;
    }
    const dst_ok = inet.eql(h.dst, board_ip) or inet.eql(h.dst, inet.broadcast);
    if (!dst_ok) return;
    switch (h.protocol) {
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
            log.line("icmp: echo reply -> {d}.{d}.{d}.{d}", .{ h.src[0], h.src[1], h.src[2], h.src[3] });
        },
        else => {},
    }
}

fn handleFrame(frame: []const u8, now_s: u64) void {
    if (frame.len < 14) return;
    const dst = frame[0..6].*;
    if (!std.mem.eql(u8, dst[0..], local_mac[0..]) and !arp.isBroadcastMac(dst)) return;
    const etype = std.mem.readInt(u16, frame[12..14], .big);
    switch (etype) {
        0x0806 => {
            const p = arp.Packet.parse(frame[14..]) catch return;
            answerArp(p);
            if (p.op == arp.Op.reply and board_ip[0] != 0 and inet.eql(p.spa, dns_ip)) {
                dns_mac = p.sha;
                log.line("arp: dns server mac learned", .{});
            }
        },
        0x0800 => handleIpv4(frame[6..12].*, frame[14..], now_s),
        else => {},
    }
}

fn bringup() void {
    hw.initTimer();
    const wdt = hw.disableRtcWdt();
    log.line("wdt: before=0x{x} after=0x{x}", .{ wdt.before, wdt.after });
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
    const snap = emac.readPhy(0, mdio_timeout_us) catch |e| trap.panic("PHY: {s}", .{@errorName(e)});
    log.line("mdio: ident=0x{x:0>8}", .{snap.ident.raw});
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
    log.raw("ch19-dhcp-dns-emac-lab | form B (EMAC + DHCP + DNS)\n");
    bringup();
    log.raw("dhcp: start (DISCOVER)\n");
    var last_sec: u64 = 0;
    var dhcp_done = false;
    const fallback_at: u64 = 10;
    var frame: [1600]u8 = undefined;
    var dns_sent = false;
    while (true) {
        const now_s = hw.nowUs() / 1_000_000;
        if (now_s != last_sec) {
            last_sec = now_s;
            if (!dhcp_done) {
                const action = dhcp_client.poll(now_s);
                switch (action) {
                    .send_discover => {
                        log.line("dhcp: DISCOVER xid=0x{x:0>8}", .{dhcp_client.xid});
                        sendDhcpBootp(.discover, null, null);
                    },
                    .send_request => sendDhcpBootp(.request, dhcp_client.offered_ip, dhcp_client.server_id),
                    else => {},
                }
                if (dhcp_client.state == .bound) {
                    dhcp_done = true;
                    dns_ip = dhcp_client.lease.dns;
                    log.raw("dns: waiting for ARP reply from DNS server\n");
                } else if (now_s >= fallback_at) {
                    // 主机 dnsmasq 的 DHCP 在本机环境不回应；先静态回退验证 DNS/ARP。
                    dhcp_done = true;
                    board_ip = .{ 10, 42, 0, 240 };
                    dns_ip = .{ 10, 42, 0, 1 };
                    log.raw("dhcp: no reply, static fallback 10.42.0.240\n");
                    sendArpRequest(dns_ip);
                }
            }
        }
        if (dhcp_done and !dns_sent and dns_mac != null) {
            dns_sent = true;
            var q: [512]u8 = undefined;
            const n = dns.encodeQuery(&q, dns_id, "example.com", .a) catch 0;
            if (n > 0) {
                sendUdp(dns_mac.?, board_ip, dns_ip, 40000, 53, q[0..n]);
                log.raw("dns: query example.com sent\n");
            }
        }
        const r = emac.rxPollCopy(20_000, &frame) catch |e| {
            if (e == error.RxError) log.line("rx: error des0=0x{x:0>8}", .{emac.last_rx_err_des0});
            continue;
        };
        if (r) |len| if (len <= frame.len) handleFrame(frame[0..len], now_s);
    }
}
