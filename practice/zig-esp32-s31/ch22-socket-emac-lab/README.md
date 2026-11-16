# ch22-socket-emac-lab：把 socket 层接到真实链路上

> 所属章节：[[ch22-socket-api-event-loop|第二十二章：socket API 与事件循环]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板（2026-11-15，双向）**
>
> 板子是**服务端**（生产 socket 层 `Table.listen` + `accept`），主机作客户端连上来。
> 每轮两个方向都走一遍：主机先发 4096 B（板侧 `recv` 逐字节校验、窗口真的卡住对端），
> 然后板侧通过 `Socket.send` 发 64 KiB，主机逐字节校验。
>
> ```text
> # 板侧（logs/ch22-socket.log）
> ch22: listen :40000 (fd=0) iss=0x20262222 plan bytes=65536
> tcp: state=LISTEN
> arp: host mac learned
> tcp: SYN from :32796 seq=0x8f54af4a
> tcp: state=SYN_RCVD
> tcp: accepted fd=1
> tcp: state=ESTABLISHED
> ch22: rx window update free=256 rx_got=4096
> ch22: socket recv bytes=4096/4096 mismatches=0 again=16 rx_free_after=256
> ch22: socket complete bytes=65536 queued=65536 elapsed_us=48361 throughput_Bps=1355141
> ch22: FIN sent
> tcp: state=CLOSING
> tcp: state=TIME_WAIT
> ch22: halt state=TIME_WAIT mirrored=4096 drained=65536 skip_dup=0
> ```
>
> ```text
> # 主机（logs/ch22-socket-host.log）
> connected ('10.42.0.240', 40000) local=('10.42.0.1', 33192)
> sent=4096 elapsed_s=0.000
> received=65536 expected=65536 mismatches=0 rx_elapsed_s=0.102 rx_rate_Bps=642588 total_elapsed_s=2.344
> closed
> ```
>
> `mismatches=0` 才是判据：板侧“发完”和主机“收对”是两件事。

## 拓扑

| 端               | 地址             | 角色                             |
| ---------------- | ---------------- | -------------------------------- |
| 主机 `enp0s31f6` | `10.42.0.1/24`   | **客户端**：connect 板子并校验   |
| 板子             | `10.42.0.240/24` | **服务端**：`Table.listen` 40000 |

方向与 ch21 相反：ch21 的 `recv_bulk.py` 是监听器等别人连进来，这里必须主动 `connect`。

## 接线（本 lab 相对 ch21 的增量）

| 方向     | 做法                                                     | 为什么                                                                        |
| -------- | -------------------------------------------------------- | ----------------------------------------------------------------------------- |
| 线上真相 | `tcp.Conn`（`listen`/`onSegment`/`tick`/`appClose`）     | 它管 `snd_nxt/rcv_nxt/RTO/重传`                                               |
| API 表面 | 生产 `Table`/`Socket`（vendor 快照）                     | fd 表、`tx_buf/rx_buf`、EAGAIN、背压                                          |
| RX 镜像  | `wire.fromTcp(seg, Bases)` → `Table.deliver`             | 两套序号空间换算；`Bases` 取 `ISS + 1`                                        |
| RX 去重  | 只在 `rs.seq == mirrored` 时投递数据段                   | socket 层 `.data` 不校验 seq，重传段会重复入账                                |
| TX       | `Socket.txPeek` 线性化 → `frame.buildDataFrame(.bytes)`  | 环形缓冲折返时直接切会静默错位                                                |
| ACK      | `conn.snd_una` 推进多少就 `drainTx` 多少                 | `tx_buf` 是应用数据唯一副本，重传还要用                                       |
| 窗口     | `Socket.rxFree()`（握手阶段也按 `rx_cap`，不许给 65535） | 该层无接收背压；握手许诺大窗口会让主机灌爆 256 B 缓冲，之后既无重传也无法补齐 |
| 窗口更新 | 应用读走数据后 `Conn.windowUpdate()` 补一个纯 ACK        | TCP 窗口不会因 `recv` 自动变大；不补发，对端永远停在上次的 0 窗口上           |

握手窗口里有个**顺序陷阱**（踩过一次）：子 socket 要收到握手 ACK 才变 `established`，
而 `takeReady` 只出不 `established` 的子 socket。所以非 SYN 段必须先投给
`cfd orelse backlog[0]`（窥视不出队），否则“等 accept 才投递、等投递才 accept”互相等死。
现象是主机 `connect()` 成功但一个字节也收不到。

## 复现

```bash
# 1. 构建 + 转镜像
zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB --flash-freq 80m \
  -o zig-out/bin/app.bin zig-out/bin/app.elf

# 2. 烧录（需要 idf-bootstrap/ 里有一次 IDF 构建产出的 bootloader/分区表）
sh tools/flash.sh /dev/ttyUSB1

# 3. 抓串口（脚本自己复位板子；**必须先起抓取、再连客户端**，否则板侧日志里没有这次传输）
python3 tools/capture.py --port /dev/ttyUSB1 --seconds 25 --out ../logs/ch22-socket.log &
sleep 3            # 复位后 ~2.6–3.1 s 链路才起来
python3 tools/verify_client.py --send-bytes 4096 | tee ../logs/ch22-socket-host.log
wait
```

抓取与客户端必须**重叠**：`capture.py` 一到 `--seconds` 就退出，之后再 connect 就没人记板侧日志了。
反过来说，抓取进程运行期间**不能**跑 esptool（端口独占），所以烧录必须在第 2 步先做完。

`capture.py` 用 pyserial 的 DTR/RTS 复位时序，所以要与 esptool 串行使用。
本机没有一个“默认带 pyserial/esptool”的 python3，命令：

```bash
PY=/nix/store/xahxrjs30p3mw0a42bqg9ikgkikskw8m-python3-3.14.8/bin/python3.14
SP=/nix/store/nmvhanfnqjsxzpj01w9vksaj1f28kiy4-python3.14-pyserial-3.5/lib/python3.14/site-packages
env -u LD_LIBRARY_PATH PYTHONPATH=$SP $PY tools/capture.py ...
```

`env -u LD_LIBRARY_PATH` 是必需的：会话 shell 的 glibc/GUI 库路径会让 nix 的 esptool launcher
直接 `stack smashing detected`。

## 数字口径（2026-11-16 用当前驱动重跑）

`logs/ch22-socket{,-host}.log` 与 `logs/ch22-socket-loss{,-host}.log` 是**当前驱动**（含
`-Dserves` 顺序服务、控制段无条件镜像、游离段隔离）跑出来的：

| 场景          | 板侧吞吐                            | `again` | 窗口更新 | 主机侧                        |
| ------------- | ----------------------------------- | ------- | -------- | ----------------------------- |
| 单连接 64 KiB | 1 355 141 B/s（`elapsed_us=48361`） | 16      | 16 次    | `received=65536 mismatches=0` |
| `-Ddrop-tx=5` | 62 435 B/s（`elapsed_us=1049651`）  | 16      | 16 次    | `received=65536 mismatches=0` |

吞吐与 `again` 每次运行会有小幅波动（窗口 256 B × 16 轮 × 主机延迟 ACK）；引用时以日志为准，
不要把这些数字当成常量。丢包那轮 `rto_retries=1`（不是 2）——RTO 一次就把丢掉的段补上了。

## 真实 RST：对端强拆不进 TIME_WAIT（已实测）

FIN 与 RST 是两条完全不同的收尾路径：FIN 走 `CLOSING → TIME_WAIT`（2MSL 60 s），
RST 必须**立即**回 `CLOSED` 且不产生 TIME_WAIT。用 `SO_LINGER(l_onoff=1, l_linger=0)`
让主机内核直接发 RST：

```bash
python3 tools/rst_client.py --read 64          # 默认先发 4096 B 让 lab 进入发送阶段
```

板侧实测（`../logs/ch22-socket-rst.log`）：

```text
tcp: state=LISTEN
tcp: state=SYN_RCVD
tcp: state=ESTABLISHED
ch22: peer RST seq=0x91cf1b8f state_before=ESTABLISHED
tcp: state=CLOSED
ch22: peer RST -> closed mirrored=4096 drained=1024 sock_state=closed rx_len=0
```

主机侧（`../logs/ch22-socket-rst-host.log`）：

```text
connected ('10.42.0.240', 40000) local=('10.42.0.1', 52686)
sent=4096
read=64
rst sent
```

判据：日志里 `TIME_WAIT` 出现 **0** 次、`ch22: timeout` **0** 次——RST 到达后主循环立刻
`halt`，不陪等 90 s 上限。`sock_state=closed` 证明镜像给 socket 层的那份也同步关了；
主机侧 `read=64` 证明板子的数据在 RST 之前真的到了主机，RST 打断的是一条**在传数据**的连接。

两处实现细节（都是这次踩出来的）：

- **控制段必须无条件镜像**。原来去重条件是 `dup or rs.seq == mirrored`，而 RST 的 seq
  与"已收字节数"不是一回事——Linux 发 `RST|ACK` 时正好落进 `dup` 分支，换一种内核就
  可能被 `mirror_skip` 吃掉，socket 层收不到 RST。现在 RST/FIN/SYN 直接投递。
- `rx_len=0` 只说明 RST 时接收缓冲是空的（lab 每轮 `drainRecv`，本来就会空），**不能**
  用它证明"残留数据被丢弃"这条 API 契约——那条仍只有注入侧用例覆盖。

## 重传验证：确定性丢包（不需要 root）

本机 `sudo` 需要密码，`iptables`/`netem` 用不了，所以丢包做成编译期选项：
`-Ddrop-tx=N` 让第 N 个**数据段**组好帧但故意不交给 DMA（模拟"这段在线上丢了"）。
Conn 仍把它当在途，主机的 dup-ACK 或 RTO 会触发重发，而重发的字节**仍从 `tx_buf` 取**——
这正是"`drainTx` 只在 ACK 之后调"那条契约的现场证明。

```bash
zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall -Ddrop-tx=5
```

```text
# logs/ch22-socket-loss.log
ch22: tx drop n=5 seq=0x20263223 len=1024
ch22: retransmit seq=0x20263223 len=1024 rto_retries=1 fast=0
ch22: socket complete bytes=65536 queued=65536 elapsed_us=2054580 throughput_Bps=31897
```

```text
# logs/ch22-socket-loss-host.log
received=65536 expected=65536 mismatches=0 rx_elapsed_s=2.110 rx_rate_Bps=31067 total_elapsed_s=4.750
```

读法：`rto_retries=1 fast=0` 明确说明这次是 **RTO** 恢复，不是快重传——丢的是第 5 段
（1024 B），之后只发了两段，凑不满 3 个 dup-ACK（小窗口下的必然结果）。吞吐掉到 31 KB/s
是这次丢弃的代价而不是数据面变慢；主机**仍旧逐字节全对**，说明重传载荷来自 `tx_buf`
而不是可再生图案。**快重传路径仍未被验证**。这是 lab 侧模拟的丢包，**不是**网络丢包。

## 并发两条连接：公平性实测（`-Dchildren=2`）

`-Dchildren=2` 把驱动从"一份 `tcp.Conn` + 一个 `cfd`"改成按对端端口路由的多上下文：
每个上下文有自己的 `tcp.Conn`、`Bases`（各自的 ISS，`iss + i·0x1000_0000`）、`mirrored`/`drained`
与计数；RX 段按 `src_port` 归属，TX 每个上下文各取各的 `txPeek`，主循环按上下文轮转。

两个客户端**同时**连入、各收 64 KiB（`../logs/ch22-socket-fair.log`）：

```text
ch22: socket complete bytes=65536 queued=65536 elapsed_us=74718 throughput_Bps=877111
ch22: conn port=44182 rx=4096 tx=65536 segs_in=82 segs_out=64 again=32
ch22: socket complete bytes=65536 queued=65536 elapsed_us=80784 throughput_Bps=811249
ch22: conn port=44194 rx=4096 tx=65536 segs_in=82 segs_out=64 again=31
ch22: fairness children=2 both_active_loops=159 segs_out min=64 max=64 spread=0% stray(port=0,ignored=0,nofd=0)
```

主机侧（`../logs/ch22-socket-fair-host.log`）两个客户端都是
`received=65536 expected=65536 mismatches=0`。

判据：

- **并发**：`both_active_loops=159` —— 有 159 个循环两条连接**同时**处于 established；
  顺序服务时这个值只能是 0。
- **公平**：两条连接的服务量完全相同（`segs_in 82/82`、`segs_out 64/64`、各 65 536 字节），
  差 0%。
- **不串线**：两条连接的 `rx=4096` 各自独立校验（`mismatches` 在主机侧为 0）；
  `stray(port=0,ignored=0,nofd=0)` 三个计数器分别统计"未知端口段 / 被丢弃的游离段 /
  没有 fd 就走到收尾"，全为 0 说明没有任何段被误路由。

并发握手的关键实现：SYN 时 `spawnChild` 把新子 socket 追加到 backlog **尾部**，驱动立刻记下
`ctx.child_fd`，之后该连接的段只投给这个 fd（不是 `backlog[0]`）；accept 时 `takeReady` 取出的
fd 先入暂存区，再由各 ctx 按 `child_fd` 认领。否则两个客户端几乎同时握手时，先到的 ACK 会落进
另一个连接的子 socket——socket 层不校验 ACK 的 seq，串线是静默的。

边界（别把它读成"生产 `event.Loop.poll` 的轮转已被板级验证"）：这里的轮转由 **lab 驱动**
对上下文做，`Loop.poll` 的扫描起点轮转仍只有主机用例覆盖。要连那段一起验，驱动应当把已
accept 的 fd 注册进 `event.Loop` 再 `poll`——那是把 lab 改成"用生产事件循环"，比现在更彻底，
但不属于本次判据。

## 顺序服务两个客户端：fd 回收与复用（已实测）

`-Dserves=2` 让 lab 在一条连接收尾后**复位驱动状态并重新 listen**，而不是停机。
第一条连接用 RST 收尾（`tools/rst_client.py`），第二条用完整 64 KiB（`tools/verify_client.py`）：

```bash
zig build -Dserves=2 -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
```

板侧（`../logs/ch22-socket-seq.log`）：

```text
tcp: accepted fd=1
ch22: peer RST -> closed mirrored=4096 drained=1024 sock_state=closed rx_len=0
ch22: connection done n=1 reason=rst fd=1 port=37510 iss=0x20262222
ch22: listen again for client 2 (iss=0x30262222)
tcp: accepted fd=1                     ← 同一个 fd，槽位被复用
ch22: socket complete bytes=65536 queued=65536 elapsed_us=52198 throughput_Bps=1255527
ch22: connection done n=2 reason=fin fd=1 port=37516 iss=0x30262222
```

主机侧（`../logs/ch22-socket-seq-host.log`）：第一条 `read=64` 后 `rst sent`，第二条
`received=65536 mismatches=0`。

**关键点：fd 复用只发生在 RST 收尾之后。** 走 FIN 路径时子 socket 停在 TIME_WAIT，
`Table.alloc` 会跳过它，第二个客户端拿到的是 **fd=2**（实测过：`accepted fd=1` → `accepted fd=2`）。
想看到复用必须等 2MSL，或用 RST 立刻把槽位释放——这也是为什么本节的场景是"RST 然后 FIN"。

两个踩出来的坑（都写进了代码注释）：

- **游离 RST 会把 listen 打成 closed**：连接结束后上一条连接的 RST 还可能重发，如果
  `cfd == null` 时也把它喂给 `conn`，`listen` 状态会被直接打成 `closed`，之后再也接不了
  新客户端（症状：第二个客户端 `No route to host`，因为板子已经不再应答 ARP）。现在
  `cfd == null` 时只让握手 ACK 通过，RST/FIN/数据一律只计数不处理。
- **逐条打印会拖死轮询**：游离段可能上百条，每条打两行会把串口和 200 µs 的 RX 轮询挤掉，
  连 ARP 都来不及回。改成计数器（`stray_segments`），收尾时汇总。

## 熵源冒烟：LP TRNG（TLS 的前置）

R2.3 要真实熵，所以先确认 TRNG 出数。地址与序列**照抄本机 IDF**
（`/home/huanglin/esp/esp-idf`，路径可由 `idf-bootstrap/build/CMakeCache.txt` 的 `IDF_PATH` 找回）：
`DR_REG_TRNG_BASE=0x20814000`、数据寄存器 `+0x48`、`conf` 的 bit31/bit30（采样/noise CRC）、
`date` 的 bit28（模块时钟）、`LP_PERICLKRST` 的 `rng_ctrl`（`0x20710_03c`）bit30/bit31；
读取节奏按 `esp_hw_support/hw_random.c`（XOR 累积 + 每次读之间等 APB 周期）。

```bash
zig build ... -Drng-smoke=true     # 开机读两次 32 B、打印十六进制并 halt
```

```text
# logs/rng-smoke.log
rng: a=a964b65e6e01ac13293ed1eba307085a4b4c5550558f216b619456eba976f7cf
rng: b=20da69809bd99758714c21ad830e605167b6fb55ceaca64485aa1eb67ec91bd6
rng: distinct=1
```

这是**冒烟**（两次样本不同），不是统计检验；`distinct=1` 只排除“读回固定值/全零”这类接错线的错误。

## 主机侧判据

```bash
python3 tools/verify_client.py    # 退出码 0 == 收满且逐字节相符
```

应用数据的生成函数在两侧必须一致（板侧 `src/main.zig` 的 `appByte()`、
主机侧 `tools/verify_client.py` 的 `app_byte()`）：`(i*37+11) ^ (i>>8) ^ 0x5A`。
用非常数图案是为了能暴露“段边界错一位”——常数填充会让错位看起来仍然正确。

## 文件

| 文件                                           | 说明                                                                        | 浏览                                                                             |
| ---------------------------------------------- | --------------------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| `src/main.zig`                                 | 板侧驱动：RX 镜像/去重、TX 出口、ACK 后 drain                               | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/src/main.zig)           |
| `src/frame.zig`                                | 零拷贝组帧；载荷来源 `union{pattern, bytes}`                                | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/src/frame.zig)          |
| `src/tcp.zig` / `checksum.zig`                 | 生产 `net-tcp` 快照（`2dc2ce0`，含 `windowUpdate()`）/ 伪首部校验和         | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/src/tcp.zig)            |
| `src/socket.zig` / `netstub.zig` / `event.zig` | 生产 socket 层快照（`s31-firmware/components/net-sockets`）                 | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/src/socket.zig)         |
| `src/wire.zig`                                 | 适配层：`netstub.Segment` ↔ 真实 `tcp.Segment`（带基址）                    | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/src/wire.zig)           |
| `src/host_tests.zig`                           | 主机侧单测入口（172 用例）                                                  | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/src/host_tests.zig)     |
| `tools/capture.py`                             | 串口抓取 + 自己复位（避免占口竞态）                                         | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/tools/capture.py)       |
| `tools/verify_client.py`                       | 主机客户端：connect → 先发 4096 B（`--send-bytes`）→ 再收 64 KiB → 双向校验 | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/tools/verify_client.py) |
| `tools/rst_client.py`                          | 真实 RST 注入：`SO_LINGER(1,0)` 关闭，验证对端强拆路径                      | [查看](/static/code/#/zig-esp32-s31/ch22-socket-emac-lab/tools/rst_client.py)    |

## 验收判据

- [x] `zig build` 退出 0；`elf2image` 两个 flash 段
- [x] `zig build test` **172/172** 通过（含生产 socket 层快照与适配层）
- [x] 板侧 `LISTEN → SYN_RCVD → accepted fd=1 → ESTABLISHED`
- [x] 板侧 `socket recv bytes=4096/4096 mismatches=0`（**接收路径**首次在真链路上跑通）
- [x] 板侧 16 次 `rx window update`：主机 4 KiB 被 256 B 窗口切成 16 轮，背压真实生效
- [x] 板侧 `socket complete bytes=65536 ... throughput_Bps=1355141`
- [x] 主机 `sent=4096` + `received=65536 mismatches=0`
- [x] 板侧 `FIN sent → CLOSING → TIME_WAIT`
- [x] 确定性丢第 5 段 → `retransmit … rto_retries=1 fast=0`（RTO）→ 主机仍 `mismatches=0`

## 已知未做

- **网络**丢包未测（无 root）：重传用的是 `-Ddrop-tx` 的确定性丢弃，验证了 SACK-less 的
  RTO 重发与 `tx_buf` 取数，但没有覆盖真实链路乱序/多丢的情况。
- ~~真实 RST（`SO_LINGER 0`）未测~~ → 已测（见上文，`logs/ch22-socket-rst.log`）；fd 回收
  仍是单连接场景，没有做"RST 后立刻复用同一 fd"的压测。
- 两条连接的公平性未测，**且本 lab 结构上做不到**：`main.zig` 只维护一个 `tcp.Conn` 和一个
  已 accept 的 `cfd`，第二个客户端会进 backlog 但没人服务。要做公平性得先把驱动改成
  "每连接一份 Conn"（或至少 2 路轮转），那是新切片，不在本 lab 的验收范围。
- 窗口打开较慢：主机 4 KiB 走了 2.3 s（16 轮 × ≈145 ms）。板侧只在 drain 之后补一个窗口
  更新，叠加主机侧的延迟 ACK 与板侧 200 µs 轮询；**没有优化**，如实记录。
