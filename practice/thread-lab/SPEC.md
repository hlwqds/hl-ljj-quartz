# Thread 双节点入网实验（S31 Border Router + C6 节点 + Android）

## 用户意图（原样保留）

> 我准备在两台esp设备中实验thread，做两个节点的入网实验，请你实现以下，我们现在有两台设备一个是esp32-s31还有一个是esp32-c6，最好能有一台是BR，支持通过app来展示当前网络中的设备。是的，我们也有一台手机。请调研和制定方案，然后实现和调试，谢谢

## 目标

- **ESP32-S31-Korvo-1**：Thread **Border Router**，以 Wi-Fi STA 接入手机热点，通过 HTTP 提供当前 Thread 网络的设备列表。
- **ESP32-C6**：Thread 节点（FTD），加入同一个 Thread 网络。
- **Pixel 8a**：开热点；App 自动发现 S31，定时拉取设备列表并展示。

## 硬件与环境

- S31：`/dev/ttyUSB0`，ESP32-S31，Wi-Fi 6 + 802.15.4，MAC `1c:29:04:d1:99:28`。
- C6：`/dev/ttyUSB1`，ESP32-C6 QFN40，802.15.4，MAC `90:64:9b:90:cd:fc`。
- ESP-IDF v6.1.0；S31 target 为 preview，必须 `idf.py --preview`。
- 手机：Pixel 8a，Android 17；JDK 21、Android SDK 37。
- 参考工程：`~/esp/esp-idf/examples/openthread/ot_br`、`ot_cli`。

## 网络拓扑

```text
Pixel 8a ──热点 10.64.93.4/24── S31 (Wi-Fi STA + Thread BR) ──802.15.4 ch24── C6 (Thread 节点)
   App ──HTTP 80 / UDP 49199──▶ 10.64.93.219（DHCP）
```

- Thread 网络使用**固定 Active Dataset**（见 PROTOCOL.md），两块板每次开机同一网络。
- 角色由 Thread 协议自行选举，不固定：两块板都当过 Leader。

## 关键决策（均有实测依据）

