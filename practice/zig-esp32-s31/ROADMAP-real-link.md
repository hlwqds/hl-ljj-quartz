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

### 已做（2026-11-15）：`SEND_SLOTS` 8 → 32 —— 否掉了“队列太浅”这个假设

代价比预估小得多：每槽只记 `(seq, len)`（rv32 上 8 B），32 槽 = **256 B `.bss`**，
不是 46.7 KiB。实测（同板、同 64 KiB、同主机脚本）：

| 指标     | 8 槽        | 32 槽                        |
| -------- | ----------- | ---------------------------- |
| 最大在途 | 10.2 KB     | 20.3 KB                      |
| `srtt`   | 3113 µs     | 2165 µs                      |
| 板侧吞吐 | 1870693 B/s | 1892135 B/s（+1.2%，噪声内） |

所以**吞吐的约束不在队列深度**；主机侧逐字节校验也排除了（`recv_bulk.py` 换成
整块切片比较后，主机耗时 27.27 → 27.19 ms）。剩余线索：45 段 / 34.6 ms ≈ 770 µs/段、
只有 10 个 RTT 样本 → 墙钟跟 ACK 轮次走，不是字节数。

**计数器已加，结论（2026-11-15）**：`ch21: cost sends=51 loops=27 build_us=5180
tx_us=698 poll_us=500 poll_idle=0 fill_us=8241 cksum_us=6423`。折算下来每段 ≈425 µs 的
CPU（图案 183 + 校验和 126 + 整帧拷贝 102 + TX 14），而一帧在 1 GbE 上只需 12 µs；
`poll_idle=0` 说明板子从没在空等 ACK。**瓶颈是发送端每字节处理，不是窗口。**

**第 1 轮优化已完成（2026-11-15）**：`checksum.Sum.add` 推迟进位折叠（固件仓
`be41b8d`）+ `sender.fill` 按 256 B 段生成图案（公式不变）→ 板侧 35686 → **30778 µs**、
吞吐 1836462 → **2129313 B/s（+15.9%）**、`fill` 183 → 112 µs/段、`cksum` 126 → 96 µs/帧、
`mismatches=0`（`logs/ch21-cwnd-opt1.log`）。

**账已闭合（`logs/ch21-cwnd-opt2.log`）**：`action_us=23721`（51 帧 ≈ 465 µs/帧）=
fill 5048 + cksum 7288 + build 5185 + tx 698 + **其余 ≈5500（拷贝/编码 ≈108 µs/帧）**；
`handle_us=5674`（28 轮 ≈ 200 µs/轮）。一帧的成本里没有一块是网络。

**第 2 轮优化已完成（2026-11-15，零拷贝组帧）**：`elapsed_us` 33684 → **23288（−30.9%）**、
吞吐 1945612 → **2814153 B/s**、主机 4.73 MB/s、`srtt` 1186 µs、`mismatches=0`
（`logs/ch21-cwnd-opt3.log`）。相对两轮优化前：**−34.7% 时间、+53% 吞吐**。`build_us` 40、
`fill_us` 0、`cksum_us` 39（数据段的活并进 `asm_us=12571`）。

**IW=10 已试（RFC 6928，2026-11-15）**：板侧 `elapsed` 23433 → 23062（−1.6%，噪声），
主机 13.93 → **8.41 ms**、`loops` 26 → 22（`logs/ch21-cwnd-iw10.log`）。结论：当前是
**CPU-bound**，少轮次只改善对端时延，不改善板侧吞吐；IW=10 保留。

**下一个动作**：压每字节成本，但要按收益排。`handle_us` 的 5.5 ms 已查明是 ARP 日志的
UART（改成只打一次后 **1012 µs**，`logs/ch21-cwnd-cost2.log`），所以 `handle` 不再是重点。
剩下 `asm` 12.6 ms（图案 ≈99 µs/段 + 校验和 ≈143 µs/帧 + 三头 ≈38 µs）与 ~10 ms 未归因。

- **对齐问题已答（2026-11-15）**：`*align(1) u32` 在本核上偏移 2 写读正常
  （`PROBE-DONE unaligned_u32=ok`，`logs/ch21-cwnd-probe.log`）→ **4 字节宽度可用**，
  不必改帧布局、也不必退回 2 字节档。下一步就直接把图案与校验和按 4 字节写/读。
