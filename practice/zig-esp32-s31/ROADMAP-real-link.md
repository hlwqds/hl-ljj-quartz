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

| 项   | 内容                                     | 前置        |
| ---- | ---------------------------------------- | ----------- |
| R2.1 | ch21 拥塞控制实测（cwnd 曲线、丢包恢复） | R1          |
| R2.2 | ch22 socket/事件循环接真实链路           | R1          |
| R2.3 | ch23 TLS 握手 + HTTPS GET                | R2.2        |
| R2.4 | ch24 MQTT 连接 / OTA 下载写 flash        | R2.3 + ch09 |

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
