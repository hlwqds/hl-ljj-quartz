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

| 现象                                       | 结论                                                                                                                                                                                                                                                                                                                                          |
| ------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| S31 同时开 Wi-Fi SoftAP 与 Thread          | beacon 可见，但手机关联/DHCP/ping 失败；只开 AP 正常。Wi-Fi 与 15.4 共用射频，改为 STA。IDF v6.1 的《RF Coexistence》（`docs/en/api-guides/coexist.rst`）支持表同样把 SoftAP + Thread Router 标为 X（不支持），STA + Router 为 C1（支持但性能不稳），并建议产品用双 SoC。                                                                     |
| Thread 启动后再调共存接口                  | 分别单独加回 `esp_coex_wifi_i154_enable()` 和 `esp_coex_preference_set()`，实测都无影响（各 ping 10/10、HTTP 3/3）。                                                                                                                                                                                                                          |
| Wi-Fi 省电开还是关                         | 同一信道背靠背各测 200 个 ping、20 次 HTTP：都 0 丢包、HTTP 全成功。开省电 RTT 均值 64 ms、最高 490 ms；关省电均值 26 ms、最高 159 ms。只影响延迟，固件关省电是为了让轮询更快。                                                                                                                                                               |
| 早期的严重丢包（未定位）                   | 热点在信道 11 时出现过两次：10 发只通 2（HTTP 5 次失败 4 次）、2 发全丢，当时省电开着。之后关省电的同时热点切到了信道 4，没再复现。未验证的假设：信道 11 上有同频 AP；手机自己的 STA 当时在别的信道，单射频分时切换让热点信标抖动；S31 的 802.15.4 在省电唤醒时刻占用射频。要分清得把热点弄回和现在不同的信道，再跑一遍省电开的 200 个 ping。 |
| S31 地址由热点 DHCP 分配，不固定           | App 用 UDP 子网广播发现 S31（PROTOCOL.md）。                                                                                                                                                                                                                                                                                                  |
| 开热点的手机解析 `esp-ot-br.local`         | `DNS_PROBE_FINISHED_NXDOMAIN`，mDNS 不可用。                                                                                                                                                                                                                                                                                                  |
| App 向 `255.255.255.255` 发现              | S31 收不到探测。改发热点子网广播地址（前缀取自系统的热点 Network），socket 绑定该 Network。                                                                                                                                                                                                                                                   |
| C6 扩展地址随机                            | S31 认不出 `C6-NODE`。C6 开机把扩展地址固定为出厂 EUI-64 `90649bfffe90cdfc`。                                                                                                                                                                                                                                                                 |
| 双节点空口抓包（`sniff/`，两块板都开 tap） | 5 个流程里 S31 的 96 次传输有 45 次是重传，C6 每帧都靠重传至少收到一份；C6 发的帧 S31 整帧没收到 58 帧（其中 31 帧在 S31 关 Thread 期间），全是广播或多播，单播一帧没漏。没有对照实验，不归因：C6 没有 Wi-Fi 也重传。要验证是不是共存（STA + Router 为 C1），得在关掉 S31 Wi-Fi 的固件上重抓同一流程。                                        |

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

## 已知限制

- 串口持续打印 `BorderRouting-: Failed to send RS`：手机热点不下发 IPv6 RA，BR 的骨干侧 ND 失败。设备列表不受影响；Thread 节点经热点访问外网（NAT64）未验证。
