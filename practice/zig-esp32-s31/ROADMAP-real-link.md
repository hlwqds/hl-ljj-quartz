# Zig × ESP32-S31 真实链路路线图

> 起点（2026-11-15）：EMAC → ARP/ICMP → DHCP/DNS → TCP 三次握手已在板上跑通。
> 后续每个阶段都必须有**板侧日志 + 对端证据**，不能只靠主机单测。

## R1：TCP 可靠性（已完成 2026-11-15）

| 项   | 判据                                                       | 状态                                                                          |
| ---- | ---------------------------------------------------------- | ----------------------------------------------------------------------------- |
| R1.1 | 用 `tcp.Conn.activeOpen/onSegment` 完成 SYN/SYN-ACK/ACK    | 已完成：`logs/ch20-tcp-conn.log`（`state=SYN_SENT → ESTABLISHED`）            |
| R1.2 | 丢弃首个 SYN-ACK，约 1 s 后同序列号重发，`retransmit=true` | 已完成：Δ1.00 s、`seq=0x20261111`，`logs/ch20-tcp-rto.log`                    |
| R1.3 | 双方 FIN 后板侧进入 TIME_WAIT，60 s 后 CLOSED              | 已完成：`TIME_WAIT entered` → `CLOSED` 实测 60.12 s，`logs/ch20-tcp-conn.log` |
| R1.4 | `net-wire` 用 Conn 而不是手写握手；日志进 matrix           | 已完成：`s31-firmware/logs/e2e-net-wire-boot.log`，matrix 4b/W3               |

R1 的四个判据都是**板侧日志 + 主机侧证据**成对出现（主机 socket 日志或
iptables `pkts` 计数），没有一条只靠主机单测。当前进度在 **R2**。

## R2：传输与服务

| 项    | 内容                                | 前置        |
| ----- | ----------------------------------- | ----------- |
| R2.1a | ch21 多段在途 + cwnd 曲线（无丢包） | R1          |
| R2.1b | ch21 注入丢包 → 快重传 / cwnd 减半  | R2.1a       |
| R2.2  | ch22 socket/事件循环接真实链路      | R1          |
| R2.3  | ch23 TLS 握手 + HTTPS GET           | R2.2        |
| R2.4  | ch24 MQTT 连接 / OTA 下载写 flash   | R2.3 + ch09 |

**进度（2026-11-15）**：第一步已完成——`s31-firmware` 的 `net-tcp` 落地有界多段在途
（8 槽队列、只重传队首、Karn 按 flight 复位、主机用例 27→32，板级 `net` profile
`net_tcp` 11/11）；`ch21-cwnd-emac-lab` 已完成真链路数据面：64 KiB、`mismatches=0`、
`cwnd` 1→45 MSS、板侧 1.87 MB/s（`logs/ch21-cwnd.log`）。剩下 R2.1b（注入丢包看锯齿）。

### R2.1a 的硬前置：`Conn` 现在是单段模型

`tcp.Conn` 只有一个 `unacked_len` 和一个计时器，cwnd 想长过 1 MSS 就必须先有
**多段在途**。落点固定为 **`s31-firmware/components/net-tcp/src/tcp.zig`**（生产唯一
开发地），不是 lab 副本：

1. `net-tcp` 加多段发送队列（有界 8 段）+ `inFlight()`，`sendData(len, window_cap)`
   只接受调用方（`net-congestion` 的 `Cwnd`）放行的字节数；
2. 部分 ACK 释放队首、洞的前一段可重传、RTO 只重传最老未确认段；
3. 主机用例跟着涨（部分 ACK / 洞重传 / 逐段 RTO / 窗口为 0 时不发），同步
   `tests/baselines.json` 的 `net-tcp` 计数（现 27）；
4. lab `ch21-cwnd-emac-lab` 再从 `net-tcp` 拷快照（`diff` 只允许注释不同）。

判据按 `ch21 §21.11.1` 的第 4/5/6 条：cwnd 逐 RTT 增长、RTT 与 `ping` 同量级、
吞吐 ≈ `min(cwnd, rwnd) / RTT`。R2.1b 才加第 7 条（丢包），注入用已验证的
主机 **OUTPUT** 链 DROP + `pkts` 计数确认命中。

## R3：无线边界

| 项   | 内容                                         | 风险               |
| ---- | -------------------------------------------- | ------------------ |
| R3.1 | ch25 blob 边界：真实链接 `libnet80211/libpp` | ABI/内存/SRAM 窗口 |
| R3.2 | ch26 Wi-Fi 扫描/连接/WPA2/WPA3               | 需要真实 AP        |
| R3.3 | ch27 BLE / 802.15.4 字节路径                 | controller 二进制  |

## R4：生产门禁

| 项   | 内容                                                              |
| ---- | ----------------------------------------------------------------- |
| R4.1 | `net-wire` 从 opt-in 提升为发布前 board gate（host 预置脚本固化） |
| R4.2 | matrix E/W 行由生产日志自动更新                                   |
| R4.3 | 两段镜像窗口 / TLS+Wi-Fi 组合的容量门禁                           |

## 执行顺序

R1.1 → R1.3 → R1.2 → R1.4 → R2.1 → R2.2 → R2.3 → R2.4 → R3 → R4。
每个 R 项完成时：板侧日志进 `practice/zig-esp32-s31/logs/`，生产侧同步 `logs/`，
更新对应章节、README、BRINGUP/ matrix。
