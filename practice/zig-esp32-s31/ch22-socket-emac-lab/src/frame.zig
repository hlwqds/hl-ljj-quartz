//! ch21-cwnd-emac-lab：数据段的“就地组帧”——把 ETH + IPv4 + TCP + 载荷直接写进 TX 缓冲。
//!
//! 抽成纯函数的原因：零拷贝路径原来只活在 `main.zig` 里，`frame` 的几个不变量
//! （TCP 校验和、`ipv4.total_len`、以太网最小帧 60 字节、载荷按 offset 现算）
//! 全靠板上跑一轮来兜底。`buildTestFrame` 那条路径有“补齐到 60 字节”的用例，
//! 而新的就地路径一开始**没有**——短载荷（窗口只剩几字节）时会组出 <60 字节的帧，
//! MAC 不保证补，主机可能直接丢，表现为一个莫名其妙的洞。
//!
//! 布局：ETH 14 + IPv4 20 = 34，TCP 头在 34，载荷在 54（**2 字节对齐**，
//! 不是 4——这也是这里仍按字节写图案的原因；要做 4 字节宽度得先解决对齐）。

const std = @import("std");
const tcp = @import("tcp.zig");
const ipv4 = @import("ipv4.zig");
const checksum = @import("checksum.zig");
const sender = @import("sender.zig");

pub const eth_len: usize = 14;
pub const ip_len: usize = 20;
pub const tcp_at: usize = eth_len + ip_len; // 34
/// 以太网最小帧（不含 FCS）。组帧时必须补齐，旧路径由 `buildTestFrame` 负责。
pub const min_frame_len: usize = 60;

pub const Error = error{
    BufferTooSmall,
    PayloadOutOfRange,
    Encode,
    IpHeader,
};

pub const Params = struct {
    src_mac: [6]u8,
    dst_mac: [6]u8,
    src_ip: [4]u8,
    dst_ip: [4]u8,
    hdr: tcp.Header,
    /// 载荷在应用数据里的偏移（= `seq - first_seq`）。
    offset: usize,
    payload_len: usize,
    /// 应用数据总长度：越界的 offset/len 直接拒绝，别组出半截帧。
    total: usize,
    ip_id: u16,
};

/// 载荷来源。
///
/// - `.pattern`：ch21 的可再生图案（`sender.fill` 现算），重传不需要留副本；
/// - `.bytes`：**已经线性化**的应用数据切片（见 `offset` 的说明）。
pub const Data = union(enum) {
    pattern: *const sender.Sender,
    /// 线性切片。驱动从 socket 的环形 `tx_buf` 取数时，必须先用 `txPeek`
    /// 拷进一块暂存区再传进来：环形缓冲折返时原始切片中间一段是旧数据，
    /// 直接切会组出“静默错位”的帧。
    bytes: []const u8,
};

