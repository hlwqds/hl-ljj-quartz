//! OTA 落盘层：把 TLS 上收到的 HTTP 响应体写进 `storage` 分区，边收边算
//! SHA-256，最后整段回读比对。
//!
//! 这不是"真 OTA 启动切换"：板子的分区表里没有第二个 app 分区，也没有
//! otadata。本模块证明的是**下载 → 落盘 → 回读校验**这条链，写的是数据
//! 分区（`storage`，0x300000/64 KiB）。要做可启动的 OTA，还差：第二个 app
//! 分区 + `otadata` + bootloader 选分区 + 镜像头/校验。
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
};

var base: u32 = 0;
var capacity: u32 = 0;
var active = false;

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
        log.line("ota: table[{d}] {s} off=0x{x} size=0x{x}", .{ i, e.labelSlice(), e.offset, e.size });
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
    hdr_len = 0;
    hdr_done = false;
    expected = 0;
    received = 0;
    sector_used = 0;
    sectors = 0;
    hasher = Sha256.init(.{});
    log.line("ota: scratch base=0x{x} size={d} (past the last partition, {d} entries)", .{ base, capacity, partition.count });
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
    const stream_hex = std.fmt.bytesToHex(stream_digest, .lower);
    const read_hex = std.fmt.bytesToHex(read_digest, .lower);
    log.line("ota: wrote {d} bytes in {d} sector(s) at 0x{x}", .{ received, sectors, base });
    log.line("ota: sha256 stream={s}", .{stream_hex});
    log.line("ota: sha256 readback={s} match={}", .{ read_hex, match });
    active = false;
    return .{
        .expected = expected,
        .received = received,
        .sectors = sectors,
        .base = base,
        .match = match,
    };
}
