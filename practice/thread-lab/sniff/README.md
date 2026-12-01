# Thread 空口抓包（thread-lab sniff）

把 thread-lab 双节点网络里的真实 802.15.4 帧抓下来，存成 pcapng，用 Wireshark 解密查看。不需要第三块板子：抓包点就是网络里的节点本身。

![C6 重启入网的 MLE 帧序](wireshark-c6-attach.png)

## 为什么不用 Wi-Fi 网卡

Thread 跑在 IEEE 802.15.4 上，Wi-Fi 网卡只解调 802.11。两者只在 2.4 GHz 频段上重叠，物理层不同，监听模式抓到 Thread 信号也只是一串无法解析的噪声。Wi-Fi 网卡能抓的只有 Border Router 的 Wi-Fi 一侧，见下文「Wi-Fi 一侧」。

## 原理

OpenThread 提供回调 `otLinkSetPcapCallback`：收到的帧在 MAC 层过滤和解密之前交给应用，是空口上的原样；发出的帧在加密之前交给应用，是明文。套件里的 `common/lab_ot_tap` 组件注册这个回调，把每一帧打成一行，经控制台串口输出：

```text
OT-TAP <T|R> <time_us> <len> <rssi|-> <十六进制 PSDU>
```

- `T` 是本节点发出的帧，`R` 是收到的帧；`time_us` 是节点自己的微秒时钟。
- 两节点网络里每一次传输都至少经过其中一块板，所以**两块板同时开 tap，记录就是完整的**（ACK 帧不经过回调）。

需要知道的边界：

| 现象                                     | 原因                                                                                                                                                                                                |
| ---------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 本节点发出的帧是明文，安全头后面没有 MIC | 回调在射频做 MAC 层加密（key id mode 1）之前触发。MLE 帧（key id mode 2）已在软件层加密，不受影响。`ot_tap.py` 会去掉这类帧的安全头和 MIC 占位                                                      |
| 同一帧连续出现好几次                     | 回调在每次发送尝试时都触发，MAC 重传会各记一次。注释说的是这一份：`received by …` 是对端记录到了这一份；`repeat transmission, … logged another copy` 是对端没记录到这一份，但记录到了同一帧的另一份 |
| 对端 tap 有时记录不到某帧                | `not seen by the xxx tap`：这一帧不管发了几次，对端的射频一次都没有交付。回调在收帧成功时触发，早于 MAC 层过滤，所以对端在线时这就是漏收；对端重启时也会这样                                        |
| 重启后时间轴不能直接比                   | 每次复位节点时钟从 0 开始。工具按时钟段对齐，对不上的段退回主机时钟                                                                                                                                 |

## 步骤

1. 两块板都打开 tap（默认关）：`idf.py menuconfig` → `Thread lab: 802.15.4 frame tap`（S31 用 `idf.py --preview menuconfig`），重新编译烧录。串口出现 `802.15.4 frame tap enabled` 即生效。
2. 抓包。两块板各占一个串口，`--step` 按顺序驱动：

   ```bash
   cd practice/thread-lab/sniff/tools
   python3 ot_tap.py --out ../pcaps/01-c6-reset-attach.pcapng --seconds 45 \
       --node s31=/dev/ttyUSB0 --node c6=/dev/ttyUSB1 --raw-dir ../logs/01-c6-reset-attach \
       --step wait:3 --step mark:C6-reset --step reset:c6 --step wait:38
   ```

   步骤语法：`wait:秒数`、`mark:文字`（注释挂在下一帧上）、`reset:节点`、`cmd:节点:命令`（往该节点控制台发一行 `ot-cli` 命令）。

3. 查看。`tools/thread_dissect.sh` 用 tshark 打开，自动带上 CoAP 端口和 Thread 密钥：

   ```bash
   TSHARK=/path/to/tshark tools/thread_dissect.sh ../pcaps/03-ping-and-address-query.pcapng
   ```

   图形界面用同样的参数启动 Wireshark：

   ```bash
   wireshark -r x.pcapng -d udp.port==61631,coap \
       -o 'uat:ieee802154_keys:"b3914792d44f45b6c7d76eb9306eec94","1","Thread hash"'
   ```

4. 没有硬件时可以从串口日志重建出帧序和注释相同的 pcapng（绝对时间以日志文件的修改时间为准）：

   ```bash
   python3 ot_tap.py --from-log ../logs/01-c6-reset-attach --node s31 --node c6 \
       --out 01.pcapng
   ```

依赖：`pyserial`（ESP-IDF 的 Python 环境自带）、Wireshark 4.x。文件用 link type 230（802.15.4，无 FCS）和绝对 UTC 时间，每帧的注释里有方向、RSSI 和对端是否收到。

## 解密

Wireshark 的 IEEE 802.15.4 密钥表每条记录三列：密钥、密钥序号、哈希模式。本实验的 dataset 是 ESP-IDF `ot_cli` 示例里的公开密钥：

