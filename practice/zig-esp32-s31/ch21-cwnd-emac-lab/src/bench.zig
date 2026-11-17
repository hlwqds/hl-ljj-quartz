//! ch21 的分项自计时基准（R2.1c 的"到底该优化哪一坨"）。
//!
//! 为什么要它：路线图里"三个头预计算"承诺把 `asm` 从 1.7 ms 降到 0.5–1 ms，但那只说得通
//! 如果三段头是大头。真实传输里的 `asm_us` 是**整段组帧**的墙钟（`main.zig` 的注释写明它含
//! "ETH+IP+TCP 头 + 图案 + 校验和"），三项混在一起看不出来。这里把它们**分开计时**，
//! 而且**不需要主机/网线**（只碰 CPU 与内存），所以不会被"主机端口没放行"挡住。
//!
//! 量法：`mcycle`（与频率无关）。每个分量跑 N 轮取平均，载荷偏移逐轮变化（模拟真实发送时
//! offset 递增），这样不会因为"永远同一个 offset"而让分支/缓存状态失真。
//!
//! 头部耗时是**差值**（`整段 − 图案 − 校验和`），不是独立测量 —— 页面与日志里都这么标。
//! 微基准的数与真实传输里每段的 `asm_us` 不可直接比（cache/分支状态、offset 分布都不同），
//! 所以两者分开记，不拿基准值覆盖传输值。

const std = @import("std");
const frame = @import("frame.zig");
const sender = @import("sender.zig");
const checksum = @import("checksum.zig");
const tcp = @import("tcp.zig");
const log = @import("log.zig");

/// 读 `mcycle`。CSR 读，不走总线。
fn cyc() u32 {
    var v: u32 = undefined;
    asm volatile ("csrr %[r], mcycle" : [r] "=r" (v));
    return v;
}

/// 基准假设的 CPU 频率（与 `main.cycToUs` 同一口径：本 lab 的 bootloader 给 80 MHz）。
pub const cpu_mhz: u64 = 80;

pub const Result = struct {
    rounds: usize,
    payload_len: usize,
    /// 整段 `buildDataFrame` 的平均周期。
    asm_cyc: u64,
    /// `sender.fill`（载荷图案）单独的平均周期。
    fill_cyc: u64,
    /// `checksum.fillTcp`（伪首部 + 段校验和）单独的平均周期。
    cksum_cyc: u64,

    /// 头部 = 整段 − 图案 − 校验和（**差值**，可能因测量噪声出现小的负数，取 0）。
    pub fn headerCyc(self: Result) u64 {
        const parts = self.fill_cyc + self.cksum_cyc;
        return if (self.asm_cyc > parts) self.asm_cyc - parts else 0;
    }

    /// 头部占整段的比例（百分数，保留一位小数用 u32 ×10 表示）。
    pub fn headerPermille(self: Result) u32 {
        if (self.asm_cyc == 0) return 0;
        return @intCast(self.headerCyc() * 1000 / self.asm_cyc);
    }

    pub fn us(cycles: u64) u64 {
        return cycles / cpu_mhz;
    }
};

pub const Params = struct {
    payload_len: usize = 1460, // = tcp.MSS_ETHERNET，满 MSS 段
    total: usize = 64 * 1024,
    rounds: usize = 200,
};

/// 跑基准。`sink` 收集每轮产物，防止编译器把整段组帧优化掉。
pub fn run(p: Params, sink: *u64) frame.Error!Result {
    var snd = sender.Sender.init(p.total, 0x2026_2223);
    var tx: [1600]u8 align(8) = undefined;
    sink.* = 0;

    const src_ip = [_]u8{ 10, 42, 0, 240 };
    const dst_ip = [_]u8{ 10, 42, 0, 1 };

    // 预热：让冷 cache / 分支预测的影响落在样本之外。
    {
        const w = try frame.buildDataFrame(tx[0..], &snd, mk(p, 0, src_ip, dst_ip));
        sink.* +%= w;
    }

    var sum_asm: u64 = 0;
    var sum_fill: u64 = 0;
    var sum_cksum: u64 = 0;

    var i: usize = 0;
    while (i < p.rounds) : (i += 1) {
        // offset 逐轮递增（按 total 回绕），别让每轮都落在同一个对齐状态上。
        const offset = (i * p.payload_len) % @max(p.total - p.payload_len, 1);

        const t0 = cyc();
        const flen = try frame.buildDataFrame(tx[0..], &snd, mk(p, offset, src_ip, dst_ip));
        const t1 = cyc();
        sum_asm += t1 -% t0;
        sink.* +%= flen;

        // 单独量图案：写到同一块区域，长度与真实段一致。
        const t2 = cyc();
        snd.fill(offset, p.payload_len, tx[frame.tcp_at + tcp.MIN_HEADER ..][0..p.payload_len]);
        const t3 = cyc();
        sum_fill += t3 -% t2;

        // 单独量校验和：覆盖"20 字节头 + 载荷"，与 buildDataFrame 里的调用范围一致。
        const t4 = cyc();
        _ = checksum.fillTcp(src_ip, dst_ip, tx[frame.tcp_at..][0 .. tcp.MIN_HEADER + p.payload_len]);
        const t5 = cyc();
        sum_cksum += t5 -% t4;
    }

    const n: u64 = @intCast(p.rounds);
    return .{
        .rounds = p.rounds,
        .payload_len = p.payload_len,
        .asm_cyc = sum_asm / n,
        .fill_cyc = sum_fill / n,
        .cksum_cyc = sum_cksum / n,
    };
}

fn mk(p: Params, offset: usize, src_ip: [4]u8, dst_ip: [4]u8) frame.Params {
    return .{
        .src_mac = .{ 0x02, 0x00, 0x00, 0x00, 0x21, 0x01 },
        .dst_mac = .{ 0x02, 0x00, 0x00, 0x00, 0x20, 0x01 },
        .src_ip = src_ip,
        .dst_ip = dst_ip,
        .hdr = .{
            .src_port = 40000,
            .dst_port = 9000,
            .seq = 0x2026_2223 + @as(u32, @intCast(offset)),
            .ack = 0x9001,
            .flags = .{ .ack = true, .psh = true },
            .window = 65535,
        },
        .offset = offset,
        .payload_len = p.payload_len,
        .total = p.total,
        .ip_id = 0x2100,
    };
}

/// 跑并打印一行可判读的结论。
pub fn runAndLog(p: Params) void {
    var sink: u64 = 0;
    const r = run(p, &sink) catch |e| {
        log.line("bench: failed: {s}", .{@errorName(e)});
        return;
    };
    log.line("bench: rounds={d} payload={d}", .{ r.rounds, r.payload_len });
    log.line("bench: asm={d}cyc({d}us) fill={d}cyc({d}us) cksum={d}cyc({d}us) header={d}cyc({d}us) header_share={d}.{d}%", .{
        r.asm_cyc,  Result.us(r.asm_cyc),
        r.fill_cyc, Result.us(r.fill_cyc),
        r.cksum_cyc, Result.us(r.cksum_cyc),
        r.headerCyc(), Result.us(r.headerCyc()),
        r.headerPermille() / 10, r.headerPermille() % 10,
    });
    log.line("bench: sink=0x{x} (header 是差值：asm - fill - cksum)", .{sink});
}
