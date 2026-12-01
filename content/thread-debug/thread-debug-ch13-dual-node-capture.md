---
title: "Thread 调试实战（十三）：双节点实验的空口抓包实战"
date: 2026-12-02 02:10:00
pin: false
description: "用两块板子抓自己网络的 802.15.4 帧：Wi-Fi 网卡为什么抓不到 Thread，节点固件里的抓帧回调怎么把收发的每一帧导出成 pcapng，Thread 密钥在 Wireshark 里怎么填，以及入网、Border Router 重新入网、地址查询、链路维持、Leader 切换五个流程的真实帧序。"
tags: [thread-debug, Thread, OpenThread, Debugging, Hardware]
---

# Thread 调试实战（十三）：双节点实验的空口抓包实战

> [!info] Thread 调试实战系列 0. [[thread-debug|系列索引]]
> 上一章：[[thread-debug-ch12-casebook-checklist|第十二章：案例手册与调试清单]]
> **第十三章：双节点实验的空口抓包实战**（当前章）
> 下一章：实战篇到此为止。配套的固件、工具和抓包文件在 `practice/thread-lab`（[套件说明](/static/code/#/thread-lab/README.md)、[抓包说明](/static/code/#/thread-lab/sniff/README.md)）

> [!note] 本章证据口径
> 全部帧序取自 2026-12-02 在 ESP32-S31-Korvo-1（Border Router）和 ESP32-C6（节点）上的真实抓包，文件在 `practice/thread-lab/sniff/pcaps/`，串口原文在同目录的 `logs/`。凡是没有单独做过对照实验的解释，都写成「推断」。

## 本章装备清单

| 分类 | 装备                                | 状态 | 用途                                 |
| ---- | ----------------------------------- | ---- | ------------------------------------ |
| 已有 | 两块 802.15.4 板（本章是 S31 + C6） | 已有 | 节点兼抓包点，不需要第三块 sniffer   |
| 已有 | 两个串口                            | 已有 | 每块板一个，导出帧并下发命令         |
| 已有 | 电脑 + Wireshark 4.x                | 已有 | 解密、看帧序                         |
| 可选 | 本机 Wi-Fi 网卡                     | 已有 | 只用来看 Border Router 的 Wi-Fi 一侧 |

## 13.1 这一章换一种证据

第三章把抓包的原理讲完了，但那里的帧序是格式示意，本章拿真板子把自己的网络抓一遍。两件事和第三章不同：

- 没有 sniffer 板。网络里只有两个节点，每一次传输至少经过其中一块板，所以让节点把 MAC 层收发的帧导出来，记录就是完整的。
- 帧是真实的。时间、地址、重传、漏收都是当时的值，包括不好看的部分。

## 13.2 Wi-Fi 网卡抓不到 Thread

Thread 和 Wi-Fi 只在频段上重叠，物理层是两套东西：

|        | Thread                 | Wi-Fi                    |
| ------ | ---------------------- | ------------------------ |
| 标准   | IEEE 802.15.4          | IEEE 802.11              |
| 调制   | O-QPSK / DSSS          | OFDM                     |
| 速率   | 250 kbit/s             | 数十到数百 Mbit/s        |
| 信道   | 11–26，每隔 5 MHz 一条 | 1–13，每条占 20 MHz      |
| 本实验 | 信道 24（2475 MHz）    | 热点在信道 4（2427 MHz） |

Wi-Fi 芯片只解调 802.11。监听模式下 Thread 信号对它只是噪声，解不出任何一帧。本实验里两者连频率都不重叠：热点在信道 4，只占 2417–2437 MHz；Thread 在信道 24，2475 MHz。所以这一节没有做「两边同时抓，再看 Wi-Fi 网卡里有没有 Thread 帧」的对照实验，这个结论来自芯片的解调能力，不来自这次抓包。

本机网卡（iwlwifi）能抓的是 Border Router 连手机热点的那一段 802.11。实测的两种做法和结果：

| 做法                          | 结果                                                                                                                                 |
| ----------------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| 监听接口和已连接的 STA 并存   | 驱动允许，但只收到广播和发往本机的帧。40 秒里热点只有 1 个 beacon 和 3 个 Probe Response，S31 与热点之间的认证、关联、数据一帧都没有 |
| 断开 STA 只开监听，没有锁信道 | 网卡在扫描，信道来回跳。抓到 S31 主动扫描时热点回给它的 8 个 Probe Response，认证和关联那一小段不在信道 4 上，漏掉了                 |

第三种做法（断开 STA、锁在信道 4）需要管理员授权，没有等到确认，所以本章没有 Wi-Fi 一侧的关联流程。

## 13.3 节点即抓包点

OpenThread 提供回调 `otLinkSetPcapCallback`。收到的帧在 MAC 层过滤和解密之前交给应用，还是空口上的原样；发出的帧在加密之前交给应用，是明文。套件里的组件 `lab_ot_tap`（[源码](/static/code/#/thread-lab/common/lab_ot_tap/lab_ot_tap.c)）注册这个回调，把帧和时间戳一起拷进队列，由低优先级任务打成一行，经控制台串口输出：

```text
OT-TAP <T|R> <time_us> <len> <rssi|-> <十六进制 PSDU>
```

`T` 是本节点发的，`R` 是收到的，`time_us` 是节点自己的微秒时钟。这个选项默认关闭，在 `idf.py menuconfig` 的「Thread lab: 802.15.4 frame tap」里打开。

电脑这一侧由 [ot_tap.py](/static/code/#/thread-lab/sniff/tools/ot_tap.py) 把两块板的输出合成一个 pcapng。它做三件事：

1. **合并**。两块板同时抓时，每一次传输尝试取发送方的副本作为数据包，接收方的那一份写进注释：`received by the c6 tap, rssi -10 dBm`，或者 `not seen by the c6 tap`。
2. **对齐时钟**。帧间隔用节点自己的时钟，串口再慢也不会把帧序拉开；两个时钟之间用配对的收发副本对齐；节点重启后时钟归零，工具按时钟段分别处理。
3. **还原发送帧**。节点发的帧在射频加密之前被抓到，是带安全头的明文，MIC 的位置是占位字节。工具去掉安全头和占位，Wireshark 就能直接读。

边界要先知道，否则会把工具的行为读成网络的问题：

| 现象                       | 原因                                                                                                                                                                                                |
| -------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 同一帧连续出现好几次       | 回调在每次发送尝试时都触发，MAC 重传会各记一次。注释说的是这一份：`received by …` 是对端记录到了这一份；`repeat transmission, … logged another copy` 是对端没记录到这一份，但记录到了同一帧的另一份 |
| `not seen by the xxx tap`  | 这一帧不管发了几次，对方的射频一次都没有交付。回调在收帧成功时触发，早于 MAC 层的过滤，所以对方在线时这一栏就是漏收                                                                                 |
| ACK 帧不在文件里           | ACK 不经过 MAC 层的这个回调                                                                                                                                                                         |
| 第三方设备之间的单播抓不到 | 射频只交给本节点发往自己的帧和广播帧。两节点网络不受影响                                                                                                                                            |

## 13.4 解密：密钥表怎么填

节点收到的帧和 MLE 帧是加了密的。Wireshark 的 IEEE 802.15.4 密钥表每条记录三列，本实验只需要一条：

| 列             | 值                                 | 说明                         |
| -------------- | ---------------------------------- | ---------------------------- |
| Decryption key | `b3914792d44f45b6c7d76eb9306eec94` | dataset 里的 Network Key     |
| Key index      | 任意（填 1）                       | Thread hash 模式不使用这一列 |
| Key hash       | `Thread hash`                      | MLE 的密钥由它和密钥源派生   |

这是 ESP-IDF `ot_cli` 示例里的公开密钥，可以放心写进文章；换成自己的网络时填自己的。第三章提醒过钥匙别外传，那条仍然成立。

命令行打开：

```bash
wireshark -r x.pcapng -d udp.port==61631,coap \
    -o 'uat:ieee802154_keys:"b3914792d44f45b6c7d76eb9306eec94","1","Thread hash"'
```

`-d` 把 UDP 61631 解析成 CoAP，Thread 的管理报文（地址查询、网络数据注册）都走这个端口。节点发的帧在文件里已是明文，不需要密钥。

## 13.5 五个流程的真实帧序

时间从每次抓包开始算，单位秒。S31 的链路本地地址以 `fe80::a491` 开头，C6 以 `fe80::9264` 开头。

### 13.5.1 入网：Link Request 到 Data Response

S31 是 Leader，重置 C6（`pcaps/01-c6-reset-attach.pcapng`）：

| 时间           | 方向          | 帧                      | 说明                                           |
| -------------- | ------------- | ----------------------- | ---------------------------------------------- |
| 0.000          | S31 → ff02::1 | Advertisement           | 重置前最后一帧                                 |
| 4.763          | C6 → ff02::2  | Link Request            | C6 启动后找路由器；S31 的 tap 没有记录到这一帧 |
| 10.159         | C6 → ff02::2  | Link Request            | 5.4 秒后再发一次，这次 S31 记录到了            |
| 10.494–10.550  | S31 → C6      | Link Accept，连发 4 次  | C6 的 tap 只记录到一份，按时间对上是第 4 份    |
| 10.614、10.648 | C6 → S31      | Data Request，2 次      | S31 记录到一份，是第 2 份                      |
| 10.680–10.750  | S31 → C6      | Data Response，两个分片 | 第二个分片发了 4 次，C6 记录到的是第 4 次      |
| 11.069–11.089  | C6 → ff02::1  | 数据、Data Response     | C6 以路由器身份广播                            |

![C6 重启入网的帧序，过滤条件 mle](assets/thread-debug-ch13-c6-attach-wireshark.png)

第四章的 attach 状态机在这里是逐帧对应的：请求发出去没人应，就重发；应答到了，就要网络数据。多出来的是示意帧序里看不到的一层：**同一个 Link Accept 连发 4 次，C6 只记录到最后一份**，见 13.6。

### 13.5.2 Border Router 重新入网

重置 S31，C6 在线（`pcaps/02-s31-reset-border-router.pcapng`）。前四步和上面方向相反：9.541 秒 S31 发 Link Request，9.953 秒 C6 回 Link Accept，10.032 秒 S31 发 Data Request。接着：

| 时间           | 方向          | 帧                                   | 说明                                                    |
| -------------- | ------------- | ------------------------------------ | ------------------------------------------------------- |
| 10.043、10.053 | C6 → S31      | MLE Data Response，两个 6LoWPAN 分片 | 网络数据有 166 字节，一帧装不下，拆成 128 + 38 字节     |
| 10.112–10.134  | S31 → 广播    | 6LoWPAN 数据，3 次                   | C6 的 tap 记录到一份，是第 3 份                         |
| 10.154–10.253  | S31 → ff02::1 | Data Response，共 6 次               | C6 的 tap 记录到其中 3 份；S31 把自己的网络数据广播出去 |
| 约 10.5        | 串口          | `Role detached -> leader`            | S31 恢复成 Leader，C6 仍为 router                       |

Wireshark 的数据包列表里，重组后的完整报文显示在最后一个分片上，前一个分片只显示 `6LoWPAN Data`。

### 13.5.3 ping 与地址查询

S31 是 Leader、C6 是 router 时，S31 先 ping C6 的 RLOC，再 ping C6 的 ML-EID（`pcaps/03-ping-and-address-query.pcapng`）：

| 时间          | 方向                  | 帧                       | 说明                                                                                                                      |
| ------------- | --------------------- | ------------------------ | ------------------------------------------------------------------------------------------------------------------------- |
| 0.000–0.058   | C6 ↔ S31，RLOC 地址   | Echo request、reply      | 直接可达，74 ms；请求发了 3 次，S31 记录到第 3 次                                                                         |
| 4.989–5.070   | S31 ↔ C6，RLOC 地址   | Echo request、reply      | 88 ms；应答发了 4 次，S31 记录到第 4 次                                                                                   |
| 9.998         | S31 → ff03::2         | CoAP `POST a/aq`         | 地址查询：这个 ML-EID 在哪个 RLOC 后面                                                                                    |
| 10.010        | C6 → S31              | CoAP `a/an`              | 地址通知                                                                                                                  |
| 10.021–10.100 | S31 ↔ C6，ML-EID 地址 | Echo request、reply      | 地址查到了，报文按 ML-EID 发；请求发了 5 次，C6 记录到第 5 次                                                             |
| 10.050–10.198 | S31 ↔ ff03::2、C6     | `a/aq` 重发 3 次、ACK ×4 | `a/aq` 的 3 次重发里有 2 次是 C6 发的，报文标识和 S31 那次相同，S31 都没收到；ACK 是同一帧在 MAC 层重传，C6 记录到第 4 份 |
| 17.998–18.070 | S31 ↔ C6，ML-EID 地址 | Echo request、reply      | 第二次 ping，没有地址查询                                                                                                 |

第五章讲 RLOC 和 ML-EID 两套地址时的那句话，「ML-EID 要先问 Leader」，在这里是一对 CoAP 报文（`a/aq` 和应答它的 `a/an`，各自都重发过）；而第二次 ping 没有，因为映射已经缓存。

### 13.5.4 空闲时的链路维持

90 秒不碰网络（`pcaps/04-idle-link-maintenance.pcapng`）：一共 23 次传输，全部是 MLE Advertisement，没有别的流量。C6 发了 8 次，间隔 8 到 14 秒不等，S31 漏了其中 4 次；S31 发了 15 次，是 7 个广播，其中 4 个重传过，C6 每个都记录到了。

### 13.5.5 Leader 切换与 Border Router 注册

S31 是 Leader。让 S31 执行 `ot thread stop`，过 215 秒再 `ot thread start`（`pcaps/05-leader-change.pcapng`）：

| 时间            | 方向          | 帧                            | 说明                                                      |
| --------------- | ------------- | ----------------------------- | --------------------------------------------------------- |
| 1.5             | 串口          | S31 `Role leader -> disabled` | Leader 离开                                               |
| 9.5–203         | C6 → ff02::1  | Announce，约每 21 秒一次      | C6 是网络里唯一的 router                                  |
| 98.9–101.3      | C6 → S31      | Link Request，7 次            | S31 的射频记录到 3 次，但 Thread 已关，没有应答           |
| 118.8–131.8     | C6 → ff02::2  | Parent Request，多次          | 退一步按 child 重新找父节点，也没有应答                   |
| 约 133          | 串口          | C6 `Role router -> leader`    | C6 自己成为 Leader，分区 ID 从 1928166507 变成 2013324430 |
| 216.1–222.0     | S31 → ff02::2 | Link Request，多次            | S31 回来了，先按 router 找路由器，C6 没有回 Link Accept   |
| 224.3           | S31 → ff02::2 | Parent Request                | 改成找父节点                                              |
| 224.4           | C6 → S31      | Parent Response，2 次         | S31 记录到第 2 次                                         |
| 225.1           | S31 → C6      | Child ID Request，3 次        | C6 记录到第 3 次                                          |
| 225.1           | C6 → S31      | Child ID Response             | S31 这次是 child，RLOC16 是 `0x6001`                      |
| 225.2           | S31 → Leader  | CoAP `POST a/sd`              | Border Router 向 Leader 注册网络数据                      |
| 225.240–225.290 | Leader → S31  | CoAP ACK `2.04 Changed`，3 次 | 注册成功；S31 记录到第 3 次                               |

这张表里有四处值得记：

- Leader 走了以后，剩下的 router 不是立刻接班。C6 先试重新建链，再试找父节点，都没有结果，约 130 秒后才自己成为 Leader。
- 回来的旧 Leader 没有拿回身份。它的 Link Request 没人应，最后是以 child 身份重新入网。
- Border Router 注册（第六章）在空口上就是一条 CoAP：`POST a/sd`，Leader 回 `2.04 Changed`。
- `ot thread stop` 停的是协议栈，不是射频。S31 关着 Thread 的那段时间，它的 tap 照样记录到了 C6 的 18 帧，只是不回。

## 13.6 抓包里看到的重传

每个抓包按发送方数三样。「发送」是传输次数，重传的每一份单独算；「其中重传」是同一帧又发了一份、而这一份对端没有记录到的次数，同一帧的另一份记录到了；「对端没记录到」是每一份对端都没有记录到的帧数。

| 流程            | S31 发送 | 其中重传 | 对端没记录到 | C6 发送 | 其中重传 | 对端没记录到 |
| --------------- | -------- | -------- | ------------ | ------- | -------- | ------------ |
| C6 重置入网     | 15       | 8        | 0            | 12      | 1        | 3            |
| S31 重置入网    | 31       | 14       | 0            | 12      | 0        | 5            |
| ping 与地址查询 | 18       | 7        | 0            | 18      | 7        | 4            |
| 空闲链路维持    | 15       | 8        | 0            | 8       | 0        | 4            |
| Leader 切换     | 17       | 8        | 0            | 80      | 10       | 42           |

能确定的事实有三个。

- 两个节点都在重传。Leader 切换以外的四个流程里，S31 的 79 次传输有 37 次是重传，C6 的 50 次里有 8 次。前面几份对端没记录到、最后一份才记录到的例子很多：Link Accept 发了 4 次，Child ID Request 发了 3 次，`a/sd` 的应答发了 3 次，对端都只收到最后一份。
- S31 发的帧，C6 每一帧都至少记录到一份，五个流程无一例外。
- C6 发的帧里有 58 帧 S31 一份都没记录到，全是广播或多播（Advertisement、Announce、发到 ff02::2 和 ff03::2 的请求），没有一帧单播。其中只有 2 帧（ping 流程里 C6 转发的 `a/aq`）发出时 S31 正处在自己的发送过程里，半双工的射频发的时候收不到；其余 56 帧 S31 当时没有在发送。

Leader 切换那一行的 42 帧要拆开看。31 帧落在 S31 关掉 Thread 的那段时间；另外 11 帧是 S31 的 Thread 开着的时候漏掉的，1 帧在关之前，10 帧在恢复之后，全部是广播。恢复之后 C6 发给 S31 的单播（Parent Response、Child ID Response、三条 CoAP 应答）S31 都记录到了，14 次广播却漏了 9 次；从 241 秒到抓包结束，S31 的 tap 没有再记录到任何一帧，而它的串口还在每 4 秒打印一行日志，固件没有停。

推断（没有做对照实验）：重传多半是发送方没有听到 ACK。S31 的 Wi-Fi 和 802.15.4 共用一条射频，IDF 的共存支持表把「Wi-Fi STA + Thread Router」标为 C1，即「支持，但性能不稳定」。但 C6 没有 Wi-Fi 也会重传，ping 那个流程里它的应答发了 4 次；S31 漏掉的又全是广播。所以原因不止一个，要分清，得把同一流程在关掉 S31 Wi-Fi 的固件上再抓一次。

## 13.7 复现

固件、工具和五个流程的完整命令在 [抓包说明](/static/code/#/thread-lab/sniff/README.md)。最小的一条：

```bash
cd practice/thread-lab/sniff/tools
python3 ot_tap.py --out attach.pcapng --seconds 45 \
    --node s31=/dev/ttyUSB0 --node c6=/dev/ttyUSB1 --raw-dir ../logs/attach \
    --step wait:3 --step mark:C6-reset --step reset:c6 --step wait:38
TSHARK=/path/to/tshark tools/thread_dissect.sh attach.pcapng
```

没有板子的时候，仓库里的串口原文可以重建成帧序和注释相同的文件（绝对时间以日志文件的修改时间为准）：

```bash
python3 ot_tap.py --from-log ../logs/01-c6-reset-attach --node s31 --node c6 --out 01.pcapng
```

---

## 本章小结

- **Wi-Fi 网卡抓不到 Thread**：两者物理层不同。监听模式和已连接的 STA 并存时，连 Border Router 的 802.11 单播也抓不到（13.2）。
- **节点就是抓包点**：`otLinkSetPcapCallback` 把 MAC 层收发的帧交给应用。两节点网络里两块板同时导出，记录完整，只缺 ACK 帧（13.3）。
- **三类帧三种处理**：节点发的帧抓到时是明文，去掉安全头即可；收到的帧和 MLE 帧要用 dataset 的 Network Key，密钥表选 `Thread hash`（13.4）。
- **五个流程都能逐帧对上章节**：入网对应第四章，地址查询和 Leader 切换对应第五章，`a/sd` 注册对应第六章（13.5）。
- **重传是真实存在的**：两个节点都有。S31 发的帧 C6 都靠重传至少收到一份，S31 漏掉的整帧全是广播，原因没有单独验证（13.6）。

**本章自查清单**：

- [ ] 两块板的串口都出现 `802.15.4 frame tap enabled`
- [ ] 双 tap 抓包的注释里能看到 `received by … tap` 和 `not seen by … tap`
- [ ] Wireshark 里 MLE 帧能解出命令名，UDP 61631 能解析成 CoAP
- [ ] 能对着 13.5.1 的表读出一次入网，并指出哪一步在重发
- [ ] 知道 `repeat transmission` 和 `not seen` 各自不能说明什么

### 本章事实出处清单

| 事实                                                    | 出处                                                                                                                                                       |
| ------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 帧序、时间、重传统计                                    | `practice/thread-lab/sniff/pcaps/01…05-*.pcapng` 及同目录 `logs/`，2026-12-02 实测                                                                         |
| 抓帧回调的语义（收发都触发、早于安全处理和 MAC 层过滤） | OpenThread `include/openthread/link.h` 里 `otLinkPcapCallback` 的注释、`src/core/mac/sub_mac.cpp` 的 `HandleReceiveDone` 和 `HandleTransmitStarted`        |
| 密钥表三列与 `Thread hash`                              | Wireshark 4.6.10 的 `uat:ieee802154_keys`，逐项试出来的                                                                                                    |
| 网卡监听模式的两种结果                                  | `practice/thread-lab/sniff/pcaps/06-…pcap`、`07-…pcap`                                                                                                     |
| 「STA + Thread Router 为 C1」                           | IDF v6.1 `docs/en/api-guides/coexist.rst` 的支持表                                                                                                         |
| 入网、地址、Leader 选举、BR 注册的协议口径              | [[thread-debug-ch04-network-formation-commissioning\|第四章]]、[[thread-debug-ch05-routing-topology\|第五章]]、[[thread-debug-ch06-border-router\|第六章]] |
| 抓包方法论与信道重叠                                    | [[thread-debug-ch03-802154-sniffing\|第三章]]、[[thread-debug-ch09-802154-rf-phy\|第九章]]                                                                 |