- **计时尺已换成 `mcycle`**（CSR 读，不走 APB）：`asm`/`action` 与 nowUs 轮次一致
  （12550/13394 vs 12580/13577）→ “nowUs 在总线忙时变慢”**被证伪**；
  `hw.nowUs()` 只留给 TCP 的 RTO/2MSL 用。
- **之前那批 23–34 ms 是污染的**：那几轮与 `gen-code-site.mjs` 并行跑（生成器占满 CPU）。
  安静环境连跑两轮是 **21.7 / 21.2 ms、3.02 / 3.09 MB/s**（`logs/ch21-cwnd-mcyc{,2}.log`）。
  纪律：计时测量期间不跑生成器；优化结论连跑两轮。
- **窗口内检查点已布（2026-11-15）**：`body_us=21397 = tick 42 + win 13393 + tail 18 + back 3
  - ~7.9 ms`；`win_us ≈ action_us`（13393 vs 13417）证明 **`fillWindow` 没有额外开销\*\*，
    之前的 7.5 ms 是桶把两条启动日志算进去了。
- **账已完全铺满（`logs/ch21-cwnd-tiled.log`）**：`body 21432 = tick 41 + pre 7516 + win 13374
  - tail 18 + back 3 + 480 记账`；“~7.9 ms 未归因”就是 **`pre`：两条启动日志的 UART**，
`win ≈ action`再次确认`fillWindow`只有`sendAction`。
- **两个吞吐口径都要写**：板侧（首字节→末个 ACK，含尾巴）21.2–21.6 ms → 3.02–3.09 MB/s；
  主机（数据到达）13.0–13.4 ms → 4.9–5.0 MB/s。
- **两项都做了（2026-11-15）**：`data start` 进 trace 环（`pre_us` 7516 → 651–727）+
  图案 4 字节写（`asm_us` 12554 → 11626）→ 两轮安静环境 `elapsed_us` **13804 / 13879**、
  吞吐 **4747609 / 4721954 B/s**、主机 6.98 / 7.53 ms、`mismatches=0`
  （`logs/ch21-cwnd-w4{,b}.log`）。累计从 35.7 ms / 1.84 MB/s 到 13.8 ms / 4.75 MB/s。
- **`asm` 现在 11440 µs，构成**：校验和 ~6.4 ms、图案 ~3.3 ms、三个头 ~1.7 ms
  （45 段）。宽度这条路已经吃到头：`align(1)` 会被拆字节，改成 `align(4)`（头补 2 字节到 56）
  加 `mask*0x01010101` 广播后只再降 186 µs。
- **校验和展开已做（2026-11-15，收益最大的单项）**：`Sum.add` 展开 4 字/轮 → `asm_us`
  11440 → **8111**、`elapsed` 13.8 → **10.4 ms**、吞吐 4.75 → **6.26–6.32 MB/s**、
  主机 7.5 → 3.3–4.2 ms（`logs/ch21-cwnd-ck4{,b}.log`），线上语义由 `net-wire` 复验。
- **剩余 `asm` 8111 µs 的构成**（45 段）：校验和 ~2.9 ms、图案 ~3.3 ms、三个头 ~1.7 ms。
  下一个动作：① 三个头预计算/减少每次重写（~1.7 ms，lab 本地）；② 图案再压（`mask*0x01010101`
  已用，剩下是 45 段 × ~73 µs 的存储本身）；③ 可选：`handle_us` 844 µs、`poll_us` ~200-270 µs。
  窗口外的 `pre_us` 651–727 µs 现在只剩状态日志。

### R2.1c（可选微优化，逐项 <10%，不阻塞主线）

| 项                                         | 现状                                             | 预期             |
| ------------------------------------------ | ------------------------------------------------ | ---------------- |
| 三个头预计算                               | `asm` 里 ~1.7 ms（45 段）                        | ~0.5–1 ms        |
| 图案再压                                   | 45 × ~73 µs 的存储本身（`mask*0x01010101` 已用） | 有限             |
| 对齐 4 字节读（校验和）                    | rv32 无 `rev8`，取两个大端 u16 要移位+掩码       | 基本持平，仅实验 |
| `handle_us` 844 µs / `poll_us` ~200–270 µs | 已很小                                           | 低优先           |

