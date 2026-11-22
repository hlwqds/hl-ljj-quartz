# ch20-tcp-handshake-emac-lab：EMAC 上的真实 TCP 连接

> 所属章节：[[ch20-tcp-state-machine-reliable-delivery|第二十章：TCP 状态机与可靠传输]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板（2026-11-15）**。手写握手已换成 `tcp.Conn` 驱动：
> 真实 SYN/SYN-ACK/ACK → 主动 FIN → FIN_WAIT → TIME_WAIT → 60 s 后 CLOSED。
>
> ```text
> tcp: connect 10.42.0.1:9000 from :40000
> arp: host mac learned
> tcp: SYN sent
> tcp: state=SYN_SENT
> tcp: state=ESTABLISHED
> tcp: FIN sent
> tcp: state=FIN_WAIT_1
> tcp: state=FIN_WAIT_2
> tcp: state=TIME_WAIT
> tcp: TIME_WAIT entered
> tcp: state=CLOSED
> tcp: TIME_WAIT expired -> CLOSED
> ```
>
> `TIME_WAIT entered` → `expired` 实测间隔 **60.12 s**（`tcp.zig: TIME_WAIT_US = 60_000_000`）。
> 日志：`../logs/ch20-tcp-conn.log`、`../logs/ch20-tcp-conn-host.log`。
>
> 丢一个 SYN-ACK 的 RTO 证据（同序列号重传，间隔 1.00 s）：
>
> ```text
> tcp: SYN sent
> tcp: state=SYN_SENT
> tcp: retransmit state=SYN_SENT seq=0x20261111
> tcp: state=ESTABLISHED
> ```
>
> 日志：`../logs/ch20-tcp-rto.log`、`../logs/ch20-tcp-rto-host.log`。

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

RTO 测试要丢**出向**的 SYN-ACK——它在 `OUTPUT` 链，不在 `INPUT`
（`INPUT` 只看到板子发来的 SYN，`--sport 9000` 永远匹配不到）：

```bash
# 只丢第一个 SYN-ACK：limit 桶 1 分钟补 1 个令牌，丢掉一个后后续放行
sudo iptables -I OUTPUT 1 -o enp0s31f6 -p tcp --sport 9000 --dport 40000 \
  --tcp-flags SYN,ACK SYN,ACK -m limit --limit 1/minute --limit-burst 1 -j DROP
# 测试结束（参数必须与上面完全一致）：
# sudo iptables -D OUTPUT -o enp0s31f6 -p tcp --sport 9000 --dport 40000 \
#   --tcp-flags SYN,ACK SYN,ACK -m limit --limit 1/minute --limit-burst 1 -j DROP
```

验证规则确实命中：`sudo iptables -vnL OUTPUT --line-numbers` 的 `pkts` 列
必须从 0 涨到 1；停在 0 说明规则匹配的不是这台机器发出去的包。

## 复现

```bash
# 主机：accept 后读一次再关闭（下面这个就是实测用的脚本）
#   握手判据用任何监听器都行；TIME_WAIT 判据要求对端也发 FIN，
#   所以监听器必须在对端 FIN 后关闭连接。
python3 - <<'PY'
import socket
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 9000)); s.listen(1)
c, a = s.accept(); print("accepted", a, flush=True)
c.settimeout(2)
try: print("recv", c.recv(64).hex(), flush=True)
except Exception as e: print("recv-timeout", e, flush=True)
c.close()
PY

cd practice/zig-esp32-s31/ch20-tcp-handshake-emac-lab
env -u LD_LIBRARY_PATH zig build \
  -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
. /tmp/idfenv.sh
python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
  --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1
```

> [!note] 抓串口的时间预算
> 板子 ESTABLISHED 后 200 ms 发 FIN，对端随后 FIN → `TIME_WAIT` 起算 60 s。
> 只抓 8 s 只能看到握手；要看到 `tcp: TIME_WAIT expired -> CLOSED` 得抓 ≥65 s
> （本轮实测 72 s，`TIME_WAIT` 在 +4.2 s 进入、+64.3 s 退出）。

## 做什么 / 不做什么

- 板侧流程：静态 IP → ARP 解析主机 MAC → `conn.activeOpen` 发 SYN（MSS=1460）→
  收 SYN-ACK 后由 `Conn` 回 ACK 进入 ESTABLISHED → 200 ms 后 `conn.appClose`
  发 FIN → 双方 FIN 后 TIME_WAIT → 60 s 后 CLOSED 并 `halt`。
- 主循环每轮调 `conn.tick(now_us)`：RTO 到期就重传当前段（SYN / FIN），
  所以丢掉一个 SYN-ACK 会在 1.00 s 后用同一 ISS 重发。
- `main.zig` 只做三件事：把 `tcp.Action` 编成以太网帧、喂进来的段给
  `conn.onSegment`、打印状态迁移。状态机、序列号、RTO 全在 `tcp.zig`。
- 不传应用数据、不做窗口管理/SACK/拥塞控制。`Conn` 自己不阻塞：2MSL 到期是拿
  传入的 `now_us` 判的；但板子主循环实打实轮询了 60.12 s（日志里的间隔就是真实
  等待时间，不是把 60 秒“算”出来的）。
- 链路层是 ch17 驱动快照（APM、YT8531 RGMII delay、IDF MDIO 顺序），
  首帧前保留 1 s 去竞争等待。

## 文件表

| 路径                 | 角色                                   | 代码浏览                                                                            |
| -------------------- | -------------------------------------- | ----------------------------------------------------------------------------------- |
| `src/main.zig`       | bring-up + ARP + `Conn` 驱动的事件循环 | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/main.zig)       |
| `src/tcp.zig`        | 段编解码、序列号、状态机、RTO、重组    | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/tcp.zig)        |
| `src/checksum.zig`   | 伪首部校验和（TCP/UDP/IPv4）           | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/checksum.zig)   |
| `src/emac.zig`       | EMAC 驱动（ch17 快照 + `rxPollCopy`）  | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/emac.zig)       |
| `src/host_tests.zig` | 主机侧单测入口（116 用例）             | [查看](/static/code/#/zig-esp32-s31/ch20-tcp-handshake-emac-lab/src/host_tests.zig) |

## 验收判据

- [x] `zig build` 退出 0；`elf2image` 两个 flash 段
- [x] `zig build test` **116/116** 通过
- [x] 板侧状态序列 `SYN_SENT` → `ESTABLISHED` → `FIN_WAIT_1` →（`FIN_WAIT_2`）→
      `TIME_WAIT` → `CLOSED`。`FIN_WAIT_2` 是否出现取决于对端把「ACK 我方 FIN」和
      「自己的 FIN」放在一个段（合并则 `FIN_WAIT_1` 直达 `TIME_WAIT`，2026-11-20
      recheck 日志）还是分两段（2026-11-22 日志显示中间态），两条路径都符合 RFC 9293
- [x] 板侧打印 `tcp: TIME_WAIT entered` 与 `tcp: TIME_WAIT expired -> CLOSED`，
      两者实测间隔 60.12 s
- [x] 主机监听器 `accept()` 到 `10.42.0.240:40000`，随后 `recv` 读到 EOF（FIN，不是 RST）
- [x] 丢一个 SYN-ACK 后板侧打印
      `tcp: retransmit state=SYN_SENT seq=0x20261111`，1.00 s 后同序列号重传并进入
      `ESTABLISHED`
- [x] 对端 RST → 板侧同毫秒 `tcp: state=CLOSED`（无重传、不进 `TIME_WAIT`）：
      **不起监听器**让主机内核回 RST 即可，日志 `../logs/ch20-tcp-rst.log`
