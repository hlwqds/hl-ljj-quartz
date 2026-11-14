# ch20-tcp-handshake-emac-lab：EMAC 上的真实 TCP 三次握手

> 所属章节：[[ch20-tcp-state-machine-reliable-delivery|第二十章：TCP 状态机与可靠传输]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板（2026-11-15）**，真实三次握手完成，随后 RST 关闭。
>
> ```text
> tcp: connect 10.42.0.1:9000 from :40000
> arp: host mac learned
> tcp: SYN sent
> tcp: SYN-ACK seq=0x0e2c7237 ack=0x20261112
> tcp: ESTABLISHED
> tcp: RST sent
> ```
>
> 主机侧 Python 监听器同时记录：
>
> ```text
> accepted ('10.42.0.240', 40000)
> recv-timeout [Errno 104] Connection reset by peer
> ```
>
> 日志：`../logs/ch20-tcp.log`、`../logs/ch20-tcp-host.log`。

## 拓扑

| 端               | 地址             | 说明                              |
| ---------------- | ---------------- | --------------------------------- |
| 主机 `enp0s31f6` | `10.42.0.1/24`   | 监听 TCP 9000                     |
| 板子             | `10.42.0.240/24` | 静态地址，MAC `02:00:00:00:20:01` |

NixOS `nixos-fw` 默认丢弃入站 TCP；测试前临时放行（测试后删除）：

```bash
sudo iptables -I INPUT 1 -i enp0s31f6 -p tcp --dport 9000 -j ACCEPT
# 测试结束：
# sudo iptables -D INPUT -i enp0s31f6 -p tcp --dport 9000 -j ACCEPT
```

## 复现

```bash
# 主机：任选一个监听器
python3 -m http.server 9000            # 或 nc -l 9000

cd practice/zig-esp32-s31/ch20-tcp-handshake-emac-lab
env -u LD_LIBRARY_PATH zig build \
  -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
. /tmp/idfenv.sh
python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
  --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1
```

板侧流程：静态 IP → ARP 解析主机 MAC → SYN（MSS=1460）→ 收 SYN-ACK →
回 ACK 进入 ESTABLISHED → 200 ms 后 RST。之后继续轮询，可重复观察。

## 做什么 / 不做什么

- 只做**主动打开的三次握手与 RST 关闭**；不传数据、不做重传/窗口/拥塞控制。
- 链路层是 ch17 驱动快照（APM、YT8531 RGMII delay、IDF MDIO 顺序），
  首帧前保留 1 s 去竞争等待。
- TCP 首部/选项/序列号算术复用 ch20 的 `tcp.zig`；校验和用 `checksum.zig`。

## 文件表

| 路径                               | 角色                                  | 代码浏览                                                                            |
| ---------------------------------- | ------------------------------------- | ----------------------------------------------------------------------------------- |
| `src/main.zig`                     | bring-up + ARP + TCP 握手             | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/main.zig)       |
| `src/emac.zig`                     | EMAC 驱动（ch17 快照 + `rxPollCopy`） | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/emac.zig)       |
| `src/tcp.zig` / `src/checksum.zig` | TCP 编解码、序列号、伪首部校验和      | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/tcp.zig)        |
| `src/host_tests.zig`               | 主机侧单测入口（116 用例）            | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/host_tests.zig) |

## 验收判据

- [x] `zig build` 退出 0；`elf2image` 两个 flash 段
- [x] `zig build test` **116/116** 通过
- [x] 板侧 `tcp: SYN-ACK` → `tcp: ESTABLISHED`
- [x] 主机监听器 `accept()` 到 `10.42.0.240:40000`
- [x] 板侧 `tcp: RST sent`，主机 recv 报 `Connection reset by peer`
