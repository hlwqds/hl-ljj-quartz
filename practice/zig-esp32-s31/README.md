# Zig × ESP32-S31 实验套件

对应系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]
构建契约：[SPEC.md](SPEC.md)

本目录是系列章节的可构建工程集合。当前第 1–28 章的工程已落地；ch01–ch06、ch09–ch27 已在 ESP32-S31 CoreBoard 上实测（ch07/ch08/ch12 为部分通过（ch17 已打通 MDIO/PHY/APLL/link/TX/RX 与线上 TX），详见 `BRINGUP-2026-11-12.md`）。ch28 是 28A 收官工程，已在 CoreBoard 上编译、烧录并跑完 12 条板侧判据（"ch28 未验证"的旧说法作废）。

## 工程清单

| 工程                                   | 所属章节                                                                             | 模板                                                                 | 状态                                                                                                         | 入口                                                                            |
| -------------------------------------- | ------------------------------------------------------------------------------------ | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------- | ---------------------------------------- |
| `ch01-board-id`                        | [[ch01-goal-boundary-hardware\|第一章：目标、边界与硬件鉴定]]                        | 无（主机侧清单）                                                     | 真机通过                                                                                                     | [README](ch01-board-id/README.md)                                               |
| `ch02-hello`                           | [[ch02-toolchain-first-image\|第二章：工具链与第一个可烧录镜像]]                     | A（IDF 托管 Zig 静态库）                                             | 真机通过                                                                                                     | [README](ch02-hello/README.md)                                                  |
| `ch03-image-inspect`                   | [[ch03-boot-image-partition\|第三章：启动链、镜像格式与分区]]                        | 主机（Zig 解析器）                                                   | 真机对拍通过                                                                                                 | [README](ch03-image-inspect/README.md)                                          |
| `ch04-linker-layout`                   | [[ch04-linker-memory-layout\|第四章：链接脚本与内存布局]]                            | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch04-linker-layout/README.md)                                          |
| `ch05-clock-reset-wdt`                 | [[ch05-clock-reset-watchdog\|第五章：时钟、复位与看门狗]]                            | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch05-clock-reset-wdt/README.md)                                        |
| `ch06-gpio-uart-log`                   | [[ch06-gpio-uart-logging-panic\|第六章：GPIO、UART、日志与 panic]]                   | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch06-gpio-uart-log/README.md)                                          |
| `ch07-interrupts-clic`                 | [[ch07-interrupts-exceptions-clic\|第七章：中断、异常与 CLIC]]                       | B（纯 Zig ELF + IDF bootloader）                                     | 部分实测（中断未投递）                                                                                       | [README](ch07-interrupts-clic/README.md)                                        |
| `ch08-timers-dma`                      | [[ch08-timers-dma-precision\|第八章：定时器、DMA 与精确时序]]                        | B（纯 Zig ELF + IDF bootloader）                                     | 部分实测（DMA 不匹配）                                                                                       | [README](ch08-timers-dma/README.md)                                             |
| `ch09-flash-partition-nvs`             | [[ch09-spi-flash-partition-nvs\|第九章：SPI Flash、分区与 NVS 存储]]                 | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch09-flash-partition-nvs/README.md)                                    |
| `ch10-context-switch-scheduler`        | [[ch10-context-switch-cooperative-scheduler\|第十章：上下文切换与协作调度]]          | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch10-context-switch-scheduler/README.md)                               |
| `ch11-preemptive-scheduler`            | [[ch11-preemptive-scheduler-tcb-tick\|第十一章：抢占调度、TCB 与 tick]]              | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch11-preemptive-scheduler/README.md)                                   |
| `ch12-sync-primitives-ipc`             | [[ch12-sync-primitives-ipc\|第十二章：同步原语与 IPC]]                               | B（纯 Zig ELF + IDF bootloader）                                     | 部分实测（pi 阶段未跑完）                                                                                    | [README](ch12-sync-primitives-ipc/README.md)                                    |
| `ch13-heap-stack-caps`                 | [[ch13-heap-stack-caps\|第十三章：堆、栈保护与内存 caps]]                            | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch13-heap-stack-caps/README.md)                                        |
| `ch14-dual-core-smp-ipi`               | [[ch14-dual-core-smp-ipi\|第十四章：双核 SMP 与 IPI]]                                | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过                                                                                                     | [README](ch14-dual-core-smp-ipi/README.md)                                      |
| `ch15-observability-testing-stability` | [[ch15-observability-testing-stability\|第十五章：可观测性、测试与稳定性]]           | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过（8/8）                                                                                              | [README](ch15-observability-testing-stability/README.md)                        |
| `ch16-stack-architecture-zero-copy`    | [[ch16-stack-architecture-zero-copy\|第十六章：协议栈架构、缓冲与零拷贝]]            | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过（主机 55 测试 + 板侧自检）                                                                          | [README](ch16-stack-architecture-zero-copy/README.md)                           |
| `ch17-ethernet-mac-phy-driver`         | [[ch17-ethernet-mac-phy-driver\|第十七章：以太网 MAC/PHY 驱动]]                      | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过（MDIO/PHY/APLL/link/TX/RX/线上 TX）                                                                 | [README](ch17-ethernet-mac-phy-driver/README.md)                                |
| `ch18-ipv4-icmp-arp-routing`           | [[ch18-ipv4-icmp-arp-routing\|第十八章：IPv4、ICMP、ARP 与路由]]                     | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过（宿主 70 测试 + 板侧 13 项自检）                                                                    | [README](ch18-ipv4-icmp-arp-routing/README.md)                                  |
| `ch18-ping-emac-lab`                   | [[ch18-ipv4-icmp-arp-routing\|第十八章：IPv4、ICMP、ARP 与路由]]（联调）             | B（纯 Zig ELF + IDF bootloader）                                     | **真机 ping 通过**（主机 4/4，板侧 ARP+ICMP）                                                                | [README](ch18-ping-emac-lab/README.md)                                          |
| `ch19-udp-dhcp-dns`                    | [[ch19-udp-dhcp-dns\|第十九章：UDP、DHCP 与 DNS]]                                    | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过（宿主 49 测试 + 板侧 14 项自检）                                                                    | [README](ch19-udp-dhcp-dns/README.md)                                           |
| `ch19-dhcp-dns-emac-lab`               | [[ch19-udp-dhcp-dns\|第十九章：UDP、DHCP 与 DNS]]（联调）                            | B（纯 Zig ELF + IDF bootloader）                                     | **真机 DHCP+DNS 通过**（租约 10.42.0.195，A 查询成功）                                                       | [README](ch19-dhcp-dns-emac-lab/README.md)                                      |
| `ch20-tcp-state-machine`               | [[ch20-tcp-state-machine-reliable-delivery\|第二十章：TCP 状态机与可靠传输]]         | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 27 测试 + 板侧 11 项，注入路径；真链路见 emac-lab）                                       | [README](ch20-tcp-state-machine/README.md)                                      |
| `ch20-tcp-handshake-emac-lab`          | [[ch20-tcp-state-machine-reliable-delivery\|第二十章：TCP 状态机与可靠传输]]（联调） | B（纯 Zig ELF + IDF bootloader）                                     | **真机 `tcp.Conn` 通过**（握手→FIN→TIME_WAIT 60 s；丢 SYN-ACK 1 s 重传）                                     | [README](ch20-tcp-handshake-emac-lab/README.md)                                 |
| `ch21-tcp-congestion`                  | [[ch21-tcp-congestion-throughput\|第二十一章：TCP 拥塞控制与吞吐]]                   | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 21 测试 + 板侧 10 项，仿真非真链路）                                                      | [README](ch21-tcp-congestion/README.md)                                         |
| `ch21-cwnd-emac-lab`                   | [[ch21-tcp-congestion-throughput\|第二十一章：拥塞控制与吞吐]]（联调）               | B（纯 Zig ELF + IDF bootloader）                                     | **真机数据面通过**（64 KiB 逐字节校验、cwnd 1→45 MSS、2.80 MB/s）                                            | [README](ch21-cwnd-emac-lab/README.md)                                          |
| `ch22-socket-emac-lab`                 | [[ch22-socket-api-event-loop                                                         | 第二十二章：socket API 与事件循环]]（联调）                          | B（纯 Zig ELF + IDF bootloader）                                                                             | **真机通过**（服务端 listen/accept，socket API 发 64 KiB，主机 `mismatches=0`） | [README](ch22-socket-emac-lab/README.md) |
| `ch23-tls-emac-lab`                    | [[ch23-tls-http                                                                      | 第二十三章：TLS 与 HTTP]]（联调） · B（纯 Zig ELF + IDF bootloader） | **真机通过**（TLS 1.3 + PIN **与链信任**两种模式 + GET ~3.9 KB；密钥与 keylog 一致；有效期因无时钟标注未验） | [README](ch23-tls-emac-lab/README.md)                                           |
| `ch22-socket-api-event-loop`           | [[ch22-socket-api-event-loop\|第二十二章：Socket API 与事件循环]]                    | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 28 测试 + 板侧 12 项，注入路径）                                                          | [README](ch22-socket-api-event-loop/README.md)                                  |
| `ch23-tls-http`                        | [[ch23-tls-http\|第二十三章：TLS 记录层与 HTTP/1.1]]                                 | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 32 测试 + 板侧 13 项，KAT 离线）                                                          | [README](ch23-tls-http/README.md)                                               |
| `ch24-mqtt-ota-application-protocols`  | [[ch24-mqtt-ota-application-protocols\|第二十四章：MQTT 3.1.1 与 OTA 应用协议]]      | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 27 测试 + 板侧 13 项，KAT 离线）                                                          | [README](ch24-mqtt-ota-application-protocols/README.md)                         |
| `ch25-wifi-blob-boundary`              | [[ch25-wifi-blob-boundary\|第二十五章：Wi-Fi blob 边界与 ABI 垫片]]                  | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 15 测试 + 板侧 13 项，stub 垫片）                                                         | [README](ch25-wifi-blob-boundary/README.md)                                     |
| `ch26-wifi-connection-wpa2-wpa3`       | [[ch26-wifi-connection-wpa2-wpa3\|第二十六章：Wi-Fi 连接管理（WPA2/WPA3）]]          | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 20 测试 + 板侧 13 项，握手向量离线）                                                      | [README](ch26-wifi-connection-wpa2-wpa3/README.md)                              |
| `ch27-ble-802154-boundary`             | [[ch27-ble-802154-boundary\|第二十七章：BLE / 802.15.4 边界]]                        | B（纯 Zig ELF + IDF bootloader）                                     | 板侧自检通过（宿主 20 测试 + 板侧 12 项，字节路径）                                                          | [README](ch27-ble-802154-boundary/README.md)                                    |
| `ch28-bootstrap-power-performance`     | [[ch28-bootstrap-power-performance\|第二十八章：自举、功耗、性能与综合项目]]         | B（纯 Zig ELF + IDF bootloader）                                     | 真机通过（宿主 14 测试 + 板侧 12 项，28A 模型）                                                              | [README](ch28-bootstrap-power-performance/README.md)                            |

