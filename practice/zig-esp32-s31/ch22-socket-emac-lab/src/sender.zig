//! ch21-cwnd-emac-lab：发送侧记账（纯逻辑，不碰网卡、不分配、不读时钟）。
//!
//! 分工必须说清楚：**段由 `tcp.Conn` 分配**（它管 `snd_nxt/snd_max`、队列槽位、
//! 重传与 RTO），本模块只管三件 `Conn` 不提供的事：
//!
//!   1. **偏移 → 图案**：`Conn` 的 `Action` 只给 `seq/payload_len`，载荷字节要按
//!      `offset = seq - first_seq` 现算。重传时 `seq` 回到旧值，公式自动给出同一串
//!      字节，所以整份数据**不落 RAM**（S31 的 SRAM 有限，几十 KiB 也放不下）。
//!   2. **RTT 采样**：`Conn` 的发送队列是私有的，拿不到“这段是什么时候发的”。
//!      这里维护一张 ≤8 项的 `(段尾 seq → 发送时刻)` 表；只有 ACK 正好覆盖某段的
//!      **段尾**时才有合法样本（段内部分确认算样本会把 RTT 算小）。
//!   3. **ACK 增量**：`cong.Cwnd.onAck` 要的是“本轮新确认了多少字节”，`Conn` 不
//!      直接给，得用连续的 `snd_una` 前后差值算——别拿 `payload_len` 顶替。
//!
//! 反过来说：本模块**不决定发多少**。窗口上限（`min(cwnd, rwnd)`）与队列深度都由
//! `Conn.sendData(len, inflight_cap, now)` 执行，这里只跟着它的 `Action` 记账——
//! 如果这里自己算长度，`Conn` 因队列满拒发时偏移就已经被预留，载荷会出现空洞
//! （主机校验和报错且极难定位）。

const std = @import("std");

/// RTT 表容量：与 `net-tcp` 的发送队列槽数（8）对齐，够覆盖一个满窗口。
pub const MAX_TRACKED: usize = 8;

pub const Acked = struct {
    /// 本轮新确认的字节数（0 表示重复 ACK 或老 ACK）。
    bytes: usize = 0,
    /// 只在 ACK 正好覆盖某段段尾时有值。
    rtt_us: ?u64 = null,
};

const Tracked = struct {
    end_seq: u32 = 0,
    sent_at_us: u64 = 0,
    used: bool = false,
};

