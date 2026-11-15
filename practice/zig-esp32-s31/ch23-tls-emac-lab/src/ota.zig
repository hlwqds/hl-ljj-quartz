//! OTA 落盘层：把 TLS 上收到的 HTTP 响应体写进 flash，边收边算 SHA-256，
//! 最后整段回读比对；目标分区表里有 `ota_0` 时再写 `otadata` 并复位，让
//! bootloader 从新槽启动。
//!
//! 两条路径：
//!   - **可启动**：`ota_0` + `otadata` 都在表里 → 写 `ota_0`（当前 0x190000/1.5 MiB），
//!     校验通过后写 otadata（seq=1 / VALID）并 `software_reset`；
//!   - **仅落盘**：没有 `ota_0`（旧 single-app-large 表）→ 写表外无主 flash
//!     （`align_up(max(offset+size), 4 KiB)`），不参与启动。
//!
//! 仍未做：回滚（PENDING_VERIFY → ABORTED 切回旧槽）、镜像签名、A/B 轮换、断电安全。
//!
//! 三个设计点：
//!   1. 只在扇区攒满（4 KiB）时擦+写一次，避免每来一个 TLS record 就擦一遍；
//!   2. SHA-256 只喂**响应体**（不喂 HTTP 头、不喂 0xFF 补齐），回读也按
//!      `content_length` 截断再算，两边才是同一个输入；
//!   3. 回读校验用哈希而不是逐字节留底——64 KiB 的原文不驻留内存。

const std = @import("std");
const flash = @import("flash.zig");
const partition = @import("partition.zig");
const log = @import("log.zig");

pub const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{
    NoStoragePartition,
    BadHeader,
    NoContentLength,
    TooLarge,
    ShortBody,
} || flash.Error;

pub const Result = struct {
    expected: usize,
    received: usize,
    sectors: u32,
    base: u32,
    /// 流式哈希与回读哈希是否一致（字节数也要一致）。
    match: bool,
    /// 写的是 ota_0 且 otadata 已写好：复位后 bootloader 会从 ota_0 启动。
    bootable: bool,
};

var base: u32 = 0;
var capacity: u32 = 0;
var active = false;

/// 目标是不是 `ota_0`（可启动槽）。是的话收工前还要写 otadata 再复位。
var bootable = false;
var otadata_off: u32 = 0;

extern fn esp_rom_crc32_le(crc: u32, buf: [*]const u8, len: u32) u32;
extern fn software_reset() void;

var hdr: [512]u8 = undefined;
var hdr_len: usize = 0;
var hdr_done = false;

var expected: usize = 0;
var received: usize = 0;

/// 4 KiB 的攒批缓冲；ROM 的 write 要求 4 字节对齐。
var sector: [flash.sector_size]u8 align(4) = undefined;
var sector_used: usize = 0;
var sectors: u32 = 0;

var hasher: Sha256 = undefined;

pub fn begin() Error!void {
    try partition.load();
    bootable = false;
    otadata_off = 0;

    // 有 ota_0 + otadata 就写**可启动槽**（本次升级）；否则退回表外 scratch
    // （只证明下载/落盘/回读，不参与启动）。
    if (partition.find("ota_0")) |slot| {
        if (partition.find("otadata")) |od| {
            base = slot.offset;
            capacity = slot.size;
            otadata_off = od.offset;
            bootable = true;
            active = true;
            resetBuffers();
            log.line("ota: target ota_0 base=0x{x} size={d}; otadata at 0x{x}", .{ base, capacity, otadata_off });
            return;
        }
    }

    // 板子的分区表（ch23 的 idf-bootstrap 烧的那份）只有 nvs / phy_init / factory，
    // **没有 storage**。所以不按标签找，而是从活表推一块"表外"区域：
    //   scratch = align_up(所有条目的最大结束地址, 4 KiB)
    // 并断言它不落在任何条目里、也不超出 flash。写的是无主 flash，不是第二个
    // app 分区——真 OTA 还差 ota 分区 + otadata + bootloader 选分区。
    var max_end: u32 = partition.table_offset + partition.table_size;
    var i: usize = 0;
    while (partition.at(i)) |e| : (i += 1) {
        const end = e.offset + e.size;
        if (end > max_end) max_end = end;
        var row = e;
        log.line("ota: table[{d}] {s} off=0x{x} size=0x{x}", .{ i, row.labelSlice(), e.offset, e.size });
    }
    base = std.mem.alignForward(u32, max_end, flash.sector_size);
    capacity = @min(flash.flash_size - base, 64 * 1024);
    if (capacity < flash.sector_size) return Error.NoStoragePartition;
    i = 0;
    while (partition.at(i)) |e| : (i += 1) {
        if (base < e.offset + e.size and e.offset < base + capacity) return Error.NoStoragePartition;
    }
    log.line("ota: scratch disjoint from all partitions: {} (base 0x{x} >= max_end 0x{x})", .{
        base >= max_end, base, max_end,
    });
    active = true;
    resetBuffers();
    log.line("ota: scratch base=0x{x} size={d} (past the last partition, {d} entries)", .{ base, capacity, partition.count });
}