/// 组一个数据帧到 `tx`，返回**帧长**（已按 60 字节补齐）。
///
/// `tx` 至少要 `tcp_at + MIN_HEADER + payload_len` 字节（数据段不带选项，头恒为 20 B；
/// 这里刻意**不**按 `MAX_HEADER` 检查——`emac.tx_buf` 只有 1518 B，
/// 34 + 60 + 1460 会误判 BufferTooSmall，曾经因此一帧都发不出去）。
pub fn buildDataFrame(tx: []u8, data: Data, p: Params) Error!usize {
    if (p.offset + p.payload_len > p.total) return Error.PayloadOutOfRange;
    // `.bytes` 的 `offset` 相对**切片起点**（切片已线性化，不再有第二层偏移）。
    switch (data) {
        .bytes => |b| if (p.offset + p.payload_len > b.len) return Error.PayloadOutOfRange,
        .pattern => {},
    }
    // 返回的帧**至少** 60 字节（最小帧补齐），所以缓冲也至少要有这么多：
    // 只按“头 + 载荷”检查会让短载荷帧在补齐时写越界。
    const need = @max(tcp_at + tcp.MIN_HEADER + p.payload_len, min_frame_len);
    if (tx.len < need) return Error.BufferTooSmall;

    @memcpy(tx[0..6], &p.dst_mac);
    @memcpy(tx[6..12], &p.src_mac);
    tx[12] = 0x08; // IPv4
    tx[13] = 0x00;

    // 数据段不带选项 → 头恒为 MIN_HEADER(20)。这里**必须**只切 20 字节：
    // 若切 `MAX_HEADER`(60)，`tx` 刚好够放“头 + 载荷”时会越界（Debug 下 panic，
    // ReleaseSmall 下是 UB），而缓冲检查只要求 34 + 20 + payload。
    const hlen = tcp.encode(p.hdr, .{}, "", tx[tcp_at..][0..tcp.MIN_HEADER]) catch return Error.Encode;
    const dst = tx[tcp_at + hlen ..][0..p.payload_len];
    switch (data) {
        .pattern => |snd| snd.fill(p.offset, p.payload_len, dst),
        .bytes => |b| @memcpy(dst, b[p.offset..][0..p.payload_len]),
    }
    const seg_len = hlen + p.payload_len;
    _ = checksum.fillTcp(p.src_ip, p.dst_ip, tx[tcp_at..][0..seg_len]);

    var ih = ipv4.Header{
        .total_len = @intCast(ip_len + seg_len),
        .id = p.ip_id,
        .ttl = 64,
        .protocol = 6,
        .src = p.src_ip,
        .dst = p.dst_ip,
    };
    _ = ih.write(tx[eth_len..][0..ip_len]) catch return Error.IpHeader;

    var frame_len = tcp_at + seg_len;
    if (frame_len < min_frame_len) {
        // 补齐到最小帧；补齐字节不属于 TCP 段，校验和/长度字段都不含它们。
        while (frame_len < min_frame_len) : (frame_len += 1) tx[frame_len] = 0;
    }
    return frame_len;
}

// ---------------------------------------------------------------------------
// 主机侧用例
// ---------------------------------------------------------------------------

const testing = std.testing;

fn params(offset: usize, payload_len: usize, total: usize) Params {
    return .{
        .src_mac = .{ 0x02, 0x00, 0x00, 0x00, 0x21, 0x01 },
        .dst_mac = .{ 0x02, 0x00, 0x00, 0x00, 0x20, 0x01 },
        .src_ip = .{ 10, 42, 0, 240 },
        .dst_ip = .{ 10, 42, 0, 1 },
        .hdr = .{
            .src_port = 40000,
            .dst_port = 9000,
            .seq = 0x2026_2223,
            .ack = 0x9001,
            .flags = .{ .ack = true, .psh = true },
            .window = 65535,
        },
        .offset = offset,
        .payload_len = payload_len,
        .total = total,
        .ip_id = 0x2100,
    };
}

test "frame: 数据帧的校验和、total_len 与载荷都自洽" {
    var snd = sender.Sender.init(4096, 0x2026_2223);
    var tx: [1600]u8 = undefined;
    const len = try buildDataFrame(tx[0..], .{ .pattern = &snd }, params(1460, 100, 4096));
    try testing.expectEqual(@as(usize, tcp_at + 20 + 100), len);
    // ETH
    try testing.expectEqual(@as(u8, 0x08), tx[12]);
    try testing.expectEqual(@as(u8, 0x00), tx[13]);
    // IPv4：total_len 只算 IP 头 + TCP 段，不含补齐
    const ip = try ipv4.Header.parseChecked(tx[eth_len..len]);
    try testing.expectEqual(@as(u16, 20 + 20 + 100), ip.total_len);
    try testing.expectEqual(@as(u8, 6), ip.protocol);
    // TCP：伪首部校验和必须自洽
    try testing.expect(checksum.verifyTcp(ip.src, ip.dst, tx[tcp_at..][0 .. 20 + 100]));
    // 载荷按 offset 现算（主机脚本用同一公式逐字节核对）
    for (0..100) |i| try testing.expectEqual(sender.Sender.pattern(1460 + i), tx[tcp_at + 20 + i]);
}

