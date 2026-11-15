//! RTC_TIMER 探针：在把"可信时钟"建起来之前，先弄清 `date` 与 `counter[2]`
//! 到底是什么、能不能写。
//!
//! 寄存器出处：IDF v6.1
//!   components/soc/esp32s31/register/soc/reg_base.h:97   DR_REG_RTC_TIMER_BASE = 0x20800000
//!   .../rtc_timer_struct.h   target[2] @0x00/0x04, update @0x10,
//!                            counter[2] @0x14/0x1C（lo 32 位 + hi 16 位）, date @0x3FC
//! `date` 是 R/W、31 位，bit31 是 `clk_en`；复位默认值 38830160（含义未文档化）。
//!
//! 本探针回答三个问题（都不靠猜）：
//!   1. `date` 在 1 秒内会不会变（它是"日历"还是"从复位开始的计数"）；
//!   2. `counter` 每秒涨多少（判断时间源与量纲：RTC 慢时钟 tick 还是秒）；
//!   3. `date` 写进去能不能读回同样的值（决定能不能把 epoch 写进 RTC）。

const log = @import("log.zig");

const base: usize = 0x20800000;
const off_target0: usize = 0x00;
const off_update: usize = 0x10;
const off_counter0_lo: usize = 0x14;
const off_counter0_hi: usize = 0x18;
const off_counter1_lo: usize = 0x1C;
const off_counter1_hi: usize = 0x20;
const off_date: usize = 0x3FC;

extern fn esp_rom_delay_us(us: u32) void;

fn rd(off: usize) u32 {
    return @as(*volatile u32, @ptrFromInt(base + off)).*;
}

fn wr(off: usize, v: u32) void {
    @as(*volatile u32, @ptrFromInt(base + off)).* = v;
}

pub fn probe() void {
    const date0 = rd(off_date);
    const c0lo0 = rd(off_counter0_lo);
    const c0hi0 = rd(off_counter0_hi);
    const c1lo0 = rd(off_counter1_lo);
    const c1hi0 = rd(off_counter1_hi);
    const upd = rd(off_update);
    const tgt0 = rd(off_target0);

    log.line("rtc: date=0x{x} ({d}) clk_en={} update=0x{x} target0=0x{x}", .{
        date0 & 0x7FFF_FFFF, date0 & 0x7FFF_FFFF, (date0 >> 31) & 1, upd, tgt0,
    });
    log.line("rtc: counter0=0x{x}:{x} counter1=0x{x}:{x}", .{ c0hi0, c0lo0, c1hi0, c1lo0 });

    esp_rom_delay_us(1_000_000);

    const date1 = rd(off_date);
    const c0lo1 = rd(off_counter0_lo);
    const c0hi1 = rd(off_counter0_hi);
    const c1lo1 = rd(off_counter1_lo);
    const c1hi1 = rd(off_counter1_hi);

    log.line("rtc: after 1s date=0x{x} delta={d}", .{ date1 & 0x7FFF_FFFF, (date1 & 0x7FFF_FFFF) -% (date0 & 0x7FFF_FFFF) });
    log.line("rtc: after 1s counter0=0x{x}:{x} counter1=0x{x}:{x}", .{ c0hi1, c0lo1, c1hi1, c1lo1 });
    log.line("rtc: counter0 delta_lo={d} delta_hi={d}", .{ c0lo1 -% c0lo0, c0hi1 -% c0hi0 });

    // 写回测试：先写一个 31 位标记值，读回比较，再把原值写回去。
    const marker: u32 = 0x0123_4567;
    wr(off_date, marker);
    const back = rd(off_date);
    log.line("rtc: date write=0x{x} read=0x{x} writable={}", .{
        marker, back & 0x7FFF_FFFF, (back & 0x7FFF_FFFF) == marker,
    });
    wr(off_date, date0);

    // 第二轮：打开 clk_en（bit31）看 counter 会不会走；再试 update.main_timer_update(bit27)。
    wr(off_date, date0 | 0x8000_0000);
    esp_rom_delay_us(100_000);
    const e0 = rd(off_counter0_lo);
    const eh0 = rd(off_counter0_hi);
    wr(off_update, 1 << 27); // main_timer_update：WT，锁存计数器
    esp_rom_delay_us(1_000_000);
    const e1 = rd(off_counter0_lo);
    const eh1 = rd(off_counter0_hi);
    log.line("rtc: clk_en=1 counter0=0x{x}:{x} -> 0x{x}:{x} delta_lo={d}", .{
        eh0, e0, eh1, e1, e1 -% e0,
    });
    log.line("rtc: date with clk_en=1 = 0x{x}", .{rd(off_date)});
    wr(off_date, date0);
}

/// 把 epoch 秒写进 `date`（保留 clk_en），并把时钟打开。
pub fn setEpoch(secs: u32) void {
    wr(off_date, (secs & 0x7FFF_FFFF) | 0x8000_0000);
}

/// 读回 `date` 里的 epoch 秒（不含 clk_en）。
pub fn epochSecs() u32 {
    return rd(off_date) & 0x7FFF_FFFF;
}

/// 读计数器（低 32 位）并锁存。
pub fn counter() u32 {
    wr(off_update, 1 << 27); // main_timer_update：WT，锁存
    return rd(off_counter0_lo);
}

/// 标定 `counter` 的 tick 速率：用 `hw.nowUs()` 的墙钟间隔当尺子。
/// 返回 tick/s；同时记下"基准 counter"，之后 `nowSecs()` 用它把 tick 折成秒。
pub fn calibrate(elapsed_us: u64) u32 {
    const hw = @import("hw.zig");
    const t0 = counter();
    const start_us = hw.nowUs();
    while (hw.nowUs() -% start_us < elapsed_us) {}
    const t1 = counter();
    const us = hw.nowUs() -% start_us;
    const ticks = t1 -% t0;
    tick_hz = @intCast(@as(u64, ticks) * 1_000_000 / us);
    return tick_hz;
}

/// 把 epoch 写进 `date` 并记录基准（counter + epoch），之后时间由 counter 推进。
pub fn setEpochAt(secs: u32) void {
    setEpoch(secs);
    base_epoch = secs;
    base_counter = counter();
}

/// 当前 epoch 秒：`date` 里的基准 + counter 折算的秒。
/// `tick_hz == 0`（没标定）时退化成只读 `date`。
pub fn nowSecs() u32 {
    if (tick_hz == 0) return epochSecs();
    const ticks = counter() -% base_counter;
    return base_epoch +% ticks / tick_hz;
}

var tick_hz: u32 = 0;
var base_epoch: u32 = 0;
var base_counter: u32 = 0;