pub const Sender = struct {
    /// 要发的总字节数。
    total: usize = 0,
    /// 第一段数据的 seq（= 握手完成后的 `snd_nxt`）。
    first_seq: u32 = 0,
    /// 已交给 `Conn` 的字节数（= 最大 offset + len）。
    handed: usize = 0,
    /// 已被确认的字节数。
    acked: usize = 0,
    /// `Conn` 给的段与预期偏移不一致的次数（>0 说明有洞，载荷校验会失败）。
    gaps: u32 = 0,
    table: [MAX_TRACKED]Tracked = @splat(Tracked{}),
    /// 环形写指针：满时覆盖最老一项（有界、无分配）。
    table_next: usize = 0,
    /// 采样过的 RTT 个数（判读用）。
    samples: u32 = 0,

    pub fn init(total: usize, first_seq: u32) Sender {
        return .{ .total = total, .first_seq = first_seq };
    }

    /// 确定性图案：位置敏感（错位、重复、漏发都会改变主机侧的校验和）。
    /// 主机侧 Python 用同一个公式重算，两边必须逐字节相等。
    pub fn pattern(offset: usize) u8 {
        const o = offset;
        return @truncate((o & 0xFF) ^ ((o >> 8) & 0xFF) ^ ((o >> 16) & 0x0F));
    }

    /// 还没交给 `Conn` 的字节数。
    pub fn remaining(self: *const Sender) usize {
        return self.total - self.handed;
    }

    /// 已占窗但未被确认的字节数。
    pub fn outstanding(self: *const Sender) usize {
        return self.handed - self.acked;
    }

    pub fn done(self: *const Sender) bool {
        return self.acked == self.total;
    }

    /// 记下一段“已经交出去了”：`Conn` 给的 `(seq, len)` 是唯一来源。
    /// 偏移必须连续——不连续就记一次 `gaps`（说明有人绕过 `Conn.sendData` 自己造段），
    /// 但仍然按最大偏移推进，避免卡死。
    pub fn noteSent(self: *Sender, seq: u32, len: usize, now_us: u64) void {
        const offset: usize = @intCast(seq -% self.first_seq);
        if (offset != self.handed) self.gaps += 1;
        if (offset + len > self.handed) self.handed = offset + len;
        const idx = self.table_next;
        self.table[idx] = .{
            .end_seq = seq +% @as(u32, @intCast(len)),
            .sent_at_us = now_us,
            .used = true,
        };
        self.table_next = (idx + 1) % MAX_TRACKED;
    }

    /// ACK 推进：算出本轮新确认的字节数，并在 ACK 正好覆盖段尾时给出 RTT 样本。
    /// `now_us` 必须晚于该段 `noteSent` 的时刻（调用方保证时钟单调）。
    pub fn onAck(self: *Sender, snd_una: u32, now_us: u64) Acked {
        // 序号是 2^32 模空间：回退的 ACK（snd_una < first_seq）在整数减法下会
        // 变成一个接近 2^32 的巨量，被误当成“确认了几十亿字节”。所以先做范围
        // 检查——合法偏移永远 ≤ total，超出的直接当旧 ACK 丢掉。
        const acked_off: usize = @intCast(snd_una -% self.first_seq);
        if (acked_off > self.total) return .{};
        if (acked_off <= self.acked) return .{};
        const bytes: usize = acked_off - self.acked;
        self.acked = acked_off;

        var i: usize = 0;
        while (i < MAX_TRACKED) : (i += 1) {
            const t = self.table[i];
            if (!t.used or t.end_seq != snd_una) continue;
            self.table[i] = Tracked{};
            // 时钟异常（now < sent）时不给样本，避免把 SRTT 拉成负数区间。
            if (now_us < t.sent_at_us) return .{ .bytes = bytes };
            self.samples += 1;
            return .{ .bytes = bytes, .rtt_us = now_us - t.sent_at_us };
        }
        return .{ .bytes = bytes };
    }

    /// 按 offset 现算载荷，写进 `dst`（`Conn` 重传时也走这里，保证字节相同）。
    ///
    /// **公式不变**（`pattern` 一字不动，主机脚本用同一个式子逐字节校验）；
    /// 变的只是实现，分三层：
    ///   1. 按 256 字节段算：段内低字节只递增，中/高字节折成常量 `mask`；
    ///   2. 头部补到 4 字节对齐，主体**一次写 4 字节**：
    ///      `(r0 | r1<<8 | r2<<16 | r3<<24) ^ (mask * 0x01010101)`；
    ///   3. 尾部逐字节收尾。
    ///
    /// 关键一点：主体必须用 `*align(4) u32`（见 `@alignCast`）。用 `*align(1) u32`
    /// 时 LLVM 会把 32 位存取拆成 4 次字节写（rv32 基线 ISA 要求对齐），实测只快 7%；
    /// 头部的对齐循环保证运行时对齐后，才是真的一条 `sw`（`asm_us` 11626 → 11440）。
    /// 实测收益：183 → ~73 µs/段（早期段算实现）→ 再因宽度降一截。
    pub fn fill(self: *const Sender, offset: usize, len: usize, dst: []u8) void {
        _ = self;
        std.debug.assert(dst.len >= len);
        var i: usize = 0;
        while (i < len) {
            const o = offset + i;
            const lo: u8 = @truncate(o);
            const mask: u8 = @truncate(((o >> 8) & 0xFF) ^ ((o >> 16) & 0x0F));
            // 本 run 不跨 256 字节边界（跨了 mid/mask 就变）
            const run = @min(len - i, 256 - @as(usize, lo));
            var j: usize = 0;
            // 先把指针补到 4 字节对齐（对齐后 32 位存储才不会被拆成 4 次）
            while (j < run and ((@intFromPtr(dst.ptr) + i + j) & 3) != 0) : (j += 1) {
                dst[i + j] = (lo +% @as(u8, @truncate(j))) ^ mask;
            }
            // 主体：一次 4 字节。段内 lo+j+3 ≤ 255，所以加 1/2/3 不会回绕。
            // 打包一次乘法广播 mask：(r0|r1<<8|r2<<16|r3<<24) ^ (mask*0x01010101)。
            // **指针类型必须是 `align(4)`**：用 `*align(1) u32` 时 LLVM 会把 32 位存取
            // 拆成 4 次字节写（rv32 基线 ISA 要求对齐），实测只快 7%；上面那段
            // “补到 4 字节对齐”的循环保证了这里的运行时对齐，所以 @alignCast 是安全的，
            // 编译出来才是一条 sw。
            while (j + 4 <= run) : (j += 4) {
                const r0: u32 = @as(u8, lo +% @as(u8, @truncate(j)));
                const w = (r0 | ((r0 +% 1) << 8) | ((r0 +% 2) << 16) | ((r0 +% 3) << 24)) ^
                    (@as(u32, mask) * 0x0101_0101);
                const p: *align(4) u32 = @alignCast(@ptrCast(&dst[i + j]));
                p.* = w;
            }
            // 尾部（run 的余数）
            while (j < run) : (j += 1) {
                dst[i + j] = (lo +% @as(u8, @truncate(j))) ^ mask;
            }
            i += run;
        }
    }
};

