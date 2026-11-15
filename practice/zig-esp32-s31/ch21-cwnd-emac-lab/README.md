# ch21-cwnd-emac-lab：EMAC 上的真实数据面与 cwnd 曲线

> 所属章节：[[ch21-tcp-congestion-throughput|第二十一章：TCP 拥塞控制与吞吐]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板（2026-11-15）**。板侧发 64 KiB 确定性图案，主机逐字节校验通过
> （`mismatches=0`），串口在传完后打出 `cwnd` 从 1 MSS 涨到 45 MSS 的曲线。
>
> ```text
> ch21: data start seq=0x20262223 total=65536 mss=1460 snd_wnd=64240 cap=1460
> ch21: complete bytes=65536 elapsed_us=35033 throughput_Bps=1870693 cwnd=66996 ssthresh=65536 srtt=3113us samples=31 fast_retx=0 timeouts=0
> ch21: ack acked=10220 cwnd=11680(8MSS) ssthresh=65536 srtt=766us inflight=8760
> ```
>
> 主机侧：
>
> ```text
> accepted ('10.42.0.240', 40000)
> done bytes=65536 expected=65536 elapsed_ms=27.55 bps=2379155 mismatches=0 first_bad=none
> verdict=pass
> ```
>
> 以上是 8 槽基线镜像；两轮优化后同一传输为 **23.4 ms / 2.80 MB/s**（`../logs/ch21-cwnd-opt4.log`）。
>
> 日志：`../logs/ch21-cwnd.log`、`../logs/ch21-cwnd-host.log`；
> 对照组（每 ACK 直接写串口）见 `../logs/ch21-cwnd-uart-blocking.log`。

## 拓扑

| 端               | 地址             | 说明                                                         |
| ---------------- | ---------------- | ------------------------------------------------------------ |
| 主机 `enp0s31f6` | `10.42.0.1/24`   | `tools/recv_bulk.py`：切片比较校验（不等才逐字节定位）+ 吞吐 |
| 板子             | `10.42.0.240/24` | 静态地址，MAC `02:00:00:00:21:01`                            |

NixOS `nixos-fw` 默认丢弃入站 TCP；测试前临时放行（测试后删除）：

```bash
sudo iptables -I INPUT 1 -i enp0s31f6 -p tcp --dport 9000 -j ACCEPT
# 测试结束：
# sudo iptables -D INPUT -i enp0s31f6 -p tcp --dport 9000 -j ACCEPT
```

## 复现

```bash
# 主机：接收 + 逐字节校验（关掉延迟 ACK，见下文“延迟 ACK 的坑”）
cd practice/zig-esp32-s31/ch21-cwnd-emac-lab
python3 -u tools/recv_bulk.py > /tmp/ch21-host.log 2>&1 &

env -u LD_LIBRARY_PATH zig build \
  -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
. /tmp/idfenv.sh
python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
  --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1        # 需要一个 IDF 构建产物：idf-bootstrap/build/
```

镜像里的 `app_desc` 是 `ch21-cwnd-emac-lab` / `ch21-cwnd`，与 ch20 的 lab 不同
（`esptool image-info` 可核对）；两个 lab 的 bootloader/分区表相同，所以
`idf-bootstrap/build/` 可以从 ch20 的 lab 复制（它是 gitignore 的生成物）。

## 做什么 / 不做什么

- 板侧流程：ARP → `conn.activeOpen` 握手 → 从 `Conn.sendData` **逐段取号**、
  按 `offset = seq - first_seq` 现算图案发出去 → 收 ACK 后 `cong.Cwnd.onAck`
  增长窗口 → 全部确认后发 FIN 并立即 `halt`。
- 在途上限有两层：`cong.Cwnd.inFlightLimit(rwnd)`（`min(cwnd, rwnd)`），
  以及 `Conn` 自己的发送队列（`SEND_SLOTS = 32`，每槽只记 `(seq,len)`，
  ≈ 46.7 KiB 窗口 / 256 B `.bss`）。**队满不是 cwnd 到了**，两层的日志都在
  （`cwnd` 与 `inflight` 分开打）。
- 载荷**不落 RAM**：`sender.pattern(offset)` 现算（
  `byte(o) = (o & 0xFF) ^ ((o >> 8) & 0xFF) ^ ((o >> 16) & 0x0F)`，
  `tools/recv_bulk.py` 用同一个公式逐字节重算），重传时按同一个 `seq` 回到同一个
  offset，字节天然一致；主机侧用同一公式逐字节校验，错位/重复/漏发都会被抓到。
- 不做：SACK、窗口缩放、pacing、Nagle；不验 TIME_WAIT（那是 ch20 的判据，
  这里发完 FIN 就 `halt`）。

## 串口每行怎么读

```text
ch21: ack seq=<snd_una> cwnd=<字节>(<MSS 数>) ssthresh=<字节> srtt=<us> inflight=<字节> acked=<字节>
```

- `cwnd` 是 `cong.Cwnd` 算出来的**字节**窗口；`(N MSS)` 只是给读者的段数视图。
- `inflight` 是 `Conn.flightSize()`（已发未确认的**载荷**字节，不含 SYN/FIN）。
- `srtt` 来自 `Conn.sampleRtt`：只有 ACK 正好覆盖某段**段尾**时才取样，
  且 Karn 会拒绝重传过的段。段内部分确认不取样。

## 热路径上的串口打印会把 RTT 与吞吐一起毁掉

第一版在每个 ACK 里直接 `log.line`。问题是 **115200 8N1 下一行 ≈90 B ≈ 7.9 ms**，
44 行 ≈ 350 ms，与实测总耗时同量级；更糟的是它把“ACK 到达 → 处理下一个 ACK”
的间隔顶开，`srtt` 从 985 µs 一路涨到 33 ms——**那 33 ms 是 UART 排队延迟，不是网络 RTT**
（路径 RTT 有独立证据：`ping -s 1000` 平均 0.737 ms，见 `../logs/ch18-ping-host.txt`）。

改成“曲线先写 RAM（`trace[96]`）、`complete` 之后再 dump”后，同一镜像：

| 指标                      | 每 ACK 直接写串口 | 先攒内存再 dump | 变化           |
| ------------------------- | ----------------- | --------------- | -------------- |
| 板侧 `elapsed_us`         | 269203            | 35033           | 7.7× 更快      |
| 板侧 `throughput_Bps`     | 243444            | 1870693         | 7.7×           |
| 主机 `elapsed_ms` / `bps` | 220.79 / 296826   | 27.55 / 2379155 | 8.0×           |
| `srtt`（末值）            | 32962 µs          | 3113 µs         | 回到毫秒级     |
| 内容校验                  | `mismatches=0`    | `mismatches=0`  | 数据面两轮都对 |

结论：**测量路径上的 I/O 会变成被测对象本身**。这条比任何算法细节都值得写进章节——
把 `cwnd` 曲线打成 44 行日志看着很直观，但它测的是串口。

## 队列深度实验：8 → 32 槽没有提高吞吐

路线图曾把“加深队列”当成最便宜的吞吐改进。实测否掉了这个假设（同一 64 KiB、
同一板、同一主机脚本，只改 `SEND_SLOTS`）：

| 指标           | `SEND_SLOTS=8` | `SEND_SLOTS=32`              |
| -------------- | -------------- | ---------------------------- |
| 最大在途       | 10.2 KB        | **20.3 KB**                  |
| `srtt`（末值） | 3113 µs        | **2165 µs**                  |
| 板侧吞吐       | 1870693 B/s    | 1892135 B/s（+1.2%，噪声内） |
| 主机侧         | 27.55 ms       | 27.19 ms                     |

同时排除了另一个嫌疑：**主机侧逐字节校验不是瓶颈**。把 `recv_bulk.py` 的
Python 逐字节循环换成整块切片比较（C 速度）后，主机耗时 27.27 → 27.19 ms，
没有变化；`mismatches=0` 仍然成立（慢路径只在不等时定位首字节）。

剩下的线索：45 段 / 34.6 ms ≈ **770 µs/段**，而一帧 1514 B 在 1 GbE 上只有 ~12 µs；
`trace` 里只有 10 个 RTT 样本，说明墙钟时间跟的是**ACK 轮次**（每轮 ~3.4 ms，含
ACK 批量），不是字节数。下一步是给板侧加时间戳计数器（`txFrame` 等待 / `rxPollCopy`
轮询 / 每 ACK 的循环次数），之后再谈 pacing 或更深的窗口。

## 每帧 CPU 成本拆解（`cost` 行）

`complete` 之后还会打一行 `ch21: cost …`，把“每段要多久”拆开：

```text
ch21: cost sends=51 loops=27 build_us=5180 tx_us=698 poll_us=500 poll_idle=0 fill_us=8241 cksum_us=6423
```

| 阶段                                            | 优化前    | 第 1 轮                    | 当前（零拷贝 + 4 字节写 + 校验和展开）  |
| ----------------------------------------------- | --------- | -------------------------- | --------------------------------------- |
| `fill`（按 offset 现算图案）                    | 183 µs/段 | 112 µs/段（按 256 B 段算） | 4 字节写 + mask 广播；`asm` 里 ≈3.3 ms  |
| `cksum`（伪首部 + 段校验和）                    | 126 µs/帧 | 96 µs/帧（折叠推迟到末尾） | **展开 4 字/轮**；`asm` 11440 → 8111 µs |
| `build`（`buildTestFrame` 整帧拷贝进 `tx_buf`） | 102 µs/帧 | 102 µs/帧                  | **0**：数据帧零拷贝，只剩小帧           |
| `tx`（踢 DMA + 等 OWN）                         | 14 µs/帧  | 14 µs/帧                   | ≈700 µs 合计（线上 12 µs/帧）           |
| `poll`（`rxPollCopy`）                          | 18 µs/次  | 18 µs/次                   | 18 µs/次，`poll_idle=0`                 |

45 段 × ≈425 µs ≈ 19 ms，是 35.7 ms 里最大的一块；剩下的 ~14.6 ms 摊在 27 个循环上
（≈540 µs/循环，含 `hw.nowUs()` 的 MMIO 读与 ACK 处理）。也就是说：**板子从没在空等网络，
时间全花在“造出一段”上**。这也是为什么加深队列、加大在途都无效——瓶颈不是能放多少段在途。

**第 1 轮优化（已做）**：`net-tcp` 的 `checksum.Sum.add` 把进位折叠推迟到末尾
（RFC 1071 §2 允许），lab 的 `sender.fill` 改成按 256 字节段算（低字节在段内只递增，
中/高字节预先折成 `mask`；**公式取值一字未改**，主机仍逐字节校验通过）。
效果：板侧 `elapsed_us` 35686 → **30778**、吞吐 1836462 → **2129313 B/s（+15.9%）**，
主机 26.13 → 21.34 ms，`mismatches=0`。日志 `../logs/ch21-cwnd-opt1.log`。

**账已经闭合（外层计数器）**：`action_us=23721`（51 帧 ≈ 465 µs/帧）里
`fill 5048 + cksum 7288 + build 5185 + tx 698` 只占 18.2 ms，剩下 **5.5 ms（≈108 µs/帧）**
是 `pkt → tseg → tx_buf` 里的那次 `@memcpy` 与 `tcp.encode`；`handle_us=5674`（28 轮
≈ 200 µs/轮）覆盖 RX 校验与 ACK 回包。日志 `../logs/ch21-cwnd-opt2.log`。

**第 2 轮优化（已做，零拷贝组帧）**：数据段直接在 `emac.tx_buf` 里组帧（ETH 14 + IPv4 20 +
TCP 头 + 载荷 = 1514 ≤ 1518，`txFrame` 返回前已等 OWN），小帧继续走 `buildTestFrame`。
`build_us` 从 5185 掉到 **40**、`fill_us`/`cksum_us` 在小帧路径上归零（数据段的工作并进
`asm_us`）。效果：`elapsed_us` 33684 → **23288（−30.9%）**、吞吐 1945612 →
**2814153 B/s（+44.6%）**、主机 23.98 → **13.86 ms（4.73 MB/s）**、`srtt` 4832 → **1186 µs**、
`mismatches=0`（`../logs/ch21-cwnd-opt3.log`）。

**初始窗口 IW=10（RFC 6928，已做）**：`cong.Cwnd.init` 之后把 `cwnd` 设为 10 个 SMSS
（MSS=1460 时 RFC 6928 允许 10）。效果分两半，都值得记：
**板侧 `elapsed_us` 23433 → 23062（−1.6%，噪声内）**，但**主机侧 13.93 → 8.41 ms
（4.73 → 7.79 MB/s）**，`loops` 26 → 22。原因很清楚：现在的时间是 CPU（`asm` 12.6 +
`handle` 5.7 = 18.3 ms），减少轮次只让数据更早到达对端，不减少造帧的工作量。
所以 IW=10 保留（RFC 正确、对端时延更好），但**它不是板侧吞吐的杠杆**（`../logs/ch21-cwnd-iw10.log`）。

**同一类坑的第三次**：`arp: host mac learned` 原本每次 ARP 应答都打一行，而它在
`handleFrame` 里 → 落在计时窗口内每行 ≈2 ms，直接把 `handle_us` 撑到 5.5 ms；
改成只打一次后 `handle_us` **5547 → 1012 µs**（`../logs/ch21-cwnd-cost2.log`）。
另外 `hw.nowUs()` 实测 **≈0.85 µs/次**，所以分段计时本身是可信的。

现在 `action` 13.6 + `handle` 1.0 + `poll` 0.4 ≈ 15.0 ms，对 `elapsed` 的 ~23–26 ms 仍有
~10 ms 未归因；试过再加一层 `loop_us`，但它与 `handle_us`/`poll_us` 相加会超过 `elapsed_us`
（口径不闭合），所以撤掉了——宁可少一个数，也不留一个读不懂的数。
下一刀是压**每字节**成本。宽度路线的前提已经实测定掉了（一次性实验，代码已撤，结论留在这里）：

```text
ch21: PROBE-DONE unaligned_u32=ok value=0xdeadbeef
```

`*align(1) u32` 在偏移 2 上写读正常 → **本核支持非对齐 32 位访存**，所以载荷在
`tx_buf` 第 54 字节（2 mod 4）也可以按 4 字节处理，不必改布局、也不必退回 2 字节档
（`../logs/ch21-cwnd-probe.log` 是那次实验的日志）。

## 吞吐看哪一个数

两个口径都真实，但**量的不是一件事**，报告时必须写出窗口：

| 口径                  | 窗口                                               | 安静环境实测                               |
| --------------------- | -------------------------------------------------- | ------------------------------------------ |
| 板侧 `throughput_Bps` | 首字节发出 → **处理完最后一个 ACK**（含 ACK 尾巴） | **10.4 ms → 6.26–6.32 MB/s**（发送侧下界） |
| 主机 `bps`            | 首字节收到 → 收满 64 KiB（数据到达速率）           | 3.3–4.2 ms → **15.7–20.0 MB/s**            |

早先那轮 6.2 ms（10.6 MB/s）属于 **4 字节写**那一轮（`../logs/ch21-cwnd-w4.log`），不是当前值。

## 计时用 `mcycle`，不用 `hw.nowUs()`

热路径的分段计时已全部改成 `csrr mcycle`（CSR 读，不走 APB），因为 `hw.nowUs()` 要写
`T0UPDATE` 再自旋等闩锁位——空闲时 0.85 µs/次，但理论上会被 DMA 的总线流量拖慢。
换过去之后 **`asm_us`/`action_us` 与之前用 nowUs 的轮次几乎一致（12550/13394 ≈ 12580/13577）**
→ “nowUs 在总线忙时变慢、污染了分项”这个假设**被证伪**；`elapsed_us` 里那部分差异来自
主机负载，不是装置。

安静环境下连续两轮（`../logs/ch21-cwnd-mcyc.log`、`ch21-cwnd-mcyc2.log`）：

| 指标                   | 轮 A          | 轮 B          |
| ---------------------- | ------------- | ------------- |
| `elapsed_us`           | 21689         | **21200**     |
| 板侧吞吐               | 3021623       | **3091320**   |
| 主机                   | 13.40 ms      | 13.03 ms      |
| `asm_us` / `action_us` | 12550 / 13394 | 12550 / 13394 |
| `body_us`              | 21463         | 21047         |

**测量纪律**：之前那些 23–34 ms 的轮次是与 `gen-code-site.mjs` 并行跑出来的（生成器占满
CPU），**已被污染**，不能当作回归。任何优化结论都要在安静环境下连跑两轮。

窗口内的检查点（`../logs/ch21-cwnd-checkpoint.log`）：

```text
ch21: cyc total_cyc=1711834 body_us=21397 tick_us=42 win_us=13393 tail_us=18 back_us=3
```

`win_us`(13393) ≈ `action_us`(13417) → **`fillWindow` 里没有任何 `sendAction` 之外的开销**；
之前那个"7.5 ms 在 fillWindow 里"是桶从 `data_started` 置位就开始计、把 `tcp: state=` 与
`ch21: data start` 两条日志（~11 ms UART）算进去造成的假象。`tick`/`tail`/`back` 合计
**63 µs**，每轮记账可忽略。

加一个 `pre` 桶（c1 → `fillWindow` 入口）后 body 被**完全铺满**（`../logs/ch21-cwnd-tiled.log`）：

## 三个会让人误判成“代码坏了”的环境坑

- **同一四元组的 TIME_WAIT 残留**：板子固定用 `10.42.0.240:40000 → 10.42.0.1:9000`，
  上一轮在主机侧留下的 `TIME_WAIT`/`LAST-ACK` 会让新 SYN 只收到 challenge ACK，
  现象是板侧连着重传 `ch21: rto seq=0x20262222`、主机 `accept()` 不返回——
  看起来像 RTO 或握手代码坏了。`tools/recv_bulk.py` 现在用 `SO_LINGER{1,0}`（RST）
  关闭，主机侧不留 `TIME_WAIT`；手工排查时用 `ss -tan | grep 40000` 与
  `sudo ss -K dst 10.42.0.240 dport = 40000`。
- **延迟 ACK 与 `TCP_QUICKACK`**：主机端加 `TCP_QUICKACK` 对本 lab 的 `srtt` 与吞吐
  没有可测影响（两次运行 33.13 ms vs 32.96 ms）——所以别把“srtt 大”归因到延迟 ACK，
  先排除测量路径（见上一节）。
- **主机 ARP 缓存串味**：ch18/19/20 lab 与生产 `net-wire` 都用 `10.42.0.240`，
  但 MAC 不同（本 lab 是 `02:00:00:00:21:01`）。换 lab 后若主机缓存还指着上一个 MAC，
  SYN-ACK 会发给空气，现象同样是“板子一直 RTO”。排查：`ip neigh show 10.42.0.240`，
  不是本 lab 的 MAC 就
  `sudo ip neigh replace 10.42.0.240 lladdr 02:00:00:00:21:01 nud permanent dev enp0s31f6`。

## 文件表

| 路径                 | 角色                                       | 代码浏览                                                                   |
| -------------------- | ------------------------------------------ | -------------------------------------------------------------------------- |
| `src/main.zig`       | bring-up + 事件循环（Action → 帧）         | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/src/main.zig)       |
| `src/sender.zig`     | 发送记账：图案、RTT 表、ACK 增量（纯逻辑） | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/src/sender.zig)     |
| `src/cong.zig`       | 拥塞控制律（`net-congestion` 快照）        | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/src/cong.zig)       |
| `src/tcp.zig`        | 状态机与多段在途（`net-tcp` 快照）         | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/src/tcp.zig)        |
| `src/emac.zig`       | EMAC 驱动（ch17 快照 + `rxPollCopy`）      | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/src/emac.zig)       |
| `src/host_tests.zig` | 主机侧单测入口（149 用例）                 | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/src/host_tests.zig) |
| `tools/recv_bulk.py` | 主机接收端：逐字节校验 + 吞吐              | [查看](/static/code/#/zig-esp32-s31/ch21-cwnd-emac-lab/tools/recv_bulk.py) |

`src/tcp.zig`、`src/checksum.zig` 与 `s31-firmware/components/net-tcp/src/` 下的同名文件
**逐字节相同**，`src/cong.zig` 同 `s31-firmware/components/net-congestion/src/cong.zig`：
三个快照都不改一行，所以端上的行为和生产组件是同一份实现（改固件 → 重拷快照）。

## 验收判据

- [x] `zig build test` **149/149**（驱动 + 协议 + `sender` + `cong`）
- [x] rv32 交叉编译退出 0；`elf2image` 打印 `Merged 2 ELF sections.`
- [x] 板侧 `cwnd` 从 1460 涨到 66996（1 → 45 MSS），`ssthresh` 未触发（无丢包）
- [x] 主机收满 65536 字节且 `mismatches=0`（内容校验，不只是字节数）
- [x] 板侧 `complete` 行同时给出 `bytes/elapsed_us/throughput_Bps/samples`
- [x] 排除接收端延迟 ACK：同一镜像关/开 `TCP_QUICKACK` 没有可测差异
      （235840 vs 243444 B/s、`srtt` 33 ms 持平），所以量级差来自热路径上的 UART 打印
- [x] 对照实验：把曲线移出热路径后，同一镜像 243 KB/s → 1.87 MB/s、`srtt` 32962 → 3113 µs
- [x] 丢包恢复：丢 1 个中间数据段 → `dupack3` + `fast-retx`（同 seq）、`ssthresh`=7300、
      `cwnd`=11680、`timeouts=0`、主机 `mismatches=0`
- [x] 队列深度对照：`SEND_SLOTS` 8 → 32 把在途从 10.2 KB 提到 20.3 KB、
      `srtt` 3.1 → 2.2 ms，吞吐不变（1.87 → 1.89 MB/s）→ 队列深度不是瓶颈
- [x] 成本归因：`cost` 行给出 build/fill/cksum/tx/poll 五块，合计 ≈425 µs/段的 CPU
      vs 14 µs 的 TX → 瓶颈是发送端每字节处理，不是窗口
- [x] 第 1 轮优化：折叠推迟 + 按 256 B 段生成图案 → 板侧 35.7 → 30.8 ms、吞吐 +15.9%，
      `mismatches=0`（`../logs/ch21-cwnd-opt1.log`）
- [x] 第 2 轮优化（零拷贝组帧）：33.7 → **23.3 ms**、吞吐 **2.81 MB/s**、主机 **4.73 MB/s**、
      `mismatches=0`（`../logs/ch21-cwnd-opt3.log`）
- [x] 第 4 轮优化（校验和展开 4×）：13.8 → **10.4 ms**、吞吐 **6.26–6.32 MB/s**、主机
      **3.3–4.2 ms（15.7–20 MB/s）**、`mismatches=0`（`../logs/ch21-cwnd-ck4{,b}.log`）；
      线上语义已由生产 `net-wire` 复验
- [x] IW=10（RFC 6928）：板侧 23.1 ms 持平、主机 **8.41 ms / 7.79 MB/s**、`mismatches=0`
      （`../logs/ch21-cwnd-iw10.log`）——说明当前是 CPU-bound，不是轮次受限