这些都已不是“链路跑不动”的量级（板侧 6.3 MB/s、主机 15.7–20 MB/s），瓶颈明确是每字节 CPU，
而窗口/队列/轮次三类假设都已用对照实验否掉并写进章节。**主线因此切回 R2.2**：把
`net-sockets` 的事件循环接到已验证的 `Conn` + `cong` 上，让一个真实连接经 socket API
走完 connect/send/recv/close。

## R2：传输与服务

| 项    | 内容                                | 前置        | 状态                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| ----- | ----------------------------------- | ----------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| R2.1a | ch21 多段在途 + cwnd 曲线（无丢包） | R1          | 已完成 2026-11-15                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| R2.1b | ch21 注入丢包 → 快重传 / cwnd 减半  | R2.1a       | 已完成 2026-11-15                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| R2.2  | ch22 socket/事件循环接真实链路      | R1          | R2.2a/R2.2b/R2.2c 已完成（证据与章节实测节均已进库）                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| R2.3  | ch23 TLS 握手 + HTTPS GET           | R2.2        | **已完成 2026-11-15**：PIN + 链两种信任、有效期闸门正反例、板侧 GET 3937 B（`logs/ch23-tls-*.log`）                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| R2.4  | ch24 MQTT 连接 / OTA 下载写 flash   | R2.3 + ch09 | **MQTT 双向 + 保活 + 断线重连均已上板**：一次启动内两次全新 TLS 握手、两次完整 MQTT 会话（`logs/ch23-mqtt-reconnect.log`）；重连新建 TLS Client/socket/ISS，不复用单次握手状态。**保活超时也已上板**（`--drop-pingresp-on` 静默桩 → `state=ESTABLISHED` 下 2 s 超时 → 新连接完成会话）；**OTA 已闭环到可启动**：`-Dota=true` 下载本工程 216448 B → 写 `ota_0` → 回读 SHA-256 三方一致 → 写 `otadata`(seq=1/`NEW`(0)) → 复位后 bootloader `Loaded app from partition at offset 0x190000`（`logs/ch23-ota-rollback-ok{,-server}.log`）；分区表改造见 `idf-bootstrap/partitions.csv`。**回滚闭环也已上板**：写入方只写 `NEW(0)`，bootloader 首启改 `PENDING_VERIFY(1)`，应用确认成 `VALID(2)`；未确认条目被判 `ABORTED(4)` 并退回 factory（`logs/ch23-ota-rollback-{ok,fail,persist}.log`，前提 `CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE=y`）。**断电安全也已上板**：`-Dota_fail_after_sectors=3` 在第 3 扇区擦写后、写 otadata 前复位 → 复位后仍启动 factory、otadata 32 字节全 `0xFF`（`logs/ch23-ota-powerloss.log`）。余下：镜像签名/secure boot、`ota_1` A/B、QoS2、retained。**可信时钟已探明寄存器**：`RTC_TIMER.date` 可写、`clk_en`(bit31) 不置位则 `counter` 不走，置位后约 7×10⁵ tick/s（`logs/ch23-rtc-probe.log`）；**两阶段可信时钟已上板**：连接 #1 取时写 RTC（`epoch=1794756904`）→ 连接 #2 运行期 epoch → `expiry_checked=true`；`-Dclock_skew_days=4000` 时 `CertificateExpired` 且不发 GET（`logs/ch23-clock-{ok,expired}.log`） |

**进度（2026-11-15）**：第一步已完成——`s31-firmware` 的 `net-tcp` 落地有界多段在途
（多段队列现为 32 槽、只重传队首、Karn 按 flight 复位、主机用例 27→32，板级 `net` profile
`net_tcp` 11/11）；`ch21-cwnd-emac-lab` 已完成真链路数据面：64 KiB、`mismatches=0`、
`cwnd` 1→45 MSS、板侧 1.87 MB/s（`logs/ch21-cwnd.log`）；R2.1b 的丢包恢复也已实测
（`logs/ch21-cwnd-loss.log`）。**R2.1a / R2.1b 均已完成**；R2.2a/R2.2b/R2.2c 已完成，R2.3（TLS）已完成，当前在 R2.4（MQTT）。

### R2.1a 的硬前置（2026-11-15 已完成）：单段 → 有界多段在途

改造前 `tcp.Conn` 只有一个 `unacked_len` 和一个计时器，cwnd 长不过 1 MSS。
落点按约定放在 **`s31-firmware/components/net-tcp/src/tcp.zig`**（生产唯一开发地），
lab 只拷快照：

