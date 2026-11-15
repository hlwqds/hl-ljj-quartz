//! OTA 落盘层：把 TLS 上收到的 HTTP 响应体写进 flash，边收边算 SHA-256，
//! 最后整段回读比对；表里有 OTA 槽时再写 `otadata` 并复位，让 bootloader 从新槽启动。
//!
//! 两条路径：
//!   - **可启动（A/B）**：`ota_0`/`ota_1` + `otadata` 都在表里 → 读 otadata 选出当前
//!     活动槽，写**另一个**槽；`seq+1` 写进**另一个** otadata 扇区，上一条好记录保留
//!     作回滚目标；校验通过后 `software_reset`。槽位 = `(seq-1) % 2`。
//!   - **仅落盘**：表里没有 OTA 槽（旧 single-app-large 表）→ 写表外无主 flash
//!     （`align_up(max(offset+size), 4 KiB)`），不参与启动。
//!
//! 回滚闭环已上板：写入方写 `NEW`，bootloader 首启改 `PENDING_VERIFY`，应用确认成
//! `VALID`，不确认则 `ABORTED` 并回退到**另一个槽**；扇区边界掉电不改变启动槽。
//! 仍未做：镜像签名与 secure boot、防降级（anti-rollback）。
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
const build_options = @import("build_options");
const prod_ota = @import("prod_ota.zig");
const kv = @import("kv.zig");
const http = @import("http.zig");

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

/// otadata 的 ota_state 取值（`esp_flash_partitions.h:69-72`，不是猜的）：
/// NEW=0 / PENDING_VERIFY=1 / VALID=2 / INVALID=3 / ABORTED=4。
/// 写入方只写 NEW；bootloader 首启把 NEW 改成 PENDING_VERIFY 并给应用一次
/// 确认机会；应用确认后写 VALID；若应用没确认就重启，bootloader 把
/// PENDING_VERIFY 改成 ABORTED 并退回上一个槽。
const img_new: u32 = 0;
const img_pending: u32 = 1;
const img_valid: u32 = 2;

/// 目标是不是 OTA 槽。是的话收工前还要写 otadata 再复位。
var bootable = false;
var otadata_off: u32 = 0;
/// A/B：当前活动槽（0/1，未选过时为 0）与下一条 otadata 的 seq。
var active_seq: u32 = 0;
var active_sector: u32 = 0;
var next_seq: u32 = 1;
/// 最近一次验签通过的清单版本（成功提交时写进 nvs）。
var verified_version: u32 = 0;
/// 响应是 `Transfer-Encoding: chunked`：没有 Content-Length，按终止块判结束。
var chunked = false;
/// chunked 的原始缓冲与解码结果（本 lab 的 fixture 很小）。
const chunked_cap: usize = 8192;
var chunked_raw: [chunked_cap]u8 = undefined;
var chunked_raw_len: usize = 0;
var chunked_done = false;

extern fn esp_rom_crc32_le(crc: u32, buf: [*]const u8, len: u32) u32;
extern fn software_reset() void;
extern fn esp_rom_delay_us(us: u32) void;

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
/// 只覆盖载荷（不含 80 B 签名块），用于 ECDSA 验签。
var sig_hasher: Sha256 = undefined;
/// 签名块（镜像最后 80 字节）：magic[8] + pad[8] + r[32] + s[32]。
const sig_magic = "S31SIGN1";
const sig_trailer_len: usize = 80;
var trailer: [sig_trailer_len]u8 = undefined;
var trailer_len: usize = 0;

