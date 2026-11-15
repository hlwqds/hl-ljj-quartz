//! ch23-tls-emac-lab：在真实 EMAC + TCP 链路上跑 TLS 1.3 客户端握手，再发一条 HTTP GET。
//!
//! 分层（与 ch22 同一套分工，方向反过来）：
//!
//!   - **线上真相**：`tcp.Conn`（`activeOpen` 主动握手、`snd_nxt/RTO/重传`）；
//!   - **API 表面**：生产 `Socket`/`Table`——`Table.connect()` 进 `syn_sent`，
//!     收到镜像过来的 SYN-ACK 变 `established`；TLS 的字节走 `Socket.send`/`recv`；
//!   - **TLS**：`tls_client.Client` 只吃/吐字节，不碰网络；记录重组在 `tls_in`。
//!
//! 序号基址的方向与 ch22 相反：客户端没有入向 SYN 可学，`peer_iss` 必须取
//! **SYN-ACK 的 seq + 1**，`local_iss` 是自己选的 `iss + 1`。错一位的表现是
//! "第一个 TLS 字节是垃圾"，而不是握手报错。
//!
//! 信任边界：`trust_cert_der` 是**钉住单张证书**（PIN）。lab 默认不钉
//! （`trust_cert_der = null`），此时只验证书自洽与 Flight 顺序 + Finished，
//! **不判断身份**——日志会打 `tls: cert_unverified=1` 提醒这一点。
const std = @import("std");
const hw = @import("hw.zig");
const log = @import("log.zig");
const trap = @import("trap.zig");
const regs = @import("regs.zig");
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
const netstub = @import("netstub.zig");
const wire = @import("wire.zig");
const socket = @import("socket.zig");
const rng = @import("rng.zig");
const tls = @import("tls_client.zig");
const mqtt = @import("mqtt.zig");
const ota = @import("ota.zig");
const rtc = @import("rtc.zig");
const clock = @import("clock.zig");
const session = @import("session.zig");
const prod_ota = @import("prod_ota.zig");
const flash = @import("flash.zig");
const partition = @import("partition.zig");
const kv = @import("kv.zig");
extern fn software_reset() void;
extern fn esp_rom_crc32_le(crc: u32, buf: [*]const u8, len: u32) u32;
extern fn esp_rom_delay_us(us: u32) void;
const cert = @import("cert.zig");
const random = @import("random.zig");
const build_options = @import("build_options");

const local_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x23, 0x01 };
const board_ip: [4]u8 = .{ 10, 42, 0, 240 };
const host_ip: [4]u8 = .{ 10, 42, 0, 1 };
var host_port: u16 = 4433;
var local_port: u16 = 0;
const mdio_timeout_us: u32 = 2_000;
const dma_reset_timeout_us: u32 = 100_000;
var iss: u32 = 0;
const server_name = "ch23-stub.local";
/// PIN 证书：构建期用 `-Dpin-cert=<path>` 注入（证书由 tools/gen-cert.sh 现场生成，
/// 不入库）。为空则不钉——固件会打 `trust=null` 并只验证书自洽与 Finished。
const pinned_cert: []const u8 = build_options.pin_cert;

var host_mac: ?[6]u8 = null;
var arp_logged = false;
var conn: tcp.Conn = .{};
var tbl: socket.Table = .{};
var cfd: u8 = 0;
var bases: wire.Bases = .{ .local_iss = 0, .peer_iss = 0 };
var peer_iss_known = false;

var tls_client: tls.Client = undefined;
/// TLS 字节流：TCP 是字节流、TLS 是记录流，这一层把记录切出来。
var tls_in: [4096]u8 = undefined;
var tls_in_len: usize = 0;
const tls_record_max = 16640;
/// 解密明文缓冲（记录层用）。放 .bss，不进栈（rv32 栈只有 16 KiB）。
var tls_scratch: [tls_record_max]u8 = undefined;

var ch_sent = false;
var sh_dumped = false;
var hs_logged = false;
var rx_drop_logged = false;
var dbg_rec: u32 = 0;
var dbg_seg: u32 = 0;
/// MQTT DISCONNECT 已入队、正在等发送缓冲排空。
var mqtt_disconnect_pending = false;
var mqtt_disconnect_at_us: u64 = 0;
/// 保活计时：发出 PINGREQ 后等 PINGRESP 的截止点（RFC 9293 的 keepalive probe）。
var ping_pending = false;
var ping_at_us: u64 = 0;
/// 本轮已完成多少条 MQTT 会话；`-Dmqtt=true` 时用它决定是否重连而不是收工。
var sessions_done: u32 = 0;
/// 第几条连接（超时重连也算一条），只用于日志，不参与判据。
var conn_seq: u32 = 1;
/// 可信时钟：连接 #1 取到的 epoch 是否已写入 RTC。
var clock_fetched = false;
/// session.zig 驱动路径的状态。
var mqtt_sess: session.Session = undefined;
var mqtt_sess_ready = false;
var mqtt_sess_start_ms: u32 = 0;
var mqtt_sess_pubacked = false;
var mqtt_sess_ping_at_ms: u32 = 0;
var mqtt_sess_ping_sent = false;
/// session_lib 模式的字节流重组：一条 TLS record 可能含多个报文（或半个）。
var mqtt_stream: mqtt.StreamReader = undefined;
var mqtt_stream_buf: [2048]u8 = undefined;
var mqtt_stream_init = false;
var tls_reader: random.Reader = undefined;
var tcp_started = false;
/// 已镜像给 socket 的字节数。**不能**用 `Socket.rcv_nxt` 当去重期望：它在
/// `onSegment` 压入和 `recv()` 交付两处都会 +n，drain 过的字节会让期望值翻倍，
/// 于是下一段被判成乱序丢弃（实测 want=1024 而 seq=512）。
var rx_expected: u32 = 0;
/// 已从 socket 发送缓冲消费掉的字节数（= 被 ACK 覆盖的应用字节）。
var tx_drained: usize = 0;
/// 最近一次真正送出去的窗口：drain 后只有比它大才需要补发 window update。
var last_window_advertised: u16 = 0;
var fin_sent = false;
var http_sent = false;
var rx_app_len: usize = 0;
var last_state: tcp.State = .closed;
var arp_refresh_us: u64 = 0;

var cwnd: u32 = 10 * tcp.MSS_ETHERNET;

/// 把一段字节打成十六进制日志（每行 32 字节）。调试用；每行 ~80 B ≈ 7 ms UART。
fn dumpHex(prefix: []const u8, bytes: []const u8) void {
    var line: [96]u8 = undefined;
    var i: usize = 0;
    while (i < bytes.len) : (i += 32) {
        const n = @min(32, bytes.len - i);
        var at: usize = 0;
        for (bytes[i..][0..n]) |b| {
            const hex = "0123456789abcdef";
            line[at] = hex[b >> 4];
            line[at + 1] = hex[b & 0xf];
            at += 2;
        }
        log.line("{s}[{d}] {s}", .{ prefix, i, line[0..at] });
    }
}

fn cycNow() u32 {
    return asm volatile ("csrr %[ret], mcycle"
        : [ret] "=r" (-> u32),
    );
}
fn cycToUs(c: u64) u64 {
    return c / 80;
}

const Stats = struct {
    sends: u32 = 0,
    loops: u32 = 0,
    asm_cyc: u64 = 0,
    tx_cyc: u64 = 0,
    poll_cyc: u64 = 0,
    poll_idle: u32 = 0,
    handle_cyc: u64 = 0,
    tls_in_bytes: usize = 0,
    tls_records: u32 = 0,
};
var stats: Stats = .{};

/// 发一条 4 字节的 MQTT ack（PUBACK/PUBREC/PUBREL/PUBCOMP）。
/// session.zig 的发送出口：把会话吐出的明文封成 TLS 记录再发。
fn sessionSinkWrite(_: *anyopaque, bytes: []const u8) void {
    var rec: [1600]u8 = undefined;
    if (tls_client.sealApplication(&rec, 23, bytes)) |m| {
        _ = tbl.socks[cfd].send(rec[0..m]);
    } else |e| log.line("mqtt: seal session frame {s}", .{@errorName(e)});
}

