# ch19-dhcp-dns-emac-lab：EMAC 上的真实 DHCP + DNS

> 所属章节：[[ch19-udp-dhcp-dns|第十九章：UDP、DHCP 与 DNS]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板（2026-11-15）**，DHCP 四步走通并完成一次 DNS A 查询。
>
> ```text
> dhcp: DISCOVER xid=0xa33779b9
> dhcp: OFFER ip=10.42.0.195 server=10.42.0.1
> dhcp: ACK ip=10.42.0.195 mask=255.255.255.0 gw=10.42.0.1 dns=10.42.0.1
> arp: dns server mac learned
> dns: query example.com sent
> dns: example.com -> 172.66.147.243 ttl=38
> ```
>
> 主机 dnsmasq 租约文件同时出现：
>
> ```text
> 1794677971 02:00:00:00:18:02 10.42.0.195 * *
> ```
>
> 完整串口日志：`../logs/ch19-dhcp-dns.log`。

## 拓扑与前置

| 端               | 地址                                | 说明                                                               |
| ---------------- | ----------------------------------- | ------------------------------------------------------------------ |
| 主机 `enp0s31f6` | `10.42.0.1/24`                      | NetworkManager `ipv4.method=shared`，dnsmasq 提供 DHCP(67)/DNS(53) |
| 板子             | DHCP 动态获取（本次 `10.42.0.195`） | MAC `02:00:00:00:18:02`                                            |

NixOS 默认 `nixos-fw` 只放行 SSH/ICMP，**必须临时放行 UDP 67/53**（测试后删除）：

```bash
sudo iptables -I INPUT 1 -i enp0s31f6 -p udp --dport 67 -j ACCEPT
sudo iptables -I INPUT 2 -i enp0s31f6 -p udp --dport 53 -j ACCEPT
# 测试结束：
# sudo iptables -D INPUT -i enp0s31f6 -p udp --dport 67 -j ACCEPT
# sudo iptables -D INPUT -i enp0s31f6 -p udp --dport 53 -j ACCEPT
```

## 复现

```bash
cd practice/zig-esp32-s31/ch19-dhcp-dns-emac-lab
env -u LD_LIBRARY_PATH zig build \
  -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
. /tmp/idfenv.sh
python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
  --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1
```

板侧按 1 Hz 推进 DHCP 状态机：DISCOVER/OFFER/REQUEST/ACK；拿到租约后主动
ARP 解析 DNS 服务器，再发 `example.com` 的 A 查询。若 10 s 内 DHCP 无响应，
会退回静态 `10.42.0.240/24` 仅用于 DNS/ARP 调试（日志会打印 `static fallback`）。

## 做什么 / 不做什么

- 只做 DHCP 客户端与一次 DNS A 查询；不做续租/NAK 重试的板级长跑（状态机逻辑
  由主机测试覆盖），不做 TCP、HTTP。
- 链路层是 ch17 驱动快照（含 APM、YT8531 RGMII delay、IDF MDIO 顺序），
  协议层来自 ch19 的 `udp/dhcp/dns` 模块。
- DHCP 帧按 RFC 2131 补到 300 字节；OFFER/ACK 不按本机 IP 过滤（此时还没有地址）。

## 文件表

| 路径                                           | 角色                                  | 代码浏览                                                                       |
| ---------------------------------------------- | ------------------------------------- | ------------------------------------------------------------------------------ |
| `src/main.zig`                                 | bring-up + DHCP/DNS 状态循环          | [查看](/static/code/#/zig-esp32-s31/ch19-dhcp-dns-emac-lab/src/main.zig)       |
| `src/emac.zig`                                 | EMAC 驱动（ch17 快照 + `rxPollCopy`） | [查看](/static/code/#/zig-esp32-s31/ch19-dhcp-dns-emac-lab/src/emac.zig)       |
| `src/dhcp.zig` / `src/udp.zig` / `src/dns.zig` | 报文编解码与状态机                    | [查看](/static/code/#/zig-esp32-s31/ch19-dhcp-dns-emac-lab/src/dhcp.zig)       |
| `src/host_tests.zig`                           | 主机侧单测入口（138 用例）            | [查看](/static/code/#/zig-esp32-s31/ch19-dhcp-dns-emac-lab/src/host_tests.zig) |

## 验收判据

- [x] `zig build` 退出 0；`elf2image` 两个 flash 段
- [x] `zig build test` **138/138** 通过
- [x] 板侧 `dhcp: OFFER` / `dhcp: ACK`，地址 `10.42.0.195`
- [x] 板侧 `dns: example.com -> 172.66.147.243`（ttl=38，归档日志同次运行）
- [x] 主机 dnsmasq 租约文件出现板子 MAC 与租约 IP