fn hexInto(dst: *[64]u8, src: []const u8) void {
    const digits = "0123456789abcdef";
    for (src, 0..) |b, i| {
        dst[i * 2] = digits[b >> 4];
        dst[i * 2 + 1] = digits[b & 0x0f];
    }
}

fn resetBuffers() void {
    hdr_len = 0;
    hdr_done = false;
    expected = 0;
    received = 0;
    sector_used = 0;
    sectors = 0;
    hasher = Sha256.init(.{});
}

/// 喂一段 TLS 应用数据。返回 `null` 表示响应体还没收完。
pub fn onAppData(bytes: []const u8) Error!?Result {
    if (!active) return null;

    if (!hdr_done) {
        // 头部可能被拆进多条 record，攒到 `\r\n\r\n` 为止。
        const need = @min(bytes.len, hdr.len - hdr_len);
        @memcpy(hdr[hdr_len..][0..need], bytes[0..need]);
        hdr_len += need;
        const term = std.mem.indexOf(u8, hdr[0..hdr_len], "\r\n\r\n") orelse {
            if (hdr_len == hdr.len) return Error.BadHeader;
            return null;
        };
        // 头部与响应体常在同一条 record 里：`rest` 是本条 record 落在 hdr 缓冲里的
        // 那部分 body，必须先喂进去，否则 body 会少一截、`received` 永远到不了 expected。
        const rest = hdr[term + 4 .. hdr_len];
        try parseHeader(hdr[0..term]);
        hdr_done = true;
        log.line("ota: response header {d} bytes content_length={d}", .{ term, expected });
        if (rest.len > 0) try feedBody(rest);
        const tail = bytes[need..];
        if (tail.len > 0) try feedBody(tail);
    } else {
        try feedBody(bytes);
    }

    if (expected != 0 and received == expected) return try finish();
    return null;
}

fn parseHeader(head: []const u8) Error!void {
    const first_end = std.mem.indexOf(u8, head, "\r\n") orelse head.len;
    const status = head[0..first_end];
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 200")) return Error.BadHeader;

    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (line.len > 15 and std.ascii.eqlIgnoreCase(line[0..15], "content-length:")) {
            const v = std.mem.trim(u8, line[15..], " \t");
            expected = std.fmt.parseInt(usize, v, 10) catch return Error.NoContentLength;
        }
    }
    if (expected == 0) return Error.NoContentLength;
    if (expected > capacity) return Error.TooLarge;
}

fn feedBody(bytes: []const u8) Error!void {
    if (received + bytes.len > expected) return Error.TooLarge;
    hasher.update(bytes);
    received += bytes.len;

    var i: usize = 0;
    while (i < bytes.len) {
        const room = sector.len - sector_used;
        const n = @min(room, bytes.len - i);
        @memcpy(sector[sector_used..][0..n], bytes[i..][0..n]);
        sector_used += n;
        i += n;
        if (sector_used == sector.len) try flushSector(false);
    }
}