1. 有界 8 槽发送队列（只记 `(seq, len)`，不复制载荷、不分配），
   `sendData(len, inflight_cap, now_us)` 一次给一段，窗口上限由调用方传
   `min(cwnd, rwnd)`；
2. 累积 ACK 整段出队、部分 ACK 裁队首前缀；RTO 与快重传都只指向**队首**；
3. 主机用例 27 → 32（cap 门控 / 部分 ACK / 队首 RTO / 队列满 / flight 清空），
   `tests/baselines.json` 同步；
4. `ch21-cwnd-emac-lab` 的快照与组件**逐字节相同**（`src/tcp.zig`、`src/cong.zig`）。

真链路结果（`logs/ch21-cwnd.log`）：64 KiB、`mismatches=0`；`cwnd` 1460 → 66996
（1 → 45 MSS），`ssthresh` 未触发；板侧 1.87 MB/s、`srtt` 3.1 ms（vs `ping` 0.737 ms）；
有效在途被 8 槽队列封顶（≈11.7 KiB），所以吞吐跟队列走、不跟 cwnd 走。
**R2.1b 已完成（2026-11-15）**：丢第 10 个数据段（`-m statistic nth`，`pkts=1`）→
`dupack3` + `fast-retx` 同 seq、`ssthresh`=14600/2=7300、`cwnd`=11680（+3 MSS）、
`timeouts=0`、主机 `mismatches=0`（`logs/ch21-cwnd-loss.log`）。**R2.1 到此收口**；窗口缩放/SACK/NewReno/pacing 仍是后续项。

### R2.2 的接缝（已调研，2026-11-15）

`net-sockets` 刻意不碰网口：它的输入是 `netstub.Segment`（10 字节自有线格式：
kind/seq/ack/len+载荷），唯一入口是 `socket.Table.deliver(fd, seg)`，内部再走
`Socket.onSegment`。**出向没有真实钩子**——注入模式下“网络”是脚本，没人把
socket 层要发的段变成帧。

所以 R2.2 分三段：

| 段       | 内容                                                                                                                                                                                                                                     | 判据                                                                                                                                                                                                     |
| -------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| R2.2a ✅ | 适配层落在**生产组件** `components/net-sockets/src/wire.zig`（不是 lab 副本）：`fromTcp`/`toHeader`/`kindOf`/`flagsOf`，RX 的 kind 优先级、TX 的 kind→flags 与端口窗口；`firmware/build.zig` 给 net group 的 host-test 补 `net_tcp` 导入 | **已完成 2026-11-15**（固件仓 `f6431ec`）：四条用例覆盖 6 种 kind 双向往返、优先级表、kind→flags 全覆盖、载荷零拷贝；net-sockets 28 → 32，全仓 353/353                                                   |
| R2.2b ✅ | `ch22-socket-emac-lab`：板侧作**服务端**（`Table.listen`/`takeReady`），socket API 发 64 KiB，主机作客户端 `connect` 并逐字节校验；随后 FIN → TIME_WAIT                                                                                  | **已完成 2026-11-15**（quartz `55e211cc`）：`received=65536 mismatches=0`、板侧 1377646 B/s（双向：收 4096 + 发 65536）、`LISTEN→SYN_RCVD→ESTABLISHED→CLOSING→TIME_WAIT`，`logs/ch22-socket{,-host}.log` |
| R2.2c ✅ | 证据与文档：日志、章节 §22 的实测节、README 深链                                                                                                                                                                                         | **已完成 2026-11-15**：`logs/ch22-socket{,-host}.log`、章节 §22.12.6（三个时间口径、逐条判据）、README 两级深链                                                                                          |

测量纪律直接沿用 ch21 那套：`mcycle` 计时、日志进 trace 环、安静环境连跑两轮。

### R2.2a 已完成（2026-11-15）：适配层在生产组件里

- **接缝**：RX 唯一入口是 `Table.deliver(fd, netstub.Segment)`；**TX 侧原本没有钩子**——
  注入模式下“网络”是脚本，没人把 socket 层要发的段变成帧。这就是 R2.2b 要补的那一段。