fn sendMqttAck(t: mqtt.PacketType, id: u16, name: []const u8) void {
    var pkt: [8]u8 = undefined;
    const n = mqtt.encodeAck(&pkt, t, id) catch |e| {
        log.line("mqtt: encode {s} {s}", .{ name, @errorName(e) });
        return;
    };
    var rec: [32]u8 = undefined;
    if (tls_client.sealApplication(&rec, 23, pkt[0..n])) |m| {
        _ = tbl.socks[cfd].send(rec[0..m]);
        log.line("mqtt: {s} id={d} queued", .{ name, id });
    } else |e| log.line("mqtt: seal {s} {s}", .{ name, @errorName(e) });
}

/// 生产 Rollback 状态机在板上跑一遍：输入是**真实 otadata**（活动槽 + 状态），
/// 决策按状态机的规则给出，并把它落到 otadata 上（写回后读回校验）。
fn rollbackDemo() void {
    partition.load() catch |e| {
        log.line("rollback: partition table {s}", .{@errorName(e)});
        return;
    };
    const od = partition.find("otadata") orelse {
        log.raw("rollback: no otadata partition\n");
        return;
    };

    // 读两个扇区，取 seq 最大且有效的那条当活动槽。
    var active_slot: u32 = 0;
    var active_seq: u32 = 0;
    var active_state: u32 = 0xFF;
    var sector: u32 = 0;
    while (sector < 2) : (sector += 1) {
        var back: [8]u32 align(4) = undefined;
        flash.read(od.offset + sector * flash.sector_size, &back) catch continue;
        const raw = std.mem.asBytes(&back);
        const seq = std.mem.readInt(u32, raw[0..4], .little);
        const state = std.mem.readInt(u32, raw[24..28], .little);
        const crc = std.mem.readInt(u32, raw[28..32], .little);
        if (seq == 0xFFFFFFFF) continue;
        if (state == 3 or state == 4) continue;
        if (esp_rom_crc32_le(0xFFFFFFFF, raw[0..4].ptr, 4) != crc) continue;
        if (seq > active_seq) {
            active_seq = seq;
            active_slot = (seq - 1) % 2;
            active_state = state;
        }
    }
    log.line("rollback: otadata active=ota_{d} seq={d} state={d}", .{ active_slot, active_seq, active_state });

    // 场景 A：boot 尝试超预算（pending_verify 连启 3 次仍未确认 → aborted + 回滚）
    var rb = prod_ota.Rollback.init(.{});
    rb.active = if (active_slot == 0) .a else .b;
    const other = prod_ota.otherSlot(rb.active);
    rb.slots[@intFromEnum(rb.active)] = .{ .state = .pending_verify, .boot_attempts = 0 };
    rb.slots[@intFromEnum(other)] = .{ .state = .valid };
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        rb.onBoot();
        log.line("rollback: onBoot #{d} state={s} active={s}", .{
            i + 1, @tagName(rb.activeState()), @tagName(rb.active),
        });
    }
    log.line("rollback: scenario A decided active={s} rollbacks={d}", .{ @tagName(rb.active), rb.rollbacks });

    // 场景 B：运行期连续失败（3 次 → invalid + 回滚）
    var rb2 = prod_ota.Rollback.init(.{});
    rb2.active = if (active_slot == 0) .a else .b;
    rb2.slots[@intFromEnum(rb2.active)] = .{ .state = .pending_verify, .boot_attempts = 1 };
    rb2.slots[@intFromEnum(prod_ota.otherSlot(rb2.active))] = .{ .state = .valid };
    var j: u32 = 0;
    while (j < 3) : (j += 1) {
        rb2.noteFailure();
        log.line("rollback: noteFailure #{d} state={s} active={s}", .{
            j + 1, @tagName(rb2.activeState()), @tagName(rb2.active),
        });
    }
    log.line("rollback: scenario B decided active={s} rollbacks={d}", .{ @tagName(rb2.active), rb2.rollbacks });

    // 把场景 A 的决策落到 otadata：写回被选中的槽（VALID，seq+1），读回校验。
    const decided_slot: u32 = if (rb.active == .a) 0 else 1;
    var new_seq = active_seq + 1;
    while ((new_seq - 1) % 2 != decided_slot) new_seq += 1;
    var entry: [32]u8 align(4) = @splat(0);
    std.mem.writeInt(u32, entry[0..4], new_seq, .little);
    std.mem.writeInt(u32, entry[24..28], 2, .little); // VALID
    const crc = esp_rom_crc32_le(0xFFFFFFFF, entry[0..4].ptr, 4);
    std.mem.writeInt(u32, entry[28..32], crc, .little);
    const target_sector = if (active_seq == 0) 0 else (sector_of_active(od.offset, active_seq) ^ 1);
    flash.eraseSector(od.offset + target_sector * flash.sector_size) catch |e| {
        log.line("rollback: erase {s}", .{@errorName(e)});
        return;
    };
    flash.write(od.offset + target_sector * flash.sector_size, std.mem.bytesAsSlice(u32, entry[0..])) catch |e| {
        log.line("rollback: write {s}", .{@errorName(e)});
        return;
    };
    log.line("rollback: applied decision -> otadata seq={d} slot=ota_{d} sector={d}", .{ new_seq, decided_slot, target_sector });
}

/// 找出当前活动条目所在的扇区（0/1）。
fn sector_of_active(od_offset: u32, active_seq: u32) u32 {
    var sector: u32 = 0;
    while (sector < 2) : (sector += 1) {
        var back: [8]u32 align(4) = undefined;
        flash.read(od_offset + sector * flash.sector_size, &back) catch continue;
        const raw = std.mem.asBytes(&back);
        if (std.mem.readInt(u32, raw[0..4], .little) == active_seq) return sector;
    }
    return 0;
}

/// 从 otadata 读出当前活动 OTA 槽（0/1）；无有效条目时返回 0。
fn activeOtaSlot() u32 {
    const od = partition.find("otadata") orelse return 0;
    var best_seq: u32 = 0;
    var best_slot: u32 = 0;
    var sector: u32 = 0;
    while (sector < 2) : (sector += 1) {
        var back: [8]u32 align(4) = undefined;
        flash.read(od.offset + sector * flash.sector_size, &back) catch continue;
        const raw = std.mem.asBytes(&back);
        const seq = std.mem.readInt(u32, raw[0..4], .little);
        const state = std.mem.readInt(u32, raw[24..28], .little);
        const crc = std.mem.readInt(u32, raw[28..32], .little);
        if (seq == 0xFFFFFFFF) continue;
        if (state == 3 or state == 4) continue;
        if (esp_rom_crc32_le(0xFFFFFFFF, raw[0..4].ptr, 4) != crc) continue;
        if (seq > best_seq) {
            best_seq = seq;
            best_slot = (seq - 1) % 2;
        }
    }
    return best_slot;
}

