//! ch22-socket-emac-lab：主机侧单测入口（驱动 + 协议 + 零拷贝组帧 + socket 层）。
//!
//! `zig build test` 只跑纯逻辑，不碰任何 MMIO。分四组：
//!
//!   - **驱动快照**（ch17）：`descs`/`regs`/`phy`/`pins`/`hw`/`apll`/`emac`——
//!     描述符布局、位域编码、PHY ID 解码、环索引、最小帧填充；
//!   - **协议快照**（ch18–ch20）：`inet`/`ipv4`/`icmp`/`arp`/`route`/`tcp`/`checksum`；
//!   - **本章发送记账**（`sender.zig`）：offset↔seq 映射、图案确定性与位置敏感性、
//!     RTT 表（只在 ACK 覆盖段尾时出样本）、ACK 增量、有界表的覆盖行为；
//!   - **拥塞控制律**（`cong.zig`）：慢启动/拥塞避免/快重传/RTO/BDP 的定点推演；
//!   - **生产 socket 层快照**（`netstub`/`socket`/`event`/`wire`）：注入模型自检、
//!     事件循环、以及本章要接的适配层（序号基址映射、kind 优先级）。
//!
//! 之所以把发送记账单独拆出来并先在这里跑：offset、seq、ACK 增量这三处
//! 只要差一个字节，板上的表现都是“卡住”或“吞吐不对”，而每轮上板要两分钟。
//! 主机侧用例能在几十毫秒内把这类错误钉出来。

test {
    _ = @import("descs.zig");
    _ = @import("regs.zig");
    _ = @import("phy.zig");
    _ = @import("pins.zig");
    _ = @import("hw.zig");
    _ = @import("apll.zig");
    _ = @import("emac.zig");
    _ = @import("inet.zig");
    _ = @import("ipv4.zig");
    _ = @import("icmp.zig");
    _ = @import("arp.zig");
    _ = @import("route.zig");
    _ = @import("tcp.zig");
    _ = @import("checksum.zig");
    _ = @import("sender.zig");
    _ = @import("frame.zig");
    _ = @import("cong.zig");
    _ = @import("netstub.zig");
    _ = @import("socket.zig");
    _ = @import("event.zig");
    _ = @import("wire.zig");
}