- **产物**：固件仓 `components/net-sockets/src/wire.zig`（`f6431ec` + `f345a2a`）：
  `fromTcp` / `toHeader` / `kindOf` / `flagsOf`，双向转换、载荷零拷贝；
  `firmware/build.zig` 给 net group 的 host-test 目标补了 `net_tcp` 导入。
  主机用例 net-sockets 28 → **33**（六种 kind 往返、kind 优先级、flags 全覆盖、载荷视图、
  空 `.data` 退化），全仓 **354/354**。
- **两条契约**（注入模型下看不出来）：`.data` 必须带载荷（空载荷在线上等价于 `.ack`）；
  **socket 层持有偏移、真实连接持有 ISS**——ISS 由 `Conn.activeOpen(iss)`/`listen(iss)` 自己选
  （`txSeqBase()` 握手时是 0，是偏移基线，不是 ISS），两者靠 `wire.Bases` 的加减换算。
- **R2.2b 进度（2026-11-15，固件仓 `bfc6560`）**：先补了 socket 层**缺的出口**——
  注入模型下 `tx_buf` 只是汇，没有任何“取出待发字节”的接口。新增 `txPending()` /
  `txSeqBase()` / `txPeek()`（`drainTx()` 原有），并写死**序号不变量**：`send()` 在缓冲时
  就推进 `snd_nxt`，待发区间的序号恰为 `[snd_nxt - tx_len, snd_nxt)`，真实 `Conn` 的 ISS
  必须与之对齐。主机用例 net-sockets 33 → **35**（顺序、折返、基线前移），全仓 356/356。
- **R2.2b 已完成**（见下文「R2.2b 已上板」）：板侧服务端 listen/accept，socket API 发 64 KiB，
  主机客户端逐字节校验 `mismatches=0`。

#### R2.2b 的架构决定（读完两套 API 后定的，2026-11-15）

把 `Socket` 和 `tcp.Conn` 各自当“一份 TCP 实现”并行驱动会立刻出问题：`Socket` 在
`.syn_rcvd` 只认 ack、**不产生任何出向段**（`spawnChild` 只建对象），而 `Conn` 自己
维护 `snd_nxt/rcv_nxt/RTO`。两条状态机各推各的，序号与重传必然打架。

所以分工定死：

| 角色                                                  | 谁负责                                         | 理由                                                  |
| ----------------------------------------------------- | ---------------------------------------------- | ----------------------------------------------------- |
| **线上真相**（seq/flags/状态/RTO/重传）               | `tcp.Conn`（ch21 已验证）                      | 它才是真的 TCP 实现；有 RTO/快重传/2MSL               |
| **API 表面**（fd 表、tx/rx 缓冲、就绪、EAGAIN、背压） | `Socket` / `Table` / `Loop`                    | 应用看到的 POSIX 语义                                 |
| 翻译                                                  | `wire.fromTcp` / `wire.toHeader`（带 `Bases`） | RX 既喂 `Conn` 也镜像进 `Table`，两者用同一份相对偏移 |

驱动器的主循环（ch22 lab 的 `main.zig`）因此是：

1. RX：真实段 → `conn.onSegment`（线上真相）→ 同段经 `wire.fromTcp` → `tbl.deliver(cfd, seg)`
   （API 表面；`Conn` 负责回 ACK/SYN-ACK，`Socket` 不再自己发）；
2. TX：从 `tbl.socks[cfd].txPeek()` 取字节（按 `txSeqBase` 的偏移），交给组帧器发出去；
   收到覆盖这些字节的 ACK 后才 `drainTx`；
3. 组帧器的载荷来源要抽象：ch21 的 `frame.buildDataFrame` 现在固定用 `sender.fill`
   （可再生图案），ch22 需要**应用数据切片**。做法：把载荷来源改成
   `union(enum) { pattern: *const Sender, bytes: []const u8 }`，两条路径共用同一套
   ETH/IP/TCP 头与最小帧补齐逻辑（`frame.zig` 的既有用例继续覆盖头/长度/补齐）。

#### R2.2b 已上板（2026-11-15）

`practice/zig-esp32-s31/ch22-socket-emac-lab`：板侧用生产 socket 层做**服务端**
（`Table.listen` + `takeReady`），`Socket.send` 写 64 KiB，主机 `connect` 后逐字节校验。