// ---------------------------------------------------------------------------
// 主机侧用例（`zig build test`）
// ---------------------------------------------------------------------------

const testing = std.testing;

test "sender: 图案确定且位置敏感" {
    // 已知值：公式一改就会红，避免主机脚本与板侧悄悄错开。
    try testing.expectEqual(@as(u8, 0x00), Sender.pattern(0));
    try testing.expectEqual(@as(u8, 0x01), Sender.pattern(1));
    try testing.expectEqual(@as(u8, 0x02), Sender.pattern(2));
    try testing.expectEqual(@as(u8, 0xFF), Sender.pattern(0xFF));
    try testing.expectEqual(@as(u8, 0x01), Sender.pattern(0x100)); // 0x00 ^ 0x01
    // 相邻偏移基本不相等（错位能被主机侧校验和抓到）。
    var same: usize = 0;
    var i: usize = 0;
    while (i < 1024) : (i += 1) {
        if (Sender.pattern(i) == Sender.pattern(i + 1)) same += 1;
    }
    try testing.expect(same < 40);
}

test "sender: noteSent 按 Conn 的 seq/len 推进偏移，连续时 gaps 保持 0" {
    var s = Sender.init(3000, 0x1001);
    try testing.expectEqual(@as(usize, 3000), s.remaining());

    s.noteSent(0x1001, 1460, 1000);
    try testing.expectEqual(@as(usize, 1460), s.handed);
    try testing.expectEqual(@as(usize, 1460), s.outstanding());
    try testing.expectEqual(@as(u32, 0), s.gaps);

    s.noteSent(0x1001 + 1460, 1460, 1100);
    try testing.expectEqual(@as(usize, 2920), s.handed);
    try testing.expectEqual(@as(usize, 80), s.remaining());

    s.noteSent(0x1001 + 2920, 80, 1200);
    try testing.expectEqual(@as(usize, 0), s.remaining());
    try testing.expectEqual(@as(u32, 0), s.gaps);
}

test "sender: 非连续段被记成 gaps（防绕过 Conn 造段）" {
    var s = Sender.init(3000, 0x1001);
    s.noteSent(0x1001, 1460, 1000);
    // 跳过了 offset 1460..2919 —— 这正是“自己拼 Action”会造成的洞。
    s.noteSent(0x1001 + 2920, 80, 1000);
    try testing.expectEqual(@as(u32, 1), s.gaps);
    try testing.expectEqual(@as(usize, 3000), s.handed);
}

test "sender: 回退/越界的 ACK 被忽略（模空间减法会算出巨量）" {
    var s = Sender.init(3000, 0x1001);
    s.noteSent(0x1001, 1460, 1000);
    // 只 ACK 了 SYN（snd_una 在数据起点之前）：% 减法会得到接近 2^32 的值。
    const back = s.onAck(0x1001 -% 1, 2000);
    try testing.expectEqual(@as(usize, 0), back.bytes);
    try testing.expectEqual(@as(usize, 0), s.acked);
    // 越过 total 的 ACK 同样不算（防止它把 done() 永久推成 false）。
    const over = s.onAck(0x1001 + 5000, 2000);
    try testing.expectEqual(@as(usize, 0), over.bytes);
    try testing.expectEqual(@as(usize, 0), s.acked);
    // 正常的短确认仍然要算。
    const ok = s.onAck(0x1001 + 100, 2000);
    try testing.expectEqual(@as(usize, 100), ok.bytes);
}