test "frame: 短载荷补齐到 60 字节，且补齐字节不进校验和" {
    var snd = sender.Sender.init(4096, 0x2026_2223);
    var tx: [1600]u8 = undefined;
    // payload 2 B → 34 + 20 + 2 = 56 < 60
    const len = try buildDataFrame(tx[0..], .{ .pattern = &snd }, params(0, 2, 4096));
    try testing.expectEqual(min_frame_len, len);
    try testing.expectEqual(@as(u8, 0), tx[56]);
    try testing.expectEqual(@as(u8, 0), tx[57]);
    try testing.expectEqual(@as(u8, 0), tx[59]);
    const ip = try ipv4.Header.parseChecked(tx[eth_len..len]);
    try testing.expectEqual(@as(u16, 20 + 20 + 2), ip.total_len);
    // 校验和覆盖的只有 20 + 2 字节
    try testing.expect(checksum.verifyTcp(ip.src, ip.dst, tx[tcp_at..][0 .. 20 + 2]));
}

test "frame: 短载荷帧需要 60 字节缓冲（补齐也受契约保护）" {
    var snd = sender.Sender.init(4096, 0x2026_2223);
    // 34 + 20 + 1 = 55 < 60：帧会被补到 60，所以 55 字节缓冲必须被拒绝
    var tight: [55]u8 = undefined;
    try testing.expectError(Error.BufferTooSmall, buildDataFrame(tight[0..], .{ .pattern = &snd }, params(0, 1, 4096)));
    // 正好 60 字节就够了
    var exact: [60]u8 = undefined;
    try testing.expectEqual(@as(usize, 60), try buildDataFrame(exact[0..], .{ .pattern = &snd }, params(0, 1, 4096)));
}

test "frame: 越界的 offset/len 被拒绝（不会组出半截帧）" {
    var snd = sender.Sender.init(4096, 0x2026_2223);
    var tx: [1600]u8 = undefined;
    try testing.expectError(Error.PayloadOutOfRange, buildDataFrame(tx[0..], .{ .pattern = &snd }, params(4000, 200, 4096)));
    try testing.expectError(Error.PayloadOutOfRange, buildDataFrame(tx[0..], .{ .pattern = &snd }, params(4096, 1, 4096)));
    // 缓冲不够也要拒绝，而不是写越界
    var small: [64]u8 = undefined;
    try testing.expectError(Error.BufferTooSmall, buildDataFrame(small[0..], .{ .pattern = &snd }, params(0, 100, 4096)));
}

test "frame: bytes 源的载荷逐字节来自切片（不是图案）" {
    // 0xA5 与 sender.Sender.pattern() 的任何输出都不同：组帧器若偷偷回落到
    // 图案生成，这条用例立刻红。
    var app: [300]u8 = undefined;
    @memset(&app, 0xA5);
    // 标记打在**被切片覆盖的两端**：offset=10、len=200 ⇒ app[10] 与 app[209]
    app[10] = 0x11;
    app[209] = 0x22;

    var tx: [1600]u8 = undefined;
    const p = params(10, 200, 300);
    const len = try buildDataFrame(tx[0..], .{ .bytes = &app }, p);
    try testing.expectEqual(@as(usize, tcp_at + 20 + 200), len);

    const payload = tx[tcp_at + 20 ..][0..200];
    for (payload, 0..) |b, i| try testing.expectEqual(app[10 + i], b);
    try testing.expectEqual(@as(u8, 0x11), payload[0]);
    try testing.expectEqual(@as(u8, 0x22), payload[199]);

    // 校验和覆盖同样这 200 字节，且与图案路径共用同一段组帧逻辑
    const seg = try tcp.parse(tx[tcp_at..][0..tcp.MIN_HEADER + 200]);
    try testing.expectEqual(@as(usize, 200), seg.payload.len);
    try testing.expectEqualSlices(u8, payload, seg.payload);

    // 越界：切片比 offset+len 短
    try testing.expectError(Error.PayloadOutOfRange, buildDataFrame(tx[0..], .{ .bytes = &app }, params(200, 200, 300)));
}