| 指标     | 值                                                           | 证据                           |
| -------- | ------------------------------------------------------------ | ------------------------------ |
| 应用字节 | 收 4096/4096 + 发 65536/65536，`mismatches=0`                | `logs/ch22-socket{-host,}.log` |
| 板侧吞吐 | 1387680 B/s（`elapsed_us=47227`）                            | `logs/ch22-socket.log`         |
| 背压     | 16 次 `rx window update`（主机 4 KiB 被 256 B 窗口分 16 轮） | 同上                           |
| 状态链   | `LISTEN → SYN_RCVD → ESTABLISHED → CLOSING → TIME_WAIT`      | 同上                           |
| 分组     | 69 帧发完全部 64 KiB（≈1460 B/段）                           | 同上                           |

踩到的两个坑（已修，写进 lab README 与 skill）：

1. **握手窗口的自等**：非 SYN 段必须先投给 `cfd orelse backlog[0]`，否则
   “要 `established` 才能 `accept` / 要 `accept` 才投递 ACK”互相等死；
   现象是主机 `connect()` 成功但收不到任何字节。
2. **串口抓取的占口竞态**：先起 `cat` 再烧录会让 esptool 打不开端口（烧录静默失败，
   看起来像“板子不打印”）。`tools/capture.py` 自己用 DTR/RTS 复位，与 esptool 串行使用。

接收方向已补（2026-11-15 第二轮）：主机先发 4096 B，板侧 `recv` 逐字节校验
`mismatches=0`，256 B 窗口被真正填满 16 次。为此在生产 `net-tcp` 新增
`Conn.windowUpdate()`（固件仓 `2dc2ce0`）——TCP 的接收窗口不会因为应用 `recv`
自动变大，不补发纯 ACK 的话对端永远停在 0 窗口上，而两端日志都“正常”。

重传路径已验（同日，lab 模拟丢包）：`-Ddrop-tx=5` 丢弃第 5 个数据段，Conn 走 **RTO** 重发（`rto_retries=2 fast=0`——快重传路径未被这次实验走到）
同一 `seq`，而重传载荷仍从 `tx_buf` 取（`drainTx` 只在 ACK 后调）——主机仍旧 `mismatches=0`。
证据：`logs/ch22-socket-loss{,-host}.log`。本机无 root，所以这是**lab 侧确定性丢弃**，
不是网络丢包。

余下：真实 RST 未测、两条连接的公平性未测；生产 `net-wire` 还没改用 socket 层
（R2.2d 的收口）。

#### 驱动必须自己维护的三个量（socket 层不校验它们，实测确认）

`socket.zig` 的 `onSegment` 有两条“注入模型合法、真链路危险”的宽松（已用用例
`onSegment 不校验序号` 钉死，net-sockets 36 项）：

| 事实                                                              | 后果                                                                                                   |
| ----------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `.data` 分支**不看 `seg.seq`**，直接 `rxPush` 并 `rcv_nxt += n`   | 重传段被镜像第二次 ⇒ 字节**重复**进 `rx_buf`、`rcv_nxt` 多算；症状是主机校验失败而板侧日志“看起来正常” |
| `.ack` 分支**不看 `seg.ack`**，`syn_rcvd` 见 ack 即 `established` | 握手宽松无妨，但**出向** seq 必须精确，错一位主机就乱序/重传                                           |

所以驱动器自己拿三个量：

1. **已收字节数**（按 `Conn` 的 `rcv_nxt`）→ 用于真实 ACK 与通告窗口；
2. **已镜像给 socket 的偏移**（**驱动自持的计数**；别用 `Socket.rcv_nxt`——它被 `onSegment` 压入和
   `recv()` 交付两处推进，是“已收+已交付”之和）→ 去重：只镜像 socket 还没见过的段；
3. **socket 偏移 → 真实 seq**（`Bases.local_iss + offset`）→ 出向组帧。

**基址取 `ISS + 1`**（数据流第一个字节）。若直接传原始 ISS，握手 ACK 会映射成 1 而不是 0，
socket 永远进不了 `established`，而现象像“握手没收到”——排查方向会被带偏。

主机脚本也要换方向：ch22 里**板子是服务端**（`Table.listen` + `accept`，与 socket API 的
形状一致），所以主机是**客户端**——`tools/verify_client.py` 连板侧 `10.42.0.240:40000`，
先发 4096 B（`--send-bytes`）再收 64 KiB，双向逐字节校验。不能再用 ch21 的 `recv_bulk.py`
（那是等别人连进来的监听器），也不能照抄 ch21 的 9000——那是**主机**那一侧的服务端口。