test "sender: ACK 段尾才产生 RTT 样本，段内部分确认不产生" {
    var s = Sender.init(3000, 0x1001);
    s.noteSent(0x1001, 1460, 1000);
    s.noteSent(0x1001 + 1460, 1460, 1200);

    // 段内部分确认：字节数要算对，但没有样本。
    const half = s.onAck(0x1001 + 100, 5000);
    try testing.expectEqual(@as(usize, 100), half.bytes);
    try testing.expect(half.rtt_us == null);
    try testing.expectEqual(@as(usize, 100), s.acked);

    // 正好覆盖第一段段尾：样本 = 5000 - 1000。
    const full = s.onAck(0x1001 + 1460, 5000);
    try testing.expectEqual(@as(usize, 1360), full.bytes);
    try testing.expectEqual(@as(u64, 4000), full.rtt_us.?);
    try testing.expectEqual(@as(u32, 1), s.samples);

    // 重复 ACK：没有新确认字节，也没有样本。
    const dup = s.onAck(0x1001 + 1460, 6000);
    try testing.expectEqual(@as(usize, 0), dup.bytes);
    try testing.expect(dup.rtt_us == null);
}

test "sender: RTT 表满时覆盖最老一项，不影响字节记账" {
    var s = Sender.init(20_000, 0x1001);
    var last_seq: u32 = 0x1001;
    var i: usize = 0;
    while (i < MAX_TRACKED + 3) : (i += 1) {
        const seq = 0x1001 + @as(u32, @intCast(i)) * 1460;
        s.noteSent(seq, 1460, 100 + i);
        last_seq = seq;
    }
    try testing.expectEqual((MAX_TRACKED + 3) * 1460, s.handed);
    // 最老的那段已被覆盖 → 拿不到样本，但字节数照算。
    const early = s.onAck(0x1001 + 1460, 900);
    try testing.expectEqual(@as(usize, 1460), early.bytes);
    try testing.expect(early.rtt_us == null);
    // 最后一段的段尾仍在表里。
    const late = s.onAck(last_seq + 1460, 9000);
    try testing.expect(late.bytes > 0);
    try testing.expect(late.rtt_us != null);
}

test "sender: done 只在全部确认后为真" {
    var s = Sender.init(2000, 0x1001);
    s.noteSent(0x1001, 1460, 0);
    s.noteSent(0x1001 + 1460, 540, 0);
    try testing.expectEqual(@as(usize, 0), s.remaining());
    try testing.expect(!s.done());
    _ = s.onAck(0x1001 + 2000, 10);
    try testing.expect(s.done());
    try testing.expectEqual(@as(usize, 2000), s.acked);
    try testing.expectEqual(@as(usize, 0), s.outstanding());
}

test "sender: fill 跨 256 字节边界仍与 pattern 一致" {
    // 4 字节分组实现最容易在这里写错：低字节回绕后 (o>>8) 变了，mask 也得跟着变。
    var s = Sender.init(70000, 0x1001);
    var buf: [32]u8 = undefined;
    // 250..269：跨 256
    s.fill(250, 20, buf[0..20]);
    for (0..20) |i| try testing.expectEqual(Sender.pattern(250 + i), buf[i]);
    // 65530..65541：跨 65536，(o>>16) 变，mask 变
    s.fill(65530, 12, buf[0..12]);
    for (0..12) |i| try testing.expectEqual(Sender.pattern(65530 + i), buf[i]);
}

test "sender: fill 起止不是 4 的倍数时逐字节收尾正确" {
    var s = Sender.init(70000, 0x1001);
    var buf: [9]u8 = undefined;
    // 53 起、9 字节：3 字节头 + 4 字节对齐段 + 2 字节尾
    s.fill(53, 9, buf[0..9]);
    for (0..9) |i| try testing.expectEqual(Sender.pattern(53 + i), buf[i]);
}

test "sender: fill 与 pattern 逐字节一致（重传取回同一串字节）" {
    var s = Sender.init(1460, 0x1001);
    var buf: [1460]u8 = undefined;
    s.fill(0, buf.len, buf[0..]);
    for (0..1460) |i| try testing.expectEqual(Sender.pattern(i), buf[i]);
    // 非零 offset 也要对得上（重传走的就是这条路径）。
    var tail: [37]u8 = undefined;
    s.fill(1234, tail.len, tail[0..]);
    for (0..37) |i| try testing.expectEqual(Sender.pattern(1234 + i), tail[i]);
}