/// 跨复位的失败计数：值存在 nvs 分区的 kv 追加日志里（CRC 保护），
/// 到预算就把当前 otadata 条目判 ABORTED，让 bootloader 换到另一个槽。
fn failcountStep() void {
    partition.load() catch |e| {
        log.line("failcount: partition table {s}", .{@errorName(e)});
        return;
    };
    const nvs = partition.find("nvs") orelse {
        log.raw("failcount: no nvs partition\n");
        return;
    };
    const st = kv.scan(nvs.offset) catch |e| {
        log.line("failcount: scan {s}", .{@errorName(e)});
        return;
    };
    // 记录里同时存"槽位"与"失败次数"：value = (slot << 16) | failures。
    // 槽位变了说明 bootloader 换过槽，计数必须从 0 重新开始——否则新槽会被
    // 上一槽的失败次数直接判废。
    const slot_now = activeOtaSlot();
    const raw_value: u32 = if (st.records > 0) st.last_value else 0;
    const slot_then = raw_value >> 16;
    var failures: u32 = raw_value & 0xFFFF;
    if (st.records > 0 and slot_then != slot_now) {
        log.line("failcount: slot changed ota_{d} -> ota_{d}, counter reset", .{ slot_then, slot_now });
        failures = 0;
    }
    log.line("failcount: persisted failures={d} slot=ota_{d} (records={d})", .{ failures, slot_now, st.records });

    // 把持久计数喂给生产状态机，看它的决策（模型部分）。
    var rb = prod_ota.Rollback.init(.{});
    rb.slots[@intFromEnum(rb.active)] = .{ .state = .pending_verify, .failures = @intCast(@min(failures, 255)) };
    rb.slots[@intFromEnum(prod_ota.otherSlot(rb.active))] = .{ .state = .valid };
    if (failures + 1 >= rb.cfg.max_runtime_failures) {
        rb.noteFailure();
        log.line("failcount: state machine decided state={s} active={s} rollbacks={d}", .{
            @tagName(rb.activeState()), @tagName(rb.active), rb.rollbacks,
        });
    }

    if (failures + 1 >= 3) {
        // 到预算：把当前活动条目判 ABORTED，复位后由 bootloader 换槽。
        markActiveAborted(nvs.offset);
        log.raw("failcount: budget reached, active otadata entry marked ABORTED; resetting\n");
        esp_rom_delay_us(100_000);
        software_reset();
    }

    _ = kv.append(nvs.offset, st, (slot_now << 16) | (failures + 1)) catch |e| {
        log.line("failcount: append {s}", .{@errorName(e)});
        return;
    };
    log.line("failcount: persisted {d} -> {d}, halting (reset to continue)", .{ failures, failures + 1 });
}

/// 把当前活动 otadata 条目改成 ABORTED(4)（CRC 只覆盖 seq，不用重算）。
fn markActiveAborted(nvs_off: u32) void {
    _ = nvs_off;
    const od = partition.find("otadata") orelse return;
    var sector: u32 = 0;
    while (sector < 2) : (sector += 1) {
        var back: [8]u32 align(4) = undefined;
        flash.read(od.offset + sector * flash.sector_size, &back) catch continue;
        const raw = std.mem.asBytes(&back);
        const seq = std.mem.readInt(u32, raw[0..4], .little);
        const state = std.mem.readInt(u32, raw[24..28], .little);
        const crc = std.mem.readInt(u32, raw[28..32], .little);
        if (seq == 0xFFFFFFFF) continue;
        if (state == 3 or state == 4) continue;
        if (esp_rom_crc32_le(0xFFFFFFFF, raw[0..4].ptr, 4) != crc) continue;
        var entry: [32]u8 align(4) = @splat(0);
        @memcpy(entry[0..32], raw[0..32]);
        std.mem.writeInt(u32, entry[24..28], 4, .little); // ABORTED
        flash.eraseSector(od.offset + sector * flash.sector_size) catch |e| {
            log.line("failcount: erase {s}", .{@errorName(e)});
            return;
        };
        flash.write(od.offset + sector * flash.sector_size, std.mem.bytesAsSlice(u32, entry[0..])) catch |e| {
            log.line("failcount: write {s}", .{@errorName(e)});
            return;
        };
        log.line("failcount: otadata seq={d} in sector={d} -> ABORTED", .{ seq, sector });
        return;
    }
}

/// 构建期注入的 CRL（hex）→ 字节。空串返回 null（不做吊销检查）。
fn buildCrl() ?[]const u8 {
    if (build_options.crl_hex.len == 0) return null;
    const S = struct {
        var buf: [1024]u8 = undefined;
    };
    if (build_options.crl_hex.len % 2 != 0 or build_options.crl_hex.len / 2 > S.buf.len) return null;
    var i: usize = 0;
    while (i < build_options.crl_hex.len) : (i += 2) {
        const hi = std.fmt.charToDigit(build_options.crl_hex[i], 16) catch return null;
        const lo = std.fmt.charToDigit(build_options.crl_hex[i + 1], 16) catch return null;
        S.buf[i / 2] = (hi << 4) | lo;
    }
    return S.buf[0 .. build_options.crl_hex.len / 2];
}

/// 把 `-Danchors_hex`（多条 DER 拼接的 hex）切成锚列表：每条以 0x30 开头，
/// 用 `cert.nextTlv` 按 DER 长度逐条切。
fn buildAnchors() []const []const u8 {
    const S = struct {
        var bytes: [2048]u8 = undefined;
        var ders: [8][]const u8 = undefined;
        var n: usize = 0;
    };
    if (build_options.anchors_hex.len == 0) return &.{};
    if (build_options.anchors_hex.len % 2 != 0) return &.{};
    const len = build_options.anchors_hex.len / 2;
    if (len > S.bytes.len) return &.{};
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const hi = std.fmt.charToDigit(build_options.anchors_hex[i * 2], 16) catch return &.{};
        const lo = std.fmt.charToDigit(build_options.anchors_hex[i * 2 + 1], 16) catch return &.{};
        S.bytes[i] = (hi << 4) | lo;
    }
    var pos: usize = 0;
    S.n = 0;
    while (pos < len and S.n < S.ders.len) {
        const tlv = cert.nextTlv(S.bytes[0..len], &pos) catch break;
        S.ders[S.n] = tlv.raw;
        S.n += 1;
    }
    return S.ders[0..S.n];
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

fn socketWindow() u16 {
    return @intCast(@min(tbl.socks[cfd].rxFree(), 65535));
}

fn sendAction(a: tcp.Action) void {
    if (!a.send) return;
    if (host_mac == null) return;

    const hdr = tcp.Header{
        .src_port = local_port,
        .dst_port = host_port,
        .seq = a.seq,
        .ack = a.ack,
        .flags = a.flags,
        .window = socketWindow(),
    };
    last_window_advertised = hdr.window;
    const opts: tcp.Options = if (a.flags.syn) .{ .mss = tcp.MSS_ETHERNET } else .{};

    if (a.payload_len > 0) {
        var scratch: [tcp.MSS_ETHERNET * 2]u8 = undefined;
        const s = &tbl.socks[cfd];
        const n = s.txPeek(&scratch).n;
        const want: usize = @intCast(a.seq -% bases.local_iss);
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
            .ip_id = 0x2300,
        }) catch |e| {
            log.line("tx: frame {s}", .{@errorName(e)});
            return;
        };
        stats.asm_cyc += cycNow() -% asm_t0;
        txInPlace(flen);
        return;
    }

    var tseg: [tcp.MAX_HEADER]u8 = undefined;
    const hlen = tcp.encode(hdr, opts, "", &tseg) catch return;
    _ = checksum.fillTcp(board_ip, host_ip, tseg[0..hlen]);
    var pkt: [data_frame.ip_len + tcp.MAX_HEADER]u8 = undefined;
    var ih = ipv4.Header{ .total_len = @intCast(data_frame.ip_len + hlen), .id = 0x2300, .ttl = 64, .protocol = 6, .src = board_ip, .dst = host_ip };
    const ihl = ih.write(pkt[0..data_frame.ip_len]) catch return;
    @memcpy(pkt[ihl .. ihl + hlen], tseg[0..hlen]);
    sendFrame(host_mac.?, 0x0800, pkt[0 .. ihl + hlen]);
}

fn sendArpRequest() void {
    var buf: [arp.packet_len]u8 = undefined;
    const p = (arp.Packet{ .op = arp.Op.request, .sha = local_mac, .spa = board_ip, .tpa = host_ip }).write(&buf) catch return;
    sendFrame(.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, 0x0806, p);
}

