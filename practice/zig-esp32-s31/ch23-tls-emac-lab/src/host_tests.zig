//! ch23-tls-emac-lab：主机侧单测入口（驱动 + TCP 快照 + socket 层 + TLS 1.3 客户端）。
//!
//! `zig build test` 只跑纯逻辑，不碰任何 MMIO。分四组：
//!
//!   - **驱动快照**（ch17）：`descs`/`regs`/`phy`/`pins`/`hw`/`apll`/`emac`——
//!     描述符布局、位域编码、PHY ID 解码、环索引、最小帧填充；
//!   - **协议快照**（ch18–ch20）：`inet`/`ipv4`/`icmp`/`arp`/`route`/`tcp`/`checksum`；
//!   - **ch21 图案源**（`sender.zig`）：本章的应用载荷走 socket 的 `tx_buf`，但
//!     `frame.zig` 的 `.pattern` 分支和它的用例仍然用这个可再生产图案做对照；
//!     它**不参与**应用数据路径（没有 RTT/记账职责，也没有 `cong.zig`——本章的
//!     发送门控是 `main.zig` 里那个加法式 cwnd，不是 ch21 的拥塞控制律）；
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
    _ = @import("netstub.zig");
    _ = @import("socket.zig");
    _ = @import("event.zig");
    _ = @import("wire.zig");
    _ = @import("tls_record.zig");
    _ = @import("tls_keyschedule.zig");
    _ = @import("x25519.zig");
    _ = @import("aead.zig");
    _ = @import("cert.zig");
    _ = @import("chain.zig");
    _ = @import("tls_handshake.zig");
    _ = @import("tls_protect.zig");
    _ = @import("tls_client.zig");
    _ = @import("random.zig");
    _ = @import("http.zig");
    _ = @import("mqtt.zig");
}