## 快速入口

1. **板卡鉴定与 16 MB 全片备份**：按 [`ch01-board-id/README.md`](ch01-board-id/README.md) 执行
   `chip-id` / `flash-id` / `read-mac` / `read-flash`，把原始输出与 SHA-256 记进
   `board-id.md`。只读阶段，不做任何写操作。
2. **第一个可烧录镜像**：按 [`ch02-hello/README.md`](ch02-hello/README.md) 构建、烧录、
   监视。IDF v6.1 的 `esp32s31` 是 **preview target**，统一用：

   ```bash
   idf.py --preview set-target esp32s31
   idf.py build
   idf.py -p <PORT> flash monitor
   ```

   `--preview` 是 `idf.py` 的全局选项，必须放在子命令之前；v6.1 正式版转正后可省略。
   本仓已有 S31 实机基线：[[onvif-deep-dive|ONVIF 深度解析系列]]的
   [[ch11-esp32s31-lab-plan|第十一章]]与 `practice/onvif-labs/SPEC.md`。

3. **镜像/分区解析（主机侧）**：进入 `ch03-image-inspect/`，用
   `zig build run -- <app.bin|partition-table.bin>` 读取字段；与 `esptool image-info`
   的对拍待真机镜像。
4. **形态 B（纯 Zig ELF + IDF bootloader）**：进入 `ch04-linker-layout/`，按 README
   先 `zig build`，再 `esptool elf2image`，最后 `sh tools/flash.sh <PORT>`；`app_desc`
   必须位于段 #0 开头，烧录前确认 `flash_args` 已生成。