pub fn begin() Error!void {
    try partition.load();
    bootable = false;
    otadata_off = 0;

    // A/B：写**当前没在用的那个槽**，校验通过后再把 otadata 指过去。
    // 槽位 = (ota_seq - 1) % ota_app_count；这里只有 ota_0/ota_1 两个 OTA 槽。
    if (partition.find("otadata")) |od| {
        const a = partition.find("ota_0");
        const b = partition.find("ota_1");
        if (a != null and b != null) {
            otadata_off = od.offset;
            const active_slot = readActiveSlot();
            const target = if (active_slot == 0) b.? else a.?;
            const target_index: u32 = if (active_slot == 0) 1 else 0;
            base = target.offset;
            capacity = target.size;
            next_seq = if (active_seq == 0) 1 else active_seq + 1;
            // 新 seq 必须映射到目标槽：(seq-1) % 2 == target_index
            while ((next_seq - 1) % 2 != target_index) next_seq += 1;
            bootable = true;
            active = true;
            resetBuffers();
            log.line("ota: A/B active=ota_{d} -> target=ota_{d} base=0x{x} size={d} next_seq={d}", .{
                active_slot, target_index, base, capacity, next_seq,
            });
            return;
        }
        if (a) |slot| {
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

    // **回退路径**：表里没有 ota_0 + otadata（例如旧的 single-app-large 表）时，
    // 不按标签找，而是从活表推一块"表外"区域：
    //   scratch = align_up(所有条目的最大结束地址, 4 KiB)
    // 并断言它不落在任何条目里、也不超出 flash。写的是无主 flash，不参与启动；
    // 现在的主路径是上面的 ota_0 + otadata（可启动）。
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

fn hexTo64(hex: []const u8, out: *[64]u8) bool {
    if (hex.len != 128) return false;
    for (0..64) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return false;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return false;
        out[i] = (hi << 4) | lo;
    }
    return true;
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
    sig_hasher = Sha256.init(.{});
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

    if (chunked) {
        if (chunked_done) return try finish();
        return null;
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
        if (line.len > 18 and std.ascii.eqlIgnoreCase(line[0..18], "transfer-encoding:")) {
            const v = std.mem.trim(u8, line[18..], " \t");
            if (std.ascii.eqlIgnoreCase(v, "chunked")) chunked = true;
        }
    }
    if (chunked) {
        // chunked 没有 Content-Length：先按缓冲上限收，遇到终止块再解码。
        expected = chunked_cap;
        return;
    }
    if (expected == 0) return Error.NoContentLength;
    if (expected > capacity) return Error.TooLarge;
}

fn feedBody(bytes: []const u8) Error!void {
    if (chunked) {
        if (chunked_raw_len + bytes.len > chunked_raw.len) return Error.TooLarge;
        @memcpy(chunked_raw[chunked_raw_len..][0..bytes.len], bytes);
        chunked_raw_len += bytes.len;
        received = chunked_raw_len;
        // 终止块 `0\r\n\r\n` 出现即收完。
        if (std.mem.indexOf(u8, chunked_raw[0..chunked_raw_len], "0\r\n\r\n")) |_| chunked_done = true;
        return;
    }
    if (received + bytes.len > expected) return Error.TooLarge;
    if (expected < sig_trailer_len) return Error.BadHeader;

    // 两个哈希：`hasher` 覆盖**整个响应体**（与回读摘要、服务端整份 sha256 对齐），
    // `sig_hasher` 只覆盖载荷（前 expected-80 字节，供 ECDSA 验签）。
    hasher.update(bytes);
    const payload_end = expected - sig_trailer_len;
    const from = received;
    const to = received + bytes.len;
    const h0 = @min(from, payload_end);
    const h1 = @min(to, payload_end);
    if (h1 > h0) sig_hasher.update(bytes[h0 - from .. h1 - from]);
    if (to > payload_end) {
        const t0 = if (from > payload_end) from else payload_end;
        const n = to - t0;
        @memcpy(trailer[trailer_len..][0..n], bytes[t0 - from ..][0..n]);
        trailer_len += n;
    }
    received = to;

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

    // 断电安全的确定性注入：擦写完成、**otadata 还没写**的时候复位。
    // 期望：bootloader 仍选旧槽（factory），ota_0 里的半截镜像永远不被选中。
    if (build_options.ota_fail_after_sectors != 0 and sectors == build_options.ota_fail_after_sectors) {
        log.line("ota: power-loss injection after {d} sector(s) at 0x{x}; otadata NOT written", .{ sectors, off });
        esp_rom_delay_us(100_000);
        software_reset();
    }
}

/// 写 otadata 的一条记录，把启动槽指向 ota_0。
///
/// 布局（IDF `esp_ota_select_entry_t`，32 B）：ota_seq(0..4) · seq_label(4..24) ·
/// ota_state(24..28) · crc(28..32)。三个容易静默失败的细节：
///   1. CRC 只覆盖 `ota_seq` 这 4 字节，初值 0xFFFFFFFF（`bootloader_common_ota_select_crc`）；
///   2. `ota_state` 由写入方写 `NEW`(0)：bootloader 首启改成 `PENDING_VERIFY`(1)，
///      应用确认后写 `VALID`(2)；没确认就复位则被判 `ABORTED`(4) 并退回 factory；
///   3. 槽位 = `(ota_seq - 1) % ota_app_count`，所以 seq=1 → ota_0。
/// 读 otadata，返回当前活动槽（0 或 1）以及它的 seq。两个条目都无效时视为 0/0。
fn readActiveSlot() u32 {
    var best_seq: u32 = 0;
    var best_slot: u32 = 0;
    var best_sector: u32 = 0;
    var slot: u32 = 0;
    while (slot < 2) : (slot += 1) {
        var back: [8]u32 align(4) = undefined;
        flash.read(otadata_off + slot * flash.sector_size, &back) catch continue;
        const raw = std.mem.asBytes(&back);
        const seq = std.mem.readInt(u32, raw[0..4], .little);
        const state = std.mem.readInt(u32, raw[24..28], .little);
        const crc = std.mem.readInt(u32, raw[28..32], .little);
        if (seq == 0xFFFFFFFF) continue;
        if (state == 3 or state == 4) continue; // INVALID / ABORTED
        if (esp_rom_crc32_le(0xFFFFFFFF, raw[0..4].ptr, 4) != crc) continue;
        if (seq > best_seq) {
            best_seq = seq;
            best_slot = (seq - 1) % 2;
            best_sector = slot;
        }
    }
    active_seq = best_seq;
    active_sector = best_sector;
    return best_slot;
}

fn stateName(state: u32) []const u8 {
    return switch (state) {
        img_new => "NEW",
        img_pending => "PENDING_VERIFY",
        img_valid => "VALID",
        3 => "INVALID",
        4 => "ABORTED",
        else => "OTHER",
    };
}

fn writeOtaData(seq: u32, state: u32) Error!void {
    var entry: [32]u8 align(4) = @splat(0);
    std.mem.writeInt(u32, entry[0..4], seq, .little);
    std.mem.writeInt(u32, entry[24..28], state, .little);
    const crc = esp_rom_crc32_le(0xFFFFFFFF, entry[0..4].ptr, 4);
    std.mem.writeInt(u32, entry[28..32], crc, .little);

    // 写**另一个**扇区：当前活动条目必须保留，否则 A/B 的意义（回滚目标、断电窗口）
    // 就没了。第一次升级时 active_sector 为 0，于是写 sector 1。
    const target_sector = if (active_seq == 0) 0 else active_sector ^ 1;
    const target_off = otadata_off + target_sector * flash.sector_size;
    try flash.eraseSector(target_off);
    try flash.write(target_off, std.mem.bytesAsSlice(u32, entry[0..]));

    var back: [8]u32 align(4) = undefined;
    try flash.read(target_off, &back);
    const same = std.mem.eql(u8, std.mem.asBytes(&back), entry[0..]);
    log.line("ota: otadata seq={d} -> ota_{d} sector={d} state={s}({d}) crc=0x{x:0>8} readback={}", .{
        seq, (seq - 1) % 2, target_sector, stateName(state), state, crc, same,
    });
    if (!same) return Error.VerifyFailed;
}

/// 启动自检后的"确认"：bootloader 在首启把 NEW 改成 PENDING_VERIFY 并把控制权
/// 交给应用；应用在这里把同一条目改回 VALID，否则下一次复位会被判 ABORTED 并
/// 回滚到上一个槽。CRC 只覆盖 `ota_seq`，所以只改 state 不影响 CRC。
pub fn confirmBoot() Error!bool {
    // 启动时 `ota.begin()` 还没跑，分区表还没读；这里必须先自己 load 一次。
    try partition.load();
    var od: u32 = 0;
    if (partition.find("otadata")) |e| od = e.offset else return false;

    var confirmed = false;
    var slot: u32 = 0;
    while (slot < 2) : (slot += 1) {
        // 两个条目在**两个相邻扇区**里，不是一条 64 字节记录：分别读。
        var back: [8]u32 align(4) = undefined;
        try flash.read(od + slot * flash.sector_size, &back);
        const raw = std.mem.asBytes(&back);
        const rec = raw[0..32];
        const seq = std.mem.readInt(u32, rec[0..4], .little);
        const state = std.mem.readInt(u32, rec[24..28], .little);
        const crc = std.mem.readInt(u32, rec[28..32], .little);
        if (seq == 0xFFFFFFFF) continue;
        if (esp_rom_crc32_le(0xFFFFFFFF, rec[0..4].ptr, 4) != crc) continue;
        if (state != img_pending) continue;

        var entry: [32]u8 align(4) = @splat(0);
        @memcpy(entry[0..32], rec);
        std.mem.writeInt(u32, entry[24..28], img_valid, .little);
        try flash.eraseSector(od + slot * flash.sector_size);
        try flash.write(od + slot * flash.sector_size, std.mem.bytesAsSlice(u32, entry[0..]));
        log.line("ota: boot confirmed seq={d} state={s}({d}) -> {s}({d})", .{
            seq, stateName(state), state, stateName(img_valid), img_valid,
        });
        confirmed = true;
    }
    if (!confirmed) {
        // 打印 sector 0 的状态，便于判断"这是 factory 首启"还是"确认丢了"。
        var s0: [8]u32 align(4) = undefined;
        try flash.read(od, &s0);
        const r0 = std.mem.asBytes(&s0);
        const sq = std.mem.readInt(u32, r0[0..4], .little);
        const st = std.mem.readInt(u32, r0[24..28], .little);
        log.line("ota: no pending entry to confirm (sector0 seq={d} state={s}({d}))", .{
            sq, stateName(st), st,
        });
    }
    return confirmed;
}

/// 用生产 ota.zig 校验下载体（前 108 B 是 manifest，其后是镜像）。
/// 镜像摘要**分块回读**计算，不把整镜像塞进 SRAM；返回是否允许提交。
/// 真实"当前版本"：nvs 里的持久记录（首次无记录按 0）。
fn persistedVersion() u32 {
    partition.load() catch return 0;
    const nvs = partition.find("nvs") orelse return 0;
    const st = kv.scan(nvs.offset) catch return 0;
    if (st.records == 0) return 0;
    return st.last_value;
}

fn recordVersion(v: u32) void {
    partition.load() catch return;
    const nvs = partition.find("nvs") orelse return;
    const st = kv.scan(nvs.offset) catch return;
    _ = kv.append(nvs.offset, st, v) catch |e| log.line("prod_ota: record version {s}", .{@errorName(e)});
}

fn verifyManifestFromFlash(base_off: u32, total: usize) bool {
    if (total <= prod_ota.manifest_len) {
        log.raw("prod_ota: blob shorter than the manifest\n");
        return false;
    }
    var man: [prod_ota.manifest_len]u8 align(4) = undefined;
    const man_words: usize = prod_ota.manifest_len / 4;
    flash.read(base_off, @as([*]u32, @ptrCast(&man))[0..man_words]) catch |e| {
        log.line("prod_ota: read manifest {s}", .{@errorName(e)});
        return false;
    };

    // 长度这一关由调用方负责（verifyDigest 的文档就是这么划的）：先比对清单声明的
    // image_len 与实际收到的镜像字节数，否则截断/半包会在摘要那关报成 Sha256Mismatch。
    const declared = prod_ota.decodeManifest(&man) catch |e| {
        log.line("prod_ota: manifest rejected: {s}", .{@errorName(e)});
        return false;
    };
    const got = total - prod_ota.manifest_len;
    if (declared.image_len != got) {
        log.line("prod_ota: manifest rejected: LengthMismatch (declared={d} got={d})", .{ declared.image_len, got });
        return false;
    }

    var img_hasher = Sha256.init(.{});
    var chunk: [1024]u32 align(4) = undefined;
    var off: u32 = base_off + prod_ota.manifest_len;
    var left: usize = total - prod_ota.manifest_len;
    while (left > 0) {
        const n = @min(left, chunk.len * 4);
        const words = (n + 3) / 4;
        flash.read(off, chunk[0..words]) catch |e| {
            log.line("prod_ota: read image {s}", .{@errorName(e)});
            return false;
        };
        img_hasher.update(std.mem.asBytes(&chunk)[0..n]);
        left -= n;
        off += @intCast(n);
    }
    var digest: [32]u8 = undefined;
    img_hasher.final(&digest);

    const m = prod_ota.verifyDigest(&man, digest) catch |e| {
        log.line("prod_ota: manifest rejected: {s}", .{@errorName(e)});
        return false;
    };
    verified_version = m.version;
    log.line("prod_ota: manifest verified version={d} image_len={d}", .{ m.version, m.image_len });
    const current = if (build_options.real_version) persistedVersion() else build_options.current_version;
    if (current != 0 or build_options.real_version) {
        log.line("prod_ota: current version={d} (source={s})", .{ current, if (build_options.real_version) "nvs" else "build" });
        prod_ota.checkVersion(current, m.version) catch |e| {
            log.line("prod_ota: version check {s} (current={d} candidate={d})", .{
                @errorName(e), current, m.version,
            });
            return false;
        };
        log.line("prod_ota: version ok (current={d} -> candidate={d})", .{ current, m.version });
    }
    return true;
}

fn finish() Error!Result {
    if (chunked) {
        // 先用生产 http.zig 的 decodeChunked 还原，再把它当成普通 body 走后续校验。
        var decoded: [chunked_cap]u8 = undefined;
        const n = http.decodeChunked(chunked_raw[0..chunked_raw_len], &decoded) catch |e| {
            log.line("http: chunked decode {s}", .{@errorName(e)});
            return Error.BadHeader;
        };
        log.line("http: chunked body decoded {d} bytes (raw={d})", .{ n, chunked_raw_len });
        chunked = false;
        expected = n;
        received = 0;
        // 重新喂：解码后的字节既进哈希也进扇区缓冲。
        try feedBody(decoded[0..n]);
    }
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
    var sig_digest: [32]u8 = undefined;
    sig_hasher.final(&sig_digest);
    var read_digest: [32]u8 = undefined;
    verify.final(&read_digest);

    const match = std.mem.eql(u8, &stream_digest, &read_digest) and received == expected;
    // 手写十六进制：`std.fmt.bytesToHex` 会把格式化机器拖进 IROM（text 窗口只有 192 KiB）。
    var stream_hex: [64]u8 = undefined;
    var read_hex: [64]u8 = undefined;
    hexInto(&stream_hex, &stream_digest);
    hexInto(&read_hex, &read_digest);
    log.line("ota: wrote {d} bytes in {d} sector(s) at 0x{x}", .{ received, sectors, base });
    log.line("ota: sha256 stream={s}", .{stream_hex});
    log.line("ota: sha256 readback={s} match={}", .{ read_hex, match });

    // 签名校验（步骤 1–3，不烧 efuse）：只认带 S31SIGN1 尾块且 ECDSA 验过的镜像。
    // 放在哈希之后：被拒的镜像也要留下"字节一致但签名不对"的证据。
    var sig_ok = true;
    var sig_state: []const u8 = "not-required";
    if (build_options.require_signature) {
        sig_ok = false;
        sig_state = "invalid";
        if (trailer_len == sig_trailer_len and std.mem.eql(u8, trailer[0..8], sig_magic)) {
            const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
            var pk_bytes: [64]u8 = undefined;
            if (hexTo64(build_options.pubkey_hex, &pk_bytes)) {
                const pk = Ecdsa.PublicKey.fromSec1(&([_]u8{0x04} ++ pk_bytes)) catch null;
                if (pk) |key| {
                    var rs: [64]u8 = undefined;
                    @memcpy(&rs, trailer[16..80]);
                    const sig = Ecdsa.Signature.fromBytes(rs);
                    if (sig.verifyPrehashed(sig_digest, key)) |_| {
                        sig_ok = true;
                        sig_state = "verified";
                    } else |_| {}
                }
            }
        }
        log.line("ota: signature {s} (trailer_len={d} magic={s})", .{
            sig_state, trailer_len, if (trailer_len == sig_trailer_len) "ok" else "short",
        });
    }
    if (build_options.require_signature and !sig_ok) {
        log.raw("ota: refusing to commit an unsigned/invalid image (otadata NOT written)\n");
        active = false;
        return .{ .expected = expected, .received = received, .sectors = sectors, .base = base, .match = match, .bootable = false };
    }
    // 生产清单校验放在**写 otadata 之前**：验不过就不提交，启动槽不变。
    if (build_options.prod_ota and !verifyManifestFromFlash(base, received)) {
        log.raw("prod_ota: refusing to commit (otadata NOT written)\n");
        active = false;
        return .{ .expected = expected, .received = received, .sectors = sectors, .base = base, .match = match, .bootable = false };
    }

    active = false;
    if (match and bootable) try writeOtaData(next_seq, img_new);
    if (match and build_options.real_version and build_options.prod_ota) {
        // 清单版本落进 nvs：下一次升级以它为"当前版本"做降级判定。
        recordVersion(verified_version);
    }
    return .{
        .expected = expected,
        .received = received,
        .sectors = sectors,
        .base = base,
        .match = match,
        .bootable = match and bootable,
    };
}