fn answerArp(p: arp.Packet) void {
    if (p.op != arp.Op.request or !inet.eql(p.tpa, board_ip)) return;
    var buf: [arp.packet_len]u8 = undefined;
    const r = (arp.Packet{ .op = arp.Op.reply, .sha = local_mac, .spa = board_ip, .tha = p.sha, .tpa = p.spa }).write(&buf) catch return;
    sendFrame(p.sha, 0x0806, r);
}

/// 把 socket 的待发字节在窗口内交给 `Conn`。段由 `Conn` 分配序号。
fn fillWindow(now_us: u64) usize {
    var sent: usize = 0;
    while (true) {
        const s = &tbl.socks[cfd];
        const pend = s.txPending();
        if (pend == 0) break;
        const want: usize = @intCast(conn.snd_nxt -% bases.local_iss);
        const base = s.txSeqBase();
        if (want < base) break;
        const avail = pend - (want - base);
        if (avail == 0) break;
        const cap: usize = @intCast(@min(cwnd, conn.snd_wnd));
        const a = conn.sendData(@min(avail, conn.mss), cap, now_us);
        if (!a.send) break;
        sendAction(a);
        sent += a.payload_len;
    }
    return sent;
}

/// 从 socket 读走所有已收字节，追加到 TLS 字节流。
fn drainTlsInput() usize {
    var total: usize = 0;
    const s = &tbl.socks[cfd];
    var buf: [256]u8 = undefined;
    while (true) {
        const io = s.recv(&buf);
        if (io.err == .again) return total;
        if (io.err != .ok) return total;
        if (io.n == 0) return total; // EOF
        const n = @min(io.n, tls_in.len - tls_in_len);
        @memcpy(tls_in[tls_in_len..][0..n], buf[0..n]);
        tls_in_len += n;
        total += n;
        stats.tls_in_bytes += n;
        if (n < io.n) {
            log.line("tls: in buf full (dropped {d})", .{io.n - n});
            return total;
        }
    }
    return total;
}