5. **各章 lab 的主机测试**：每章的 lab 都是独立工程，有自己的 `test` step。
   生产仓的 `check-all.sh` 只覆盖自己那一边，所以这里单独有门禁：

   ```bash
   scripts/check-lab-tests.sh            # 跑全部并与基线比对（CI 的 lab-tests job 跑的就是它）
   scripts/check-lab-tests.sh --update   # 新增用例后重写 practice/zig-esp32-s31/lab-tests-baseline.json
   ```

   基线是 `lab-tests-baseline.json`（逐工程计数）：**少一条即失败，多一条要求显式 `--update`**，
   否则新用例不会被门禁保护。手工逐章跑（排查用）：

   ```bash
   for b in */build.zig; do
     d=$(dirname "$b")
     grep -q 'step("test"' "$b" || continue
     ( cd "$d" && zig build test --summary all --cache-dir "/tmp/labt-$d" ) || echo "FAIL $d"
   done
   ```

   两个细节都会让"跑过"变成假象，必须照抄：
   **① `--summary all`** 才会打印用例数（不加时命中缓存只显示 `run test cached`，**看起来像没跑**）；
   **② 独立 `--cache-dir`** 强制真正执行，否则缓存命中同样不给计数。

   2026-11-18 校验和快路径落地后全量实测：**20 个带 `test` step 的工程、1315 项用例、0 失败**
   （ch15 10 · ch16 55 · ch17 21 · ch18 70 · ch18-ping 90 · ch19 138 · ch19-udp 49 ·
   ch20-handshake 116 · ch20-tcp 27 · ch21-cwnd 152 · ch21-cong 21 · ch22-socket 28 ·
   ch22-emac 175 · ch23-tls 235 · ch23-http 32 · ch24 27 · ch25 15 · ch26 20 · ch27 20 · ch28 14）。