| 现象                                                           | 结论                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| -------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| S31 同时开 Wi-Fi SoftAP 与 Thread                              | beacon 可见，但手机关联/DHCP/ping 失败；只开 AP 正常。Wi-Fi 与 15.4 共用射频，改为 STA。IDF v6.1 的《RF Coexistence》（`docs/en/api-guides/coexist.rst`）支持表同样把 SoftAP + Thread Router 标为 X（不支持），STA + Router 为 C1（支持但性能不稳），并建议产品用双 SoC。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| Thread 启动后再调共存接口                                      | 分别单独加回 `esp_coex_wifi_i154_enable()` 和 `esp_coex_preference_set()`，实测都无影响（各 ping 10/10、HTTP 3/3）。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| Wi-Fi 省电开还是关                                             | Wi-Fi 一侧只影响延迟：同一信道背靠背各测 200 个 ping、20 次 HTTP，都 0 丢包；开省电 RTT 均值 64 ms、最高 490 ms，关省电均值 26 ms、最高 159 ms。Thread 一侧相反（2026-12-04 三块板对照，见下文「两跳流水线里的重传分布」）：Border Router 的 Wi-Fi 常开时，发往它的帧只有约 57% 一次成功，一个 32 KB 报文约 19 秒；开省电后 86% 以上、约 8–9.5 秒（常开、省电、刷回、再省电交替各测一组，结果重复）。固件关省电是为了让 App 轮询更快；量 Thread 时先改成开省电。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| 早期的严重丢包（未定位）                                       | 热点在信道 11 时出现过两次：10 发只通 2（HTTP 5 次失败 4 次）、2 发全丢，当时省电开着。之后关省电的同时热点切到了信道 4，没再复现。未验证的假设：信道 11 上有同频 AP；手机自己的 STA 当时在别的信道，单射频分时切换让热点信标抖动；S31 的 802.15.4 在省电唤醒时刻占用射频。要分清得把热点弄回和现在不同的信道，再跑一遍省电开的 200 个 ping。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| S31 地址由热点 DHCP 分配，不固定                               | App 用 UDP 子网广播发现 S31（PROTOCOL.md）。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| 开热点的手机解析 `esp-ot-br.local`                             | `DNS_PROBE_FINISHED_NXDOMAIN`，mDNS 不可用。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| App 向 `255.255.255.255` 发现                                  | S31 收不到探测。改发热点子网广播地址（前缀取自系统的热点 Network），socket 绑定该 Network。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| C6 扩展地址随机                                                | S31 认不出 `C6-NODE`。C6 开机把扩展地址固定为出厂 EUI-64 `90649bfffe90cdfc`。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| 双节点空口抓包（`sniff/`，两块板都开 tap）                     | 5 个流程里 S31 的 96 次传输有 45 次是重传，C6 每帧都靠重传至少收到一份；C6 发的帧 S31 整帧没收到 54 帧（58 次传输，其中 29 帧在 S31 关 Thread 期间），全是广播或多播，单播一帧没漏。C6 没有 Wi-Fi 也会重传，所以原因不止一个；共存这一条由三块板对照实验证实（见下文），这五个流程本身没有在省电固件上重抓。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| 一个 32 KB 的 UDP 报文，不分块、靠 IP 分片（三块板 A → B → C） | 默认固件发不出去，和链路无关：IPv6 分片没编进协议栈、发送队列上限 100 帧（27 个分片只留下 9 个）、重组上限 2000 字节。节点工程用 `common/cmake/ipv6_fragmentation.cmake` 改掉后，C6 → S31 BR → S31 节点 10/10 成功，反向 9/10，一次约 19 秒（约 14 kbit/s）。失败的一次是一帧连续 16 次没收到 ACK（`macMaxFrameRetries` = 15），所在的 IP 分片作废，接收端重组不完整。19 秒是 Border Router 的 Wi-Fi 常开时的数字，原因见下一行。数据在 `sniff/pcaps/08`、`09`，表见 [抓包说明](sniff/README.md)。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| 两跳流水线里的重传分布                                         | 第一跳（末端节点 → BR）约 56% 的帧一次成功，24% 重传 2 次、13% 重传 3 次，只重传 1 次就成功的不到 0.5%，平均每帧 1.24 次，另有每帧 0.55 次信道忙推迟；第二跳（BR → 末端节点）95% 以上一次成功，平均每帧 0.03–0.06 次，但每帧约 1 次信道忙推迟。原先推断是 BR 确认后立即转发、和末端节点的下一帧相撞；把每次尝试对到 BR 当时的状态上之后，这个推断被否定：BR 发射期间到达的帧只有 1 次（共 7761 次尝试），没收到 ACK 的 4301 次里落在它自己的发送过程里的只有 44 次，BR 自己的 3355 次「信道忙」里 95%–99% 的时刻没有板子在发射。对照实验只把 BR 的 `WIFI_PS_NONE` 改成 `WIFI_PS_MIN_MODEM`，按常开 → 省电 → 刷回 → 再省电交替进行：第一跳一次成功率按空口记录约 57% → 87% 以上 → 57% → 87% 以上，按发送端驱动是 54% → 83%–87%；一个报文约 19 秒 → 8–9 秒 → 16–20 秒 → 8–9 秒；没有板子发射时 BR 判「信道忙」的次数从每组的 2508–3384 降到 324–429。省电后仍有约 12% 的帧在 BR 空闲时丢失；另有一组 17% 的帧 ACK 没回到发送端、一份报文帧全部到达而 IPv6 重组没凑齐，都未定位。表和证据见 [抓包说明](sniff/README.md)。 |
| tap 只记「发送开始」得不到准确的重传数                         | 信道忙时 MAC 重新启动同一次发送，帧计数器不变，空口记录分不出它和「没收到 ACK 的重传」。组件里用 `--wrap=otPlatRadioTxDone` 记下每次尝试的结果（OK / NOACK / CCA），统计才和 `ot counters mac` 逐项吻合。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| 抓包时串口 115200 不够                                         | 一行 tap 输出约 300 个字符；32 KB 一跳 346 帧，BR 两跳都记，115200 下每秒只能出约 38 行。`sdkconfig.defaults.tap` 把串口提到 2 Mbaud，实测三路都没有丢弃。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| UDP 接收回调里释放消息                                         | 这版 OpenThread 的 `otUdpReceive` 不转移消息所有权。回调里多释放一次会把缓冲池搞坏，下一份大报文收完后 OpenThread 任务卡死在 `MessagePool::FreeBuffers`，任务看门狗报 `ot_main`。                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |

## 软件设计

### S31 BR 固件（`s31-br/`）

- `CONFIG_OPENTHREAD_RADIO_NATIVE=y`、`CONFIG_ESP_COEX_SW_COEXIST_ENABLE=y`、`CONFIG_OPENTHREAD_BORDER_ROUTER=y`。
- Wi-Fi STA 接入热点，SSID/密码走 Kconfig（`CONFIG_LAB_WIFI_SSID/PASSWORD`），断线自动重连；STA netif 作为 `esp_openthread_set_backbone_netif()` 的骨干。
- 使用固定 dataset 调用 `esp_openthread_auto_start()`。
- HTTP：`GET /devices` 返回网络与设备 JSON；`GET /status` 返回简版状态。
- 设备列表来源：本机 + `otThreadGetNextNeighborInfo`。
- UDP 49199 应答发现请求（PROTOCOL.md）。
- `DIAG_NO_THREAD=1` 可编出不含 Thread 的诊断固件，用于区分 Wi-Fi 问题与共存问题。