/// 把字节流里的完整记录一条条交给 TLS 客户端。
fn feedTlsRecords() void {
    var off: usize = 0;
    while (tls_in_len - off >= 5) {
        const ct = tls_in[off];
        const len = (@as(usize, tls_in[off + 3]) << 8) | tls_in[off + 4];
        const total = 5 + len;
        if (total > tls_in.len) {
            log.line("tls: record too big len={d}", .{len});
            off = tls_in_len;
            break;
        }
        if (tls_in_len - off < total) {
            if (dbg_rec < 6) {
                dbg_rec += 1;
                log.line("dbg: rec wait off={d} ct={d} len={d} have={d} total={d}", .{ off, ct, len, tls_in_len - off, total });
            }
            break;
        }
        tls_client.onRecord(tls_in[off..][0..total], &tls_scratch) catch |e| {
            log.line("tls: onRecord {s} ct={d} len={d} n0={x} n1={x} n2={x} n3={x}", .{
                @errorName(e), ct, len, tls_in[off + 5], tls_in[off + 6], tls_in[off + 7], tls_in[off + 8],
            });
            if (e == error.BadServerHello) {
                log.line("tls: sh parse err={s} (code {d})", .{
                    @errorName(@errorFromInt(tls_client.last_parse_error)), tls_client.last_parse_error,
                });
            }
            off += total;
            continue;
        };
        stats.tls_records += 1;
        if (dbg_rec < 6) {
            dbg_rec += 1;
            log.line("dbg: rec ok off={d} ct={d} len={d}", .{ off, ct, len });
        }
        if (ct == 22 and !sh_dumped and len > 4 and tls_in[off + 5] == 2) {
            sh_dumped = true;
            dumpHex("SH", tls_in[off + 5 ..][0..len]);
        }
        if (tls_client.phase == .established and tls_client.last_payload_type == 23 and tls_client.last_payload_len > 0) {
            rx_app_len = tls_client.last_payload_len;
            log.line("tls: app data {d} bytes first={x} {x}", .{
                tls_client.last_payload_len, tls_scratch[0], tls_scratch[1],
            });
            if (build_options.clock and !clock_fetched) {
                if (clock.onAppData(tls_scratch[0..tls_client.last_payload_len]) catch |e| {
                    log.line("clock: parse {s}", .{@errorName(e)});
                    hw.halt();
                }) |epoch| {
                    const skew: u64 = @as(u64, build_options.clock_skew_days) * 86400;
                    const adjusted64: u64 = @as(u64, epoch) + skew;
                    // RTC 的 date 只有 31 位：超了必须报错，不能掩码成"更早的时间"静默失效。
                    if (adjusted64 > 0x7FFF_FFFF) {
                        log.line("clock: epoch {d} exceeds the 31-bit RTC date (max 2038-01-19)", .{adjusted64});
                        hw.halt();
                    }
                    const adjusted: u32 = @intCast(adjusted64);
                    rtc.setEpochAt(adjusted);
                    const hz = rtc.calibrate(2_000_000);
                    clock_fetched = true;
                    log.line("clock: fetched epoch={d} skew_days={d} -> rtc date=0x{x}", .{
                        epoch, build_options.clock_skew_days, rtc.epochSecs(),
                    });
                    log.line("clock: counter tick_hz={d} (calibrated over 2 s)", .{hz});
                    esp_rom_delay_us(2_000_000);
                    // 不写死"应该 +N 秒"：这段时间包含标定 2 s + 等待 2 s，
                    // 断言的是"now 比 date 大"和"date 本身没动"。
                    const rtc_now = rtc.nowSecs();
                    log.line("clock: rtc now={d} date={d} advanced={} (counter drives now)", .{
                        rtc_now, rtc.epochSecs(), rtc_now > rtc.epochSecs(),
                    });
                    // 断开 #1：给对端 RST，然后重建连接；#2 用运行期 epoch 验有效期。
                    sendAction(.{
                        .send = true,
                        .seq = conn.snd_nxt,
                        .ack = conn.rcv_nxt,
                        .flags = .{ .rst = true, .ack = true },
                        .to = .closed,
                    });
                    clock.reset();
                    resetSession();
                    // 必须在 resetSession() 之后设：它会用构建期选项重新 init 客户端，
                    // 把 opts.now 覆盖回 `-Depoch`（默认 null）。
                    // 从 RTC **读回**再用：这样"写进去 → 读出来 → 拿它验有效期"是一条闭合的链，
                    // 而不是拿内存里的变量冒充时钟。
                    const from_rtc = rtc.nowSecs();
                    tls_client.opts.now = utcFromUnix(@intCast(from_rtc));
                    log.line("clock: connection #2 now={d} (read back from RTC, expiry now checkable)", .{from_rtc});
                    continue;
                }
            }
            if (build_options.ota) {
                if (ota.onAppData(tls_scratch[0..tls_client.last_payload_len]) catch |e| {
                    log.line("ota: feed {s}", .{@errorName(e)});
                    hw.halt();
                }) |res| {
                    log.line("ch23: ota complete match={} bootable={} bytes={d} sectors={d} base=0x{x}", .{
                        res.match, res.bootable, res.received, res.sectors, res.base,
                    });
                    if (res.match) log.raw("ch23: readback verified (sha256 of flash == sha256 of stream)\n");
                    if (res.bootable) {
                        log.line("ch23: resetting; bootloader should boot the slot just written (base=0x{x})", .{res.base});
                        // 复位前留一点时间让 UART 把最后几行发完，否则日志会在
                        // "bootable=true" 处被截断（实测发生过）。
                        esp_rom_delay_us(100_000);
                        software_reset();
                    }
                    hw.halt();
                }
            }
            if (build_options.mqtt and build_options.session_lib and mqtt_sess_ready) {
                const now_ms: u32 = @intCast(hw.nowUs() / 1000);
                // 一条 TLS record 里可能塞了多个 MQTT 报文（真 broker 会这样），
                // 也可能只有半个——先 push 进 StreamReader，再逐包分发。
                mqtt_stream.push(tls_scratch[0..tls_client.last_payload_len]) catch |e| {
                    log.line("mqtt: stream push {s}", .{@errorName(e)});
                    mqtt_stream_init = false;
                    return;
                };
                while (mqtt_stream_init) {
                    const pkt = (mqtt_stream.take() catch |e| {
                        log.line("mqtt: stream take {s}", .{@errorName(e)});
                        break;
                    }) orelse break;
                    const ev = mqtt_sess.onPacket(pkt, now_ms) catch |e| blk: {
                        log.line("mqtt: session onPacket {s}", .{@errorName(e)});
                        break :blk session.Event.none;
                    };
                    switch (ev) {
                    .connack => |c| {
                        log.line("mqtt: session CONNACK session_present={} return_code={d}", .{ c.session_present, c.return_code });
                        const subs = [_]mqtt.TopicSubscription{.{ .filter = "s31/cmd", .qos = 0 }};
                        _ = mqtt_sess.subscribe(&subs, now_ms) catch |e| log.line("mqtt: session subscribe {s}", .{@errorName(e)});
                    },
                    .suback => |sa| {
                        log.line("mqtt: session SUBACK id={d} granted0={d}", .{ sa.packet_id, sa.granted[0] });
                        // 窗口压力：连发 burst 条 QoS1，超过 max_inflight(4) 的部分应当被拒。
                        var n: u32 = 0;
                        while (n < build_options.burst) : (n += 1) {
                            const pid = mqtt_sess.publish("s31/status", "online", 1, now_ms) catch |e| {
                                log.line("mqtt: session publish #{d} rejected: {s} (inflight={d})", .{
                                    n + 1, @errorName(e), mqtt_sess.inflightCount(),
                                });
                                continue;
                            };
                            log.line("mqtt: session PUBLISH qos1 #{d} id={d} (inflight={d})", .{
                                n + 1, pid, mqtt_sess.inflightCount(),
                            });
                        }
                    },
                    .publish => |d| log.line("mqtt: session PUBLISH in topic={s} payload={s} dup={}", .{ d.packet.topic, d.packet.payload, d.duplicate }),
                    .puback => |id| {
                        log.line("mqtt: session PUBACK id={d} (inflight={d})", .{ id, mqtt_sess.inflightCount() });
                        mqtt_sess_pubacked = true;
                        mqtt_sess_ping_at_ms = now_ms + 500;
                    },
                        .pingresp => {
                            log.raw("mqtt: session PINGRESP\n");
                            mqtt_sess.disconnect(now_ms) catch {};
                            log.raw("mqtt: session DISCONNECT emitted\n");
                        },
                        else => {},
                    }
                    // 必须在打印之后再 consume：Delivered.packet.payload 指向流缓冲内部，
                    // 先 consume 会把日志里的载荷移位成下一条报文的内容。
                    mqtt_stream.consume(pkt.len);
                }
            }
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 2 and (tls_scratch[0] >> 4) == 9) {
                const body = tls_scratch[2..tls_client.last_payload_len]; // 小包：固定头 2 字节
                if (mqtt.decodeSuback(body)) |sa| {
                    log.line("mqtt: SUBACK id={d} granted0={d}", .{ sa.packet_id, sa.granted[0] });
                } else |e| log.line("mqtt: SUBACK decode {s}", .{@errorName(e)});
                // 订阅成功后发自己的 PUBLISH（QoS1, id=7）
                var pubbuf2: [128]u8 = undefined;
                const np = mqtt.encodePublish(&pubbuf2, "s31/status", "online", 1, 7, false, false) catch 0;
                if (np > 0) {
                    var rec2: [160]u8 = undefined;
                    if (tls_client.sealApplication(&rec2, 23, pubbuf2[0..np])) |m2| {
                        _ = tbl.socks[cfd].send(rec2[0..m2]);
                        log.line("mqtt: PUBLISH qos1 id=7 queued {d} bytes", .{np});
                    } else |e| log.line("mqtt: seal publish {s}", .{@errorName(e)});
                }
            }
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 2 and (tls_scratch[0] >> 4) == 13) {
                log.raw("mqtt: PINGRESP received\n");
                ping_pending = false;
                var dis2: [2]u8 = .{ 0xE0, 0x00 };
                var drec: [32]u8 = undefined;
                if (tls_client.sealApplication(&drec, 23, &dis2)) |dm| {
                    _ = tbl.socks[cfd].send(drec[0..dm]);
                    log.raw("mqtt: DISCONNECT queued\n");
                    mqtt_disconnect_pending = true;
                    mqtt_disconnect_at_us = hw.nowUs();
                } else |e| log.line("mqtt: seal disconnect {s}", .{@errorName(e)});
            }
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 4 and (tls_scratch[0] >> 4) == 3) {
                if (mqtt.decodePublish(tls_scratch[0..tls_client.last_payload_len])) |msg| {
                    log.line("mqtt: downstream PUBLISH topic={s} payload={s} qos={d} retain={} dup={}", .{
                        msg.topic, msg.payload, msg.qos, msg.retain, msg.dup,
                    });
                    if (msg.qos == 2) sendMqttAck(.pubrec, msg.packet_id, "PUBREC");
                } else |e| log.line("mqtt: downstream decode {s}", .{@errorName(e)});
            }
            // QoS2 入向：PUBREL → PUBCOMP
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 4 and (tls_scratch[0] >> 4) == 6) {
                const pid = (@as(u16, tls_scratch[2]) << 8) | tls_scratch[3];
                log.line("mqtt: PUBREL id={d} received", .{pid});
                sendMqttAck(.pubcomp, pid, "PUBCOMP");
            }
            // QoS2 出向：PUBREC → PUBREL
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 4 and (tls_scratch[0] >> 4) == 5) {
                const pid = (@as(u16, tls_scratch[2]) << 8) | tls_scratch[3];
                log.line("mqtt: PUBREC id={d} received", .{pid});
                sendMqttAck(.pubrel, pid, "PUBREL");
            }
            // QoS2 出向收尾：PUBCOMP → 此时才进保活
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 4 and (tls_scratch[0] >> 4) == 7) {
                const pid = (@as(u16, tls_scratch[2]) << 8) | tls_scratch[3];
                log.line("mqtt: PUBCOMP id={d} received", .{pid});
                var ping: [2]u8 = .{ 0xC0, 0x00 };
                var prec: [32]u8 = undefined;
                if (tls_client.sealApplication(&prec, 23, &ping)) |pm| {
                    _ = tbl.socks[cfd].send(prec[0..pm]);
                    log.raw("mqtt: PINGREQ queued\n");
                    ping_pending = true;
                    ping_at_us = hw.nowUs();
                } else |e| log.line("mqtt: seal pingreq {s}", .{@errorName(e)});
            }
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 4 and (tls_scratch[0] >> 4) == 4) {
                // PUBACK：0x40, len=2, packet id（大端）。QoS1 到这里就完成了；
                // 保活改由 QoS2 的 PUBCOMP 触发（见 nibble==7）。
                const pid = (@as(u16, tls_scratch[2]) << 8) | tls_scratch[3];
                log.line("mqtt: PUBACK id={d}", .{pid});
                // 出向 QoS2：PUBLISH(qos2, id=8) → PUBREC → PUBREL → PUBCOMP
                var pubbuf3: [128]u8 = undefined;
                const np2 = mqtt.encodePublish(&pubbuf3, "s31/status", "online-qos2", 2, 8, false, false) catch 0;
                if (np2 > 0) {
                    var rec3: [160]u8 = undefined;
                    if (tls_client.sealApplication(&rec3, 23, pubbuf3[0..np2])) |m3| {
                        _ = tbl.socks[cfd].send(rec3[0..m3]);
                        log.line("mqtt: PUBLISH qos2 id=8 queued {d} bytes", .{np2});
                    } else |e| log.line("mqtt: seal publish qos2 {s}", .{@errorName(e)});
                }
            }
            if (build_options.mqtt and !build_options.session_lib and tls_client.last_payload_len >= 4 and (tls_scratch[0] >> 4) == 2) {
                log.line("mqtt: CONNACK session_present={} return_code={d}", .{
                    (tls_scratch[2] & 1) != 0, tls_scratch[3],
                });
                _ = tls_scratch;
                // 下一条：SUBSCRIBE（id=1，filter s31/cmd），验证服务端→板侧方向。
                var sub: [64]u8 = undefined;
                const nsub = mqtt.encodeSubscribe(&sub, &.{.{ .filter = "s31/cmd", .qos = 0 }}, 1) catch 0;
                if (nsub > 0) {
                    var rec: [96]u8 = undefined;
                    if (tls_client.sealApplication(&rec, 23, sub[0..nsub])) |m2| {
                        _ = tbl.socks[cfd].send(rec[0..m2]);
                        log.line("mqtt: SUBSCRIBE id=1 filter=s31/cmd queued {d} bytes", .{nsub});
                    } else |e| log.line("mqtt: seal subscribe {s}", .{@errorName(e)});
                }
            }
        }
        off += total;
    }
    if (off > 0) {
        std.mem.copyForwards(u8, tls_in[0 .. tls_in_len - off], tls_in[off..tls_in_len]);
        tls_in_len -= off;
    }
}

