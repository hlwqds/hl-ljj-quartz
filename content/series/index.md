---
title: 📚 系列总览
---

全站共 33 个系列、约 848 章。每个系列有独立索引页，从那里进入线性阅读；散记不入系列，保持花园平铺（见首页）。

## 网络小知识（日更）

| 系列                           | 章  | 主题                                                                    |
| ------------------------------ | --- | ----------------------------------------------------------------------- |
| [[wifi-basics\|WiFi 小白系列]] | 10  | 每天一个网络小知识：5 分钟一篇的小白科普，WiFi 是第一棒（第二轮连载中） |

## 嵌入式与 RTOS

| 系列                                               | 章    | 主题                                                                                 |
| -------------------------------------------------- | ----- | ------------------------------------------------------------------------------------ |
| [[freertos-deep-dive\|FreeRTOS 深度解析]]          | 24    | ESP32 上的 RTOS 内核源码级走读：调度、IPC、端口层、双核 SMP                          |
| [[lwip-deep-dive\|lwIP 深度解析]]                  | 24    | RTOS 上的网络协议栈：pbuf、TCP 状态机、邮箱模型，全部 QEMU 实测                      |
| [[embedded-basics\|嵌入式硬件基础]]                | 12    | STM32+GD32 双架构：裸机启动、外设、总线协议（无板先行版）                            |
| [[esp32-s3-box-3\|ESP32-S3-BOX-3 工程实战]]        | 20    | 真机全栈：从点灯到语音识别的完整项目线                                               |
| [[zig-esp32-s31\|Zig × ESP32-S31 全栈开发]]        | 28/28 | 用 Zig 重写应用、TCP/IP 与 RTOS：RISC-V 双核、CLIC、EMAC、Wi-Fi / BLE 真实链路与共存 |
| [[f429-lab\|F429 裸机实验室]]                      | 28    | 从寄存器到 RTOS 的对照之路（含硬件支线）                                             |
| [[wifi-coproc\|F429 × Korvo-1 WiFi 协处理器]]      | 10    | SPI 供网实战：帧协议→socket 代理→对照 ESP-Hosted                                     |
| [[wifi-rf-hw\|WiFi 射频硬件入门]]                  | 18    | 写给软件工程师的射频课                                                               |
| [[wifi-airtime\|WiFi 空口调度实战]]                | 8     | 图传争抢解剖：DCF/测量/聚合/WMM/ATF/pacing                                           |
| [[wifi-hw-debug\|WiFi 硬件调试实战]]               | 12    | 射频入门续作：空口抓包、连不上/掉线/吞吐案例、功耗与认证预测试                       |
| [[ble-debug\|蓝牙调试实战]]                        | 12    | BLE 为主：广播/连接/GATT 抓包、掉线/吞吐/功耗案例、认证预测试                        |
| [[thread-debug\|Thread 调试实战]]                  | 12    | 802.15.4 抓包、OpenThread 组网/BR 外网、SED 低功耗与 Matter 配网                     |
| [[radio-coexist\|无线共存调试实战]]                | 8     | 收官篇：WiFi×蓝牙×Thread 同板，频谱/片上/网络三层共存调试                            |
| [[rpi-lab\|树莓派实验室]]                          | 8     | 仪器、对端与 Linux 反向解剖                                                          |
| [[linux-driver-deep-dive\|Linux 设备驱动开发详解]] | 2     | 通用 OS 里的驱动世界（连载中）                                                       |

## 内核与传输协议

| 系列                                                | 章  | 主题                                                       |
| --------------------------------------------------- | --- | ---------------------------------------------------------- |
| [[kernel-protocol-stack-deep-dive\|内核网络协议栈]] | 45  | Linux 内核协议栈全景                                       |
| [[quic-deep-dive\|QUIC]]                            | 49  | QUIC 协议深度探索                                          |
| [[srv6-deep-dive\|SRv6]]                            | 45  | SRv6 与流量工程                                            |
| [[vpn-deep-dive\|VPN 与翻墙技术]]                   | 50  | 隧道协议全家桶                                             |
| [[rdma-deep-dive\|RDMA]]                            | 52  | RDMA 深度探索                                              |
| [[p2p-deep-dive\|P2P 网络深度解析]]                 | 10  | 对等网络由浅入深：NAT 穿透、DHT、BitTorrent、WebRTC        |
| [[onvif-deep-dive\|ONVIF 协议深度解析]]             | 10  | 网络视频设备通用语言：WS-Discovery/SOAP/RTSP 取流          |
| [[diy-vpn\|手写 VPN]]                               | 10  | 亲手造轮子：明文隧道→ChaCha20→TUN mini-VPN，对照 WireGuard |

## 高性能数据面

| 系列                         | 章  | 主题               |
| ---------------------------- | --- | ------------------ |
| [[dpdk-deep-dive\|DPDK]]     | 77  | DPDK 2026 深度探索 |
| [[ebpf-deep-dive\|eBPF]]     | 52  | eBPF 2026 深度探索 |
| [[vpp-deep-dive\|VPP]]       | 41  | VPP 深入探索       |
| [[p4-deep-dive\|P4]]         | 46  | 可编程数据面       |
| [[cilium-deep-dive\|Cilium]] | 46  | 云原生网络         |

## 流量安全与观测

| 系列                             | 章  | 主题             |
| -------------------------------- | --- | ---------------- |
| [[suricata-deep-dive\|Suricata]] | 45  | IDS/IPS 深度探索 |
| [[zeek-deep-dive\|Zeek]]         | 45  | 网络分析框架     |

## AI 与工具

| 系列                                                    | 章  | 主题                                                             |
| ------------------------------------------------------- | --- | ---------------------------------------------------------------- |
| [[pi-agent-deep-dive\|Pi Agent]]                        | 5   | AI Agent 深度探索（连载中）                                      |
| [[harness-engineering-deep-dive\|Agent Harness 工程化]] | 10  | awesome-harness-engineering 精读：上下文、工具、验证、沙箱与运维 |