### C6 节点固件（`c6-node/`）

- 基于 `ot_cli`，开机自动 `otDatasetSetActiveTlvs` + `otThreadSetEnabled(true)`；CLI 保留。
- 启动时 `otLinkSetExtendedAddress(出厂 EUI-64)`，在 `otThreadSetEnabled` 之前调用（Thread 使能后不允许改）。
- 串口打印 state/rloc16/extaddr/ipaddr。

### 抓帧导出（`common/lab_ot_tap/`，两块板共用）

- `CONFIG_LAB_OT_TAP=y` 时 `lab_ot_tap_start()` 注册 `otLinkSetPcapCallback`，把收发的每一帧从控制台串口打成 `OT-TAP` 行；默认关闭，此时是空操作。
- 用法、工具和抓到的帧序见 [sniff/README.md](sniff/README.md)。

### Android App（`android/`）

- Kotlin + OkHttp + RecyclerView，每 2 秒拉 `/devices`。
- 地址框留空 = 自动发现；填了 URL 则直接使用。
- 上一次请求未返回时跳过本轮，不叠加请求（`callTimeout` 5 s 兜底）。
- URL 非法时显示提示，不崩溃；已发现的地址请求失败即丢弃并重新发现。

## 验收与实测结果

Wave 1（构建）：

- S31 `idf.py --preview build` 通过；串口启动日志出现 `Wi-Fi STA up: SSID=test ip=10.64.93.219`、`Role detached -> leader`（先启动的一方成为 Leader，后启动的为 router）。
- C6 `idf.py build` 通过；启动日志 `extaddr <- factory EUI-64: OK`、`state=router rloc16=0x6000`。
- Android `./gradlew :app:testDebugUnitTest :app:assembleDebug` 通过（12 个单测），APK 可安装。

Wave 2（联调）：

- App 自动发现 S31，`/devices` 返回 200。
- 设备列表同时出现 `S31-BR`（leader，`0x4c00`）与 `C6-NODE`（router，`0x6000`）。
- 证据：`logs/s31-boot.log`、`logs/c6-boot.log`、`logs/app-devices.png`。

Wave 3（空口抓包，2026-12-02）：

- 两块板开 tap 后抓下 5 个流程：`sniff/pcaps/01…05-*.pcapng`，串口原文在 `sniff/logs/`。`sniff/tools/thread_dissect.sh` 打开时 MLE 命令名和 CoAP 全部能解出。
- Wi-Fi 一侧只拿到扫描阶段（`sniff/pcaps/06`、`07`）：监听与 STA 并存时收不到单播；纯监听锁信道需要管理员授权，没有等到。

Wave 4（三块板，一个 32 KB 的 UDP 报文走两跳，2026-12-03）：

- 第三块板（S31-Korvo-1）刷 `s31-node` 固件；C6 和 S31 节点设成子设备（`ot mode r`），Border Router 是唯一的路由器。
- C6 → BR → S31 节点 10/10 成功，S31 节点 → BR → C6 9/10，接收端校验的 CRC32 和发送端一致。
- 驱动报的重传数和 `ot counters mac` 逐项吻合：C6 第一跳 3463 帧、7766 次上空口、4303 次无 ACK、1894 次信道忙。
- 证据：`sniff/pcaps/08-32kb-udp-c6-to-s31-x10.pcapng`、`09-32kb-udp-s31-to-c6-x10.pcapng`，串口原文在 `sniff/logs/` 同名目录（gzip），可用 `ot_tap.py --from-log` 重建出逐帧相同的文件。

## 已知限制

- 串口持续打印 `BorderRouting-: Failed to send RS`：手机热点不下发 IPv6 RA，BR 的骨干侧 ND 失败。设备列表不受影响；Thread 节点经热点访问外网（NAT64）未验证。
- 三块板放在同一张桌子上；没有测节点相隔较远、互相听不到的情况。
- Border Router 固件默认 Wi-Fi 常开，这个配置下第一跳平均每帧重传约 1.2 次；改成省电后约 0.15 次，但仍有约 12% 的帧在它空闲时丢失，原因未定位。省电固件下还有一次报文的 346 帧全部到达接收节点的 MAC 层、IPv6 重组却没有凑齐而超时，也未定位。