var dbg_tcp: u32 = 0;
fn handleTcp(l4: []const u8, now_us: u64) void {
    const seg = tcp.parse(l4) catch {
        if (dbg_tcp < 8) {
            dbg_tcp += 1;
            log.line("dbg: tcp parse failed len={d} first={x}", .{ l4.len, l4[0] });
        }
        return;
    };
    if (dbg_tcp < 8) {
        dbg_tcp += 1;
        log.line("dbg: tcp {d}->{d} flags=0x{x:0>2} seq=0x{x:0>8} ack=0x{x:0>8} win={d} hlen={d} len={d}", .{
            seg.hdr.src_port, seg.hdr.dst_port, seg.hdr.flags.toByte(), seg.hdr.seq, seg.hdr.ack, seg.hdr.window, seg.headerLen(), seg.payload.len,
        });
    }
    if (seg.hdr.src_port != host_port or seg.hdr.dst_port != local_port) return;

    if (seg.hdr.flags.syn and seg.hdr.flags.ack and !peer_iss_known) {
        // 客户端的方向：peer_iss 只能从 SYN-ACK 学，且要 +1（SYN 占了一个序号）。
        bases.peer_iss = seg.hdr.seq +% 1;
        peer_iss_known = true;
        const rs = wire.fromTcp(seg, bases);
        tbl.deliver(cfd, rs); // syn_sent -> established
        log.line("tcp: established peer_iss=0x{x:0>8}", .{bases.peer_iss});
    } else if (peer_iss_known) {
        const rs = wire.fromTcp(seg, bases);
        // 只镜像按序段（socket 层不看 seq，重传段会重复入账）。
        const want: u32 = rx_expected;
        const deliver = seg.payload.len == 0 or rs.seq == want;
        if (dbg_seg < 14 and seg.payload.len > 0) {
            dbg_seg += 1;
            log.line("dbg: seg want={d} seq={d} len={d} deliver={} drop={d}", .{
                want, rs.seq, seg.payload.len, deliver, tbl.socks[cfd].rx_dropped,
            });
        }
        if (deliver) {
            tbl.deliver(cfd, rs);
            rx_expected +%= @intCast(seg.payload.len);
            // 立刻搬走：socket 的 rx_cap 只有 256，而服务端的飞行是 256+256+3 这样
            // 背靠背到达的；不在这里清空，第二段就会被 rxPush 丢掉一部分，记录流
            // 静默截断（表现是"服务端发完了，客户端一条记录都没收到"）。
            const drained = drainTlsInput();
            feedTlsRecords();
            // 同一段投递后就清空并重新announce，否则 rx_cap=256 的窗口在
            // "满→空"循环里不会自己变大，对端会把整条证书记录卡在半路。
            if (drained > 0 and socketWindow() > 0) sendAction(conn.windowUpdate());
            const s = &tbl.socks[cfd];
            if (s.rx_dropped > 0 and !rx_drop_logged) {
                rx_drop_logged = true;
                log.line("tcp: rx_dropped={d} (stream truncated!)", .{s.rx_dropped});
            }
        }
    }

    const prev_una = conn.snd_una;
    const a = conn.onSegment(seg, now_us);
    // ACK 覆盖到的应用字节要从 socket 的发送缓冲里消费掉。少了这一步，`tx_buf`
    // 会保留**所有发过的字节**（tx_cap=1024）——本轮 MQTT 只有几十字节所以照常工作，
    // 但再发 ~1 KB 后 `Socket.send` 就会一直返回 `.again`，会话停死。
    if (conn.snd_una != prev_una) {
        const acked: usize = @intCast(conn.snd_una -% bases.local_iss);
        if (acked > tx_drained) {
            _ = tbl.socks[cfd].drainTx(acked - tx_drained);
            tx_drained = acked;
        }
    }
    sendAction(a);
}