| 字段           | 值                                 | 说明                         |
| -------------- | ---------------------------------- | ---------------------------- |
| Decryption key | `b3914792d44f45b6c7d76eb9306eec94` | dataset 的 Network Key       |
| Key index      | 任意（填 1）                       | Thread hash 模式不使用这一列 |
| Key hash       | `Thread hash`                      | MLE 帧的密钥由它派生         |

本节点发出的帧在抓包文件里已是明文，不需要密钥。

## 抓到的五个流程

每个 pcapng 在 `pcaps/`，对应的串口原文在 `logs/<同名目录>/{s31,c6}.log`。时间从抓包开始算。

| 文件                                | 触发                                   | 帧里的主线                                                                                                                                                                                                                                                               |
| ----------------------------------- | -------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `01-c6-reset-attach.pcapng`         | 重置 C6，S31 是 Leader                 | C6 → `ff02::2` Link Request（4.8 s，S31 的 tap 没记录到，10.2 s 重发）→ S31 Link Accept（连发 4 次）→ C6 Data Request → S31 Data Response → 之后两侧周期 Advertisement                                                                                                   |
| `02-s31-reset-border-router.pcapng` | 重置 S31（Border Router）              | S31 Link Request → C6 Link Accept → Data Request → 网络数据（166 字节，分两个 6LoWPAN 分片）→ Data Response 广播 → 之后 S31 以 Leader 身份回来                                                                                                                           |
| `03-ping-and-address-query.pcapng`  | S31 先 ping C6 的 ML-EID，再 ping 一次 | CoAP `a/aq`（地址查询，发往 `ff03::2`）→ C6 回 `a/an` → ICMPv6 Echo → 回显。第二次 ping 同一个 ML-EID 没有地址查询，直接 Echo                                                                                                                                            |
| `04-idle-link-maintenance.pcapng`   | 90 秒不碰                              | 23 次传输，全部是 MLE Advertisement：C6 8 次，S31 15 次（含重复发送）                                                                                                                                                                                                    |
| `05-leader-change.pcapng`           | Leader S31 停 Thread 215 秒再启动      | C6 约每 21 s 发 Announce，99 s 起向 S31 发 Link Request 无应答，119 s 起改发 Parent Request，约 133 s 成为新 Leader（分区 ID 变了）。S31 回来后 Link Request 无人应答，改走 Parent Request → Parent Response → Child ID → CoAP `POST /a/sd` 到 Leader，回 `2.04 Changed` |

`05` 里的 `a/sd` 就是 Border Router 向 Leader 注册网络数据，第六章讲的流程在这一帧上能看到。

## Wi-Fi 一侧

Border Router 连手机热点这段是 802.11，本机网卡（iwlwifi）的监听模式能抓。实测结论：

| 做法                                  | 结果                                                                                                                                             |
| ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| 监听接口与已连接的 STA 并存（信道 4） | 能用，但只收到广播和发往本机的帧：40 秒里热点 `test` 只有 1 个 beacon 和 3 个 Probe Response，S31 与热点之间的单播（认证、关联、数据）一帧都没有 |
| 断开 STA，只开监听，信道没锁住        | 网卡在扫描，信道来回跳：抓到 S31 主动扫描时热点回给它的 8 个 Probe Response（`pcaps/07-…pcap`），认证和关联那一段不在信道上，漏掉了              |
| 断开 STA，只开监听，锁信道 4          | 没有跑成：需要管理员授权，等了 220 秒没有确认                                                                                                    |

所以 Wi-Fi 一侧目前只有扫描阶段的证据。要把 SAE 认证、关联和四次握手抓全，得用第三种做法：锁在信道 4 的纯监听模式，期间本机 Wi-Fi 会断开约一分钟。

## 文件

| 路径                                            | 作用                                                      |
| ----------------------------------------------- | --------------------------------------------------------- |
| `tools/ot_tap.py`                               | 串口转 pcapng，双 tap 合并、时钟对齐、发送帧去安全头      |
| `tools/thread_dissect.sh`                       | tshark 封装：CoAP 端口 + Thread 密钥                      |
| `../common/lab_ot_tap/`                         | 固件组件，`CONFIG_LAB_OT_TAP`                             |
| `pcaps/01…05-*.pcapng`                          | 五个 Thread 流程                                          |
| `pcaps/06-wifi-side-monitor-next-to-sta.pcap`   | 本机网卡监听与 STA 并存时收到的热点帧（已只保留热点相关） |
| `pcaps/07-wifi-side-monitor-only-unlocked.pcap` | 纯监听未锁信道时，热点回给 S31 的 Probe Response          |
| `logs/<流程>/{s31,c6}.log`                      | 两块板的串口原文，可用 `--from-log` 重建 pcapng           |