fn flushSector(pad: bool) Error!void {
    if (sector_used == 0) return;
    if (pad) @memset(sector[sector_used..], 0xFF);
    const off = base + sectors * flash.sector_size;
    try flash.eraseSector(off);
    const words = std.mem.bytesAsSlice(u32, sector[0..]);
    try flash.write(off, words);
    sectors += 1;
    sector_used = 0;
}

/// 写 otadata 的一条记录，把启动槽指向 ota_0。
///
/// 布局（IDF `esp_ota_select_entry_t`，32 B）：ota_seq(0..4) · seq_label(4..24) ·
/// ota_state(24..28) · crc(28..32)。三个容易静默失败的细节：
///   1. CRC 只覆盖 `ota_seq` 这 4 字节，初值 0xFFFFFFFF（`bootloader_common_ota_select_crc`）；
///   2. `ota_state` 必须是 `ESP_OTA_IMG_VALID`(1)——PENDING_VERIFY(0) 在开启回滚时会被
///      启动前改成 ABORTED，条目作废，bootloader 退回 factory；
///   3. 槽位 = `(ota_seq - 1) % ota_app_count`，所以 seq=1 → ota_0。
fn writeOtaData(seq: u32) Error!void {
    var entry: [32]u8 align(4) = @splat(0);
    std.mem.writeInt(u32, entry[0..4], seq, .little);
    std.mem.writeInt(u32, entry[24..28], 1, .little); // ESP_OTA_IMG_VALID
    const crc = esp_rom_crc32_le(0xFFFFFFFF, entry[0..4].ptr, 4);
    std.mem.writeInt(u32, entry[28..32], crc, .little);

    try flash.eraseSector(otadata_off);
    try flash.write(otadata_off, std.mem.bytesAsSlice(u32, entry[0..]));

    var back: [8]u32 align(4) = undefined;
    try flash.read(otadata_off, &back);
    const same = std.mem.eql(u8, std.mem.asBytes(&back), entry[0..]);
    log.line("ota: otadata seq={d} state=VALID(1) crc=0x{x:0>8} readback={}", .{ seq, crc, same });
    if (!same) return Error.VerifyFailed;
}

fn finish() Error!Result {
    try flushSector(true);

    // 回读：按 content_length 截断，逐扇区喂给独立的哈希器。
    var verify = Sha256.init(.{});
    var back: [1024]u32 align(4) = undefined;
    var left = expected;
    var off = base;
    while (left > 0) {
        const n = @min(left, back.len * 4);
        // ROM 读的长度必须是 4 的倍数：末尾不足一个字时多读一个字，但只哈希 n 字节。
        // `n / 4` 会把最后 1–3 字节留成缓冲里的陈旧内容，长尾会误报 mismatch。
        const words = (n + 3) / 4;
        try flash.read(off, back[0..words]);
        const got = std.mem.asBytes(&back)[0..n];
        verify.update(got);
        left -= n;
        off += @intCast(n);
    }

    var stream_digest: [32]u8 = undefined;
    hasher.final(&stream_digest);
    var read_digest: [32]u8 = undefined;
    verify.final(&read_digest);

    const match = std.mem.eql(u8, &stream_digest, &read_digest) and received == expected;
    // 手写十六进制：`std.fmt.bytesToHex` 会把格式化机器拖进 IROM。
    // 本章的 `.flash.text` 窗口在 DROM 后移到 0x40030020 后是 192 KiB，
    // 加 OTA 代码时曾因 128 KiB 窗口溢出而链接失败。
    var stream_hex: [64]u8 = undefined;
    var read_hex: [64]u8 = undefined;
    hexInto(&stream_hex, &stream_digest);
    hexInto(&read_hex, &read_digest);
    log.line("ota: wrote {d} bytes in {d} sector(s) at 0x{x}", .{ received, sectors, base });
    log.line("ota: sha256 stream={s}", .{stream_hex});
    log.line("ota: sha256 readback={s} match={}", .{ read_hex, match });
    active = false;
    if (match and bootable) try writeOtaData(1);
    return .{
        .expected = expected,
        .received = received,
        .sectors = sectors,
        .base = base,
        .match = match,
        .bootable = match and bootable,
    };
}