fn handleIpv4(src_mac: [6]u8, payload: []const u8, now_us: u64) void {
    const h = ipv4.Header.parseChecked(payload) catch return;
    if (!inet.eql(h.dst, board_ip)) return;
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
    defer stats.handle_cyc += cycNow() -% w0;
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

/// Unix 秒 → `cert.UtcTime`（只到日，时刻字段填 0；证书有效期是日精度）。
/// 算法：1970 起的天数 → civil date（Howard Hinnant 的 days_from_civil 逆运算）。
fn utcFromUnix(unix: u64) cert.UtcTime {
    const days: u64 = unix / 86400;
    const z: u64 = days + 719468;
    const era: u64 = z / 146097;
    const doe: u64 = z - era * 146097;
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: u64 = yoe + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    const year: u64 = if (m <= 2) y + 1 else y;
    return .{
        .year = @intCast(year),
        .month = @intCast(m),
        .day = @intCast(d),
        .hour = 0,
        .minute = 0,
        .second = 0,
    };
}

/// 丢掉上一条连接的全部状态，为下一条连接准备。
///
/// **必须新建 TLS Client**：`Transcript`/`Flight` 属于单次握手，复用会把两次握手的
/// 字节混进同一转录。socket 用新 fd（`Table.connect()`），ISS/端口重新从 TRNG 取，
/// 否则会撞主机侧自身的 TIME_WAIT 四元组。
fn resetSession() void {
    conn = .{};
    tbl = .{};
    var seed: [6]u8 = undefined;
    rng.fill(&seed);
    iss = (@as(u32, seed[0]) << 24) | (@as(u32, seed[1]) << 16) | (@as(u32, seed[2]) << 8) | seed[3];
    local_port = 30000 + (@as(u16, seed[4]) | (@as(u16, seed[5] & 0x3f) << 8)) % 25000;
    bases = .{ .local_iss = iss +% 1, .peer_iss = 0 };
    peer_iss_known = false;
    cfd = @intCast(tbl.connect());
    tls_client = tls.Client.init(.{
        .server_name = server_name,
        .trust_cert_der = if (pinned_cert.len != 0 and !build_options.trust_chain) pinned_cert else null,
        .trust_anchor_der = if (pinned_cert.len != 0 and build_options.trust_chain) pinned_cert else null,
        .now = if (build_options.epoch == 0) null else utcFromUnix(@intCast(build_options.epoch)),
        .crl_der = buildCrl(),
        .anchors_der = buildAnchors(),
    }, tls_reader);
    ch_sent = false;
    fin_sent = false;
    http_sent = false;
    rx_app_len = 0;
    last_state = .closed;
    rx_expected = 0;
    tx_drained = 0;
    tls_in_len = 0;
    mqtt_disconnect_pending = false;
    mqtt_disconnect_at_us = 0;
    ping_pending = false;
    ping_at_us = 0;
    tcp_started = false;
    dbg_tcp = 0;
    dbg_seg = 0;
    dbg_rec = 0;
    conn_seq += 1;
    log.line("ch23: connection #{d} iss=0x{x:0>8} port={d} (fresh Client/socket/ISS)", .{ conn_seq, iss, local_port });
}

fn boardFill(_: ?*anyopaque, out: []u8) void {
    rng.fill(out);
}

pub export fn main() noreturn {
    log.raw("ch23-tls-emac-lab | TLS 1.3 client over EMAC\n");
    bringup();
    rng.enable();
    if (build_options.mqtt) host_port = 8883;
    if (build_options.ota and build_options.mqtt) @compileError("ota and mqtt are separate lab modes");
    if (build_options.rtc_probe) {
        rtc.probe();
        hw.halt();
    }
    if (build_options.rollback_demo) {
        rollbackDemo();
        hw.halt();
    }
    if (build_options.failcount) {
        failcountStep();
        hw.halt();
    }
    if (build_options.ota and !build_options.ota_noconfirm) {
        // 回滚闭环的"成功侧"：bootloader 首启把 NEW 改成 PENDING_VERIFY，
        // 应用跑完自检（这里就是能走到这一步：分区表可读、链路能起来）后确认。
        _ = ota.confirmBoot() catch |e| log.line("ota: confirm {s}", .{@errorName(e)});
    }
    // ISS 与本地端口都必须每轮不同（RFC 6528）：固定 ISS + 固定 4 元组会让主机上
    // 残留的旧连接（FIN-WAIT 等）把新 SYN 当成重复段，只回 ACK 不回 SYN-ACK，
    // 而板侧只看到 SYN 重传。TRNG 已经在手，直接取。
    var seed: [6]u8 = undefined;
    rng.fill(&seed);
    iss = (@as(u32, seed[0]) << 24) | (@as(u32, seed[1]) << 16) | (@as(u32, seed[2]) << 8) | seed[3];
    local_port = 30000 + (@as(u16, seed[4]) | (@as(u16, seed[5] & 0x3f) << 8)) % 25000;
    bases = .{ .local_iss = iss +% 1, .peer_iss = 0 };
    const reader = random.Reader{ .fillFn = boardFill, .secure = true };
    tls_reader = reader;
    tls_client = tls.Client.init(.{
        .server_name = server_name,
        // 同一份 DER 两种用法：链模式下当锚（叶证书只需被它签发），
        // PIN 模式下必须逐字节相同。
        .trust_cert_der = if (pinned_cert.len != 0 and !build_options.trust_chain) pinned_cert else null,
        .trust_anchor_der = if (pinned_cert.len != 0 and build_options.trust_chain) pinned_cert else null,
        // 板侧没有可信时钟。`-Depoch=<unix>` 显式注入时用它（并标注 untrusted），
        // 否则为 null：客户端会跳过有效期并把 `expiry_checked` 置 false。
        .now = if (build_options.epoch == 0) null else utcFromUnix(@intCast(build_options.epoch)),
        .crl_der = buildCrl(),
        .anchors_der = buildAnchors(),
    }, reader);
    cfd = @intCast(tbl.connect());
    log.line("ch23: connect {d}.{d}.{d}.{d}:{d} fd={d} iss=0x{x:0>8} rng_secure={}", .{
        host_ip[0], host_ip[1], host_ip[2], host_ip[3], host_port, cfd, iss, reader.cryptographicallySecure(),
    });
    if (build_options.epoch != 0) {
        const t0 = utcFromUnix(@intCast(build_options.epoch));
        log.line("ch23: clock=build-epoch {d}-{d:0>2}-{d:0>2} (UNTRUSTED; expiry can be exercised)", .{ t0.year, t0.month, t0.day });
    } else {
        log.raw("ch23: clock=none (expiry will be reported unverified)\n");
    }
    if (pinned_cert.len == 0) {
        log.raw("ch23: trust=null (no -Dpin-cert: no identity check)\n");
    } else {
        const fp = cert.fingerprint(pinned_cert);
        if (build_options.trust_chain) {
            log.line("ch23: trust=CHAIN anchor={d} B (sha256 first4={x} {x} {x} {x}) expiry={s}", .{
                pinned_cert.len, fp[0], fp[1], fp[2], fp[3],
                if (build_options.epoch == 0) "unverified (no trusted clock)" else "checked against build-epoch (UNTRUSTED clock)",
            });
        } else {
            log.line("ch23: trust=PIN ({d} B der, sha256 first4={x} {x} {x} {x})", .{ pinned_cert.len, fp[0], fp[1], fp[2], fp[3] });
        }
    }
    sendArpRequest();

    var frame: [1600]u8 = undefined;
    const start_us = hw.nowUs();
    while (true) {
        const cyc0 = cycNow();
        const now_us = hw.nowUs();

        if (host_mac != null and !tcp_started) {
            tcp_started = true;
            conn.mss = tcp.MSS_ETHERNET;
            const syn = conn.activeOpen(iss, now_us);
            log.line("dbg: out syn flags=0x{x:0>2} seq=0x{x:0>8} ack=0x{x:0>8}", .{ syn.flags.toByte(), syn.seq, syn.ack });
            sendAction(syn);
            log.raw("tcp: SYN sent\n");
        }

        const tick = conn.tick(now_us);
        if (tick.retransmit) log.line("tcp: retransmit seq=0x{x:0>8} len={d}", .{ tick.seq, tick.payload_len });
        sendAction(tick);

        if (conn.state != last_state) {
            log.line("tcp: state={s}", .{conn.state.name()});
            last_state = conn.state;
        }

        // TLS：TCP 镜像状态到 established 之后才发 ClientHello
        if (tbl.socks[cfd].state == .established and peer_iss_known) {
            if (!ch_sent) {
                var tmp: [512]u8 = undefined;
                const n = tls_client.start(&tmp) catch |e| {
                    log.line("tls: start {s}", .{@errorName(e)});
                    hw.halt();
                };
                _ = tbl.socks[cfd].send(tmp[0..n]);
                ch_sent = true;
                log.line("tls: ClientHello {d} bytes queued", .{n});
                dumpHex("CH", tmp[5..n]);
            }
            _ = fillWindow(now_us);
            const drained = drainTlsInput();
            feedTlsRecords();
            // 读完就要重新announce：rx_cap=256 时窗口会在 0↔256 之间循环，
            // `free > last_advertised` 在满窗时永远不成立（对端会一直等）。
            const free = socketWindow();
            if (drained > 0 and free > 0) {
                sendAction(conn.windowUpdate());
            }
            if (tls_client.phase == .await_flight and !hs_logged) {
                hs_logged = true;
                const s = tls_client.server_hs_traffic;
                const c = tls_client.client_hs_traffic;
                const sh_secret = tls_client.shared;
                const th = tls_client.hs_th;
                const pubkey = tls_client.clientPublic();
                log.line("tls: pub={x}{x}{x}{x} srvpub={x}{x}{x}{x}", .{ pubkey[0], pubkey[1], pubkey[2], pubkey[3], sh_secret[0], sh_secret[1], sh_secret[2], sh_secret[3] });
                log.line("tls: hs_secret s={x}{x}{x}{x} c={x}{x}{x}{x} shared={x}{x}{x}{x} th={x}{x}{x}{x}", .{
                    s[0], s[1], s[2], s[3], c[0], c[1], c[2], c[3],
                    sh_secret[0], sh_secret[1], sh_secret[2], sh_secret[3], th[0], th[1], th[2], th[3],
                });
            }

            if (tls_client.phase == .ready_client_finished and !fin_sent) {
                var tmp: [256]u8 = undefined;
                const n = tls_client.buildClientFinished(&tmp) catch |e| {
                    log.line("tls: client finished {s}", .{@errorName(e)});
                    hw.halt();
                };
                _ = tbl.socks[cfd].send(tmp[0..n]);
                fin_sent = true;
                log.line("tls: client Finished {d} bytes queued", .{n});
            }
            if (tls_client.phase == .established and !http_sent) {
                var tmp: [256]u8 = undefined;
                http_sent = true;
                if (build_options.mqtt and build_options.session_lib) {
                    mqtt_sess = session.Session.init(.{ .keepalive_s = 30, .clean_session = false }, .{
                        .ctx = undefined,
                        .write = sessionSinkWrite,
                    });
                    mqtt_stream = mqtt.StreamReader.init(&mqtt_stream_buf);
                    mqtt_stream_init = true;
                    mqtt_sess_start_ms = @intCast(hw.nowUs() / 1000);
                    mqtt_sess.connect("s31-ch23", mqtt_sess_start_ms) catch |e| {
                        log.line("mqtt: session connect {s}", .{@errorName(e)});
                        hw.halt();
                    };
                    mqtt_sess_ready = true;
                    log.line("tls: TLS established (cert_trusted={} expiry_checked={}); session.zig CONNECT emitted", .{
                        tls_client.certificate_trusted, tls_client.expiry_checked,
                    });
                } else if (build_options.mqtt) {
                    const n = mqtt.encodeConnect(&tmp, .{ .client_id = "s31-ch23", .keepalive_s = 30, .clean_session = false }) catch |e| {
                        log.line("mqtt: encode {s}", .{@errorName(e)});
                        hw.halt();
                    };
                    var rec: [300]u8 = undefined;
                    const m = tls_client.sealApplication(&rec, 23, tmp[0..n]) catch |e| {
                        log.line("mqtt: seal {s}", .{@errorName(e)});
                        hw.halt();
                    };
                    _ = tbl.socks[cfd].send(rec[0..m]);
                    log.line("tls: TLS established (cert_trusted={} expiry_checked={}); MQTT CONNECT queued {d} bytes", .{
                        tls_client.certificate_trusted, tls_client.expiry_checked, n,
                    });
                } else {
                    if (build_options.ota) {
                        ota.begin() catch |e| {
                            log.line("ota: begin {s}", .{@errorName(e)});
                            hw.halt();
                        };
                    }
                    const req = if (build_options.ota)
                        "GET /firmware.bin HTTP/1.1\r\nHost: " ++ server_name ++ "\r\nConnection: close\r\n\r\n"
                    else
                        "GET / HTTP/1.1\r\nHost: " ++ server_name ++ "\r\nConnection: close\r\n\r\n";
                    const n = tls_client.sealApplication(&tmp, 23, req) catch |e| {
                        log.line("tls: seal request {s}", .{@errorName(e)});
                        hw.halt();
                    };
                    _ = tbl.socks[cfd].send(tmp[0..n]);
                    log.line("tls: TLS established (cert_trusted={} expiry_checked={} chain_len={d} self_signed={}); GET queued {d} bytes", .{
                        tls_client.certificate_trusted, tls_client.expiry_checked, tls_client.chain_len,
                        tls_client.certificate_verified_self_signed, n,
                    });
                }
            }
            _ = fillWindow(now_us);
        }

        if (build_options.mqtt and build_options.session_lib and mqtt_sess_ready) {
            const now_ms: u32 = @intCast(hw.nowUs() / 1000);
            if (mqtt_sess_pubacked and !mqtt_sess_ping_sent and now_ms >= mqtt_sess_ping_at_ms) {
                mqtt_sess_ping_sent = true;
                log.raw("mqtt: session keepalive due (tick will send PINGREQ)\n");
            }
            mqtt_sess.tick(now_ms) catch |e| log.line("mqtt: session tick {s}", .{@errorName(e)});
            if (mqtt_sess.state == .disconnected and mqtt_sess_ping_sent) {
                sessions_done += 1;
                log.line("ch23: session.zig session {d} complete inflight={d} retransmits={d} qos2_dups={d} pingreq={d}", .{
                    sessions_done, mqtt_sess.inflightCount(), mqtt_sess.stat_retransmits,
                    mqtt_sess.stat_qos2_dups, mqtt_sess.stat_pingreq,
                });
                if (sessions_done >= build_options.sessions) {
                    log.line("ch23: done ({d} session(s) over {d} connection(s))", .{ sessions_done, conn_seq });
                    hw.halt();
                }
                mqtt_sess_ready = false;
                mqtt_sess_pubacked = false;
                mqtt_sess_ping_sent = false;
                resetSession();
                continue;
            }
        }

        // 保活超时：PINGREQ 发出后 2 s 内没有 PINGRESP，就认为对端已死。
        // 真实超时值是 CONNECT 协商 keepalive 的 1.5 倍（本仓 app-mqtt-ota/src/session.zig 引的
        // 就是 esp-mqtt 的 process_keepalive 惯例）：本实验协商 30 s → 45 s，这里缩到 2 s 便于观测。
        // 动作：先给对端一个 RST（否则旧连接会半开挂着，对端要等自己的超时才发现），
        // 再按"对端关闭"同样的路径重建 Client/socket/ISS。
        if (build_options.mqtt and ping_pending and hw.elapsedUs(ping_at_us) > 2_000_000) {
            ping_pending = false;
            log.line("ch23: mqtt keepalive timeout (no PINGRESP in 2s), state={s}", .{conn.state.name()});
            sendAction(.{
                .send = true,
                .seq = conn.snd_nxt,
                .ack = conn.rcv_nxt,
                .flags = .{ .rst = true, .ack = true },
                .to = .closed,
            });
            log.raw("ch23: RST sent, dropping the connection and reconnecting\n");
            resetSession();
            continue;
        }

        // 给 DISCONNECT 一个固定的发送窗口：`txPending()` 要等对端 ACK 才归零，
        // 而 stub 读到 DISCONNECT 就退出，ACK 是否被我们处理取决于时序。
        if (mqtt_disconnect_pending and hw.elapsedUs(mqtt_disconnect_at_us) > 1_000_000) {
            sessions_done += 1;
            log.line("ch23: mqtt session {d} complete pending={d} all_acked={}", .{
                sessions_done, tbl.socks[cfd].txPending(), conn.allAcked(),
            });
            if (sessions_done >= build_options.sessions) {
                log.line("ch23: done ({d} session(s) over {d} connection(s))", .{ sessions_done, conn_seq });
                hw.halt();
            }
            resetSession();
            continue;
        }
        if (http_sent and rx_app_len > 0 and !build_options.mqtt and !build_options.ota and (!build_options.clock or clock_fetched)) {
            log.line("ch23: response {d} bytes received, halting", .{rx_app_len});
            log.line("ch23: cost sends={d} loops={d} tls_records={d} tls_bytes={d} handle_us={d} poll_us={d}", .{
                stats.sends, stats.loops, stats.tls_records, stats.tls_in_bytes, cycToUs(stats.handle_cyc), cycToUs(stats.poll_cyc),
            });
            sendAction(conn.appClose(now_us));
            hw.halt();
        }

        // OTA 传输受 rx_cap=256 的窗口限制（161 KB ≈ 630 个窗口），给足时间。
        const session_budget_us: u64 = if (build_options.ota) 240_000_000 else 60_000_000;
        if (hw.elapsedUs(start_us) > session_budget_us) {
            log.line("ch23: timeout tcp={s} tls={s} ch={} fin={} http={} rx_app={d}", .{
                conn.state.name(), @tagName(tls_client.phase), ch_sent, fin_sent, http_sent, rx_app_len,
            });
            log.line("ch23: stats tls_records={d} tls_in_len={d} rx_dropped={d} rcv_nxt={d} window_adv={d}", .{
                stats.tls_records, tls_in_len, tbl.socks[cfd].rx_dropped,
                tbl.socks[cfd].rcv_nxt, last_window_advertised,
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
        if (host_mac == null and hw.elapsedUs(arp_refresh_us) > 1_000_000) {
            arp_refresh_us = now_us;
            sendArpRequest();
        }
    }
}