#### 接线时必须守住的三条（R2.2b 的前置，已实测/已写进代码）

1. **序号是“基址 + 偏移”两套**（固件 `11b4b1e`）：socket 层 `seq/ack` 从 0 起按字节计数，
   真实 TCP 从 ISS 起计。`wire.Bases{ local_iss, peer_iss }` 都是“数据流第一个字节”的序号
   （SYN 不占该偏移，lab 里用 `ISS + 1`）；RX `seq ← peer_iss`、`ack ← local_iss`，
   TX 反之。**别把 `txSeqBase()` 当 ISS**——它握手时就是 0。
2. **`drainTx` 只在收到 ACK 之后调**：`tx_buf` 是应用数据的唯一副本，重传还要用。
   ch21 lab 能随手重传是因为载荷是可再生图案，ch22 的应用数据不是。
3. **窗口要与 socket 的接收空间挂钩**：socket 层**没有接收背压**（`rx_cap` 装不下就丢并计数，
   `rx_dropped`），所以板侧通告的 rwnd 必须取 `rx_cap - rx_len`（至少不能超过它），
   否则主机会按 Conn 通告的窗口发出 socket 装不下的数据，表现为“主机逐字节校验失败”，
   而根因在窗口——socket 自检仍会全绿。

### R2.3 已开工（2026-11-15）：先定熵源，再写首包

| 段    | 内容                                                                   | 状态                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| ----- | ---------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| R2.3a | 熵源接缝 `random.Reader`（函数指针 + `secure` 标志）+ ClientHello 编码 | ✅ 固件 `4f6f1ee`（接缝改为只留接口，确定性流移进测试）、`02d7ad0`；net-tls-http 44 项                                                                                                                                                                                                                                                                                                                                                             |
| R2.3b | **硬件熵源** LP TRNG                                                   | ✅ 板级 `rng.zig`：地址/序列取自本机 IDF（`DR_REG_TRNG_BASE=0x20814000`、数据 `+0x48`、`LP_PERICLKRST.rng_ctrl@0x2071003c`）；板上冒烟 `rng: distinct=1`（`logs/rng-smoke.log`）                                                                                                                                                                                                                                                                   |
| R2.3c | 握手驱动（客户端状态机 + 密钥切换）                                    | ✅ 组件侧完成（固件 `e90e272`、`79f3f84`，net-tls-http 56 项）：脚本服务端跑完整链、Finished 真验、established 后用 `server_ap` 解应用数据、错误可分辨（`BadFinished`/`RecordAuthFailed`/`ServerAlert`）。**信任边界**：`trust_cert_der` 是 PIN 语义（用钉住的证书验 CV），不做链信任/域名匹配                                                                                                                                                     |
| R2.3d | 板侧 HTTPS GET                                                         | ✅ **已完成 2026-11-15**：TLS 1.3 + GET 3937 B；PIN 与链两种信任模式都上板。链模式含**有效期闸门**：注入 `-Depoch`（标注 UNTRUSTED）后，正例 `expiry_checked=true`（`logs/ch23-tls-chain-expiry-ok.log`）、反例 epoch=2030 → `CertificateExpired` 且不发 GET（`logs/ch23-tls-chain-expired.log`）。可信时钟已能取时并存 epoch（`logs/ch23-clock-ok.log`，两阶段）；仍缺 `counter` 速率标定/掉电保时（或 ch05 网络授时）、CA 库、多级链、revocation |

**驱动必须特判的两种记录（真实服务器会发）**：`ChangeCipherSpec`(0x14)——OpenSSL 默认
为中间盒兼容发一条哑 CCS，驱动要**静默跳过**（`tls_protect.open` 只认 0x17，必须先过滤）；
`alert`(0x21)——要把 level+description 打出来，而不是当解析错误吞掉，因为服务端拒绝
ClientHello（例如没有共同套件）时发的正是它。

**证据边界（必须写进任何 R2.3 的结论里）**：随机数来自板级 TRNG（`secure = true`）时，
那轮 TLS 的随机性才算真实；只要来源是测试流（`secure = false`），结论只能到
**报文编码与密钥调度接线**，不能声称会话安全。`Reader.cryptographicallySecure()`
就是给日志引用的判据——别再写“没有寄存器映射”，那是被证伪的旧说法。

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