## 约定

- **只提交源码**：`.zig`、`.c`、`.h`、`CMakeLists.txt`、`sdkconfig.defaults`、链接脚本、
  `README.md`、真实 `run.log`。生成物（`.zig-cache/`、`zig-out/`、`build*/`、
  `managed_components/`、`sdkconfig`）由仓库 `.gitignore` 统一忽略。
- **不伪造日志**：尚未上机的工程没有 `run.log`，README 写“run.log 待真机回填”；真机跑通
  后回填原始串口输出，超 1 MB 按 SPEC §6 截断。
- **不引入 managed component**：依赖只允许 IDF 树内组件或本仓相对路径。
- **代码浏览**：收录规则已在 `scripts/gen-code-site.mjs` 登记；code-site 当前覆盖 ch01–ch27，
  正文里对应 `/static/code/#/zig-esp32-s31/<工程>/<文件>` 深链可用。ch28 按用户要求不做
  highlighted/code-site，其章节与 README 改用 GitHub 源链。

## 状态

| 项                 | 状态                                                                                                                                                                         |
| ------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 第 1–28 章正文     | 已落地；ch01–ch06/ch09–ch11/ch13–ch16/ch18/ch19/ch17 真机通过，ch07/ch08/ch12 部分通过，ch20–ch27 板侧自检通过（非真链路），ch28 已编译/烧录并通过 12 条板侧判据（28A 模型） |
| ch01-board-id      | 命令清单与记录模板已落地；实机输出待回填                                                                                                                                     |
| ch02-hello         | 模板 A 工程已落地；真机 `hello s31` + 每秒 `tick` 通过                                                                                                                       |
| ch03-image-inspect | 与 `esptool image-info` 逐字段对拍通过（186 832 B 镜像）                                                                                                                     |
| ch04–ch28          | 模板 B 工程已落地；状态见上表（部分通过项：ch07 中断、ch08 DMA、ch12 pi 阶段、ch17 TX/RX DMA（MDIO/PHY/link 已通））                                                         |
| `run.log`          | 均未生成（不伪造；真机回填）                                                                                                                                                 |
