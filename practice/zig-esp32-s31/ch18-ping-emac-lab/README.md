# ch18-ping-emac-lab：EMAC 上的真实 ARP/ICMP ping

> 所属章节：[[ch18-ipv4-icmp-arp-routing|第十八章：IPv4、ICMP、ARP 与路由]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板（2026-11-14）**，主机 `ping -c 4 10.42.0.240` **4/4 收到**。
>
> ```text
> 64 bytes from 10.42.0.240: icmp_seq=1 ttl=64 time=1178 ms
> 64 bytes from 10.42.0.240: icmp_seq=2 ttl=64 time=148 ms
> 64 bytes from 10.42.0.240: icmp_seq=3 ttl=64 time=0.247 ms
> 64 bytes from 10.42.0.240: icmp_seq=4 ttl=64 time=0.229 ms
> 4 packets transmitted, 4 received, 0% packet loss
> ```
>
> 板侧日志（`../logs/ch18-ping.log`）：
>
> ```text
> link: t=2600ms bmsr=0x796d link=1 ssr=0xbc40 speed_bits=2
> ip: 10.42.0.240/24
> ping: ready (answer ARP + ICMP echo)
> arp: reply to c8:53:09:d0:6d:85
> icmp: echo reply -> 10.42.0.1   ×4
> ```

## 拓扑

| 端               | 地址             | 说明                                                 |
| ---------------- | ---------------- | ---------------------------------------------------- |
| 主机 `enp0s31f6` | `10.42.0.1/24`   | 直连，1000M/full                                     |
| 板子             | `10.42.0.240/24` | 静态地址，MAC `02:00:00:00:18:02`                    |
| PHY              | Motorcomm YT8531 | MDC=GPIO5、MDIO=GPIO6、PHY_RST=GPIO7、RGMII=GPIO8–19 |

## 复现

```bash
cd practice/zig-esp32-s31/ch18-ping-emac-lab
env -u LD_LIBRARY_PATH zig build \
  -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
. /tmp/idfenv.sh   # 或先 source 你的 ESP-IDF 导出脚本
python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
  --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1
ping -c 4 10.42.0.240
```

> 需先在 `idf-bootstrap/` 里完成一次 IDF 构建，`tools/flash.sh` 会从
> `build/flash_args` 读取 bootloader/分区表偏移。

## 做什么 / 不做什么

- 只回应**发往 10.42.0.240** 的 ARP 请求与 ICMP echo 请求；不做路由、DHCP、
  TCP、分片（收到分片直接忽略）。
- 链路层是 ch17 的驱动快照（`src/emac.zig` = ch17 当前实现 + `rxPollCopy`）；
  协议逻辑来自 `ch18-ipv4-icmp-arp-routing` 的 `inet/ipv4/icmp/arp` 模块。
- 启动时先做 ch17 的完整 bring-up（APM、APLL 125 MHz、YT8531 RGMII delay、
  autoneg、MDIO、描述符环），link up 后等 1 s 再进入应答循环——这 1 s 是
  取证用的去竞争等待，不是协议要求。
- 首帧前不发送任何帧；主机 ping 的 ARP 请求由板子应答，随后 ICMP echo 回包。

## 文件表

| 路径                                            | 角色                                  | 代码浏览                                                                   |
| ----------------------------------------------- | ------------------------------------- | -------------------------------------------------------------------------- |
| `src/main.zig`                                  | bring-up + ARP/ICMP 应答循环          | [查看](/static/code/#/zig-esp32-s31/ch18-ping-emac-lab/src/main.zig)       |
| `src/emac.zig`                                  | EMAC 驱动（ch17 快照 + `rxPollCopy`） | [查看](/static/code/#/zig-esp32-s31/ch18-ping-emac-lab/src/emac.zig)       |
| `src/ipv4.zig` / `src/icmp.zig` / `src/arp.zig` | 协议编解码与校验                      | [查看](/static/code/#/zig-esp32-s31/ch18-ping-emac-lab/src/ipv4.zig)       |
| `src/host_tests.zig`                            | 主机侧单测入口（驱动 + 协议）         | [查看](/static/code/#/zig-esp32-s31/ch18-ping-emac-lab/src/host_tests.zig) |
| `tools/flash.sh`                                | 按 `flash_args` 烧录                  | [查看](/static/code/#/zig-esp32-s31/ch18-ping-emac-lab/tools/flash.sh)     |

## 验收判据

- [x] `zig build` 退出 0；`elf2image` 两个 flash 段
- [x] `zig build test` 90/90 全绿（驱动 + 协议）
- [x] 板侧 `link=1`、`speed_bits=2`（1000M）
- [x] 主机 `ping -c 4` 4/4 收到；`ping -s 1000` 2/2
- [x] 板侧日志出现 `arp: reply` 与 4 条 `icmp: echo reply`

> 本章正文的“板侧不驱动网卡”说的是原 `ch18-ipv4-icmp-arp-routing` 自检工程；
> 本工程是 18.11 跨工程联调的实际交付，二者边界不同。
