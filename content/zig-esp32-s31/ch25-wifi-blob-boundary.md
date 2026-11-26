---
title: "Zig × ESP32-S31 全栈开发（二十五）：Wi-Fi blob 边界与 ABI 垫片"
date: 2026-12-04 18:00:00
description: "把「全 Zig 卡在 Wi-Fi」这件事拆成可测的形状：用 nm 量出 libnet80211/libpp/libcore 三份预编译归档（S31 Wi-Fi 的 7 份里承载 MAC/PP 的 3 份）的导出与未定义符号，找到它们真正的对外通道（ROM 的 g_osi_funcs_p 与 128 项 OSI 函数表），再在不链接任何 blob 的前提下，把这段边界写成有版本号、有长度校验、有上行队列、有错误码映射的 ABI 契约，并用模拟 blob 在主机与 rv32 上把每一条分支跑通。"
tags: [zig, esp32-s31, riscv, wifi, blob, abi, osi-funcs, freertos, series]
---

> [!info] Zig × ESP32-S31 全栈开发系列 0. [[zig-esp32-s31|系列索引]]
>
> 上一章：[[ch24-mqtt-ota-application-protocols|第二十四章：MQTT 与 OTA]]
>
> **本章：第二十五章：Wi-Fi blob 边界与 ABI 垫片**
>
> 下一章：[[ch26-wifi-connection-wpa2-wpa3|第二十六章：Wi-Fi 连接管理（WPA2/WPA3）]]

# Zig × ESP32-S31 全栈开发（二十五）：Wi-Fi blob 边界与 ABI 垫片

到 ch24 为止，这个系列已经能自己写出以太网 MAC（ch17）、IPv4/ICMP/ARP
（ch18）、UDP/DHCP/DNS（ch19）、TCP 状态机与拥塞控制（ch20/ch21）、
socket 与事件循环（ch22）、TLS 记录层与 HTTP/1.1（ch23）、MQTT 与 OTA
的编码（ch24）。这些章节有一个共同点：**协议是我们自己写的，所以边界
也是我们定的。**

Wi-Fi 不一样。S31 的 Wi-Fi 驱动由 **7 份预编译归档**组成（IDF
`components/esp_wifi/CMakeLists.txt:106` 的 `set(blobs core espnow mesh net80211 pp smartconfig wapi)`），
而本章只取其中承载 802.11 MAC / PP 的 3 份做 `nm` 取证（另用 `esp_coex` 的
`libcoexist.a` 作对照）：

```text
components/esp_wifi/lib/esp32s31/
    libnet80211.a   1 815 340 B   50 个成员
    libpp.a           943 030 B   54 个成员
    libcore.a           4 102 B    1 个成员
```

本章正面回答一个问题：**「全 Zig」卡在这里，卡的到底是什么？** 答案不是
「没有源码」这么含糊，而是三段可以逐一测量的东西：

1. blob 对外**导出**什么（1467 + 1227 + 4 个 `T`，见 25.2）；
2. blob 对外**要求**什么（1913 个不同的未定义符号，其中 39 个连 ROM 和所有
   S31 预编译归档都不提供，必须由 C 胶水补上，见 25.2 与
   `practice/zig-esp32-s31/ch25-wifi-blob-boundary/inventory.txt`）；
3. blob 通过什么**通道**提要求（不是直接调 FreeRTOS，而是走 ROM 数据符号
   `g_osi_funcs_p` 指向的一张 OSI 函数表：头文件里 128 行函数指针声明，
   S31 有效配置 126 个，见 25.1.3）。

测清楚之后，本章做一个刻意的选择：**不链接 blob**，只把「边界」写成一份
可编译、可断言、可在板子上跑的 ABI 契约，再用一个模拟 blob 把垫片的每条
分支跑通。真实的链接、真实的连接，留给 ch18 的 ARP/ICMP 联调之后的后续章节——
判据写在 25.12。

> [!warning] 本章的证据边界（重要）
>
> ch17 的以太网驱动**已闭环**（2026-11-14：APM ctrl filter 根因，TX 一帧 + RX 两帧均通，见 `practice/zig-esp32-s31/logs/ch17t-apm.log`），但写这一段时 ch18 的 ARP/ICMP 真实联调还没做，板卡也没有可用的 Wi-Fi
> 连接路径（这两件事后来都通了：以太网见 ch18–ch20 的 lab，Wi-Fi 见下面两个「当前状态」）。因此本章的实验**不可能、也不允许**给出下面任何一条结论：
>
> - ✗「板子连上了 Wi-Fi」
> - ✗「扫描到了 N 个 AP」
> - ✗「blob 已经链接进固件」
> - ✗「`esp_wifi_init` 返回 ESP_OK」
> - ✗「事件来自真实射频」
>
> 本章的证据只有三种来源，缺一不可：
>
> 1. **`nm` 实测**（`tools/symbols.sh`）：每个符号数都能重跑复现；
> 2. **主机侧单测**（`zig build test`，15 个用例）：ABI 布局、注册表、
>    队列、错误码、生命周期、分配会计；
> 3. **板侧自检**（`practice/zig-esp32-s31/logs/ch25-boot.log`）：
>    `checks: passed=13 failed=0 total=13` 与 `main: verdict=pass`。
>
> 板侧跑的是**模拟 blob**（`src/stub_blob.zig`），它的入口表、版本字段、
> 错误码形状都是真的，内部一行 802.11 都没有。日志里没有「连接」，
> 因为确实没有发生连接。

## 当前状态（2026-11-26 更新，晚）：连上真实 AP，DHCP + ping 网关

**结论**：上一节留下的「连接、收发没做」，两步都在生产仓（`s31-firmware`，真实 blob）打通了——WPA2-PSK + CCMP-128，一台 AP。
真实链路探针在扫描之后接着走：配 STA → 发起连接 → 等 `WIFI_EVENT_STA_CONNECTED` → 核对 MAC 密钥表 → 把驱动的以太网帧接到
本仓库的 IP 栈（DHCP + ping 网关）→ 再泵 5 秒 → 断开。

```text
wpa: eapol rx msg 1 (99 B) -> tx msg 2 (127 B) rc=0
wpa: eapol rx msg 3 (155 B) -> tx msg 4 (99 B) rc=0
wifi-blob: wpa_psk handle succeed
wpa: keys installed after msg 4: ptk rc=0, group keys rc=0, port truevalid
wifi-link-probe: STA_CONNECTED bssid=44:f7:70:16:fa:ba ch=1 authmode=3 aid=1
wifi-link-probe: CONNECTED in 3031 ms (1 progress reports)
wifi-link-probe: key table entry 4 (pairwise TK): equal bits vs tk=ffff vs gtk=0000 (nonzero=ffff)
wifi-link-probe: key table entry 0 (group GTK): equal bits vs tk=0000 vs gtk=ffff (nonzero=ffff)
wifi-link-probe: data path: DHCP bound in 105 ms ip=192.168.31.151 router=192.168.31.1
wifi-link-probe: net: ping done: sent=10 received=10 timed_out=0 rtt min/avg/max=13103/23077/30179 us
wifi-link-probe: stayed connected for 5 s
wifi-link-probe: esp_wifi_disconnect_internal -> DISCONNECTED reason=8
```

四次握手由 [[ch26-wifi-connection-wpa2-wpa3|ch26]] 的请求方（`wifi-connect` 的 `Supplicant`）走完：blob 每收到一帧 EAPOL-Key
就调 `wpa_sta_rx_eapol`，回应经 `esp_wifi_internal_tx()` 发出，钥匙等消息 4「发送完成」才装进驱动。为此登记给 blob 的回调表
从 4 项填到 12 项，范围只有 RSN + PSK。入库日志是 `practice/zig-esp32-s31/logs/wifi-link-connect.log`——**脱敏副本**。
（本章的板侧自检仍然是**模拟 blob**，上面这段证据不来自它。）

### 这一次修的四处都在运行时，不在协议侧

**① 任务栈按 blob 报的尺寸给。** blob 建任务时报 6656 字节，那是给它的代码留的；四次握手跑在同一个栈上，实际用 9252 字节，
长了 2.6 KiB 压坏栈下面的对象。栈的下限改成 16 KiB，底下留护栏。

**② NVS 的键表。** `esp_wifi_set_config` 把 STA 配置逐字段写成四十多个 NVS 键，RAM 版 NVS 装不下（驱动回 `0x1105`）。
改成键表加分档的 blob 池。

**③ `memcpy` 写密钥表。** 镜像的 `memcpy` 是 compiler_rt 的逐字节循环，而 blob 装钥匙的 MAC 密钥表是整字寄存器堆：
每 4 个字节只剩最后 1 个。握手照常完成、驱动也报成功，数据帧却双向都解不开。`rom_syms.ld` 把 `memcpy` / `memmove` / `memset`
用赋值指到 ROM 的实现之后才对得上——**全镜像的内存原语因此都换了**，默认镜像上板 `main: verdict=pass`。

**④ 数据通路不答 ARP 请求。** 网关的邻居缓存里没有本机时，回显应答发不出去，ping 时通时不通。

每一处的现场、怎么找到的，见 [[ch29-modem-wall-postmortem|ch29]] 的 §29.26。

**顺带：共存核在同一轮里的读数。** 探针开着 `-Dcoex`，在 start 后、扫描后、连上、ping 结束、断开前后各取一组：胶水没有拒绝过
一次调用；blob 的 13 次申请核都回 `0x102`——这些事件在核的事件表里没有配硬件定时器；BLE 没开，核的状态位是 0。细目见
`s31-firmware/docs/verification/coex-verification.md` §12。

**共存核是前提，不是可选项。** 上面这些轮次全都开着 `-Dcoex`。同一天补的对照把同一个探针的 `-Dcoex` 关掉：扫描又是 0 个 AP、
连接 `reason=201`，两轮相同。不开共存核时，`MODEM_LPCON` 里共存低功耗时钟的配置（`COEX_LP_CLK_CONF`）与 `DCMEM_VALID_*` 都是 0，
MAC 不收帧。所以「扫描到真实 AP」的条件是三样——共存核已启动、APM 过滤器已关、supplicant 回调表已登记；[[ch29-modem-wall-postmortem|ch29]]
的 §29.25 讲的是后两处，§29.27 讲这一处和那次对照。细目见 `coex-verification.md` §13。

**没有做的**：其余 AKM 与套件（SAE、OWE、FT、企业）、多台 AP、重连、长时间稳定性；把 TCP / TLS 接到这条链路上；抓包；
PHY 标定数据的持久化。

完整记录在 `s31-firmware/docs/verification/wifi-ieee80211-verification.md` §11；细目见 `practice/zig-esp32-s31/ROADMAP-real-link.md`
的「R3.2 现状更新（2026-11-26，晚）」。

## 历史：当前状态（2026-11-26 更新）：首次扫描到真实 AP

**结论**：下一节留下的「扫描、连接、收发没做」，扫描这一步已在生产仓（`s31-firmware`，真实 blob）打通。
真实链路探针在 `esp_wifi_start` 之后发起主动扫描，约 9.1 s 走完全部信道，取到 38 条真实记录：

```text
wifi-blob: Send scan done event: status=0, apnum=38
wifi-link-probe: wait scan-done 10s -> GOT in 9079 ms (hooks=2296, events=3)
wifi-link-probe: esp_wifi_scan_get_ap_records rc=0x0 got=38
```

与同板的官方 IDF（oracle）逐 AP 对照，oracle 看到的 8 个 AP 里 7 个一致（信道、authmode、SSID 相同，RSSI 差 1–3 dB）。
入库日志是 `practice/zig-esp32-s31/logs/wifi-link-scan.log`——**脱敏副本**：除用户自己的 AP 外，邻居的 SSID 与 BSSID
换成了标签。（本章的板侧自检仍然是**模拟 blob**，上面这段证据不来自它。）

### 又是两个「IDF 替我们做了、裸机镜像里没人做」的前置

上一节是 IDF 启动期 `pmu_init()` 里的一步。这一次的两个缺口形态相同，只是藏得更深。

**① APM 访问控制过滤器。** 扫描能逐信道走完，但一条帧都收不到。IDF 的应用在启动期调 `bootloader_init_mem()`，
把三条访问路径的控制过滤器关掉（`LP_APM` / `HP_APM` / `HP_MEM_APM` 的 `FUNC_CTRL` 写 0）。这三行在二级 bootloader 里
被 `#if !BOOTLOADER_BUILD` 包着——bootloader 自己跳过，留给应用做，所以由同一个 bootloader 加载的裸机镜像必须自己做。
复位值 `0x0F` / `0x7F` / `0x3F` 只放行 TEE master；Wi-Fi MAC 的 DMA 属 REE，射频收到的帧写不进内存，**而且不报 bus error**。
这正是 [[ch17-ethernet-mac-phy-driver|ch17]] 以太网 DMA 不取描述符的根因——同一个过滤器，换了一个 master。
板上读数：`apm ctrl filters LP/HP/HP_MEM: 15/127/63 -> 0/0/0`。修复在板级包的 `apm.zig`。

**② supplicant 回调表是空指针。** 关掉过滤器之后，第一帧 beacon 就让驱动崩在 `scan_add_ssid_do`
（`load access fault`，`mtval=0x54`）。IDF 的 `esp_wifi_init()` 收尾还会调 `esp_supplicant_init()`，把一张
`struct wpa_funcs` 登记给 blob；镜像里没有 IDF 的 `wpa_supplicant` 组件，这张表的指针一直是空的，
而 blob 有一处连表指针都不判空就解引用。修法是登记自己的表（`wifi-blobs/src/wpa_cb.zig`）：attach / detach /
断开通知驱动 [[ch26-wifi-connection-wpa2-wpa3|ch26]] 的请求方，`wpa_parse_wpa_ie` 是 IDF 同名函数的移植——blob 拿它判
每个 AP 的 authmode，所以扫描结果里 `auth=` 那一列现在来自我们自己的代码。

**③ 共存核没有启动（2026-11-26 的对照轮补记；它是前两处的前提）。** 上面的读数和之后的每一轮都开着 `-Dcoex`（共存胶水加
`libcoexist.a` 的真核心）。同一份探针只把它关掉，扫描又是 0 个 AP、连接 `reason=201`，两轮相同。IDF 在系统初始化的 SECONDARY
级调 `init_coexist`；裸机镜像里这一步只有开着 `-Dcoex` 才有人做。不开的时候 `MODEM_LPCON` 里共存低功耗时钟的配置
（`COEX_LP_CLK_CONF`）与 `DCMEM_VALID_*` 都是 0，MAC 不收帧。所以这里是三样，`-Dcoex` 对要收发的 Wi-Fi 镜像不是可选项；
把 `init_coexist` 从开关后面挪出来还没有做。入库的对照日志是 `practice/zig-esp32-s31/logs/wifi-link-nocoex.log`。

**没有做的**：连接、收发（同日晚已打通，见上一节）；把真实记录喂给 ch26 的 `selectCandidates`；抓包；PHY 标定数据的持久化。

完整记录在 `s31-firmware/docs/verification/wifi-ieee80211-verification.md` §10 与
`s31-firmware/docs/adr/ADR-001-wifi-blobs-cooperative-yield.md` 文末；细目见 `practice/zig-esp32-s31/ROADMAP-real-link.md`
的「R3.2 现状更新（2026-11-26）」。排查过程写成了 [[ch29-modem-wall-postmortem|ch29]] 的 §29.25。

## 历史：当前状态（2026-11-25 更新）：根因已定，`esp_wifi_start` 首次返回

**结论**：下一节记录的卡点已解决。`MAC_ST` 的忙位不清，是因为我们的裸机镜像没做 IDF 启动期
`pmu_init()` 里的一步——给三个 HP 电源模式写 modem 的 ICG 码并触发立即更新。补上之后，同一块板上的
生产仓（`s31-firmware`，真实 blob）读数是：

```text
wifi-init-probe: pmu modem ICG code 0->2 (2 = active)
wifi-init-probe: after-init MAC_ST=0x00000000 (init_rc=0)
wifi-init-probe: esp_wifi_start rc=0x0 (idle_calls=22)
```

（`s31-firmware/logs/wifi-probe-start-rc0-boot.log`。本章的板侧自检仍然是**模拟 blob**，上面这段证据不来自它。）

### 怎么找到的：与官方 IDF 做全量寄存器对照

之前对照过的只有 11 个时钟寄存器、MAC 块校验和与 hp1e0，全部相同——差异不在那 11 个里。这次换成
**同一个时点的全量对照**：官方 IDF 的最小 station 与我们的探针各在 `esp_wifi_init` 之后读一遍 SoC 头文件里
定义过的 523 个寄存器（12 个外设块），按地址做差。

| 步骤                                       | 结果                                                      |
| ------------------------------------------ | --------------------------------------------------------- |
| 差集                                       | 95 个不同；时钟相关寄存器全部相同                         |
| 77 个可以安全照抄的寄存器全部按 IDF 值写入 | `MAC_ST` 仍是 `0xE000`，`esp_wifi_start` 不返回           |
| 逐个单变量收窄                             | 只有「写 ICG 码**且**触发立即更新」才清零，缺哪一个都不行 |

### 机理：位图的每一位是一个「码」

时钟适配层给每个 modem 时钟域写一张 4 位的门控位图（`CLK_CONF_POWER_ST`，各域 `0x6`）。位图的第 n 位
意思是「码 n 之下不门控」，码是 `SLEEP=0`、`MODEM=1`、`ACTIVE=2`。PMU 当前处于哪个电源模式，就拿那个模式的
`DIG_ICG_MODEM_CODE` 去查位图。IDF 在启动期把 active 态的码写成 2，正好对上位图里的 bit 2；我们的镜像没做
这一步，码停在复位值 0，而 `0x6` 里没有 bit 0。于是 `CLK_CONF1.clk_wifimac_en` 是 1，Wi-Fi MAC 的核却没在跑，
忙位停在复位值。

所以下一节「时钟没给」那条被否掉是对的：门控位开了，没接上的是门控的上游（电源状态码）。

### 修复与边界

修复在 `s31-firmware`：板级包的 `boards/esp32s31-coreboard/src/pmu.zig`（`initModemIcg()`），由 `wifi-blobs` 的
`initOnly()` 开头调用；`_wifi_clock_disable` 按 IDF 补齐两处。init 之后 `MODEM_SYSCON` / `MODEM_LPCON` 的时钟
寄存器与官方 IDF 逐位相同，两个射频同链的合并镜像重跑 `main: verdict=pass`。

**没有做的**：

- `esp_wifi_start` 返回之后的扫描、连接、收发——[[ch26-wifi-connection-wpa2-wpa3|ch26]] 的判据都还是离线的；
- BLE 侧不能照搬这一步：接上之后 BLE 探针锁死，属于 [[ch27-ble-802154-boundary|ch27]] 的后续；
- `pmu_init()` 的其余部分（稳压器电压档、睡眠配置）。

完整记录（差集、逐个实验、IDF 源码出处）在
`s31-firmware/docs/adr/ADR-001-wifi-blobs-cooperative-yield.md` 文末。

## 历史：当前状态（2026-11-17，修复前的记录）

**结论**：`esp_wifi_init_internal` 返回 0，但**没有把 MAC 使能起来**（`MAC_ST` 停在复位值 `0xE000`，
IDF 的 init 后是 0）；`esp_wifi_start` 因此在 deinit 路径里等 TX/RX 排空，永久自旋。

```mermaid
flowchart TD
    A["IDF 的 init 把 MAC_ST 清到 0<br/>（二分证明在 init_internal 内部）"] --> B["我们的 init 后仍是复位值 0xE000"]
    B --> C["start 的 deinit 等 TX/RX 排空"]
    C --> D["永久自旋"]
    E["同窗口对拍：init 里 IDF 调 _wifi_clock_enable 1 次<br/>我们 0 次；IDF 收 2 条消息，我们 0 条"] -.-> B
```

### ★ 同口径窗口下的 init 钩子计数（最有诊断力的一张表）

```text
我们的 INITWIN: qsend=1 qrecv=0 rstmac=0 clken=0
IDF 的 IDFCNT : qsend=1 qrecv=2 rstmac=0 clken=1
```

| 钩子                     | IDF（init 窗口） | 我们（init 窗口） | 判读                           |
| ------------------------ | ---------------- | ----------------- | ------------------------------ |
| `_queue_send`            | 1                | **1**             | ✅ 一致                        |
| `_wifi_reset_mac`        | 0                | **0**             | ✅ 一致                        |
| `_queue_recv`            | 2                | **0**             | **我们只发不收**               |
| **`_wifi_clock_enable`** | **1**            | **0**             | **我们 init 里没开 WiFi 时钟** |

> 后两条很可能是**同一个根因的两个表征**：IDF 是**先收后发**（`QR` → `QS type=6`），我们是**只发不收**
> ⇒ 极可能是"没收到 ⇒ 所以没走到开时钟那一步"。**不要把它们当两条独立的线分别查。**

### 三个可调度实体都泵过了，都不推进（但 PP worker **未被排除**）

| 实体                                          | 泵法                                         | 结果                                               |
| --------------------------------------------- | -------------------------------------------- | -------------------------------------------------- |
| blob 的 Wi-Fi 任务（entry `0x2f00d70a`）      | 8 轮 `swapContext`                           | `b288` 仍 0、`MAC_ST` 不变                         |
| ROM 的 PP worker（`ppTask` `0x2f800fc0`）     | 自己的栈 + 16 轮 `swapContext`               | 同上                                               |
| ROM 的定时回调（`g_timer_func` `0x4003012e`） | 装到 ROM 表 ext#9，被 trap 调用 **4096+ 次** | 同上                                               |
| 真阻塞 + tick 泵 PP worker                    | 2,000,000 次让出上限                         | **活锁**：`hooks` 冻结在 17、`idle_calls` 涨到上限 |

> 泵法分两路：**start 之前、从主上下文**（8 轮 / 16 轮）与**从 tick 泵**（自旋期间）。
> 前者试过、无效果；后者**在 init 期间会崩**（任务上下文未初始化），**自旋期间的 tick 泵还没做**。

**注意**：`hooks 17 → 17` 说明**泵 PP worker 的整个过程里它一次 osi 钩子都没调用** ⇒ 它多半卡在某个
前置条件上（最可能仍是 PHY/RF 就绪）。**"泵了没效果"不等于"它不是生产者"**。

### 已排除的假设（25 条，全部有实测）

| 假设                           | 否掉方式                                                                              |
| ------------------------------ | ------------------------------------------------------------------------------------- |
| tick handler 没跑              | `g_timer_func` 装到 ext#9，调用 **4096+ 次**，自旋不变                                |
| PP 任务没建                    | `pp_task_hdl` 非空                                                                    |
| 合作式调度饿死任务             | 泵 8 轮（blob 任务）/ 16 轮（`ppTask`）全无变化                                       |
| 软件定时器没人 fire            | 14 个回调全部 force-arm 并 fire（`fires=14`），无变化                                 |
| MAC 在复位里                   | `rst_wifimac`(bit9)=0                                                                 |
| 复位脉冲是机制                 | 脉冲前后 `MAC_ST` 都是 `0xE000`（**待重验**：依赖"寄存器写生效"这一当时未验证的前提） |
| 时钟没给                       | `CLK_CONF1=0x0038e7ff`、ICG 与 IDF 一致                                               |
| `ctx[14]`/`b14` 是闸门         | 强制 b14=1（含 init 之前）三个成功标志仍全 0                                          |
| `ctx[15]` 是闸门               | 强制 ctx[15]=1 后 wrapper 仍未被调用                                                  |
| 段错位/别名                    | blob `.o` 带 `R_RISCV_HI20 .LANCHOR0` 重定位，由我们的链接器解析                      |
| `cb_slot=0` 是分歧点           | 镜像内无写者，两边起点都是 0                                                          |
| 漏掉第二个任务                 | `tasks recorded=1`                                                                    |
| 建任务失败可回退               | `_task_create` 返回 pdFAIL → init `rc=257`                                            |
| ROM 表 entry 9 是 tick handler | **IDF 侧也是空**                                                                      |
| 应用侧表 init 前有 9           | IDF 只注册了 `int_no=2/3`                                                             |
| `wifi_init_config_t` 不同      | 逐字段实测**完全一致**（含 `magic=0x1F2F3F4F`）                                       |
| `power_domain_on` 清位         | S31 上 `SOC_PM_MODEM_PD_BY_SW` 未定义 ⇒ 编译期空操作                                  |
| clock_tree 开 MODEM_APB        | S31 上 `SOC_CLOCK_TREE_MANAGEMENT_SUPPORTED` 未定义 ⇒ 空操作                          |
| SYSCON 逐域 ICG 没写           | 写 `0x64646400` 读回一致，`MAC_ST` 仍不清                                             |
| LPCON 逐域 ICG 没写            | 写 `+0x20 = 0x66660000`（wifipwr=6）读回一致，仍不清                                  |
| `set_bb_wdg`（IDF 第三步）没做 | 补上后无变化                                                                          |
| `SOC_PLL_SOURCE_CG` 没开       | 补上 `modem_conf=0x3d` 后无变化                                                       |
| NVS 校准数据缺失               | `_nvs_get_blob` 返回 `0x1102`（NOT_FOUND），两边同样空白                              |

**当前唯一剩下的软件面候选**：通用 osi 钩子的**语义**（`_queue_recv` 的 `portMAX_DELAY` vs 我们的有界自旋）。

### ★ IDF 侧对照（决定性）

把 IDF 的 station 例程插桩后在同一块板上跑：

```text
PROBE mac_st before_init =0x0000e000  rst=0x00000000 clk1=0x00000000 icg=0x00000000
PROBE mac_st after_init  =0x00000000
PROBE mac_st before_start=0x00000000
PROBE mac_st after_start =0x00ff1000
```

| 阶段        | IDF                            | 我们                                   |
| ----------- | ------------------------------ | -------------------------------------- |
| init 前     | `0x0000E000`                   | `0x0000E000`（一致）                   |
| **init 后** | **`0x00000000`**               | **仍是 `0x0000E000`** ← **唯一分歧**   |
| start 后    | `0x00FF1000`（bits 15:13 = 0） | `0x00FFF000`（bits 15:13 = 1，永远忙） |

两条硬结论：

1. **根因精确定位**：IDF 的 `esp_wifi_init_internal` 把 `MAC_ST` 从 `0xE000` 清到 **0**，我们的没有。
   start 里的 deinit 等待就是要等 `bits[15:13]` 清零——IDF 那边本来就是 0，我们这边是复位值且从未被清。
2. **命令字 `0xff1000` 不需要"应答"**：IDF 的 start 结束后 `MAC_ST` 就是 `0x00FF1000`（写位在、忙位为 0）
   并返回 OK。所以"写命令等硬件清忙位"是我们这边的现象，不是硬件语义。

**下一步唯一目标**：找出 IDF 的 init 里把 `MAC_ST` 从 `0xE000` 清到 0 的那一步。

**二分尝试（已否）**：在 IDF 例程里于 `esp_wifi_init` 之前单独调 `esp_phy_enable(1)`：

```text
PROBE after_phy_enable rc=1 mac_st=0x0000e000
（随后板子进入重启循环；after_phy_disable 从未打印）
```

⇒ 单独调 `esp_phy_enable` **既不清 MAC_ST、还会崩**（它必须在 IDF 的 init 序列上下文里调）。

**二分判定（IDF `wifi_init.c` 插两处读数，测完已还原）**：

```text
PROBE2 before_power_domain_on  mac_st=0x0000e000
PROBE2 after_power_domain_on   mac_st=0x0000e000    ← power_domain_on 不清
PROBE2 before_init_internal    mac_st=0x0000e000
PROBE2 after_init_internal     mac_st=0x00000000    ← 清位在这里
```

⇒ **清位发生在 blob 的 `esp_wifi_init_internal` 内部**；我们的调用返回 0 却没清，
说明**内部走了不同分支**。而 `MAC+0xCAC` 的写者图谱里**没有任何一处写 0 到 bits 15:13**，
所以那三位是被**间接**清掉的（例如 MAC 软复位/时钟门控脉冲）。

## 25.1 「全 Zig」到底卡在哪

### 25.1.1 三份归档，三种不同的东西

三份 blob 不是同一类东西，混在一起谈「Wi-Fi 没源码」会掩盖真正的分工：

| 归档            | 成员 | 已定义符号 | 它是什么                                             |
| --------------- | ---: | ---------: | ---------------------------------------------------- |
| `libnet80211.a` |   50 |       1806 | 802.11 状态机：扫描/认证/关联/加密/省电/TWT/mesh/NAN |
| `libpp.a`       |   54 |       1381 | 包处理与 PHY 侧调度：TX/RX 管线、聚合、速率控制、TSF |
| `libcore.a`     |    1 |          7 | 一个成员 `misc_nvs.o`：把 blob 的 NVS 句柄接进调用方 |

（数字来自 `sh tools/symbols.sh` 的第 1、2 节；`defined_total` 含 `t`/`W`
等局部与弱符号，下面会拆开。）

`libcore.a` 只有 4 KB 却最能说明问题：它只有一个目标文件、7 个符号，
其中 5 个是未定义：

```text
$NM -u libcore.a
misc_nvs.o:
         U g_misc_nvs
         U g_osi_funcs_p
         U g_wifi_menuconfig
         U memset
         U wifi_log
```

这不是「一堆加密算法」的问题。这是**胶水**：blob 需要调用方给它一个
NVS 句柄、一个 OS 抽象表指针、一份 menuconfig 快照、一个日志函数。
`memset` 来自 libc，剩下四个全部来自调用方。

### 25.1.2 真正的问题：blob 要求调用方提供一整套 OS

把 1913 个未定义符号按形态分类（`inventory.txt` 第 6 节），net80211 侧是：

```text
lib=libnet80211.a unique=1147
  ieee80211_*=208      ← 同库/跨库内部引用（net80211 内部、以及 pp 提供）
  hal_*=47             ← PHY/硬件抽象层（由 libpp.a 或 ROM 提供）
  pm_*=51              ← 电源管理（ROM 的 pm_* 与 IDF 的 esp_pm）
  pp_*=3               ← 跨到 libpp.a
  g_globals=48         ← 全局数据锚点（多数是 ROM 数据段里的指针）
  compiler_rt(__*)=22  ← 软件浮点/64 位除法等
  libc_candidates=10   ← memcpy/memset…
```

pp 侧更极端：`hal_*=136`、`pm_*=143`。这不是「写个 WiFi 驱动」的量级，
而是「重建一整套 HAL + 电源管理 + 定时器 + 中断分配 + 内存分配」的量级。
本章不去重建它——但必须知道它的形状，否则垫片无从下手。

### 25.1.3 blob 不是直接调 FreeRTOS 的：它走 ROM 里的一张函数表

最容易误解的一点是「blob 直接调 `xQueueSend`」。用 `nm -u` 查一下就知道
不是：

```text
$NM -u libnet80211.a | grep -E '$Queue|$Task|^port' | wc -l
0
```

三份库里没有一个 `xQueue*` / `vTask*` / `port*` 未定义符号。它们全部通过
**一个函数指针表**间接调用。入口是 ROM 里的一个数据符号：

```text
$ grep -n g_osi_funcs_p ~/esp/esp-idf/components/esp_rom/esp32s31/ld/*.ld
esp32s31.rom.pp.ld:340:g_osi_funcs_p = 0x2f07ff44;
```

`0x2f07ff44` 在 SRAM 顶端（应用可用到 `0x2F07AFC0`，这一段是 ROM 给自己
留的全局区）。blob 读这个指针，得到 `wifi_osi_funcs_t`，然后按下标调用：

```c
// components/esp_wifi/include/esp_private/wifi_os_adapter.h:29
typedef struct wifi_osi_funcs_t {
    int32_t _version;                                        // :30
    ...
    bool (* _is_from_isr)(void);                             // :37
    ...
    int32_t (* _queue_send_from_isr)(void *queue, void *item, void *hptw);  // :56
    ...
    void *(* _malloc)(size_t size);                          // :73
    void (* _free)(void *p);                                 // :74
    ...
    int32_t _magic;                                          // :171
} wifi_osi_funcs_t;                                          // :172
```

这张表在头文件里共声明 **128 行函数指针字段**（`sed -n '29,172p' ... | grep -cE '\(\*'` →
128）。但其中两行是 ESP32 专有：

```c
#if CONFIG_IDF_TARGET_ESP32 || CONFIG_IDF_TARGET_ESP32S2 || CONFIG_ESP_WIFI_TARGET_ESP32
    void (* _phy_common_clock_enable)(void);    // :85
    void (* _phy_common_clock_disable)(void);   // :86
#endif
```

S31 不编译这两行，所以**有效配置是 126 个函数指针**；再加
`_version`（`:30`）与 `_magic`（`:171`）两个标量，恰好 128 个成员。
下文凡是说“要填多少项”，一律指 **126**（S31 有效）；“头文件声明多少行”
才是 128。调用方要把这 126 项填满，再让 `g_osi_funcs_p` 指过去：

```c
// components/esp_wifi/esp32s31/esp_adapter.c:699
wifi_osi_funcs_t g_wifi_osi_funcs = {
    ._version = ESP_WIFI_OS_ADAPTER_VERSION,   // 0x00000009，见头文件 :20
    ._set_intr = set_intr_wrapper,
    ...
    ._malloc = malloc,                         // :743
};
// components/esp_wifi/include/esp_private/wifi_os_adapter.h:174
extern wifi_osi_funcs_t g_wifi_osi_funcs;
```

于是「边界」这句话有了具体所指：**它就是这张表，加上版本字段
（`_version`）与结尾的 `_magic`。** 本章的 `HostApi` 是它的最小可判定子集。

> [!note] 版本不是装饰
>
> 表里第一个字段是 `_version`，IDF 把它定义为 `0x00000009`
> （`wifi_os_adapter.h:20`）。此外 blob 里还导出了一个
> `D g_wifi_osi_funcs_md5`（`nm --defined-only libnet80211.a` 可见），
> 配套的检查函数是 `esp_wifi_internal_osi_funcs_md5_check()`
> （`components/esp_wifi/include/esp_private/wifi.h:647`，注释写明
> “used for internal CI version check”）。
>
> 也就是说：**连 Espressif 自己都不敢用「结构一致」来保证兼容，
> 而是用版本号 + 结构 MD5 双重校验。** 本章把这条经验照抄：版本不匹配
> 一律拒绝，且不猜布局（25.5）。

### 25.1.4 还有 39 个符号，连 ROM 都不提供

把 1913 个未定义符号依次扣掉「三份库内部互相满足」（1688）、
「ROM 链接脚本提供」（473），再扣掉「其它 S31 预编译归档能提供」的部分，
剩下 39 个（`inventory.txt` 第 3、5 节）：

```text
left_for_idf_c_glue_and_newlib=39
```

它们分成三组：前两组能在 `esp_wifi` 组件自己的 C 源码里找到出处；第三组大部分属工具链
（newlib / compiler-rt），另有一个 `hexstr2bin` 在 IDF 的 `wpa_supplicant` 组件里
（`components/wpa_supplicant/src/utils/common.c:80`）：

| 组        | 符号                                                                                                  | 提供者                                                                                                                              |
| --------- | ----------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| 打印      | `pp_printf`、`net80211_printf`                                                                        | `components/esp_wifi/src/lib_printf.c:45`、`:72`                                                                                    |
| 监管/校准 | `regdomain_table`、`regulatory_data`、`est_PHY_*`（24 个）                                            | `regulatory/esp_wifi_regulatory.c:93`、`:280`；`src/ftm_load_calibration.c:15`                                                      |
| 事件/libc | `WIFI_EVENT`、`free`/`sprintf`/`strtok`/`puts`/`putchar`/`ceil`/`floor`、`__fixunsdfdi`、`hexstr2bin` | `src/wifi_init.c:59`（`ESP_EVENT_DEFINE_BASE(WIFI_EVENT)`）、newlib、compiler-rt、`components/wpa_supplicant/src/utils/common.c:80` |

（`esp_test_tx_duration` 在 IDF 的 `.c/.h` 里 `grep` 不到定义，本机没法给它
定位；本章不猜，把它记成「未定位」，见 `inventory.txt` 第 5 节原文。）

这就是「全 Zig」真正的成本清单：不是重写 802.11（那是几十万行），而是
**重写这几百个胶水 + 一张 126 项的表 + 版本/MD5 约定**。本章只做最后那一项，
并且做到可以验证。

## 25.2 blob 的实测事实

本节所有数字都由一条命令产出，输出确定（排序 + 去重）：

```bash
sh tools/symbols.sh              # 打印
sh tools/symbols.sh > inventory.txt
```

脚本只读本机 IDF 归档，可以覆盖 `IDF_PATH` / `NM` / `RISCV_NM`。
本机用的是 `riscv32-esp-elf-nm` 2.45（`esp-15.2.0_20251204`）。

### 25.2.1 归档元数据（`inventory.txt` 第 1 节，原文）

```text
lib=libnet80211.a bytes=1815340 members=50 stripped_members=7 sha256_16=bb011bf4e8125426
lib=libpp.a bytes=943030 members=54 stripped_members=17 sha256_16=1fe72c9b13813c30
lib=libcore.a bytes=4102 members=1 stripped_members=0 sha256_16=649dac152b6aa6a0
lib=libcoexist.a bytes=103760 members=11 stripped_members=2 sha256_16=9b8f55b1a1670ac8
```

第 4 行的 `libcoexist.a` 是 `esp_coex` 组件的**对照归档**，不属于 esp_wifi 的
7 份；把它列进来是为了验证「27 个跨归档符号」这个数的来源。

`stripped_members` 是「`nm` 报 `no symbols` 的成员数」：net80211 有 7 个、
pp 有 17 个。也就是说**这些归档不是完整可读的**——一部分目标文件连符号表
都被剥掉了。这一条决定了本章的取证方式：只能看**导出与引用**，不能看实现。

### 25.2.2 已定义符号（`inventory.txt` 第 2 节，原文节选）

```text
lib=libnet80211.a defined_total=1806
  B=82     R=7      T=1467   W=33     t=177
  D=41
lib=libpp.a defined_total=1381
  B=40     R=8      T=1227   W=15     t=45
  D=44     b=1      r=1
lib=libcore.a defined_total=7
  B=2      D=1      T=4
```

怎么读这几行：

- `T`（text，全局函数）是主体：1467 / 1227 / 4。它们之中有相当一部分是
  `esp_wifi_*_internal` 这类**只给 IDF 内部用、但对外可见**的入口
  （`inventory.txt` 第 8 节能列出 20 个）；
- `D`/`B`（已初始化/未初始化全局数据）共 41+82（net80211）、44+40（pp），
  这些是 blob 的全局状态——**它们决定了 blob 只能被初始化一次**，
  也解释了为什么 25.7 的注册表要拒绝重复注册；
- `t`（局部函数）说明符号表**部分保留**：net80211 里 177 个、pp 里 45 个；
- `W`（weak）33 / 15 个，是 LTO 之后的弱定义，链接时可能被调用方覆盖。

### 25.2.3 未定义符号与提供者归属（`inventory.txt` 第 3 节，原文）

```text
unique_undefined_all=1913
provided_by_same_set_libs=1688
provided_by_rom_linker_scripts=473
found_in_any_s31_archive_overlapping=1715
left_for_idf_c_glue_and_newlib=39
```

前三行是**重叠计数**（同一个符号可能既在 ROM ld 里、又被别的归档导出），
最后一行才是互斥的剩余集合。这个 39 就是 25.1.4 的那张表。

### 25.2.4 未定义符号的形态（`inventory.txt` 第 6 节，原文）

```text
lib=libnet80211.a unique=1147
  ieee80211_*=208   hal_*=47   pm_*=51   pp_*=3
  g_globals=48      compiler_rt(__*)=22   libc_candidates=10
lib=libpp.a unique=867
  ieee80211_*=6     hal_*=136  pm_*=143  pp_*=24
  g_globals=45      compiler_rt(__*)=15   libc_candidates=4
lib=libcore.a unique=5
  g_globals=3       libc_candidates=1
```

这张表可以读出一件很重要的事：**三份库的「外向需求」不是均匀分布的。**
net80211 主要要「协议内部互相调用」（`ieee80211_*` 208 个）+ 电源管理
（`pm_*` 51 个）；pp 主要要 HAL（`hal_*` 136 个）与电源（`pm_*` 143 个）。
`compiler_rt` 那 37 个（22+15）说明 blob 里有软浮点/64 位除法——调用方
必须链接 compiler-rt，否则链接期就会缺符号。

### 25.2.5 结构性依赖：三个可以验的结论

把上面的读数收敛成三句话，本章的工程就围绕这三句展开：

1. **blob 的对外公共面是函数表，不是 FreeRTOS 头文件。**
   证据：`nm -u` 里 0 个 `xQueue*`/`vTask*`/`port*`；`g_osi_funcs_p` 在 ROM ld
   里是数据符号（`esp32s31.rom.pp.ld:340`）。
2. **blob 的版本兼容靠版本字段 + 结构 MD5，不靠“应该一样”。**
   证据：`wifi_os_adapter.h:20` 的 `ESP_WIFI_OS_ADAPTER_VERSION`、
   `:171` 的 `_magic`、`wifi.h:647` 的 md5 检查声明、
   `libnet80211.a` 导出的 `g_wifi_osi_funcs_md5`。
3. **blob 需要一小撮只存在于 C 侧的胶水与 newlib。**
   证据：39 个剩余符号里，**30 个能在 IDF 组件源码定位**（`esp_wifi/src` 的
   `lib_printf.c`、`wifi_init.c`、`ftm_load_calibration.c` 与 `regulatory/`，
   外加 `wpa_supplicant/src/utils/common.c:80` 的 `hexstr2bin`）、
   **8 个属工具链**（`free`/`sprintf`/`strtok`/`puts`/`putchar`/`ceil`/`floor` + `__fixunsdfdi`）、
   **1 个 `esp_test_tx_duration` 本机未定位**（见 25.1.4 表与 `inventory.txt` 第 5 节）。

## 25.3 三种策略：直链接、垫片、进程/核间拆分

知道边界之后，有且只有三条路。本章的选择是第二条，但代价表必须写全，
否则「为什么不用第一条」就只是偏好。

### 25.3.1 策略 A：直链接（lblob 直接进固件）

把**承载 MAC/PP 的 3 份 `.a` 连同 esp_wifi 的另外 4 份**（`espnow`/`mesh`/`wapi`/`smartconfig`，
再加 `esp_phy/libphy.a` 与 `esp_coex/libcoexist.a`）一起链进来，提供 ROM 地址、从其它
S31 归档取到的符号、以及 39 个纯胶水，让 `g_osi_funcs_p` 指向自己填的 126 项表（S31 有效配置）。
只链 3 份是不够的：`inventory.txt` 第 3 节的口径是 1913 个未定义符号里 1688 个由这 3 份
自己满足，剩下的 225 个 = **159 个 ROM + 27 个来自其它 S31 归档 + 39 个纯胶水**。

| 维度       | 代价                                                                                                                                                                              |
| ---------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 链接       | 除这 3 份之外还要链 4 份 esp_wifi 归档 + `libphy.a`/`libcoexist.a`；要提供 159 个 ROM 地址、27 个由其它归档提供的符号、39 个纯胶水；缺一个就是链接错误，且错误名与 Wi-Fi 无关     |
| 初始化     | 要按 IDF 的顺序做：`esp_phy` 上电、NVS 初始化、`esp_event` 循环、`esp_timer`、`esp_pm` 锁                                                                                         |
| 内存       | blob 的 `D`/`B` 段（41+82、44+40 个符号）需要落位；本章 SRAM 只剩 `0x7AFC0` 给数据和栈                                                                                            |
| 中断       | 必须打开中断、分配 Wi-Fi 中断源——与本章「MIE=0、全轮询」的骨架直接冲突                                                                                                            |
| 可判定性   | 一旦跑起来，失败表现为「扫描不到 AP」；没有示波器/抓包时几乎无法归因                                                                                                              |
| 本章能做吗 | **不能**：ch17 的链路已闭环（APM ctrl filter，TX/RX 均通）；本章的真实 Wi-Fi 路径已走到连接与 IP 层收发（2026-11-26，见文首「当前状态」）；且直链接会把「边界」问题藏进链接错误里 |

### 25.3.2 策略 B：垫片 + 边界（本章选择）

不链接 blob，只把边界写成契约：

- `blob_abi.zig`：`HostApi`（4 个入口）、`BlobVTable`（5 个入口）、`Event`、
  `Handle`、版本与长度字段；
- `adapter.zig`：注册表、上行队列、错误码映射、分配会计、`not_linked`；
- `stub_blob.zig`：模拟 blob，填满入口表并制造事件/错误；
- `selftest.zig` / `host_tests.zig`：主机 15 例 + 板侧 13 条判据。

| 维度     | 代价                                                                                               |
| -------- | -------------------------------------------------------------------------------------------------- |
| 真实性   | 没有真实射频、没有真实 blob；本章所有「事件」都来自 stub                                           |
| 收益     | 每一条分支都可判定（版本、长度、容量、队列满、注销、泄漏），失败点精确到 `check:` 行               |
| 迁移成本 | 真链接时要写一个 `real_blob.zig` 把 vtable 指到 blob 的入口，并填满 126 项 HostApi（S31 有效配置） |
| 内存     | `.bss` 实测 `0x3f0`（1008 B），不需要中断、不需要堆                                                |
| 风险     | 垫片与真实 blob 的行为差异（ISR 上下文、阻塞语义）必须靠接口文档与后续判据兜住                     |

### 25.3.3 策略 C：进程/核间拆分（blob 跑在另一个核或另一个 OS）

把 blob 塞进第二个核、或塞进一个「Wi-Fi 服务」里，用核间队列/IPI 通信。

| 维度     | 代价                                                                               |
| -------- | ---------------------------------------------------------------------------------- |
| 硬件     | S31 是双核，但 blob 的 ROM 依赖（`0x2f07ff44` 等）是**全局地址**，跨核共享要重定位 |
| 语义     | 事件要跨核搬运，`Event` 必须固定宽度（本章正好做成 20 字节，见 25.5）              |
| 调试     | 需要两侧日志对齐；本章连单核的事件顺序都还在用 tick 计量                           |
| 何时值得 | 当 blob 必须与 RTOS 共存、且主核要跑硬实时任务时；本章的骨架连调度器都没有，谈不上 |

### 25.3.4 为什么本章选 B

三个理由，按重要性排序：

1. **可判定**：B 的每条分支都能在板子上打印 `ok=1/0`，不需要射频、不需要 AP；
2. **不撒谎**：`linked_real_blob = false` 让「未链接」变成被测对象，而不是
   一句注释；
3. **可迁移**：`Event`/`Errno`/`HostApi` 的形状就是为了将来换成真实 blob 时
   **只改一处**（25.8.3）。

## 25.4 本章选择：边界 + 垫片

### 25.4.1 边界画在哪里

```text
    ┌───────────────────────────── 本工程（Zig，可判定） ─────────────────────────────┐
    │  selftest / main                                                                 │
    │      │                                                                           │
    │      ▼                                                                           │
    │  adapter.zig  ── register/attach/start/stop/deinit/deregister ──┐                │
    │      │   ▲                                                       │                │
    │      │   └──────────── HostApi（post/alloc/free/now_tick）────────┼──┐            │
    │      ▼                                                           │  │            │
    │  queue(8) → sink → 状态机                BlobVTable(init/start/stop/deinit/poll) │
    └──────────────────────────────────────────────────────────────────┼──┼────────────┘
                                                                       │  │
                        ┌──────────────────────────────────────────────┘  │
                        ▼                                                 ▼
                 stub_blob.zig（本章）                          real blob（未来，25.12）
```

边界的两侧各自只有一张表：

- 调用方 → blob：`BlobVTable`（5 个函数指针 + 版本 + 长度 + 名字）；
- blob → 调用方：`HostApi`（4 个函数指针 + 版本 + 长度 + 魔数）。

### 25.4.2 为什么边界要“薄而硬”

「薄」是指字段少：本章的 `HostApi` 只有 4 个入口，而 IDF 在 S31 上有 126 个函数指针。
少的好处是**能全测**：15 个主机用例 + 13 条板侧判据覆盖了它的每一条路径。

「硬」是指不可协商：`abi_version` 不等就拒绝（`.version_mismatch`），
`struct_size` 不等就拒绝（`.invalid_size`），`reserved` 非零就拒绝
（`.invalid_arg`）。判据 ③ 用三个改坏的 vtable 一次性验证这三条。

## 25.5 ABI 设计：vtable、版本、size/align、字节序

### 25.5.1 `Event`：20 字节的值类型

事件是跨边界的**唯一数据形状**，所以它必须满足三个条件：固定宽度、
无指针、无填充歧义。

```zig
// src/blob_abi.zig
pub const Event = extern struct {
    kind: u8,        // offset 0
    flags: u8,       // offset 1
    len: u16,        // offset 2   ← 小端
    seq: u32,        // offset 4
    payload: [12]u8, // offset 8
};
```

```text
offset  field    type   size
  0     kind     u8      1
  1     flags    u8      1
  2     len      u16     2
  4     seq      u32     4
  8     payload  [12]u8 12
------------------------------
        total    20 字节，4 字节对齐
```

20 字节不是随手选的：

- 它正好是 ch07 `TrapFrame`（80 字节）的四分之一，四个事件一屏日志能对齐；
- 12 字节 payload 够放 MAC(6) + 信道(1) + RSSI(1) + 一个 u32；
- 没有指针对齐问题：在 rv32 与 x86_64 上 `@sizeOf(Event)` 都是 20。

板侧读数（`logs/ch25-boot.log`）：

```text
read: sizes event=20 handle=4 vtable=44 hostapi=28 ptr=4
```

### 25.5.2 `Handle`：4 字节的不透明句柄

```zig
pub const Handle = extern struct {
    slot: u8,        // offset 0
    generation: u8,  // offset 1
    tag: u16,        // offset 2   ← 0x25A5
};
```

三段的用途各不相同：

| 字段         | 用途                                                                 |
| ------------ | -------------------------------------------------------------------- |
| `slot`       | 指向注册表下标（0..3），越界即拒绝                                   |
| `generation` | 每次回收 +1；**旧句柄因此指向“上一个生命周期”**，判据 ⑪ 靠它拒绝     |
| `tag`        | 0x25A5。句柄被 memcpy、被塞进 u32 之后，只有它还能证明「这是我们的」 |

### 25.5.3 `BlobVTable`：blob 的入口表

```zig
pub const BlobVTable = extern struct {
    abi_version: u32,   // offset 0   ← 必须 == 0x0001_0000
    struct_size: u16,   // offset 4   ← 必须 == @sizeOf(BlobVTable)
    reserved: u16,      // offset 6   ← 必须 == 0
    name: [16]u8,       // offset 8
    init: InitFn,       // offset 24
    start: StartFn,
    stop: StopFn,
    deinit: DeinitFn,
    poll: PollFn,
};
```

```text
offset  field        type      rv32   x86_64
  0     abi_version  u32        4       4
  4     struct_size  u16        2       2
  6     reserved     u16        2       2
  8     name         [16]u8    16      16
 24     init         ptr        4       8
 24+p   start        ptr        4       8
 24+2p  stop         ptr        4       8
 24+3p  deinit       ptr        4       8
 24+4p  poll         ptr        4       8
---------------------------------------------
        total                  44      64
```

**长度不是常数，而是 `24 + 5 × @sizeOf(usize)`。** 这条公式在
`comptime` 里用同一个表达式算出期望值，两侧各自断言：

```zig
fn expectedVTableSize(p: comptime_int) comptime_int {
    return 24 + 5 * p;
}

comptime {
    if (@offsetOf(BlobVTable, "init") != 24) @compileError("init 必须在偏移 24");
    if (@sizeOf(BlobVTable) != expectedVTableSize(ptr_size))
        @compileError("BlobVTable 长度必须是 24 + 5*sizeof(ptr)");
}
```

这就是「不手算常数」的意思：改一个字段，编译器告诉你哪条断言不成立，
而不是板子上读出一个错位的事件。

### 25.5.4 `HostApi`：调用方的能力表

```zig
pub const HostApi = extern struct {
    version: u32,      // 0
    struct_size: u32,  // 4
    post: PostFn,      // 8    blob → 调用方：上行事件
    alloc: AllocFn,    // 8+p
    free: FreeFn,      // 8+2p
    now_tick: TickFn,  // 8+3p
    magic: u32,        // 8+4p  ← 0x25A5_0001
};
```

rv32：`4 + 4 + 16 + 4 = 28`；x86_64：`8 + 32 + 4 = 44`，按 8 字节对齐变成
`48`。公式与对齐规则都写在 `expectedHostApiSize()` 里，板侧读数是
`hostapi=28`。

### 25.5.5 字节序：blob 眼里只有字节

Zig 的类型在跨语言边界上是**没有意义**的：对面拿到的是字节。所以本章把
事件头的编解码写成显式小端：

```zig
pub fn writeLe16(dst: *[2]u8, value: u16) void { ... }
pub fn writeLe32(dst: *[4]u8, value: u32) void { ... }
pub fn readLe16(src: *const [2]u8) u16 { ... }
pub fn readLe32(src: *const [4]u8) u32 { ... }

pub fn encodeEventHeader(ev: *const Event, dst: *[8]u8) void {
    dst[0] = ev.kind;
    dst[1] = ev.flags;
    writeLe16(dst[2..4], ev.len);
    writeLe32(dst[4..8], ev.seq);
}
```

判据 ② 用 `len = 0x0102`、`seq = 0x0403_0201` 验证字节序列是
`02 01` / `01 02 03 04`，并顺手断言 `@sizeOf(usize) == 4`、
`@bitSizeOf(usize) == 32`：

```text
check: abi width usize=4B le(u16=0x102 u32=0x4030201) roundtrip=1 ok=1
```

反过来说：如果哪天有人在事件结构里塞一个 `usize` 或一个 Zig `enum`，
这条判据会立刻变成 `ok=0`——因为 `enum` 的位宽是实现定义的，而 `usize`
在两侧不等宽。

### 25.5.6 为什么不用 `packed struct`

`packed struct` 在 Zig 里保证「无填充」，听起来更适合 ABI。但它会把每个
字段变成非对齐访问：rv32 上 `u32` 落在 2 字节边界时，一次读取会被拆成
两条指令（或者直接 trap，取决于目标是否允许非对齐访问）。本章的
`extern struct` + 显式断言达到了同样的布局确定性，却保留了自然对齐。

## 25.6 事件与错误码映射

### 25.6.1 事件通路

```text
blob 侧（stub_blob.zig）                    调用方侧（adapter.zig）
  pollFn(out)  ──写 Event──▶  pollEvent()  ──▶  drainBlob()
                                                   │
  startFn()  ──host.post(&ev)──▶  post()  ─────────┤
                                                   ▼
                                             queue_buf[8] （环形）
                                                   │
                                            dispatch() / pop()
                                                   ▼
                                               sink(ev)
```

两条上行路径都有，是因为真实 blob 两种都用：

- **异步回调**：连接完成这类事件在 `start` 返回之前就会投递
  （所以 `adapter.start` 先把状态置成 `.started` 再调 blob，失败回滚）；
- **轮询**：blob 内部有队列时，由调用方 `poll` 取。

判据 ⑥ 的顺序就是这条规则的可测形态：

```text
check: event order queued=5 delivered=5 seq=1..5 ordered=1 ok=1
```

### 25.6.2 队列满是一种背压，不是崩溃

环形队列容量 8。判据 ⑦ 让 stub 在启动时一次投 9 个：

```text
check: queue full capacity=8 queued=8 dropped=1 direct=no_space ok=1
```

第 9 个返回 `no_space`，`drop_count` 加一。**丢弃但不崩**是刻意的选择：
在真实 blob 里，事件丢弃比阻塞 blob 的调用栈安全得多（blob 可能正在
中断上下文里）。README 的待闭环项里因此留了「ISR 上下文的上行」一条。

### 25.6.3 错误码映射表

`esp_err_t` 是「0 = 成功，非 0 = 失败」，且多数失败是**正数**；本章的
`Errno` 是「0 = 成功，负数 = 失败」的 errno 风格。映射表如下（判据 ⑨
逐项对拍，共 10 项，含一个未知码）：

| `esp_err_t`             | 值       | 本章 `Errno`     | 语义                              |
| ----------------------- | -------- | ---------------- | --------------------------------- |
| `ESP_OK`                | `0`      | `.ok`            | 成功                              |
| `ESP_FAIL`              | `-1`     | `.fail`          | 通用失败                          |
| `ESP_ERR_NO_MEM`        | `0x101`  | `.no_mem`        | 内存不足                          |
| `ESP_ERR_INVALID_ARG`   | `0x102`  | `.invalid_arg`   | 参数错误                          |
| `ESP_ERR_INVALID_STATE` | `0x103`  | `.invalid_state` | 状态不允许（未 attach 就 start）  |
| `ESP_ERR_INVALID_SIZE`  | `0x104`  | `.invalid_size`  | 长度/结构不匹配                   |
| `ESP_ERR_NOT_SUPPORTED` | `0x106`  | `.not_supported` | 不支持                            |
| `ESP_ERR_TIMEOUT`       | `0x107`  | `.timeout`       | 超时                              |
| `ESP_ERR_WIFI_NOT_INIT` | `0x3001` | `.not_linked`    | **Wi-Fi 没被初始化 ≡ 本章未链接** |
| 其它                    | 任意     | `.fail`          | 未知码不猜                        |

最后一行是本章的关键设计：`ESP_ERR_WIFI_NOT_INIT` 是
`ESP_ERR_WIFI_BASE + 1`（`esp_wifi.h:63`，`ESP_ERR_WIFI_BASE = 0x3000`
见 `esp_err.h:39`），语义正是「驱动没装」。本章把「没有 blob」映射到同一个
语义位置，于是后续换成真实 blob 时，**调用方代码不需要改**
（判据 ⑩ 的期望从 `not_linked` 翻成 `ok` 即可）。

实现上要同时认两种输入：

```zig
pub fn errnoFromInt(rc: i32) abi.Errno {
    if (rc == 0) return .ok;
    if (rc > 0) return mapEsp(rc);              // ESP 正数错误码
    if (rc >= -13 and rc <= -1) return @enumFromInt(rc);  // 本章负数 errno
    return .fail;
}
```

`ESP_FAIL == -1` 与 `.fail == -1` 恰好同值，不冲突。

## 25.7 生命周期：注册、注销与泄漏

### 25.7.1 五步生命周期

```text
register  ──▶ attach  ──▶ start  ──▶ stop  ──▶ deinit  ──▶ deregister
  (登记)      (交表)      (启动)     (停止)     (释放)       (归还 slot)
```

每一步的拒绝条件都是显式的：

| 步骤         | 允许的前置 | 失败返回                                                                          |
| ------------ | ---------- | --------------------------------------------------------------------------------- |
| `register`   | 无         | `.version_mismatch` / `.invalid_size` / `.invalid_arg` / `.duplicate` / `.no_mem` |
| `attach`     | registered | `.invalid_state` / `.duplicate`（重复交表）/ `.no_mem`                            |
| `start`      | attached   | `.invalid_state`（未 attach）/ blob 的错误码                                      |
| `stop`       | started    | `.invalid_state`                                                                  |
| `deinit`     | attached   | `.invalid_state`                                                                  |
| `deregister` | registered | `.invalid_state`（还是 started）/ `.not_linked`（陈旧句柄）                       |

为什么把 `attach` 单独拆出来：`init` 需要传入 `HostApi`，而 `register`
时调用方还没准备好（真实 IDF 里也一样：先有 `wifi_init_config_t`，才有
`esp_wifi_init_internal(config)`，见 `wifi.h:437` 与 `wifi_init.c:471`）。
拆开之后，「注册但没交表」这个中间态可以被判据 ⑥ 直接测到：

```text
check: lifecycle start_before_attach=invalid_state attach=ok attach_again=duplicate init=1 ok=1
```

### 25.7.2 注销之后，旧句柄必须失效

注销做三件事：清 vtable、清 attached、`generation +%= 1`。第三件是关键：
旧句柄的 `generation` 与新值不同，`findSlot` 立刻拒绝。判据 ⑪：

```text
check: deregister batch=2 stop=ok dereg=ok stale=not_linked post=not_linked queued=0 ok=1
```

同一判据还验证了「注销之后 blob 再上行会被拒」——否则注销只是把调用方的
账本清零，blob 侧的回调还在往队列里塞事件。

### 25.7.3 泄漏检测：两本账

本章没有堆，`HostApi.alloc` 后面是 `.bss` 里 512 字节的 bump 池。每块前面
有 8 字节头：

```zig
pub const Header = extern struct {
    magic: u32,   // 0x25B10C4B
    len: u32,
};
```

`alloc` 写头、`free` 校验头并把 magic 清零。于是有两本账：

| 账       | 含义                                        | 判据 ⑫ 的读数                              |
| -------- | ------------------------------------------- | ------------------------------------------ |
| 分配会计 | `alloc_live` / `alloc_total` / `free_total` | `alloc_live=1->0 total=1 freed=1 errors=0` |
| 句柄会计 | `handlesOutstanding()` / `slotsFree()`      | `outstanding=0`，`slotsFree` 回到 4        |

重复释放不会静默通过：头里的 magic 已经是 0，第二次 `free` 记一次
`free_errors` 并返回。主机侧用例
`alloc accounting balances and double free is caught` 专门测这条。

**诚实说明**：bump 池没有回收路径，`free` 只是把会计减回去，内存要等
`reset()` 才真正复用。所以这里的「泄漏检测」看的是**会计是否平衡**，
不是水位——章节不把这一点说成内存管理。

### 25.7.4 并发假设

本章的骨架 `mstatus.MIE = 0`、没有中断、没有调度器。因此适配层**不加锁**，
所有函数都在同一个主循环上下文里调用。

唯一的例外是 `post()`：真实 blob 会从 Wi-Fi 任务甚至中断里回调它
（`wifi_os_adapter.h:37` 的 `_is_from_isr`、`:56` 的 `_queue_send_from_isr`
就是为这个存在）。所以 `post()` 的形状刻意做成单写者环形队列的 push：
只要外面包一层中断屏蔽，就能直接升级成 ISR-safe，不需要改数据结构。
这条假设写在 `adapter.zig` 的文件头，也写在 README 的待闭环项里。

## 25.8 最小可链接 demo 的验收途径

### 25.8.1 判据怎么排

13 条判据不是随便凑的，它们按「从静态到动态」的顺序排：

| #   | 判据                                    | 失败时说明什么                         |
| --- | --------------------------------------- | -------------------------------------- |
| ①   | ABI 布局（Event/Handle/VTable/HostApi） | 结构定义漂移，后面所有判据都无意义     |
| ②   | 宽度/字节序                             | 目标 ABI 不是 ilp32 或整数宽度假设错了 |
| ③   | 版本/长度/保留位拒绝                    | 兼容性检查没生效                       |
| ④   | 注册表容量（4 满，第 5 个 `no_mem`）    | 槽位计算错                             |
| ⑤   | 重复注册 → `duplicate`                  | 同一 blob 被初始化两次                 |
| ⑥   | 生命周期顺序（未 attach 不能 start）    | 状态机漏了一档                         |
| ⑦   | 事件顺序 1..5                           | 环形队列的 head/tail 写错              |
| ⑧   | 队列满 → `no_space` 且只丢 1 个         | 背压路径不计数                         |
| ⑨   | 错误码映射 10 项                        | ESP 与本章语义错位                     |
| ⑩   | 未链接 → 四种入口全 `not_linked`        | 垫片在撒谎（假装成功）                 |
| ⑪   | 注销后上行被拒、旧句柄失效              | generation 没自增                      |
| ⑫   | 泄漏：分配会计平衡、句柄归还            | init/deinit 不对称                     |
| ⑬   | 一帧闭包 = 2 逻辑 tick                  | 计时/派发的记账位置变了                |

### 25.8.2 判据 ⑬：为什么是「逻辑 tick」而不是「微秒」

本章没有可用的定时器（ch08 的 TIMG0 在别的工程里），也没有中断。要给出
「处理一帧事件要多久」这种读数，只有两种选择：编一个微秒数（不行），
或者定义清楚计时单位。

适配层里的 `tick` 是单调计数器：

- stub 的 `poll` 给事件打时间戳时调一次 `HostApi.now_tick()`（+1）；
- `dispatch` 每交付一个事件 +1。

于是「一帧事件的闭包」恒等于 2 个逻辑 tick：

```text
check: frame ticks=6 frames=3 per_frame=2 (logical, not wall clock) ok=1
```

这条判据的作用不是性能，而是**回归**：如果有人把 `now_tick` 从 `poll` 里
删掉，或者把 `dispatch` 的记账搬到 `pop` 外面，`per_frame` 就会变，
判据立刻 `ok=0`。章节里任何「耗时」的说法都必须带「逻辑 tick」这个定语。

### 25.8.3 将来换成真实 blob 要改哪里

未来接真实 blob 时，改动被限制在三个点：

1. `adapter.linked_real_blob = true`（判据 ⑩ 的期望自动翻转）；
2. 写一个 `real_blob.zig`：把 `BlobVTable` 的 5 个函数指针指到真实入口
   （`esp_wifi_init_internal` 等），`abi_version`/`struct_size` 填真实值；
3. 把 `HostApi` 从 4 项扩到 126 项（S31 有效配置），逐项接 FreeRTOS/esp_timer/esp_phy——
   **表结构本身不用改**，因为 `version` + `struct_size` + `magic` 已经在
   协议里（判据 ③ 会拒绝任何不匹配）。

这也解释了为什么本章要先把 `Event` 做成 20 字节的值类型：真实 blob 的
事件最终要跨上下文搬运，值类型比指针安全得多。

## 25.9 工程走读

### 25.9.1 浏览页深链表

| 文件                 | 在章节里的作用                                                  | 浏览器                                                                          |
| -------------------- | --------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| `README.md`          | 工程根：验证状态、快速开始、符号取证用法、待闭环项              | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/README.md)          |
| `build.zig`          | 目标串、链接脚本、`zig build test`（15 例）                     | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/build.zig)          |
| `linker/s31.ld`      | 两个 flash 段、`.trap_ram`、堆/栈边界、6 条 ASSERT              | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/linker/s31.ld)      |
| `src/start.zig`      | `esp_app_desc_t`（project_name = ch25…）+ naked `_start`        | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/start.zig)      |
| `src/main.zig`       | banner → 自检 → verdict → `wfi`                                 | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/main.zig)       |
| `src/blob_abi.zig`   | ABI v1.0 的全部结构、断言、小端编解码（25.5）                   | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/blob_abi.zig)   |
| `src/adapter.zig`    | 垫片：五步生命周期、环形队列、错误码映射、分配会计（25.6/25.7） | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/adapter.zig)    |
| `src/stub_blob.zig`  | 模拟 blob：入口表 + 错误注入 + poll 时间戳（25.8）              | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/stub_blob.zig)  |
| `src/selftest.zig`   | 板侧 13 条判据（25.10 的每一行都来自这里）                      | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/selftest.zig)   |
| `src/host_tests.zig` | 主机侧 15 个用例                                                | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/src/host_tests.zig) |
| `tools/symbols.sh`   | 符号取证（25.2 的每个数字）                                     | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/tools/symbols.sh)   |
| `inventory.txt`      | 符号取证产物（25.2 的原始数字：元数据/直方图/归属/胶水清单）    | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/inventory.txt)      |
| `tools/flash.sh`     | 按 `flash_args` 烧录，替换 factory 应用行                       | [查看](/static/code/#/zig-esp32-s31/ch25-wifi-blob-boundary/tools/flash.sh)     |

### 25.9.2 代码规模

| 文件                 | 行数 | 角色                          |
| -------------------- | ---: | ----------------------------- |
| `src/blob_abi.zig`   |  333 | ABI 契约 + 断言 + 编解码      |
| `src/adapter.zig`    |  464 | 垫片（注册表/队列/映射/会计） |
| `src/stub_blob.zig`  |  183 | 模拟 blob                     |
| `src/selftest.zig`   |  496 | 板侧 13 条判据                |
| `src/host_tests.zig` |  301 | 主机 15 例                    |

（行数以 `wc -l` 实际输出为准。）

### 25.9.3 `.bss` 花在哪里

`.bss` 实测 `0x3f0`（1008 B），四块：

| 对象           | 大小                     | 为什么必须在 `.bss`                    |
| -------------- | ------------------------ | -------------------------------------- |
| `slots[4]`     | 4 × `Slot`（约 12 B/个） | 注册表要跨函数调用存活                 |
| `queue_buf[8]` | 8 × 20 B = 160 B         | 环形队列；放栈上等于每层调用一份新队列 |
| `sink_buf[8]`  | 8 × 20 B = 160 B         | 判据 ⑦ 保存投递顺序                    |
| `pool[512]`    | 512 B                    | `HostApi.alloc` 的后备；无堆           |

主栈 16 KiB，`.bss` 1 KiB，中间是留给后续章节的 `_heap_start.._heap_end`。

## 25.10 上板自检输出

### 25.10.1 镜像

```text
$ env -u LD_LIBRARY_PATH $ZIG build -Dtarget=riscv32-freestanding-eabihf \
    -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
（退出 0，无输出）

$ python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
    --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf
Creating ESP32-S31 image...
Merged 2 ELF sections.
Successfully created ESP32-S31 image.

$ python -m esptool --chip esp32s31 image-info zig-out/bin/app.bin | grep 'DROM, IROM'
      0  0x02e80  0x40000020  0x00000018  DROM, IROM
      4  0x01048  0x40020020  0x00010018  DROM, IROM
```

正好两条 `DROM, IROM`：`0x40000020`（IROM，含 256 字节 `esp_app_desc_t`）
与 `0x40020020`（DROM）。本章没有 AES 软件查表，所以 `.rodata` 不需要
64 字节对齐，段起点就是 ORIGIN——这一点与 ch23 的 `0x40020040` 不同，
两条 ASSERT（`_rodata_start >= ORIGIN(drom)`、16 字节对齐）钉住了它。

`.section` 实测（`readelf -SW zig-out/bin/app.elf`）：

```text
[ 1] .flash.text    PROGBITS  40000020  002e80  AX  16
[ 2] .flash.rodata  PROGBITS  40020020  0007f0  AMS 16
[ 5] .trap_ram      PROGBITS  2f000000  00006c  AX  4
[ 6] .data          PROGBITS  2f000070  0000d0  WA  16
[ 7] .bss           NOBITS    2f000140  0003f0  WA  16
```

### 25.10.2 banner（日志前五行）

```text
ch25-wifi-blob-boundary | form B (Zig ELF + IDF 2nd-stage bootloader)
console: UART0 TX=GPIO58 RX=GPIO59 115200 8N1 (ROM default)
scope: blob abi v1.0 + adapter shim + stub blob (13 checks)
note: no radio, no wifi link, no real blob linked - ch17 link pending
host: 15 unit tests via 'zig build test'
```

第一行就是工程身份。抓到别人的 banner 必须重烧重抓，不得改名。

### 25.10.3 十三条判据（`logs/ch25-boot.log` 原文）

```text
check: abi layout event=20 payload@8 handle=4 tag@2 vtable=44 hostapi=28 ok=1
check: abi width usize=4B le(u16=0x102 u32=0x4030201) roundtrip=1 ok=1
check: abi reject version=version_mismatch size=invalid_size reserved=invalid_arg slots_free=4 ok=1
check: registry capacity max=4 registered=4 fifth=no_mem free=0 ok=1
check: duplicate first=ok second=duplicate outstanding=1 ok=1
check: lifecycle start_before_attach=invalid_state attach=ok attach_again=duplicate init=1 ok=1
check: event order queued=5 delivered=5 seq=1..5 ordered=1 ok=1
check: queue full capacity=8 queued=8 dropped=1 direct=no_space ok=1
check: errno map cases=10 mismatched=0 esp_wifi_not_init(0x3001)=not_linked ok=1
check: not linked linked_real=0 real=not_linked start=not_linked poll=not_linked post=not_linked ok=1
check: deregister batch=2 stop=ok dereg=ok stale=not_linked post=not_linked queued=0 ok=1
check: leaks alloc_live=1->0 total=1 freed=1 errors=0 outstanding=0 ok=1
check: frame ticks=6 frames=3 per_frame=2 (logical, not wall clock) ok=1
```

### 25.10.4 读数与总结

```text
read: sizes event=20 handle=4 vtable=44 hostapi=28 ptr=4
read: counters post=3 drop=0 delivered=3 alloc=1/0 free_errors=0 tick=6
read: stub init=1 start=1 stop=0 deinit=0 poll=4 emitted=3
checks: passed=13 failed=0 total=13
main: verdict=pass, blob boundary verified with stub blob (wfi)
main: halting (wfi)
```

`read:` 三行不是判据，只是让日志能被人肉眼对拍：

- 第一行把四个结构的长度摊开（rv32：20 / 4 / 44 / 28，指针 4 字节）；
- 第二行是适配层的会计（3 次上行、0 次丢弃、3 次交付、1 次分配、0 次释放、
  6 个逻辑 tick）；
- 第三行是 stub 的入口调用计数（init 1、start 1、stop 0、deinit 0、poll 4、
  投递 3）。这是**最后一条判据 ⑬ 的快照**：它自己 `reset()` 之后只走了
  attach/start，没有 stop/deinit，所以这两个计数是 0；前面各条判据的计数器
  都被各自的 `reset()` 归零了，不是漏调用。

### 25.10.5 主机侧 15 例

```text
$ env -u LD_LIBRARY_PATH $ZIG build test --summary all
Build Summary: 3/3 steps succeeded; 15/15 tests passed
test success
+- run test 15 pass (15 total)
```

覆盖：ABI 布局、vtable/hostapi 长度公式、小端编解码、版本/长度/保留位拒绝、
注册表容量、重复注册、生命周期顺序、环形队列回绕、FIFO 投递顺序、队列背压、
错误码映射、未链接行为、注销语义、分配会计与重复释放、tick 计量。

## 25.11 决策记录（ADR-25）

### 25.11.1 上下文

- S31 的 Wi-Fi 由 7 份预编译归档组成（`esp_wifi/CMakeLists.txt:106`），本章只对
  承载 MAC/PP 的 3 份（`libnet80211`/`libpp`/`libcore`）做 `nm` 取证：1913 个未定义符号，
  其中 39 个必须由 C 胶水提供；
- blob 通过 ROM 数据符号 `g_osi_funcs_p`（`0x2f07ff44`）拿到 OSI 函数表
  （头文件 128 行声明，S31 有效 126 项），
  并用版本字段 + 结构 MD5 校验兼容性；
- 本章的骨架没有调度器、没有中断、没有堆，且 ch17 的链路已闭环（APM ctrl filter，TX/RX 均通）；本章的真实 Wi-Fi 路径已走到连接与 IP 层收发（2026-11-26，见文首「当前状态」）。

### 25.11.2 选项

| 选项              | 结论                                                                                                                                 |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| A 直链接          | 需要 7 份 Wi-Fi 归档 + `libphy`/`libcoexist`；159 个 ROM 地址 + 27 个跨归档符号 + 39 个纯胶水 + 126 项表 + 中断/PHY/NVS/PM；不可判定 |
| **B 边界 + 垫片** | **本章选择**：13 条判据 + 15 个主机用例，全部可复现                                                                                  |
| C 进程/核间拆分   | 需要调度器与跨核队列，本章骨架不具备；且 ROM 全局地址重定位未解决                                                                    |

### 25.11.3 决定

采用 B：交付 `blob_abi.zig`（契约）+ `adapter.zig`（垫片）+
`stub_blob.zig`（模拟 blob）+ 两侧判据。真实 blob 的链接推迟到 ch18 的 ARP/ICMP 联调后。

### 25.11.4 后果

正面：

- 每条分支都有 `check:` 行与主机用例，失败点精确到结构/字段/错误码；
- `not_linked` 成为被测行为，不再是一句注释；
- ABI 的版本/长度/魔数约定与 IDF 的 `_version`/`_magic`/md5 思路一致，
  将来接真实 blob 时迁移面被压到三个点（25.8.3）。

负面（必须记住）：

- 没有验证任何真实射频行为；「Wi-Fi 可用」这句话在本章完全不成立；
- `HostApi` 只有 4 项，真实需要 126 项（S31 有效），扩展时每一项都要重测；
- bump 池不回收内存，泄漏检测只覆盖会计；
- `post()` 的 ISR 安全性只是**形状上**成立，没有实测。

## 25.12 边界：真实 blob 链接与 Wi-Fi 连接待后续

本章明确不做的四件事，以及将来怎么验收：

### 25.12.1 真实 blob 链接

**做什么**：在 `zig build` 里把 `libnet80211.a` / `libpp.a` / `libcore.a`
连同 esp_wifi 另外 4 份归档一起链进固件，提供 159 个 ROM 地址（`esp32s31.rom.*.ld`）、
27 个来自其它 S31 归档的符号与 39 个纯胶水符号，
`HostApi` 扩到 126 项（S31 有效）。

> [!success] 已在 `s31-firmware` 侧完成（2026-11-16）
>
> 本工程的 `linked_real_blob = false` 结论不变（它刻意不链接 blob）。真实链接与 init
> 在固件仓的 `components/wifi-blobs` 里推进：105 个 blob 对象全部链进，irom 586 KB、
> drom 163 KB、`.iram_blobs` 62 KB，`elf2image` 仍两段，且 `esp_wifi_init_internal`
> 已返回 **0**（详见 25.12.5）。

**判据**：

1. `nm zig-out/bin/app.elf | grep ' U g_osi_funcs_p'` → 无输出（已解析）；
2. `elf2image` 仍打印 `Merged 2 ELF sections.`；
3. `image-info` 仍是两条 `DROM, IROM`；
4. 判据 ⑩ 的期望从 `not_linked` 翻成 `ok`（`linked_real_blob = true` 后
   自检会走到真实入口）；
5. `read: sizes` 行里的 `hostapi=` 从 28（本章的 4 项表）变成扩容后的表长
   （126 项函数指针 + 两个标量，按 `4+4+4p+4` 公式算出的值）。

### 25.12.2 `esp_wifi_init` 路径

**做什么**：按 IDF 顺序初始化（PHY 上电 → NVS → `esp_event` 循环 →
`esp_timer` → PM 锁 → `esp_wifi_init_internal`，见 `wifi_init.c` 的调用链）。

**判据**：`esp_wifi_init_internal` 返回 `0`；`read: counters post=` 出现真实事件计数；
ROM 自己的注册路径校验通过（`_version == 9`、`_magic == 0xDEADBEAF`，
`wifi_osi_funcs_register` 返回 0 且槽位由它写入）。

> [!warning] 不要用 `esp_wifi_internal_osi_funcs_md5_check` 当判据
>
> 那个 md5 是**对整张表的字节**求的，包含每个函数指针的**具体地址**。手写的表必然和 IDF 编译出的
> `g_wifi_osi_funcs` 地址不同，所以**结构完全正确也会报不匹配**——它只适用于"用 IDF 自己编译的
> 表"。手写表的正确性判据是：ROM 的注册校验通过 + `esp_wifi_init_internal` 返回 0
> （init 内部会逐字段使用这些指针，走完就证明布局与调用约定都对）。

**现状（2026-11-16）**：前两条已达成——`esp_wifi_init_internal rc=0`、槽位由 ROM 自己注册
（`wifi_osi_funcs_register rc=0`）。事件计数要等任务拿到真实帧才谈得上（见 25.12.5）。

### 25.12.3 Wi-Fi 连接

**做什么**：依赖 ch17+ch18 联调（链路层与 TCP/IP 可用）。

**判据**：板侧事件队列里出现 `sta_connected`，且 `sink` 打印出真实 BSSID
（`Event.payload` 的前 6 字节）。在这之前，任何「连上了」的说法都是假的。

### 25.12.4 中断上下文的上行

**做什么**：给 `post()` 加中断屏蔽，让 blob 可以从 ISR 里投递。

**判据**：在 `mstatus.MIE = 1`、一个已知频率的定时器中断里反复 `post()`，
事件不丢、顺序不乱、`drop_count` 只在队列真满时增长。

### 25.12.5 真实 blob init 的板级实测（2026-11-16）

这一节记录的是**固件仓 `s31-firmware/components/wifi-blobs`** 的实测，不是本工程的模拟 blob。
`rc` 从 `257` 一路推到 `0`，每一步都由故障点的反汇编定住，没有一步靠猜：

| rc / 故障                                | 定位过程                                                                                                                                                          | 修法                                                                        |
| ---------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| `257`                                    | `_calloc_internal` 桩返回 null                                                                                                                                    | 补齐 9 个分配器族钩子                                                       |
| `258`                                    | `wifi_menuconfig_init` 的 `.L718/.L720` 校验 `magic` 与 `wpa_crypto_funcs.size`                                                                                   | `size=52`、`version=1`（crypto 结构全零时 size=0）                          |
| `257`                                    | `pp_create_task` 的 `.L641`：`li a0,200 / li a1,8 / lw a5,376(a5)` = 表 index 94                                                                                  | `_wifi_create_queue` 是**独立钩子**，接到队列实现（不是 `_queue_create`）   |
| fault `mtval=0xc`（`lw a0,4(s0)`，s0=8） | 同函数 `lw a5,0(a0)` 把返回对象的**第一个字**当队列句柄存全局，之后传给 `_queue_send`；旧 `Queue` 首字是 `item_size`，这条队列建自 `(200, 8)` → 句柄=8，`8+4=0xc` | `_wifi_create_queue` 返回包装体 `{ inner: *Queue }`，首字必须是内部队列指针 |
| `257`                                    | `hits` 里只剩 `_wifi_thread_semphr_get`                                                                                                                           | 实现成一个全局信号量                                                        |
| **`0`**                                  | `esp_wifi_init_internal` 直接返回                                                                                                                                 | ——                                                                          |

```text
wifi-init-probe: arena=389248 B
wifi-init-probe: table=0x2f017d3c cfg magic=0x1f2f3f4f crypto size=52
wifi-init-probe: esp_wifi_init_internal rc=0
wifi-init-probe: INIT OK, arena free=385376/389232 B, bad_handle=0, blocking_refused=2
wifi-init-probe: tasks recorded=1
```

三个数字比 `rc=0` 本身更有信息量：

| 数字                       | 含义                                                                                                |
| -------------------------- | --------------------------------------------------------------------------------------------------- |
| `arena free=385376/389232` | init 只吃掉 **3.9 KB**，390 KB 的堆基本没动——生产镜像与探针共用同一段链接脚本堆，所以这不是容量风险 |
| `bad_handle=0`             | 没有任何句柄是"标量被当指针"（越界句柄现在会被计数而不是 fault）                                    |
| `tasks recorded=1`         | blob 建了 **1 个任务**（PP task）并登记在案，但**从未被调度**——下一个里程碑                         |

表指针 `0x2f017d3c` 落在 SRAM：表是**文件作用域的静态对象**。ROM 在 `g_osi_funcs_p` 槽位里长期
持有这个指针，栈上的表在 `run()` 返回后就会失效——生产路径同理。

> 判读 trap 时要先对齐指令：panic 打印的 `mepc` 可能已越过故障指令（这里是 `lw a0,4(s0)` 之后的
> 两条指令），真正的判据是 `mtval` 减去 `lw` 的立即数偏移反推出的基址——`0xc - 4 = 8`，正好是那条
> 队列的 `item_size`，于是"标量被当指针"这个结论才立得住。

两个工程纪律，代价都是"一次板级运行"换来的：

1. **init 只能调一次**。重复初始化在第二次进入时解引用无效指针（`exception code=5`）。
   分阶段探针（`pm_funcs_init` / `wifi_menuconfig_init` / `ic_create_wifi_task` …）会改状态，
   只能放在**失败之后**做诊断。
2. **桩不能覆盖已实现的钩子**。`osi_stubs.fill` 改成只填仍为 null 的字段，并加主机用例断言
   "已实现集合 ∩ 桩集合 = ∅"。否则新写的钩子会被同名桩静默吃掉——表现为"代码改了但
   `hits` 还在涨"，一个假设白白烧掉一次上板。

#### 让任务体真正跑起来（2026-11-16）

init 返回 0 之后，探针做了一件更硬的事：**协作式调用一次登记的任务体**。
第一次跑就暴露了它的等待点——任务体（`entry=0x2f00d012`）立刻进入
`_queue_recv(queue=0x2f018820, blocking=0xffffffff)`，而我们的 `recv` 当时"空即失败"，
于是 306 次钩子调用在瞬间烧完（忙等）。

两个改动把"忙等"变成"让出"：

| 改动                           | 作用                                                                                                                                   |
| ------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------- |
| 阻塞等待改成**合作式让出**     | `_semphr_take`/`_queue_recv` 遇到 `TIME_BLOCKING` 时调用注入的 `Hooks.on_idle`（上限 64 次）再重查，让调用方在等待期间去跑主循环的收发 |
| 钩子调用预算 + 最近 8 次事件环 | `impl.budget` 归零时回调打印现场；`impl.events` 记 `(钩子 id, a0, a1)`——就是它把"在等什么"直接说出来了                                 |

板侧结果（`logs/ch25-wifi-blob-task.log`）：

```text
wifi-init-probe: task blocked -> yielded to idle hook
wifi-init-probe: esp_wifi_init_internal rc=0
wifi-init-probe: INIT OK, arena free=385264/389120 B, bad_handle=0, blocking_refused=2
wifi-init-probe: tasks recorded=1
wifi-init-probe: running task[0] entry=0x2f00d012 arg=0x00000000
wifi-init-probe: idle hook called 200 times, task alive and cooperative
wifi-init-probe: hook calls total=32, blocking_refused=4
```

注意 `task blocked -> yielded to idle hook` 出现在 **init 期间**：init 自己就会阻塞在信号量上，
合作式让出对 init 路径同样生效（`rc` 仍是 0，说明语义没被改坏）。

#### 队列句柄的两种形态（同一条队列，两个句柄）

`pp_create_task` 把**两个**值都存了下来：包装体（`-228(s3)`）和它的首字（全局 `0x2f07ff0c`）。
所以收/发钩子必须两种都认，否则真实消息一开始流动就会静默错读——包装体被当成 `Queue` 时，
`item_size` 会读到**指针值**，`cap`/`count` 读到相邻的 `.bss`，不 fault 但会写坏内存。

判别是无歧义的：裸 `Queue` 的首字是 `item_size`（小标量），包装体的首字指向 arena 内部。
实现里 `unwrapQueue()` 就按这条规则判，并对内部队列做一次自洽检查（`item_size`/`cap` 非 0）。
主机用例同时驱动裸队列、包装体与越界句柄（后者计数而不是解引用），共 20 个用例。

#### 两根栈：API 与任务体不能共用一根栈

下一个实验暴露了硬约束。在 `on_idle` 之外直接调 blob 的对外 API：

```zig
esp_wifi_internal_reg_rxcb(0, &rxCb)   // 注册收帧回调
```

板侧没有任何后续日志——`reg_rxcb` 阻塞在"等任务应答"上，而任务体还没跑（它一旦跑就永不返回）。
**同一根栈上两者无法共存**：先调 API 就没人跑任务，先跑任务就回不到调用点。

于是加了最小上下文切换（`s31-firmware/components/wifi-blobs/src/sched.zig`）：保存/恢复
`(sp, ra, s0..s11)`，主上下文继续调 API、任务体在自己的栈上跑，阻塞时切回主上下文。三个坑都
由失败的上板结果定住：

| 坑                          | 现象                                                                   | 修法                                                                                                             |
| --------------------------- | ---------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| 切换函数是普通函数          | 进了任务、打印一行、再无下文（保存的帧基址与 `ret` 弹出位置差 N 字节） | 改成 `callconv(.naked)`；Zig 不允许直接调 naked 函数，故 `@export` 成 `s31_swap_context` 再经 `@extern` 间接调用 |
| 初始 `sp` 用 `alignForward` | 静默踩坏相邻 arena 块头（越过区间最多 15 字节）                        | 栈向下增长，必须 `alignBackward`                                                                                 |
| arena 只接受自然对齐请求    | 16 字节对齐的 16 KiB 申请直接失败                                      | 申请 8 字节对齐，栈顶在 `initContext` 里自己对齐                                                                 |
| 帧用 `usize` 写             | 64 位主机上 13 个字写成 96 字节、越过 64 字节帧（rv32 上碰巧正确）     | 帧显式用 **32 位字**；`@export` 与 asm 按目标门控，`initContext` 进主机用例                                      |

最后一行是"把 `sched.zig` 拉回覆盖率门禁"的收益：原本想整文件排除（理由是"rv32 汇编主机跑不了"），
但 `initContext` 是纯 Zig——主机用例断言帧在区间内、16 字节对齐、`s0..s11` 为 0、`ra` 非 0，
顺手把上面那个 96 字节越界抓了出来。只有 asm 按目标门控（无条件 `@export` 会强制在主机上
codegen RV32 汇编，主机测试直接 SIGSEGV 且无输出）。

板侧自检（`logs/ch25-wifi-blob-sched.log`）：

```text
sched-test: task iteration 0 (yielding)
sched-test: main resumed after round 0 (main_sp=0x2f07ac50 task_sp=0x2f01ba40)
sched-test: task iteration 0 resumed
...
sched-test: task done, returning to main
sched-test: PASS
```

#### 有了调度器，blob 的 API 就答话了

同一份探针，把 `on_idle` 从"只计数"改成"主上下文与任务上下文互相让出"之后，之前会永久阻塞的
API 立刻返回：

```text
wifi-init-probe: reg_rxcb rc=0
wifi-init-probe: get_config_channel rc=0 primary=0 second=0
wifi-init-probe: internal_tx rc=0x3002 (64 B)
```

`0x3002` = `ESP_ERR_WIFI_NOT_STARTED`（早期实测是 `0x3007`/`ESP_ERR_WIFI_CONN`；把任务 handle 与
"当前任务"统一成同一个对象之后，blob 对 wifi 状态的判断变准了）。两者都是 Wi-Fi 域错误码，
不是协议栈故障——它证明调用**到达了** blob。

顺带修掉一个隐蔽的坑：`_task_get_current_task` 原来返回**一个字节**的假对象，而 blob 会
`lw s0,12(a0)` 再解引用 `s0`，于是读到相邻 `.bss`（值 `0x102`）后 fault（`mtval=0x102`）。
假对象改成 256 字节清零缓冲、handle 改成 64 字节，字段读到 0 就走 blob 自己的"空"分支。

#### 任务体不能在 `esp_wifi_start` 之前手动跑

把任务体提前跑起来会崩在 blob 内部的回调派发处：

```asm
40015b8e: lw a5,4(s0)     # s0+4 是回调函数指针
40015b90: mv a0,s0        # 上下文当参数
40015b92: jalr a5
...
4001783a: lw s0,12(a0)    # 被调方读 ctx+12 = 0x102 → 再解引用 → misaligned fault
```

也就是说任务体期待 **start 状态机**先把它的上下文建好。探针改成只**建立**任务上下文，让第一次
阻塞的 API 调用把控制权交过去。

#### 当前的墙：`esp_wifi_start` 自己忙等

`esp_wifi_start` 是 blob 符号（在 `ieee80211_api.o` 里，不是 IDF 的 C 层）。调它之后板侧**再无任何
日志**，也没有 panic——它在等任务设置某个标志，而且是**忙等**，一次都不经过我们的钩子，所以合作式
让出无从介入。

**证据（2026-11-16）**：在 idle 钩子里每 1000 次让出打一行、并在调用前打一行，板侧结果：

```text
wifi-init-probe: calling esp_wifi_start (idle_calls=320)
（之后没有任何输出，连 idle_calls=1000 都没有）
```

> **【已更正】** 当时据此认为它"一次都没进我们的钩子"，这个推断是错的（预算 1000 未耗尽只证明
> "少于 1000 次"）。逐行追踪给出的真实序列见本节后面"逐行追踪"表格：start 会
> `zalloc(24 B)` → 三次 `mutex_lock` → `event_post(id=43, 16 B)`，之后才不再调用钩子。
> 因此下面"排除把 `on_idle` 接得更好"的结论仍然成立（那四次之后确实没有任何钩子），
> 但理由要按追踪那一节读。

这条结论后来被**逐行追踪**修正过两次，值得完整记下来——两次都说明"没看到日志"不等于"没调用"：

| 判据                                       | 结果                      | 结论                                                |
| ------------------------------------------ | ------------------------- | --------------------------------------------------- |
| 钩子预算设 1000，看是否耗尽                | 未耗尽                    | **不成立**的推断：只证明"少于 1000 次"，不证明 0 次 |
| 预算设 1（第一次调用就触发）               | 触发，事件环显示 `zalloc` | start **确实**调我们的钩子                          |
| `Hooks.on_note` 逐行追踪（调用前清空计数） | 见下                      | 精确序列                                            |

```text
wifi-init-probe: calling esp_wifi_start (idle_calls=129, tracing hooks)
wifi-init-probe: trace zalloc a0=0x00000018
wifi-init-probe: trace mutex_lock a0=0x2f01c90c
wifi-init-probe: trace mutex_lock a0=0x2f01c90c
wifi-init-probe: trace mutex_lock a0=0x2f01c90c
wifi-init-probe: trace event_post a0=0x0000002b a1=0x00000010
（之后没有任何钩子调用，也没有返回）
```

（`event_post` 那一行要先把 `_event_post` 从具名桩换成实现才看得到——桩不走打点。事件 id 43、
载荷 16 字节，是 Wi-Fi 的 start 事件。）

所以准确的说法是：**start 取完 API 互斥锁、发出 start 事件之后就不再调用任何钩子，也从未把
消息投进 wifi 队列**——它在自己的状态机里等一个只有任务能推进的状态，而任务此刻正阻塞在收消息上
（没有消息可收）。这也顺带解释了之前的 0x102 fault：那不是"任务体不能在 start 之前跑"，
而是任务身份分叉的副作用；身份统一后，任务先跑一轮能干净地阻塞并让回主上下文。

反汇编也确认
`wifi_init_completed` 只读一个状态字（不等待），`esp_wifi_start` 先 `_wifi_zalloc`（表 index 93）
再调 `ieee80211_ioctl`，所以卡点在 ioctl/状态机内部的忙等。

两条可选路线：

1. **定时器中断里抢占**：把"切换上下文"放进中断，忙等期间也能把 CPU 交给任务；
2. **找到 post 型入口**：让 start 走"投递消息 + 等待应答"（会经过 `_semphr_take`），
   合作式切换就能介入。

日志：`logs/ch25-wifi-blob-api.log`。

#### 上下文感知的任务身份（一个反直觉的必要条件）

`wifi_api_lock` 用 `current_task_is_wifi_task()` 决定走哪条路：**如果调用方自称 wifi 任务，
ioctl 会"就地处理"而不是投队列**——这正好解释了追踪里为什么没有 `queue_send`。把身份统一成
一个对象之后，主上下文也自称 wifi 任务，于是它走了就地处理分支。

正确做法是**两个对象**：创建任务时写出的 handle 只在调度器说"CPU 属于任务"时返回，主上下文另有
自己的清零对象。板侧效果是任务开始真正处理消息：

```text
trace semphr_give a0=0x00000000
trace queue_recv a0=0x2f01ca80 a1=0xffffffff
trace semphr_give a0=0x2f01d120
trace queue_recv a0=0x2f01ca80 a1=0xffffffff
panic: mepc=0x40017846 mtval=0x102 (a0=0x2f01d0f8)
```

——两轮之后仍撞到同一个"未初始化上下文"故障（`ctx+12` 是 `0x102`，`ESP_ERR_INVALID_ARG`）。
也就是说这个故障来自 blob 自己的消息处理路径，指向缺失的 **PHY/coex bring-up**（start 状态机负责
建那个上下文），不是调度器。

#### PHY bring-up 的第一次尝试：调用不返回

按 IDF 的顺序（PHY 先于 wifi 任务）在任务跑起来之前调用库自己的入口：

```zig
register_chipv7_phy(&phy_init_data.params, &cal_data /*1894 B 清零*/, 0 /*PHY_RF_CAL_PARTIAL*/)
```

`params` 是从 `$IDF/components/esp_phy/esp32s31/phy_init_data.c` 导出的真实 128 字节表
（用 sdkconfig 的 `CONFIG_ESP_PHY_MAX_TX_POWER=20` 展开 `LIMIT(...)` 宏；S31 自己的
`esp32s31/include/phy_init_data.h` 把上界设为 **0x54（84）**，所以 20×4=80 不被裁剪——
52 是通用头里的旧上界，别照抄）。生成脚本：`scripts/gen-phy-init-data.py`。。板侧结果是一个**新的
失败模式**：调用**既不返回也不 fault**，日志停在 `internal_tx` 之后，既没有 `rc=` 行也没有 panic。

#### 定位到单个函数：`phy_rf_init`

继续二分（把主体里的调用逐个单独跑），得到两个硬事实：

| 测量                                         | 结果                                                                      |
| -------------------------------------------- | ------------------------------------------------------------------------- |
| `cal_mode = PHY_RF_CAL_NONE`（跳过 RF 标定） | **仍然挂起** → 不是标定路径                                               |
| 逐个调用主体里的函数                         | `phy_get_xtal_freq` ✓、`phy_get_rf_cal_version` ✓、**`phy_rf_init` 挂起** |

`phy_rf_init`（`phy_init.o`）里有 23 个调用，其中 `phy_rc_cal_init` → `phy_rc_cal` 会驱动 PHY 的
I2C master 去访问 `0x20162824` —— 这是**硬件握手**，需要调制解调器/I2C 时钟在位。所以问题回到
"电源域/时钟"这一侧，但位置已经从"整个 PHY 初始化"缩小到**一个具名函数**。

再往下一层：直接读 `phy_rc_cal_init` 传给 `phy_rc_cal` 的那个地址 `0x20162824`，结果是
**load access fault**（`mtval=0x20162824`）——说明这个窗口**不是 CPU 可访问的内存映射寄存器**，
而是 PHY 自己 I2C master 的数据。两个推论：

1. `phy_rf_init` 里的挂起**不可能**是"卡在读 `0x20162824`"，因为 CPU 根本碰不到它；
2. 更可能是 PHY 寄存器文件里的 I2C 完成标志——只有调制解调器/I2C 时钟打开后才可达。

于是下一步试了电源域/时钟的第一刀：S31 的调制解调器时钟门在
`MODEM_LPCON_TEST_CONF_REG`（`0x2010F000`）bit 0（`MODEM_LPCON_CLK_EN`，默认 0），
正是 IDF 的 `modem_clock_module_enable(PERIPH_PHY_MODULE)` 打开的那一位。写下去生效了：

```text
wifi-init-probe: MODEM_LPCON_CLK_EN 0x0 -> 0x1
wifi-init-probe: phy_get_xtal_freq returned
wifi-init-probe: phy_get_rf_cal_version returned
wifi-init-probe: calling phy_rf_init        ← 仍然挂起
```

再把 `MODEM_LPCON_CLK_CONF_REG`（`0x2010F018`）的 bit0..3（WIFIPWR / COEX / I2C_MST / LP_TIMER）
一起打开，结果更说明问题：

```text
wifi-init-probe: MODEM_LPCON_CLK_CONF 0x4 -> 0xf
wifi-init-probe: phy_get_xtal_freq returned
wifi-init-probe: phy_get_rf_cal_version returned
wifi-init-probe: calling phy_rf_init        ← 仍然挂起
```

写之前读到 **`0x4`** —— I2C 模拟主控的时钟**本来就是开的**。于是继续按 IDF 的
`modem_clock_module_enable(PERIPH_PHY_MODULE)` 把整组依赖打开（S31 分支在
`esp_hw_support/modem/port/esp32s31/modem_clock_impl.c:20`）：

```text
wifi-init-probe: HP_SYS_CLKRST_MODEM_CONF 0x25 -> 0x3d
wifi-init-probe: MODEM_SYSCON_CLK_CONF1 0x0 -> 0x38e000
wifi-init-probe: phy_get_xtal_freq returned
wifi-init-probe: phy_get_rf_cal_version returned
wifi-init-probe: calling phy_rf_init        ← 仍然挂起
```

注意 `HP_SYS_CLKRST_MODEM_CONF` 读到的是 **`0x25`**——那正是 IDF 关闭时写的值
（`modem_clock_hal.c:122`：开=0x3d、关=0x25），说明这一位确实是我们刚打开的；`CLK_CONF1` 也从 0
变成 `0x38e000`（FE_80M/FE_160M/FE_APB/FE_PWDET_ADC/FE_ADC/FE_DAC 六位）。

再把 `PERIPH_PHY_CALIBRATION_MODULE` 的独立组也加进同一处写（WIFI_BB_44M(2)/WIFI_BB(3)/
WIFI_BB_80X1(7)/WIFI_APB(9)），`CLK_CONF1` 读回 **`0x38E28C`**——PHY 与标定的每一个文档化时钟位
都开了，`phy_rf_init` **仍然不返回**。

两条排除让剩下的范围很窄：

| 事实                                                                                                   | 含义                                                                                                  |
| ------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------- |
| 模拟 I2C 主控时钟（`MODEM_LPCON.clk_conf.clk_i2c_mst_en`，0x2010F018 bit2）**本来就是 1**              | IDF 二级 bootloader 就打开了它（`bootloader_esp32s31.c:56-57`），不是候选                             |
| S31 定义了 `SOC_MODEM_CLOCK_IS_INDEPENDENT`，且没有 `SOC_PM_SUPPORT_WIFI_PD` / `SOC_PM_MODEM_PD_BY_SW` | 这颗芯片的 `esp_wifi_power_domain_on` **就是**我们刚移植的时钟序列，没有 RTC_CNTL force-PD 那一步可试 |

所以剩下的解释是 **RF 标定本身的完成握手**：要么是一个 `MIE=0` 下永远收不到的中断，要么是只能从
PHY 自己寄存器窗口读到的状态位。也就是说下一步该做**中断路径**，而不是再找一个时钟位。

再把 `phy_rf_init` 里**不接收参数**的被调函数逐个单独调用（反汇编确认它们无参，可安全单跑），
挂起点又缩小了一级：

```text
phy_get_xtal_freq       returned
phy_get_rf_cal_version  returned
phy_open_fe_bb_clk      ← 挂在这里
```

`phy_open_fe_bb_clk` 不在我们链接的任何归档里，也不是我们的桩——它是 **ROM 函数**：
`rom_syms.ld:115` 写着 `phy_open_fe_bb_clk = 0x2f80131c`。也就是说自旋在 ROM 代码内部，
等的是一个我们还没制造出来的硬件状态位。

下一步因此很具体：把 ROM 里 `0x2f80131c` 那几个字 dump 出来反汇编，它轮询的寄存器与位就是缺失的
条件。dump 结果如下（先核对了地址来源：IDF 自己的 `esp32s31.rom.phy.ld:96` 就是
`phy_open_fe_bb_clk = 0x2f80131c`，与 `rom_syms.ld:115` 一致）：

第一个字 `0x3a52206f` 看着像 ASCII（`"o R:"`），其实是**一段 `j` thunk 表**——每 4 字节一条
`jal x0, <target>`（都以 `0x…206f` 结尾）。解码第一条得 `j 0x2f823ec0`，那里是真代码：

```asm
2f823ec0  lui  a5, 0x20100      # 0x20100000
2f823ec4  addi a4, zero, 0x1e7
2f823ec8  sw   a4, 0x400(a5)    # 0x20100400 = 0x1E7
2f823ecc  lui  a4, 0x20101
2f823ed0  lw   a5, -2048(a4)    # 0x20100800（我们之前读到 0x1）
2f823ed4  lui  a3, 0x20704
2f823ed8  ori  a5, a5, 3
2f823edc  sw   a5, -2048(a4)    # 置 bit0|bit1
2f823ee0  lui  a5, 0x20108
...
2f823ee8  jalr a7, ...          # 间接调用另一个 ROM 例程 —— 自旋在这里
```

**完整反汇编**（把 dump 出来的字按 RV32 解码）显示它是**直筒代码**：没有循环、没有 `jalr`，
就是四次寄存器写然后 `ret`：

```asm
sw   a4, 1024(a5)    # 0x20100400 = 0x1E7
lw   a5, -2048(a4)   # 0x20100800
ori  a5, a5, 3
sw   a5, -2048(a4)   # 0x20100800 |= 3
sw   a4, -896(a5)    # 0x20107C80 = 0xFFFFFFFF
lw   a5, 28(a3)      # 0x2070401C
or   a5, a5, 0x40000F
sw   a5, 28(a3)      # 0x2070401C |= 0x0040000F
ret
```

于是"挂起"只可能是其中某个**写**在总线上 stall。探针逐条复现、每条写之前打一行日志：

```text
wifi-init-probe: write 0x20100400        ✓
wifi-init-probe: rmw 0x20100800          ✓
wifi-init-probe: write 0x20107C80        ← 停在这里（下一行日志再没出现）
```

`0x20107C80` = `MODEM_BASE + 0x7C80`，正是 **WiFi BB** 的寄存器窗口
（`DR_REG_WIFI_BB_BASE = MODEM_BASE + 0x7000`）。写这个窗口会 stall，说明 **BB 块的时钟并没有真正
跑起来**——尽管 `MODEM_SYSCON_CLK_CONF1` 读回里 BB 位是置上的。也就是说"使能位"不等于"时钟在跑"：
还缺 BB 的上电/复位释放，或该时钟的 POWER_ST 状态位。

下一步就是读状态寄存器。`MODEM_SYSCON_CLK_CONF_POWER_ST_REG`（`0x20109C0C`）的字段是
`MODEM_APB[31:28]` / `MODEM_PERI[27:24]` / `WIFI[23:20]`，实测：

```text
wifi-init-probe: CLK_CONF_POWER_ST=0x00000000 apb=0 peri=0 wifi=0
wifi-init-probe: write 0x20100400
wifi-init-probe: rmw 0x20100800
wifi-init-probe: write 0x20107C80        ← 仍然 stall
```

**三个域全部报告 0** —— 也就是说时钟**使能位是置上的**（`CLK_CONF1` 读回 `0x38E28C`），但域**并没有
真的上电**。这正是写 BB 窗口 stall 的原因：窗口背后的寄存器文件没有时钟。

所以缺的是"上电"那一半，而不是又一个使能位。设上 force-on 位之后**写就通了**：

```text
wifi-init-probe: SYSCON_FORCE_ON 0x0 -> 0x1c     # WIFI_APB_FO(2)|FE_FO(3)|FE_APB_FO(4)
wifi-init-probe: LPCON_FORCE_ON 0x4 -> 0x5       # 加 WIFIPWR_FO(0)；I2C_MST_FO(2) 本来就置上
wifi-init-probe: CLK_CONF_POWER_ST=0x00000000 apb=0 peri=0 wifi=0
wifi-init-probe: write 0x20100400
wifi-init-probe: rmw 0x20100800
wifi-init-probe: write 0x20107C80
wifi-init-probe: fe_bb writes done               ← 整段写序列走完
```

两个结论：**force-on 位才是让调制解调器域可用的那一步**；而 `POWER_ST` 即使在这之后仍读 0，
说明它在这颗芯片上不是"域已上电"的判据（不要拿它当轮询条件）。

随后 PHY 初始化继续前进，撞到一个**新的、更晚的**故障：ROM 里 `mepc=0x2f82625a`、`mtval=0xa4`
（通过 null+0xA4 的指针做 load）。

但这个故障其实是**探针自己造成的**：它来自"手工逐个调用 ROM 里的 PHY 函数"这条路径——顺序被打乱，
ROM 本该在前面填好的全局指针（`0x2f07FC40`）还是 0。把手动二分关掉、只跑真实路径
（`register_chipv7_phy`）之后，**PHY 入口返回了**：

```text
wifi-init-probe: fe_bb writes done
wifi-init-probe: register_chipv7_phy(NONE) rc=1 (cal_data 1894 B)
```

于是这条线的结论变成：**force-on 位 + 时钟使能之后，PHY 初始化不再卡死**。

再往后是一个**新的、与 PHY 无关**的故障：`illegal instruction`，`mepc=0x2f01c9d4`（在 SRAM 里！）、
`ra=0x40017876`——执行流跳进了 RAM，说明有一次调用走了坏函数指针。

把这个函数定位到符号的办法很朴素：把 6 字节指令序列按**小端**（`aa84 4840 8297`）在全部 105 个
blob 对象里搜，唯一命中 **`ieee80211_ioctl.o`**，包含它的符号是 **`wifi_ipc_process`**——也就是 blob 的
**IPC 消息派发**：它从消息里取出一个"处理函数指针"再调用。坏指针落在我们的缓冲区范围，说明这条
消息携带的指针来自我们的内存（或消息在入队/出队时被弄坏了）。

两条线索都做了，结论是否定的：

```text
cal_data    = 0x2f011680
wrapper     = 0x2f01df04     # _wifi_create_queue 返回的包装体
inner queue = 0x2f01d8a0
called      = 0x2f01c9e4     ← 三个都不匹配
```

`_queue_send` 的载荷追踪显示消息里带的是**小整数**（`a1=6` 这类），不是指针。所以那个被当成函数
指针的 arena 地址**不是我们任何具名对象**，而是 blob 自己分配的缓冲区里的一个指针——也就是说坏
上下文是 blob 内部那条路径造出来的，不是我们的包装体被误当上下文。

（`cal_data` 填 `0xA5` 后故障地址只移动了 `0x10`，也印证它不是那个缓冲区。）

再补两件：给 `note()` 加了 `alloc`（id 13，`a0`=size、`a1`=返回指针）追踪分配，以及
`arena_state.describe()` 判断地址是否落在 arena 块内。结果是：

```text
0x2f01c9e4 不在 arena 里
panic: illegal instruction mepc=0x2f011674 mtval=0xac50   ← 下一次运行，地址又变了
```

**更正**：把每次运行的地址对齐后，规律是确定的——被调地址**稳定等于 `cal_data - 12`**：

| 运行 | `cal_data`   | 被调地址     | 差值    |
| ---- | ------------ | ------------ | ------- |
| A    | `0x2f011680` | `0x2f011674` | **-12** |
| B    | `0x2f011690` | `0x2f011684` | **-12** |

所以不是"随机未初始化 SRAM"，而是**从我们的标定缓冲区派生出的一个指针被当成了代码地址**。
`arena_state.describe()` 也确认它不在 arena 里——它就是我们的静态区。

真正的结论：**ROM 把 `esp_phy_calibration_data_t` 当作有明确布局的结构来用**，而我们传的是零/`0xA5`
填充的裸缓冲；它据此取到的"函数指针"自然不是代码。下一步是真正做出 IDF 的标定数据
（`ftm_load_calibration.c` 的 eFuse 读取 + 24 张 `est_PHY_*` 表），按 IDF 偏移铺进 `cal_data`。

trap 帧里补了 `s0` 之后，还能直接看到那个"上下文"的四个字：

```text
panic: mepc=0x2f011684 mtval=0xac50
panic: sp=0x2f01c950 s0=0x2f07ac60
panic: ctx[0]=0x2f011684 ctx[1]=0x2f01c9e0 ctx[2]=0x2010a000 ctx[3]=0x20101000
```

三条事实：

1. `ctx[0]`（被当成函数的那一项）**正好是 `cal_data - 12`**——两次构建都是 -12，确定不是随机值；
2. `ctx[2]`/`ctx[3]` 是**调制解调器寄存器地址**（`0x2010a000`、`0x20101000`），说明这个"上下文"
   其实是一张**寄存器访问描述符**，不是回调表；
3. 描述符在**主栈**上（`s0=0x2f07ac60`），而派发发生在**任务栈**上（`sp=0x2f01c950`）。

于是下一步的问题非常具体：谁在主栈上构造了这张四字段描述符，以及它第一项为什么是
`cal_data - 12`（即 blob 从标定缓冲区算出来的那个值）。

一个自然的假设——"主上下文把栈上描述符的**指针**塞进 8 字节队列消息交给任务"——被实测否掉了：
把 trace 同时记录 `queue_send`（`a1` = 载荷首字）后，所有消息载荷都是小整数：

```text
trace queue_send a0=0x2f01d940 a1=0x00000006   ×3
```

没有任何一条携带主栈指针。所以那条传递路径要么是 blob 内部的队列/全局，要么是别的机制；
下一步要反汇编 `wifi_ipc_process` 的**调用者**，看它的 `a0` 来自哪个全局。

顺着这条线读 `ieee80211_api.o`，消息的构造者也读出来了：**`esp_wifi_ipc_internal(a0, a1)`**
在栈上填一条 24 字节消息（`msg[0]=0x31` 命令、`msg[4]=&wifi_ipc_process`、`msg[12]=s1`），
其中 `s1 = a0` 就是**调用者传进来的上下文**；派发端做 `ctx = *(msg+12); fn = *(ctx); fn(*(ctx+4))`。

据此试了一个很自然的修法：把 `TIME_BLOCKING` 的 take/recv 从"有界让出"改成**真的等到被 give**
（API 就不会在描述符还挂着时返回）。板侧结果不是修好，而是**活锁**：

```text
wifi-init-probe: idle_calls=10000 in_task=false hooks=16
wifi-init-probe: idle budget exhausted (20001), halting
```

`hooks` 始终是 16（没有新的钩子调用）→ **任务侧也在等**：主上下文等 ack、任务等消息，两边互相
让出、谁都不前进。所以"真等"不是答案——ack/消息的**生产者**本身缺失。已回退成有界让出，并在代码
里写明这次实测结论，避免下次重复同一条路。

把 trace 扩到 `semphr_take`/`give` 之后，根因链闭合了：

```text
trace semphr_take a0=0x2f01dfe0 a1=0xffffffff   # API 等 ack（BLOCKING）
trace queue_send  a0=0x2f01d940 a1=0x00000006   # 投递消息
（重复三次）
trace semphr_give a0=0x00000000 a1=0x00000000   # ← give 的句柄是 NULL
```

`_semphr_give(NULL)` 在我们的壳里直接 `return 0`（静默丢弃），所以那个 ack **永远不会被 give**：
API 的 take 超时返回 → 栈上的 24 字节描述符被回收 → 任务派发到过期内容 → 非法指令。

所以真正的根因不是"等待策略"，而是 **blob 用一个空句柄去 give ack**。

在 `_semphr_give` 里对 null 句柄记录 `@returnAddress()`，抓到了调用者：

```text
trace semphr_give a0=0x00000000 a1=0x2f00d70c   # a1 = 调用者 ra
```

`0x2f00d70c` 落在 **`.iram_blobs`**（blob 的 IRAM 代码）：

```asm
2f00d70a  jalr a5            # ← 通过表指针调用 _semphr_give
2f00d70c  li   s4, 0         # 返回地址
```

即 **blob 自己的 IRAM 任务代码**在 give 时传了 null。

> **修正**：这个 null 更可能是**症状**而不是根因——take 失败（我们的有界让出返回 0）之后，blob 走
> 取消/错误路径用一个空句柄 give 掉。真正缺的仍是"任务为什么没有 ack"。

把 `queue_recv`(id 4) 也纳入追踪后，同一份日志里的**顺序**给出了答案：

```text
take(dfb8) → send(6)      # API 发第一条
take(dfe0) → send(6)      # 第二条
take(dfe0) → send(6)      # 第三条
take(dfe0) → give(NULL)   # API 放弃（take 超时）
queue_recv(0x2f01d940, BLOCKING)   # ← 任务到这时才第一次进入 recv
```

两个关键事实：**recv 的句柄与 send 的相同**（`0x2f01d940`，通道没错）；**任务直到 API 放弃之后才
进入 recv**——也就是说 API 阻塞等待期间，`on_idle` 的上下文切换并没有把任务推进到"处理消息"那一步。

继续按日志**顺序**看，根因就浮出来了：那些 `take/send` 全发生在 `INIT OK` **之前或紧邻**，
也就是**任务上下文还不存在**的时候——API 在栈上建描述符、排队、等 ack；没有任务，ack 永远不来
（`give(NULL)` 是取消路径），API 返回、栈帧被复用，任务后来消费到过期描述符 → 非法指令。

**修法：先让任务跑起来，再调 blob 的 API。** 板侧结果：

```text
task blocked -> yielded to idle hook
task blocked, main resumed (idle_calls=193)
reg_rxcb rc=0
get_config_channel rc=0 primary=0 second=0
internal_tx rc=0x3002 (64 B)
wifi_init_completed=1
calling esp_wifi_start (idle_calls=197)
alloc(0x18) -> 0x2f01dfb8 ; queue_send(6) ; semphr_take(ack, BLOCKING)
```

**整份日志里 panic 出现 0 次**，`esp_wifi_start` 也带着活着的任务进入了它的 IPC 握手。
抓取窗口停在那次阻塞 take 里——这是下一件要看的事（任务是否应答）。

改序之后，seam 探针那几次调用**完整跑通了**（同一份 45 s 日志）：

```text
trace queue_recv a0=0x2f01d940 a1=0xffffffff   # 任务取消息
trace semphr_take a0=0x2f01dfe0 a1=0xffffffff
trace semphr_give a0=0x2f01dfe0 a1=0x00000000  # ← ack 用**有效句柄** give 了
```

描述符 → 队列 → 任务处理 → ack 这条链**是通的**（句柄 `0x2f01dfe0` 非空，与之前的 `give(NULL)`
形成对照）。

现在停在下一处：`esp_wifi_start` 自己那次 take——

```text
calling esp_wifi_start (idle_calls=197)
trace alloc  a0=0x18 a1=0x2f01dfb8
trace queue_send a0=0x2f01d940 a1=0x00000006
trace semphr_take a0=0x2f01dfe0 a1=0xffffffff
（此后 45 s 无输出；trace 只用了 52/200 行，不是被截断）
```

消息已经入队（`queue_send` 在 take 之前），但任务在 start 的等待期间**没有再 recv**。下一步是把
`idleHook` 在 start 期间的实际调用情况记下来（`in_task`/`task_ctx_ready`/`on_idle` 是否被调用），
这次计数要放在**任务就绪之后**。

两次追加测量把范围又收窄了：

**① 让出确实发生了**（`idleHook` 按"任务就绪后的次数"计数）：

```text
swap#5 in_task=true
calling esp_wifi_start (idle_calls=197)
trace semphr_take a0=0x2f01dfe0 a1=0xffffffff
swap#6 in_task=false          # start 的 take 调了 on_idle 并切到任务
```

**② recv 本身是好的**（入口打印 `count`/`item_size`）：

```text
trace recv_probe a0=0x00000001 a1=0x00000008   # count=1、item_size=8 → 第一次就取到
trace recv_probe a0=0x00000000 a1=0x00000008   # 之后 count=0 → 消息确实被消费
```

所以队列收发与 `item_size` 都没问题，任务也把消息取走了。`calling esp_wifi_start` 之后不再出现
`queue_recv` —— 说明任务此刻阻塞在**别处**（很可能是它自己的某次 `semphr_take`），不是在等消息。

**③ 决定性观测**：把 swap 日志上限提到 24 条并带上钩子计数后——

```text
swap#5 in_task=true  hooks=124
calling esp_wifi_start (idle_calls=197)
swap#6 in_task=false hooks=7      # start 的 take 让出，切到任务
（之后再没有 swap#7，也没有新的钩子调用）
```

也就是说：**任务一旦拿到 CPU 就再也没让回来**，它在 blob 代码里自旋/长循环，且不经过任何 OSI 钩子。
这解释了为什么主上下文的 `take` 永远等不到 ack——不是 ack 没被给，而是任务根本没回到能 give 的位置。

于是"中断路径"从"以后再说"变成**当前必需的下一步**：只有定时器中断能在任务不让出的情况下抢回
CPU，用采样 PC 定位它卡在哪。

中断采样的 trap 侧已经做好：**中断分支只采样 `mepc`（前 8 次直接打印）然后 `mret` 返回**——asm 里
原本就保留了完整的恢复路径，异常仍然停机；另外加了 `hw.enableInterrupts()`（`csrsi mstatus, 8`），
探针在切到任务前打开全局中断。

板侧结果：**没有任何 `irq-sample` 行**。也就是说 `mstatus.MIE=1` 还不够——**没有任何中断源被武装**
（定时器没启动、CLIC 输入没使能）。

顺着这条线又发现一个更基础的问题：探针**从未初始化 TIMG0 T0**，`nowUs()` 全程返回 **0**
（`timer 0 -> 0`）——也就是说探针里所有基于时间的判断都失效了。补上 `hw.initTimer()` 之后：

```text
timer 278417 -> 278419 (delta=2)          # 时间基正常了
irq ena=0x1 alarm=0x0:0x44ec5 clic=0x1fc00100 mie=0x0 mstatus=0x2009 int_st=0x0
```

即 T0 中断已使能、alarm 已设、CLIC 的 IE 位已置、`mstatus.MIE=1`（`0x2009`）——但**仍然没有
`irq-sample`**。

再补一处：T0 的 **alarm 必须显式使能**（config 的 bit10），否则计数到点也不触发。加上之后：

```text
irq ena=0x1 alarm=0x0:0x446cc clic=0x1fc00100 mie=0x0 mstatus=0x2009 int_st=0x1
```

`int_st=0x1` —— **外设已经把中断拉起来了** ✓，但 CPU 仍不取。`mtvec` 是直接模式（低 2 位=0，
见 `firmware/src/start.zig:170`），所以不是向量模式的问题。

**根因是缺中断矩阵路由**：`ETS_*_INTR_SOURCE` 是**源号**，不是 CPU 输入号；源必须先映射到某个
CPU 输入。S31 上是 `INTERRUPT_CORE0_TIMERGRP0_T0_INTR_MAP_REG = 0x2058_5000 + 0x64`
（低 6 位 = 输入号）。补上之后采样立刻工作：

```text
irq-sample #0 input=25 mepc=0x400490ca
...（8 次，PC 完全一致）
```

反汇编 `0x400490ca` 附近很说明问题：

```asm
400490be  sw   a1, 100(s7)     # 0x10801064 = CLIC ctrl word for input 25
400490c2  lui  a0, 0x2000
400490c6  csrs mie, a0         # mie bit 25
400490ca  auipc ra, 0x1 ; jalr → 0x40049fb2
```

也就是说 **blob 自己就在配置 TIMG0_T0**（CLIC 输入 25 + `mie` bit25）——它把这颗定时器当自己的 tick
中断用。

另外踩到一个**偏移坑**：S31 的 TIMG 是 `int_ena=+0x70`、`int_st=+0x78`、**`int_clr=+0x7C`**
（`timer_group_reg.h:649/701/727`）。第一版把"清中断"写到了 `+0x78`（状态寄存器），于是电平中断
永远不清 → 中断风暴 → 8 次采样全部同一 PC。改成 `+0x7C` 后采样立刻有意义：

```text
irq-sample #0 mepc=0x400490ca
irq-sample #1..#7 mepc=0x2f83efd2..0x2f83efde     ← ROM
```

dump 该 ROM 段并反汇编，是一个"读某外设寄存器 +28 的 [23:16] 字节"的辅助函数：

```asm
2f83efd2  add  a0, a0, 0x2038A
2f83efd4  slli a0, a0, 0xc
2f83efd6  lw   a0, 28(a0)
2f83efd8  srli a0, a0, 0x10
2f83efda  zext.b a0, a0
2f83efde  ret
```

即 `(*(u32*)(((idx + 0x2038A) << 12) + 28) >> 16) & 0xFF`。任务在反复调用它——**在轮询某个外设的
状态字段**。下一步就是找它的调用者（谁在循环里调它）。

顺着"谁在等 tick"这条线又做了一个实验：**把 `mtvec` 还给 ROM**。理由是我们覆盖了 ROM/bootloader
装的中断向量，而 blob 自己在 init 里就把 TIMG0_T0 配成 tick——我们的 handler 只采样不处理，
ROM 的 tick ISR 就永远不跑。

实现：`start.zig` 在覆盖前保存旧 `mtvec`（实测 **`0x2f801703`**，ROM 地址），探针在切到任务前
写回它并打开中断。板侧结果：

```text
wifi-init-probe: restore ROM mtvec=0x2f801703
...
swap#6 in_task=false hooks=7      ← 任务拿到 CPU 后仍然没有下文
```

也就是说"tick 被我们截获"这条假设**单独不足以解释**：把向量还回去之后任务仍然不让出。

### 一次被打印上限骗过的排查，和它换来的干净证据

自然的下一步是把两者**合起来**——保留自己的 `mtvec` 采样，把**别人的中断链式转发**给 ROM 的入口。
`trapDispatch` 改成返回"是否转发"，入口加一条链式路径：恢复寄存器与被中断的 `sp`，再 `jr rom_mtvec`。

**第一次跑出的"进展"是假象。** 板侧确实多出了 `semphr_give`/`queue_recv`/`recv_probe` 三行，
于是当时把它归因给"链式转发让 tick 跑起来了"。但代码里 `input == 25` 的分支是**先自己 ack 再
`return false`**——而 blob 的 tick **正是输入 25**（同一个定时器源），所以链式分支**一次都没执行**。
换成不带链式的构建重跑，同样三行照样出现：那是构建间差异，不是机制效果。

**接着又踩了一个更隐蔽的坑：打印上限。** `irq_samples` 是 `[16]usize`，而打印语句嵌在
`if (irq_count < irq_samples.len)` 里面——所以"有效打印上限"一直是 **16**，里面写 `< 32` 还是
`< 64` 都到不了。于是"16 条之后静默"被读成"中断停了"，甚至据此推断"采样在 `swap#6` 之后消失、
一定是 blob 改了 `mtvec`"。这些判读全部作废：

| 曾经的写法                    | 真相                      |
| ----------------------------- | ------------------------- |
| "16 次同 PC 之后中断停了"     | 只是打印预算耗尽          |
| "16 < 32 所以不是风暴"        | 算术无效，上限本来就是 16 |
| "`swap#6` 之后采样器没触发过" | 同上，伪影                |

修法是一行结构性调整：**数组只存前 16 个，打印独立限长**（前 64 条全打，之后每 256 条一条心跳）。
重跑（30 s）拿到的才是干净证据：

```text
calling esp_wifi_start (idle_calls=197, tracing hooks)
trace alloc -> queue_send -> semphr_take
swap#6 in_task=false hooks=7
irq-sample #256  input=25 mepc=0x2f009206
irq-sample #512  input=25 mepc=0x2f009206
...
irq-sample #2304 input=25 mepc=0x2f009206
```

两点都是新的：**中断在 `swap#6` 之后仍然活着**（"观测手段失效"的假设也作废）；任务拿到 CPU 后
**恒定自旋在 `0x2f009206`**。

**这个地址是 blob 自己的代码**——这里先纠正一版错误判读：当时用 `esptool read-mem` dump 出"数据
样式的字"就断言它"不是代码"，但 `read-mem` 会**先复位芯片**，读到的是复位后残留，没有判据价值。
正确来源是 ELF：`0x2f009206` 落在 `.iram_blobs`（`0x2f0000b0 + 0xf5b0`，flags=EXEC），
反汇编出来是**干净的自旋循环**：

```asm
2f0091fe  lui   a5, 0x20105
2f0091fe  addi  a5, a5, -852     # a5 = 0x20104CAC
2f009202  lw    a5, 0(a5)        # a5 = REG[0x20104CAC]
2f009204  and   a5, a5, a4       # a4 = 0xE000（lui 0xe）
2f009206  bnez  a5, 0x2f0091fe   # while ((REG & 0xE000) != 0) 空转
```

所以任务既不是"等不到 tick"，也不是"跳进数据区打转"，而是在**轮询硬件寄存器 `0x20104CAC` 的
[15:13] 位，等它们清零**。同一个函数在上面刚写过这个寄存器（`or` 上 `0x00FF1000` 再 `sw`），
所以这是"写下去 → 等硬件把状态位清掉"的握手。

**结论**：真正的阻塞点是**硬件/PHY 状态没有按 blob 预期变化**，与调度器、tick、中断向量都无关。
`0x20104CAC` 的归属也确认了：IDF 的 `soc/esp32s31/include/modem/reg_base.h` 里
**`MODEM_BASE = 0x20100000`**，所以它是 **modem/PHY 窗口的 `+0x4CAC`**——不在公开寄存器头文件里，
属于闭源 PHY 的内部寄存器。

把自旋点上下十几条指令连起来，语义就很清楚了：

```asm
2f0091ee  sw   a4, 0(a5)         # REG[0x20104CAC] |= 0x00FF1000
2f0091f0  auipc ra, 0x7f7
2f0091f4  jalr -436(ra)          # -> 0x2f80003c，且 a0 已置 20 = ets_delay_us(20)
2f009202  lw   a5, 0(a5)
2f009204  and  a5, a5, a4        # a4 = 0xE000
2f009206  bnez a5, 0x2f0091fe    # 等 [15:13] 清零
```

即：**置 `0x00FF1000` → 等 20 µs → 轮询 [15:13] 是否自清**。注意 `lui a3, 0xff1` 的立即数是
`0x00FF1 << 12 = 0x00FF1000`（bit12 + bits16..23），**不含** [15:13]——写入触发动作、
硬件完成后自动清零，是典型的**硬件握手位**。

当时的第一猜测是"modem/PHY 那块硬件没有在跑（时钟没开或电源域没上），所以写入不生效"。**这个猜测后来
被上板读数否证了**：寄存器写入是生效的（见本节末尾的心跳读数），MAC 块的时钟是通的。

顺着"PHY 没被打开"这条线，我们查到一个确实存在的空桩：`components/wifi-blobs/src/osi_stubs.zig` 把
osi 表的 **`_phy_enable` 指向 `stub8`（空函数）**。但要注意——把它实现之后实测**它根本不在自旋之前被
调用**（见下），所以"空桩导致 PHY 没上电"这个因果**已被否证**，桩本身仍然要补，但不是当前卡点的原因。

**静态证据（不需要上板）**：blob 通过 ROM RAM 的 `g_osi_funcs_p`（`0x2F07FF44`）取 osi 表，再按
固定偏移取函数指针。在 blob 的 `.o` 上用 `objdump -dr` 找出所有"先 `lw reg, %lo(g_osi_funcs_p)`
再 `lw fn, OFF(reg)`"的模式，把 `OFF` 映射回 `osi.zig` 的字段名：

| idx                    | 钩子                                                                                  | 被引用次数                 |
| ---------------------- | ------------------------------------------------------------------------------------- | -------------------------- |
| 2 / 3 / 4              | `_set_intr` / `_clear_intr` / `_set_isr`                                              | 28 / 17 / 29               |
| 53                     | **`_phy_enable`**                                                                     | 4                          |
| 56 / 57 / 58 / 59 / 60 | **`_timer_arm` / `_timer_disarm` / `_timer_done` / `_timer_setfn` / `_timer_arm_us`** | 164 / 336 / 537 / 289 / 88 |
| 62                     | **`_wifi_clock_enable`**                                                              | 19                         |

（映射自检：idx 44 = `_free` 264 次、idx 93 = `_wifi_zalloc` 231 次，与直觉一致。）

也就是说这些空桩不是边缘 API，而是 blob 的**主路径**——`_timer_*` 那一族被引用上千次（ESP 的
ets*timer 语义），`_phy_enable` 也在其中。但**静态引用只证明"它们会被调用"，不证明因果**：
其中 `_phy_enable` 一项已被上板否证（自旋前根本没被调用），`\_timer*\*` 也在实现后排除。

修复路径两条，从便宜的试起：

1. **去掉 `PHY_RF_CAL_NONE`**（改走 `PHY_RF_CAL_FULL`）——当初跳过标定是因为中断关着、怕标定等待；
   现在中断已经开着，理由不成立，而 blob 很可能正是**靠标定完成**才清那三位；
2. **把 `_phy_enable` 真实化**：PHY 时钟位在 `MODEM_SYSCON`（`0x20109C00`）的 `clk_conf1`，
   ROM 侧的等价物是 `phy_open_fe_bb_clk`（`0x2f80131c`）；`_timer_*` 五件套则必须应用侧自己实现
   （S31 的 ROM 没有 `ets_timer_*`），挑一条空闲定时器（T0 已被 blob 的 tick 和采样器占用）。

**第一条已经试过了：不成立。** 把标定模式从 `PHY_RF_CAL_NONE(1)` 改成 `PHY_RF_CAL_FULL(2)` 上板
（40 s 采集），`register_chipv7_phy` 返回 rc=0，但自旋点**一字不变**：

```text
swap#6 in_task=false hooks=7
irq-sample #256 .. #1792 input=25 mepc=0x2f009206
```

所以"跳过标定导致握手位不清"被排除。剩下的主候选就是**空桩本身**：`_phy_enable`（静态 4 处引用）
与 `_timer_*` 全族（上千处）都还是 no-op——blob 的 PHY 上电与定时器驱动因此都不存在。

**第二条也试了一半：`_phy_enable` 实现了，但它不在自旋之前被调用。** 把 `_phy_enable` 从空桩改成
真实实现（幂等重申 `MODEM_SYSCON.CLK_CONF1` 的 PHY 时钟位与两个 `FORCE_ON` 寄存器，并记一条追踪），
上板 40 s 后日志里**一条 `trace phy_enable` 都没有**：

```text
swap#6 in_task=false hooks=7
irq-sample #256 .. #1792 mepc=0x2f009206
```

也就是说任务在调用 `_phy_enable` **之前**就已经进自旋了——这个钩子仍然必须补，但不是当前卡点的解药。

### 自旋函数正名：这是 **MAC deinit**，不是"等 PHY 上电"

ROM 符号表（`esp32s31.rom.pp.ld:417-419` / 我们自己的 `rom_syms.ld:216-218`）给出了这三个全局的名字：

| 地址         | 符号                 |
| ------------ | -------------------- |
| `0x2f07fd30` | `g_mac_deinit_count` |
| `0x2f07fd2d` | `g_mac_deinit_rxing` |
| `0x2f07fd2c` | `g_mac_deinit_txing` |

对上前面的反汇编就一目了然了：`0x2f009190` 先把 `g_mac_deinit_count++`，再把 `0x20104CAC` 的
**bit14 写进 `g_mac_deinit_rxing`、bit13 写进 `g_mac_deinit_txing`**，然后调用 `0x2f00254e` 发起
停止，最后**等 `0x20104CAC` 的 [15:13] 变成 0**。

注意这里的**极性尚未定**（见本节末的复位基线）：blob 自己的变量名 `g_mac_deinit_txing/rxing`
暗示"1 = TX/RX 在活动 ⇒ 等它停下"，但**复位值就是 1**——MAC 复位时理应空闲，若 1 = 空闲，那它等的
恰恰是"引擎启动"。两种读法指向同一结论（MAC/PHY 没真正初始化），但会改变下一轮的排查方向，
所以这里只陈述"等 [15:13] 变 0"，不预设是等停还是等起。

所以这段不是"等 PHY 上电"，而是 blob 在 `esp_wifi_start` 期间**走了一次 MAC 的 deinit/复位流程**，
在等 TX/RX 真正静止。剩下的问题是：为什么 TX/RX 停不下来（谁还在活动），以及 `0x2f00254e` 具体写了
什么。

### 自旋函数的完整结构

反汇编 `0x2f009190` 起（`ret` 在 `0x2f009220`）：

```asm
2f0091ac  lw   a5, 0(a4)           # a4 = 0x20104CAC
2f0091b0  srli/andi -> 0x2f07fd2d  # 缓存 bit14
2f0091be  srli/andi -> 0x2f07fd2c  # 缓存 bit13
2f0091c6  jal  0x2f00254e          # "是否需要等"的判定
2f0091ca  beqz a0, 0x2f0091dc      # 返回 0 就跳过前置等待
2f0091d2  ...                      # 前置自旋：等 [15:13] 清零
2f0091dc  ... sw 0x00FF1000 ...    # 写请求位
2f0091f4  jalr -> 0x2f80003c       # ets_delay_us(20)（a0=20）
2f009202  lw/and 0xe000 ; bnez 0x2f0091fe   # 后置自旋（采样落点）
2f009220  ret
```

调用链（静态）：`0x4003eb6e`（`.flash.text`）→ `0x2f005cc4` → `0x2f009190`。
两个全局 `0x2f07fd2c`/`0x2f07fd2d` 缓存了 bit13/bit14 的最近值——**下次采样顺带读这两个字节**，
就能直接看到硬件那两位在写前/写后的真实值，比再猜一轮便宜。

### 硬件读数：写入生效，硬件置上 busy{13..15} 后一直不清

把心跳行接上硬件现场（读 `0x20104CAC` 整字与自旋函数缓存的两个字节），板侧 25 s：

```text
irq-sample #256  mepc=0x2f009202 mac=0x00fff000 b13=1 b14=1
irq-sample #512  mepc=0x2f009206 mac=0x00fff000 b13=1 b14=1
irq-sample #1024 mepc=0x2f009206 mac=0x00fff000 b13=1 b14=1
irq-sample #5120 mepc=0x2f009204 mac=0x00fff000 b13=1 b14=1
```

先精确算一遍位（这是理解整段的关键）：

- 写：`lui a3, 0xff1` → `0x000ff1 << 12` = **`0x00FF1000`** = bit 12 + **bits 16..23**；
- 等：`lui a4, 0xe` → `0xE000` = **bits 13..15**；
- 读回：`0x00FFF000` = **bits 12..23** = 写位 ∪ `{13,14,15}`。

也就是说：硬件自己置上的恰好就是**被轮询的那三位 busy 位**。叙事因此很干净——**写触发动作 →
硬件置 busy{13:15} → 完成后自清**，与"写下去等自清"的原始语义一致。它既不偏向"tick 饥饿"，
也不偏向"模拟域没起来"，两个候选照旧并列，等转发实验判别。

由此得到**两个并列的主候选**（谁都没被证实，别再叫"定案"）：

| 候选                                               | 判据                                                                                                                       |
| -------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| A. blob 的 T0 tick ISR 从未运行 → 时序步进不被推进 | 我们所有带采样的运行里，input 25 都被自己的 handler 吃掉并自 ack 自重装；转发给 ROM 的 handler 表后 [15:13] 若自清，即成立 |
| B. 下游/模拟侧没完成初始化                         | 转发实验后 [15:13] 仍不清，才轮到这条（`I2C_ANA_MST` / `MODEM_PWR`）                                                       |

候选 A 原本想走"把 input 25 转发给 ROM 的 handler 表"，查过之后**这条路不通**：ROM 的
`intr_handler_set`（`0x2f800764`）写的是 **ROM 内部的静态数组** `s_intr_handlers[core][int_no]`
（`components/riscv/interrupt.c:36`），而分发器 `_global_interrupt_handler` **没有导出符号**
（`esp32s31.rom.ld` 里只有 `intr_handler_set` / `intr_matrix_set`）——表地址拿不到，分发器也调不到。

但沿着这条线找到了更可信的候选 A 形态：blob 的软件定时器（coex/协议栈调度）走的是 **osi 表的
`_timer_setfn` / `_timer_arm` / `_timer_arm_us` / `_timer_disarm` / `_timer_done`**，而这五个在
`osi_stubs.zig` 里全是**空桩**（`stub10..14`）。静态扫描的引用次数：`_timer_done` 537、
`_timer_disarm` 336、`_timer_setfn` 289、`_timer_arm` 164、`_timer_arm_us` 88。

也就是说"时序步进不被推进"的机制很可能是：**blob 注册的软件定时器永远不会到期**，它等的状态机
步骤自然永远不前进。下一步就是把这五个钩子实现出来（挑一条空闲硬件定时器 + 一个 CLIC 输入，
到期回调 `setfn` 存的 `fn(arg)`；`_timer_arm` 单位 ms、`_timer_arm_us` 单位 µs）。

**实现之后上板，这条候选也被排除了。** 五个钩子实现成协作式软件定时器（16 槽，`serviceTimers()`
在每个让出点推进）。但第一次跑出的"fires=0"**不可判读**——那时对定时器没有任何观测：`hook_ids`
只有 16 项、`note_id_max` 还是 14、探针的 `traceNote` 只放行 id 0/1/4/5/13/14，新加的 id 根本打不出来。
补齐观测（`hook_ids` 20 项、`note_id_max=19`、放行 16..19、`host_tests` 的 `implemented.len` 71→77）
后重跑才拿到数据：

```text
trace timer_setfn a0=0x2f01452c a1=0x400334ee     # blob 确实注册了回调，共 14 次
trace timer_arm   : 0 次
trace timer_fire  : 0 次
```

结论：**blob 在自旋前注册了 14 个回调，但一次都没 arm**——"定时器被桩 → 调度不推进"不是这个自旋的
原因（我们的实现本身是被调用的，`setfn` 14 次）。

下一步的判别器就是这一行心跳：在 `esp_wifi_start` 之前把模拟域拉起来后，`mac` 的 bits 12..19
变成 0 → 自旋会消失；仍为 `0x00fff000` → 换下一组位再试。

### 下一步的两条具体线索（都有符号支撑）

1. ~~**`wifi_rf_phy_enable`（`0x2f800cf4`）**：在 start 之前主动调一次~~ —— **已试，不成立**。
   调用与返回都有日志，但自旋点与 `mac=0x00fff000` 一字不变：

   ```text
   calling wifi_rf_phy_enable()
   wifi_rf_phy_enable returned
   calling esp_wifi_start (idle_calls=197, tracing hooks)
   irq-sample #256 .. mepc=0x2f00920x mac=0x00fff000 b13=1 b14=1
   ```

   至此**四个候选全部被实验排除**：标定模式、`_phy_enable` 空桩、`_timer_*` 空桩、
   `wifi_rf_phy_enable` 未调用。

2. **`0x2f00254e` 已反汇编清楚**：它只有 6 条指令，是个**取字节的判定函数**（`lbu` 读
   `0x2f01463e`，为 0 再读 `0x2f01475c`，返回其一），**不是"发起停止"**。所以自旋函数的控制流是：

   ```text
   if (wait_needed() != 0) { 等 [15:13] 清零 }        # 前置轮询
   写 0x00FF1000 → ets_delay_us(20) → 等 [15:13] 清零   # 后置轮询（采样落点）
   ```

   我们采到的全是**后置**轮询，即写入已发生、busy 位就是不清。

   顺带记一条方法学：想用字节匹配在 `.o` 里反查这些函数是**不可行**的——链接后的
   `lui a5,0x2f001` 是重定位结果，`.o` 里立即数是 0（`libphy` 等 4 个 archive 的 49 个成员全试过）。

### 找到真正的缺失钩子：`_wifi_reset_mac` 就在自旋之前被调用

给 `_wifi_clock_enable/_disable` 与 `_wifi_reset_mac` 三个空桩加上追踪后上板，任务在自旋前的路径
第一次完整可见：

```text
swap#6 in_task=false hooks=9
trace timer_disarm
trace wifi_clk_en
trace wifi_reset_mac        ← ★ 紧接着就进自旋
trace timer_disarm
irq-sample #256 .. mepc=0x2f00920x mac=0x00fff000 b13=1 b14=1
```

blob 在等 MAC 的 TX/RX 静止之前，**先请求了一次 MAC 复位**——而这个钩子一直是空桩，等于 MAC 从来没被
复位过。

实现照 IDF 的真实路径：S31 的 `_wifi_reset_mac` = `modem_clock_module_mac_reset(PERIPH_WIFI_MODULE)`
（`esp_wifi/esp32s31/esp_adapter.c:376`），内核是 `modem_syscon_ll_reset_wifimac()`：

- `MODEM_SYSCON.modem_rst_conf` = **`0x20109C10`**（字段序 `test_conf` 0x00 / `clk_conf` 0x04 /
  `clk_conf_force_on` 0x08 / `clk_conf_power_st` 0x0C / **`modem_rst_conf` 0x10** / `clk_conf1` 0x14，
  与探针里 FORCE_ON=0x08、POWER_ST=0x0C、CLK_CONF1=0x14 三个锚点吻合）；
- `rst_wifimac` = **bit 9**，动作是 **1 → 0 脉冲**。

**上板结果：自旋仍然不变**（`mac=0x00fff000`）。所以"复位脉冲缺失"是必要条件但不充分——复位之后
MAC 的初始化（时钟/配置）也得走完，busy 位才会在硬件侧清掉。

### 候选清单（截至目前的完整账）

| #   | 候选                               | 实验                                                  | 结果                           |
| --- | ---------------------------------- | ----------------------------------------------------- | ------------------------------ |
| 1   | 跳过 RF 标定                       | `PHY_RF_CAL_FULL(2)`                                  | 自旋不变                       |
| 2   | `_phy_enable` 空桩                 | 实现真实上电                                          | 自旋前**未调用**               |
| 3   | `_timer_*` 空桩                    | 实现协作式软件定时器                                  | 自旋前注册 14 次、**arm 0 次** |
| 4   | `wifi_rf_phy_enable` 未调用        | start 前显式调用                                      | 自旋不变                       |
| 5   | `_wifi_reset_mac` 空桩             | 实现 `rst_wifimac`(`0x20109C10` bit9) 1→0 脉冲        | **被调用**，自旋不变           |
| 6   | `_wifi_clock_enable` 位不全        | 补齐 `WIFI_CLOCK_DEPS` 全部位（`CLK_CONF1=0x38E7FF`） | 自旋不变                       |
| 7   | init 的 `internal_tx` 弄脏 TX 引擎 | 跳过该帧                                              | 自旋不变                       |
| 8   | FE 的 TX/RX 状态机未复位           | start 前调 ROM `phy_fe_txrx_reset`(`0x2f8013d8`)      | 自旋不变                       |

**诚实结论**：`esp_wifi_start` 期间 blob 走 MAC deinit 路径（`g_mac_deinit_count++`、
`g_mac_deinit_txing/rxing` ← `0x20104CAC` 的 bit13/bit14），随后**等 busy{13..15} 自清**；这三位在镜像里
**没有任何一处软件写清**（9 处访问里唯一的 AND 清的是 bits 17..19），只能由硬件在 TX/RX 真正静止时清。

八条宿主侧解释全部被实验排除，剩下的是**闭源寄存器语义**。继续推进需要的不是更多猜测，而是硬件手册，
或在另一台已知正常的 S31 上做同址对比（例如 IDF 官方 `esp_wifi_start` 成功后 `0x20104CAC` 的读回值）。

### 决定性读数：busy{13..15} 从第一条样本起就是 1，而且写不掉

两条证据把这条线闭合了：

1. **最早期的样本就是 `mac=0x0000e000`**（#0/#1/#2/#3/#10/#50）——那时 start 代码一条都没跑。所以
   bits 13..15 不是"init 弄脏的"，而是**复位默认态**（引擎在 MAC/PHY 上电初始化前就报 busy）。
2. **blob 自己的清状态函数也清不掉**。`0x2f005b0c` 是按掩码清状态的小函数：

   ```asm
   2f005b20  lui a5, 0xff0        # bits 12..23
   2f005b26  and a5, a5, a0       # a5 = a0 & 0xFF000
   2f005b28  lui a2, 0x1 ; or     # a5 |= bit12
   2f005b2e  not a5, a5 ; and a5, a5, a3 ; sw a5, 0(a4)
   ```

   在 start 前用 `a0 = 0xE000` 调它：`pre-start mac=0x0000e000` → `post-clear mac=0x0000e000`，一位都没变
   → bits 13..15 是**硬件只读状态位**。

**最终结论**：`esp_wifi_start` 的 MAC deinit 在等 TX/RX 引擎的硬件忙位清零；这些位复位即为 1、软件不可写，
只有**真正完成 MAC/PHY 上电与初始化**（DMA 环 + RF 前端）才会清。裸机探针没有真实 PHY 收发链路，所以它们
永远不清——这已不是宿主钩子能修的问题。

要让 `esp_wifi_start` 返回，只剩两条路：① 提供真实的 MAC/PHY 初始化（IDF `esp_phy_enable` 的完整等价物

- MAC DMA 环建立），或 ② 在另一台**已知正常**的 S31 上读同址做对比，确认那三位的清零条件。

### 最后两个复位变体也无效

按 IDF 开 BB 时钟的序列（`modem_clock_wifi_bb_configure` 是**先脉冲 `rst_wifibb` 再开时钟**）与
"clock-gated reset"惯例各试一次，都在 start 之前：

| #   | 实验                                                              | 结果                                |
| --- | ----------------------------------------------------------------- | ----------------------------------- |
| 9   | 脉冲 `rst_wifibb`（`0x20109C10` bit8）                            | `0x0 -> 0x0`，`mac` 仍 `0x0000e000` |
| 10  | 时钟门控复位：清 `clk_wifimac_en` → 脉冲 `rst_wifimac` → 重新使能 | `mac=0x0000e000` 不变               |

**十条宿主侧路径全部无效**，加上"blob 自己的清状态函数也写不掉"，可以确定：`0x20104CAC` 的
bits 13..15 由硬件独占，软件（含复位与时钟门控）都无法改变。

这条线到此为止。再推进只剩：① 忠实实现 IDF 的 `esp_phy_enable` + MAC DMA 环建立；② 在一台已知正常的
S31 上读同址做对照，确定这三位的清零条件。

### `WIFI_CLOCK_DEPS` 七项逐条核对：全部已开

之前只核了 `CLK_CONF1`，没把七项与寄存器一一对上。现在逐条落实：

| dep                     | 寄存器 / 位                                        | 状态                      |
| ----------------------- | -------------------------------------------------- | ------------------------- |
| `WIFI_MAC`              | `CLK_CONF1(0x20109C14)` bit9                       | ✅                        |
| `WIFI_APB`              | 同上 bit10                                         | ✅                        |
| `WIFI_BB`               | 同上 `0x17b`（bit0,1,3,4,5,6,8）                   | ✅                        |
| `WIFI_BB_44M`           | 同上 bit2                                          | ✅                        |
| `WIFI_BB_80X1`          | 同上 bit7                                          | ✅                        |
| **`COEXIST`**           | **`MODEM_LPCON(0x2010F000).clk_conf(+0x18)` bit1** | ✅（板侧 `0x4 -> 0xf`）   |
| **`SOC_PLL_SOURCE_CG`** | **`HP_SYS_CLKRST.modem_conf(0x205871E0) = 0x3d`**  | ✅（板侧 `0x25 -> 0x3d`） |

所以"时钟依赖没开全"这条**有据可查地**被排除：七项全开、复位脉冲全试过，`0x20104CAC` 的 bits 13..15 仍不清。

### coex 家族：只被调用 `_coex_enable` 一次

`_coex_*` 一直是全空桩。先给八个最可能的钩子（`init/enable/status_get/pti_get/wifi_request/
wifi_release/schm_interval_set/register_start_cb`）装上追踪，上板结果：

| 钩子           | 调用次数                            |
| -------------- | ----------------------------------- |
| `_coex_enable` | **1**（在 `swap#6` 之后、自旋之前） |
| 其余七个       | 0                                   |

所以 start 路径上 coex 只走到 `enable` 就停了——"coex 调度器拿不到 interval/status 导致 TX/RX 一直忙"
这条在**本轮观测下不成立**（没有调用，也就谈不上缺实现），自旋照旧。

### `_coex_enable` 改成真实调用：也不解开

观测到 `_coex_enable` 确实被调用后，把它从空桩改成调用 `libcoexist.a` 里的真函数：

```zig
fn shellCoexEnable() callconv(.c) usize {
    note(24, 0, 0);
    const f = @extern(*const fn () callconv(.c) void, .{ .name = "coex_enable" });
    f();
    return 0;
}
```

链接 `coex_enable` 会拉进 `coex_core.o`，它要 ROM RAM 里的表指针——已在 `rom_syms.ld` 补上
`g_coex_param_ptr`(0x2f07ff94)、`g_coa_funcs_p`(0x2f07ff98)、`coexist_funcs`(0x2f07ff9c)、
`coex_schm_env_ptr`(0x2f07ffa0)、`coex_pti_tab_ptr`(0x2f07ffa4)、`coex_env_ptr`(0x2f07ffa8)。

上板：`coex_enable` 真跑了（无 panic），**自旋照旧**。

### 最后一个变体：不注册 RX 回调（候选 13）

`reg_rxcb` 会把我们的 RX 回调挂进 blob，RX 引擎可能因此认为"有人持有缓冲"而永远不静止。把它也做成
开关（`probe_register_rxcb = false`）后上板：`reg_rxcb SKIPPED`，自旋照旧 `mac=0x00fff000`。

**十三候选全表**（每项都有板侧证据）：

| #   | 候选                        | 结果                       |
| --- | --------------------------- | -------------------------- |
| 1   | 跳过 RF 标定                | ✗                          |
| 2   | `_phy_enable` 空桩          | 自旋前未调用               |
| 3   | `_timer_*` 空桩             | 注册 14 次、arm 0 次       |
| 4   | `wifi_rf_phy_enable` 未调用 | ✗                          |
| 5   | `_wifi_reset_mac` 空桩      | 被调用，✗                  |
| 6   | 时钟位不全                  | 七项 dep 全开，✗           |
| 7   | init `internal_tx` 弄脏 TX  | ✗                          |
| 8   | FE TX/RX 未复位             | ✗                          |
| 9   | `rst_wifibb` 未脉冲         | ✗                          |
| 10  | clock-gated 复位            | ✗                          |
| 11  | coex 调度器缺实现           | 只有 `_coex_enable` 被调用 |
| 12  | `coex_enable` 空桩          | 真实调用后 ✗               |
| 13  | RX 回调持有缓冲             | 不注册，✗                  |

### 候选 14：补齐 IDF 标准配置序列

触发 MAC deinit 的函数读 `g_chm`（`0x2f07ff88`，channel manager），于是怀疑"CHM/信道未配置"。探针此前
从 init **直接跳到** start，中间三步一步都没做。补齐后：

```text
set_mode(STA) rc=0
set_country(01,1..11) rc=258      # 258 = 0x102 = ESP_ERR_INVALID_ARG
set_country(CN,1..13) rc=258      # 换真实国家码也一样
set_storage(RAM) rc=0
calling esp_wifi_start ...
irq-sample #16640 .. mepc=0x2f009206 mac=0x00fff000 b13=1 b14=1
```

`set_mode`/`set_storage` 成功，`set_country` 一律 258（结构体已按 `esp_wifi_types_generic.h:69-81` 复刻：
`char cc[3]; u8 schan; u8 nchan; i8 max_tx_power; u32 policy`），**自旋照旧** → 配置序列缺失也不是原因
（`set_country` 的 258 另案，不影响自旋）。

**十四个候选全部实验排除。**

### 复位基线：`MAC_ST` 在**任何 blob 代码之前**就是 `0x0000e000`

在探针 `begin`（还没调 `esp_wifi_init_internal`）与 init 之后各读一次 `0x20104CAC`：

```text
wifi-init-probe: MAC_ST at begin   = 0x0000e000
wifi-init-probe: MAC_ST after init = 0x0000e000
irq-sample #0 input=25 mepc=0x4004a2fe mac=0x0000e000
```

bits 13..15 **是芯片的复位态**，与 init、与任何钩子都无关——这也解释了为什么 blob 自己的清状态函数也
写不掉它们。两种极性读法（1=busy 或 1=idle）都指向同一结论：**只有真实的 MAC/PHY 上电初始化
（DMA 环 + RF 前端）才能改变它们**，任何宿主钩子都不行。

**极性判据**（这是复位基线给出的关键信息）：

| 读法     | 与"复位值 = 1"是否自洽         | 含义                     |
| -------- | ------------------------------ | ------------------------ |
| 1 = busy | 复位即"忙"（引擎没上电时报忙） | blob 在等 TX/RX **停下** |
| 1 = idle | 复位即"闲"（引擎未启动）       | blob 在等 TX/RX **起来** |

两种都自洽，所以命名（`g_mac_deinit_*`）不能当证据。**下一步的判别点**：在 ROM 镜像里搜对该寄存器的
访问（特征字节 `lui aX,0x20105` + `addi aX,-852`），看 ROM 有没有"停 TX/RX 并清 [15:13]"的例程——
有 ⇒ 1=busy、blob 在等 ROM 做这一步；没有 ⇒ 更可能是 1=idle、等的是引擎启动。

### 静态确认：没有任何 blob 代码清 bits 13..15

把 `libpp.a`（54 个成员）解包后逐个反汇编、搜 `0x20104CAC` 的访问，只有 `pm.o` 命中，且都是 TX 队列的
block/unblock：

```asm
<hal_pm_unblock_txq>:            # 清 bits 17..19
   lw a4,0(a5) ; and a4,a4,0xFFF1FFFF ; sw a4,0(a5)
（另两处）:                       # 置 bits 17..19
   lw a4,0(a5) ; or a4,a4,0xE0000     ; sw a4,0(a5)
```

所以 **bits 17..19 = "TX 队列被 PM 阻塞"（软件置/清）**，而 **bits 13..15 没有任何软件写入点**——与我们
镜像里 9 处访问的结论一致（唯一清位那处清的也是 17..19）。

"等 [15:13] 变 0"等的是**纯硬件状态**，静态层面已无可查的软件路径。

### 极性**倾向** 1 = 空闲（但反汇编后降级，见下一节）

ROM 导出 `is_lmac_idle = 0x2f800da4`（`esp32s31.rom.pp.ld:58`）。在 start 之前同时读它与 `0x20104CAC`：

```text
wifi-init-probe: is_lmac_idle=1 mac=0x0000e000
wifi-init-probe: after ic_mac_init: is_lmac_idle=1 mac=0x0000e000
```

ROM 的"LMAC 是否空闲"返回 **1（空闲）**，寄存器里 bits 13..15 也正好是 **1**——**倾向**说明这三位是
"空闲"标志。但下一节的反汇编表明 `is_lmac_idle` 走的是 IC vtable、并不直接读这个寄存器，所以这只是
**相关性**，不是证明。

于是自旋要**反过来读**：

```asm
while ((REG[0x20104CAC] & 0xE000) != 0) { }   # 等 [15:13] 变成 0
```

等的是"**不再是空闲**"——blob 在 **启动 MAC**（等引擎变活跃），不是等它停下。`g_mac_deinit_*` 只是
blob 自己的变量名，不能当语义证据（这条判据正好推翻了之前"deinit 等静止"的读法）。

同时试了 ROM 的 `ic_mac_init()`（`0x2f800d9c`）：调用前后 `is_lmac_idle` 仍为 1、`mac` 仍 `0x0000e000`，
自旋照旧——"叫一次 ROM 的 MAC init"不足以让引擎真正跑起来。

**方向因此明确**：要让 `[15:13]` 变 0（LMAC 变活跃），需要真正的 MAC 启动序列（`ic_mac_init` +
使能 TX/RX + DMA 环建立），而不是任何"停止/复位"动作。

### 补充读数：`ic_interface_enabled()=0`

```text
wifi-init-probe: is_lmac_idle=1 ic_interface_enabled=0 mac=0x0000e000
wifi-init-probe: after ic_mac_init: is_lmac_idle=1 mac=0x0000e000
```

ROM 的三个读数一致：

| 读数                       | 含义                            |
| -------------------------- | ------------------------------- |
| `is_lmac_idle = 1`         | LMAC 空闲                       |
| `ic_interface_enabled = 0` | **接口未使能**                  |
| `0x20104CAC = 0x0000e000`  | bits 13..15 = 1（与"空闲"一致） |

blob 的自旋在等"**接口/引擎变成活跃**"，而 `ic_mac_init()` 单独调用**不会**把 `ic_interface_enabled`
翻成 1。真正使能接口的那一步（多半是带参数的 `ic_mac_init`/`hal_mac` 序列 + DMA 环）仍是缺口。

### 反汇编 `is_lmac_idle` 本体：它读 IC vtable，不直接读 `0x20104CAC`

thunk `0x2f800da4` → `j 0x2f8342c6`，真体：

```asm
2f8342d0  li   s0,0                # i = 0
2f8342d2  lui  s2,0x2f080
2f8342d6  li   s1,5                # 5 个接口
2f8342d8  lw   a5,-184(s2)         # a5 = *(0x2f07ff48)  ← IC 上下文指针
2f8342dc  zext.b a0,s0
2f8342e0  lw   a5,220(a5)          # a5 = ic->fns[55]
2f8342e4  jalr a5                  # 调 ic->fns[55](i)
2f8342e6  beqz a0, ret_path
```

两个结论：

1. `is_lmac_idle` 通过 **IC vtable**（`*(0x2f07ff48)+220` 槽）间接判断，**并不直接读 `0x20104CAC`**，
   所以"它=1 且 bits=1 ⇒ 1=空闲"只是**不矛盾**，不是证明——极性的表述已按此降级为"倾向"。
2. **IC 上下文指针在 `0x2f07ff48`**；`ic_mac_init` 这类 IC 层函数很可能要它作参数，之前那次"无参调用"
   没生效可能就是 ABI 不对。

### 候选 15：`ic_mac_init(g_ic)`（带 IC 上下文）同样无效

按 `is_lmac_idle` 的反汇编，IC 层函数走 `*(0x2f07ff48)` 的 vtable，所以 `ic_mac_init` 很可能要这个上下文：

```text
wifi-init-probe: g_ic=0x2f01d3c8
wifi-init-probe: after ic_mac_init(g_ic): is_lmac_idle=1 iface=0 mac=0x0000e000
irq-sample #14336 .. mepc=0x2f009206 mac=0x00fff000 b13=1 b14=1
```

`g_ic` 是有效指针（arena 里的对象），调用后三个读数全不变、自旋照旧 → "ABI 不对"这条解释也排除。

**十五个候选全部实验排除。** 剩下的唯一方向是完整实现 MAC 使能链（vtable 的 `fns[55]` 真体、
`hal_mac_*` 的 TX/RX 使能、DMA 环建立），已经不是"补一个钩子"能解决的事。

### ⚠ 撤回：`hal_mac_is_dma_enable()` 是**恒返回 0 的桩**

```text
wifi-init-probe: after ic_mac_init(g_ic): is_lmac_idle=1 iface=0 mac=0x0000e000
wifi-init-probe: dma_enable=0
irq-sample #14336 .. mepc=0x2f009206 mac=0x00fff000 b13=1 b14=1
```

四个读数第一次拼成完整图景：

| 读数                        | 值           | 含义            |
| --------------------------- | ------------ | --------------- |
| `is_lmac_idle`              | 1            | LMAC 空闲       |
| `ic_interface_enabled`      | 0            | 接口未使能      |
| **`hal_mac_is_dma_enable`** | **0**        | **DMA 未使能**  |
| `0x20104CAC`                | `0x0000e000` | bits 13..15 = 1 |

反汇编 thunk `0x2f800d4c` → `j 0x2f83879a`，真体只有两条指令：

```asm
2f83879a  li  a0,0
2f83879c  ret
```

**它无条件返回 0。** 所以"`dma_enable=0` ⇒ DMA 没使能"这个判读**不成立**——那是常量，不是读数。
这一节的"决定性"定性已撤回。

补上 ABI 修正后的实验：`ic_mac_init(0)`（接口号，而不是上下文指针）——无 panic，但
`is_lmac_idle=1 iface=0 mac=0x0000e000` 全不变、自旋照旧。

**踩坑记录**：`hal_mac_get_txq_state`/`hal_mac_get_txq_complete` **带参数**，用垃圾 a0 调会
`store access fault`（`mtval=0xa6b000a`、`mepc=0x4004e0ca`）。ROM 里只有 `is_*` 谓词可当无参调。

### 两个全局定名 + `ic_interface_enabled` 是真谓词

| 地址         | 符号                                  |
| ------------ | ------------------------------------- |
| `0x2f07ff48` | **`pp_wdev_funcs`**（PP/WDEV 函数表） |
| `0x2f07ff40` | **`wDevCtrl_ptr`**（WDEV 控制块指针） |

`ic_interface_enabled` 的 thunk `0x2f800da0` → `0x2f839372`：

```asm
2f839376  lw   a5,-192(a5)      # a5 = *(0x2f07ff40) = wDevCtrl
2f83937a  lbu  a5,49(a5)        # a5 = wDevCtrl->[49]  ← 各接口使能位图
2f83937e  srl  a0,a5,a0
2f839382  andi a0,a0,1
```

所以它是**真函数**：返回 `wDevCtrl->[49]` 的第 `ifx` 位。实测 `ic_interface_enabled(0) = 0` ⇒ **接口 0 的
使能位是 0**，这是**有效读数**（与那个恒 0 的 DMA 桩不同）。

**下一步的确切目标**：找到谁把 `wDevCtrl->[49]` 的第 0 位置 1。在 blob 的 `.o` 与 `libpp` 里搜
`sb ?,49(base)` 有多个命中（`pp.o` 3 处、`if_hwctrl.o` 2 处、`ieee80211_output.o` 3 处…），
需要按 base 寄存器回溯确认哪一处写的是 `wDevCtrl`。

### `wDevCtrl->[49]` 的语义与写入者（`libpp` 静态定位）

`ic_interface_enabled(ifx)` 读的是 **`wDevCtrl+49` 这个单字节位图的第 `ifx` 位**（`lbu a5,49(a5)` 后
`srl a0,a5,a0`，立即数 49、**没有** ifx 缩放）。在 `libpp.a` 里
逐个 `objdump -dr` 搜 `sb ?,49(` 并按所在函数归类：

| 站点                   | 函数                  | 动作                               |
| ---------------------- | --------------------- | ---------------------------------- |
| `sb zero,49(a5)`       | **`ppEnableQueue`**   | 清该接口的"就绪"字节               |
| `sb zero,49(a5)`       | `ppSelectNextQueue`   | 同上                               |
| `sb a4,49(a5)`（a4=1） | **`ppSearchTxframe`** | **置 1**（该接口已有可发的 TX 帧） |

**注意这里有个陷阱**：`wDevCtrl+49` 与 `pp.o` 里那三处 `sb ?,49(base)` **不是同一个对象**。

- `ic_interface_enabled` 读的是 **`wDevCtrl+49` 的单个字节位图**（`lbu 49(a5)` 后 `srl by ifx`，地址不含 ifx 缩放）；
  链接镜像里同一函数内的读者/写者也是这个形状：`0x400315f8 lbu a5,49(a5)` + `srl`、`0x40031612 sb a5,49(s1)`（`s1=0x2f01085c`）。
- `pp.o` 的 `ppSearchTxframe`/`ppEnableQueue`/`ppSelectNextQueue` 用的是 **`base + ifx*52 + 49`**（52 字节步长的
  描述符字段），那是 TX 队列描述符，**不是** `wDevCtrl`。

所以正确表述是：**`wDevCtrl+49` 是一个单字节位图，第 `ifx` 位表示接口 `ifx` 的某个"就绪/使能"状态**；
`ic_interface_enabled(0)=0` 只说明**该位当前为 0**，不能直接推出引擎状态（它可能被我们的桩污染，见下节）。

### 修掉一个真实的链接 bug：101 个 ROM 数据符号被做成了空函数桩

`components/wifi-blobs/link/zz_stubs.c` 原本把 `stub-symbols.txt` 里的**每个**符号都生成
`void <sym>(void) {}`。但其中 **101 个是 ROM RAM 里的数据指针**（`rom_syms.ld` 以
`PROVIDE(name = 0x2f0xxxxx)` 提供），例如 `g_chm`、`g_ic_ptr`、`g_lmac_cnt_ptr`、`wDevCtrl_ptr`、
`pp_wdev_funcs`、`trc_ctl_ptr`、`xphyQueue`、`regdomain_table`……

桩是 `.text` 里的**强定义**，会压过 `PROVIDE`（后者只对未定义符号生效）——于是 **blob 读这些"指针变量"时
拿到的是"一个空函数的地址"**，而不是 ROM RAM 里的真指针。这等于让 blob 的整个 PP/WDEV/CHM 状态层指向垃圾。

修法：`gen-blob-stubs.py` 解析 `rom_syms.ld`，把这 101 个数据符号排除（桩数 185 → 84）。

上板结果：`esp_wifi_init_internal rc=0`、`register_chipv7_phy rc=0`、无 panic，但**自旋照旧**
（`mac=0x00fff000`，`mepc` 仍是 `0x2f0091fe/0x2f009206`）。所以这是**必须修的正确性问题**，
但不是当前卡点的原因——至少现在 blob 的状态层拿到的是真指针，后续观察才可信。

### 调用链归因（未定案）：自旋的调用者属于**信道管理路径**

在 blob 的 `.o` 里按重定位搜 `g_chm`（`0x2f07ff88`），命中的是 `wl_chm.o` 的
`chm_acquire_lock / chm_cancel_op / chm_change_channel / **chm_deinit** / chm_end_op / …`。
反汇编 `chm_deinit`：

```asm
chm_deinit:
  lui  s1,%hi(g_chm) ; lw a0,%lo(g_chm)(s1)   # a0 = g_chm
  lui  s0,%hi(g_osi_funcs_p) ; lw a5,0(s0)
  addi a0,a0,36                               # a0 = g_chm + 36（内嵌定时器）
  lw   a5,232(a5) ; jalr a5                   # osi->fns[58] = _timer_done
```

**别过度归因**：`chm_deinit` 的真体只有两次 `_timer_done` 调用，**没有**调用 MAC 拆除包装
（`0x4003eb5a`），所以"自旋在 `chm_deinit` 里"**未被证明**。可证的是：自旋的调用者（`0x4003ef8e`）
**读 `g_chm`**，而 `wl_chm.o` 的 `chm_*` 整族都引用它——稳妥的表述是"自旋的调用者属于**信道管理路径**"，
`chm_change_channel`（切信道会触发 MAC 重配）仍是活的候选。

下一步应沿 `wifi_start_process` 的返回值分支找"进 deinit 之前那次失败"——trace 里 start 只走到
`alloc → queue_send → semphr_take → swap`，之后直接进 deinit，失败点就在这几步之间或紧随其后。

### 信道相关：`set_channel` 在 start 之前被拒（`0x3002`）

```text
wifi-init-probe: set_country(CN,1..13) rc=258
wifi-init-probe: set_channel(6,0) rc=12290      # 12290 = 0x3002 = ESP_ERR_WIFI_NOT_STARTED
wifi-init-probe: wDevCtrl=0x2f01085c pp_wdev_funcs=0x2f01d3c8
```

1. **`set_channel` 必须在 start 之后**——所以"start 前信道是 0"是**正常状态**，"信道 0 触发
   `chm_change_channel` 去 deinit"这条因果**不成立**。
2. `wDevCtrl = 0x2f01085c`、`pp_wdev_funcs = 0x2f01d3c8` 都是 **DRAM 真指针** ✓——正面验证了
   "解除 101 个数据符号桩化"的修复生效。

### ★ 修桩后流程真的前进了：`_phy_enable(2)` 就在自旋之前

修桩后的 trace 在任务上下文里给出完整序列：

```text
trace wifi_clk_en a0=0x0038e7ff
trace phy_enable  a0=0x00000002      ← 以前从未出现
trace coex_enable a0=0x00000000
trace wifi_reset_mac
trace mutex_lock
trace event_post  a0=0x0000002b a1=0x00000010   ← event 43 / bits 0x10
trace timer_disarm
[进入自旋]
```

**候选 2 因此复活**：早先"`_phy_enable` 在自旋前从未被调用"是在**修桩之前**观测的；修桩后 blob 走得更远，
确实调了它。

于是按 IDF 的真实顺序改造：探针 init 阶段**不再**注册 PHY，改由 `_phy_enable(modem)` 首次调用时做
（新增 `Hooks.on_phy_enable` 注入点，探针持有 `phy_init_data`/`cal_data`）：

```text
register_chipv7_phy SKIPPED at init (交给 _phy_enable)
_phy_enable(modem=0) -> register_chipv7_phy rc=0
irq-sample #19456 .. mepc=0x2f009206 mac=0x00fff000
```

注册在钩子里成功（rc=0），**自旋照旧** → "PHY 注册时机"不是卡点原因，候选 2 在**正确顺序**下再次排除。

### 补两处观测缺口（都曾误导判断）

1. **`shellMutexUnlock` 没有 `note()`** —— trace 里看不到任何解锁行，容易被误读成"只加锁不解锁"。
   已补 `note(3, …)`，修后 `mutex_lock`/`mutex_unlock` 成对出现。
2. **`event_bus.post` 只做 `(base,id)` 严格匹配**，而 IDF 允许用 `ESP_EVENT_ANY_ID`(-1) 注册通配处理器。
   已加 `id == -1` 匹配 + `undispatched` 计数，并在 `event_post` 的 trace 里一并打印。

板侧读数：

```text
trace event_post id=43 bits=0x10 handlers=0 undispatched=0
```

`handlers=0` 是**预期**的（探针不注册处理器），而 event 43 就是 `WIFI_EVENT_WIFI_READY`（给应用的通知）。
所以"event 43 落空导致状态机不推进"这条**不成立**——它是信息性事件，不需要处理器。

### 干净路径复跑：去掉探针侧所有手动 PHY/MAC 调用，仍自旋

把三处"实验遗留"的手动调用全部关掉（`probe_manual_phy_calls`/`probe_manual_ic_mac_init` = false）：
`wifi_rf_phy_enable`、`phy_fe_txrx_reset`、`ic_mac_init(0)` 都不再由探针调用，PHY 注册只在 blob 经
`_phy_enable` 触发时发生——与 IDF 的 wrapper 行为一致。

```text
（manual calls: 0 次）
_phy_enable(modem=0) -> register_chipv7_phy rc=0
trace ... phy_enable → coex_enable → wifi_reset_mac → mutex_lock → mutex_unlock → timer_disarm
irq-sample #16896 .. mepc=0x2f009206 mac=0x00fff000
无 panic
```

**结论**：探针侧的手动调用既不是卡点原因，也不是"半初始化干扰"——在完全干净的 IDF 顺序下自旋照旧。
trace 尾部这个顺序现在是**可信的基线**。

### 心跳加打 `a0`/`a1`：给"在等哪个外设"点名

```text
# ROM 轮询助手里的样本
irq-sample #1 mepc=0x2f83efda mac=0x0000e000 a0=0x0000e080 a1=0x00000073
irq-sample #7 mepc=0x2f83efda mac=0x0000e000 a0=0x00006080 a1=0x00000061
# 自旋样本（稳定）
irq-sample #14336 mepc=0x2f009206 mac=0x00fff000 a0=0x00000640 a1=0x2f01cab0
```

- 落在助手 `0x2f83efda` 的样本里，`a0` 是它读的**外设索引**，`a1` 是它读到的字节。
  （早先那个公式 `(*(u32*)(((a0+0x2038A)<<12)+0x1C) >> 16) & 0xFF` 是**近似重构**：代入实测
  `a0=0xE080/0x6080` 算出的地址落不进外设窗口，说明反汇编时漏了中间立即数，别直接套用。）
- 自旋样本的 `a0=0x640`、`a1=0x2f01cab0`（arena 指针）**完全稳定**。

  `a0`/`a1` 确实是**被中断上下文**的寄存器，但**自旋函数从不读 a0/a1**（只用 a4/a5/a3/s0/s1），
  所以它们只是调用链上的残留（`0x640` 与 `ets_delay_us(20)` 有关，换算未标定——300 MHz 下 20 µs
  应是 6000 周期，对不上，别把算术钉死）。**没有额外信息。**

### 定时器计数复测（当前构建）：`setfn` 14、`arm` **0**、`fire` 0

流程变了但结论没变：blob 只注册回调、从不 arm——"超时逃逸被饿死"这条**不适用**。

**但要记住一个结构性风险**：`serviceTimers()` 只在**让出点**推进，而自旋从不让出——一旦将来有定时器
被 arm，它的到期回调永远不会被调用，届时要把 `serviceTimers()` 也挂进采样器 ISR（每 2 ms）。

### 三个全局的实际值 + 自旋的 `a1` 不是 `g_chm`

```text
wifi-init-probe: wDevCtrl=0x2f01085c pp_wdev_funcs=0x2f01d3d8 g_chm=0x2f015264
irq-sample #14336 mepc=0x2f009206 mac=0x00fff000 a0=0x00000640 a1=0x2f01cab0
```

1. 三个指针都是 **arena 里的真实对象** ✓；
2. **`a0`/`a1` 是调用者的遗留寄存器，不是自旋操作的对象**：自旋函数 `0x2f009190` 只用
   `a4/a5/a3/s0/s1`，**从不读 a0/a1**。所以 `a1=0x2f01cab0` 只是调用链上的残留指针，不必去定名；
3. `a1 ≠ g_chm` 只说明"调用者手里那个指针不是 g_chm"，**不能**推出"自旋操作另一个对象"。

### 顺带核对的 ROM 数据指针（不是为了给 `a1` 定名）

既然已经把 `a1` 定性为"调用者遗留寄存器"，就不再追它。但同一批 ROM RAM 数据指针值得记一笔——它们反映
"宿主/blob 到此刻填了哪些全局"：

```text
g_hmac_cnt_ptr=0x2f0129dc   g_ic_ptr=0x2f012194      g_eb_list_desc_ptr=0x2f00f660
g_lmac_cnt_ptr=0x2f0149b8   pp_sig_cnt_ptr=0x2f011f68  trc_ctl_ptr=0x2f010834
xphyQueue=0x2f01dbd0        g_coex_param_ptr=0x00000000
```

除 `g_coex_param_ptr` 之外都是真实 arena 对象（coex 参数在 start 期间才由 `coex_init` 填）。**这份清单
的价值在于"哪些全局仍是 null"**——将来若要找"宿主没提供的东西"，把 109 个数据符号在**自旋期间**整体
打一遍（而不是 start 之前），持续为 null 的那些就是答案。

**方向收尾**：真正该定名的不是 `a1`，而是**自旋函数读的那几个对象**（它用 a4/a5/a3/s0/s1，分别指向
`0x20104CAC` 与 `g_mac_deinit_*`）；或者干脆走"与 IDF 对照"这条更硬的路（见下）。

### 下一步：与 IDF 自身对照（最硬的一条路）

二十来轮宿主侧实验之后，唯一还没试的**决定性对照**是：用本机的 IDF 树 + 工具链，把
`wifi/getting_started/station` 编译烧到同一块板子上，加一个每秒打印 `REG[0x20104CAC]`（以及
`MODEM_SYSCON` 的时钟/复位字）的小任务，读出**MAC 真正跑起来时**这些位的值。

这一步能同时回答三件事：

1. bits 13..15 在"MAC 活着"时到底是 0 还是 1 —— 把 idle/busy 的极性**彻底钉死**；
2. 我们的裸机时钟/复位状态与 IDF 的是否一致（逐字对比 `MODEM_SYSCON`）；
3. IDF 的 start 序列做了哪些我们没做的事（对照 trace）。

这比继续在自旋点周围找解释更有价值。

## ★★ 与 IDF 的实测对照：`POWER_ST` 是 0 vs `0x64646400`

把 IDF 自己的 `examples/wifi/getting_started/station`（`idf.py --preview set-target esp32s31` 可直接构建）
加上一个每秒打印寄存器的小任务，烧到**同一块板**：

```text
DIAG: MAC_ST=0x00000000 CLK_CONF1=0x00000000 RST_CONF=0x00000000 POWER_ST=0x64646400
DIAG: esp_wifi_start() ...
DIAG: esp_wifi_start() returned OK          ← IDF 的 start 直接返回，不卡
DIAG: MAC_ST=0x00000000 CLK_CONF1=0x0038e7ff RST_CONF=0x00000000 POWER_ST=0x64646400
DIAG: MAC_ST=0x10004000 CLK_CONF1=0x0038e7ff ...
```

对照我们的裸机探针：

| 寄存器                                  | 我们的裸机       | **IDF（同一块板，正常工作）**         | 判定                                      |
| --------------------------------------- | ---------------- | ------------------------------------- | ----------------------------------------- |
| `0x20104CAC`（MAC 状态）                | **`0x0000e000`** | **`0x00000000`**（偶尔 `0x10004000`） | **1 = busy/未就绪** ⇒ 我们的 MAC 从未就绪 |
| `CLK_CONF1`（`0x20109C14`）             | `0x0038e7ff`     | **`0x0038e7ff`**                      | ✅ 完全一致，时钟位没配错                 |
| **`CLK_CONF_POWER_ST`（`0x20109C0C`）** | **`0x00000000`** | **`0x64646400`**                      | ❌❌ **决定性差异**                       |
| `RST_CONF`（`0x20109C10`）              | —                | `0x00000000`                          | 正常                                      |

**三条结论**：

1. **极性钉死**：MAC 真正跑起来时 `0x20104CAC` 是 **0**，所以 bits 13..15 的 **1 = busy/未就绪**。
   之前"1 = idle"的倾向**被推翻**——我们读到的 `0x0000e000` 说明 MAC 从未进入就绪状态。
2. **时钟配置没问题**：`CLK_CONF1` 与 IDF 逐位相同。
3. **真正缺的是电源域**：`CLK_CONF_POWER_ST` 我们是 **0**，IDF 是 **`0x64646400`**（三个域各 0x64）。
   也就是说 `SYSCON_FORCE_ON` 那类"使能位"并没有让域真正上电，而 MAC 引擎在未上电的域里永远报 busy
   ⇒ 自旋永远等不到。

**下一步**：在 IDF 侧把 `POWER_ST` 在 `esp_wifi_init` 前后各打一次，定位**哪一步**把域真正打开——
我们的 bring-up 缺的正是那一步。

### IDF 侧 modem 块 dump：`POWER_ST` 在 init/start 期间从 0 变成 `0x64646400`

在 IDF 例程里加了整块 dump（`MODEM_SYSCON` / `MODEM_PWR` / `MODEM_LPCON` 各 8 字），三个采样点：

| 采样点                           | `SYSCON+0c`(POWER_ST) | `LPCON+18`   | `MAC_ST`         |
| -------------------------------- | --------------------- | ------------ | ---------------- |
| `app_main` **之前**（还没 init） | `0x00000000`          | `0x00000001` | **`0x0000e000`** |
| `esp_wifi_start` 之后            | **`0x64646400`**      | `0x00000007` | **`0x00000000`** |
| 连接重试阶段                     | `0x64646400`          | `0x00000001` | **`0x00ff1000`** |

四条结论：

1. **`MAC_ST = 0x0000e000` 确实是复位态**——IDF 在 init 之前也是这个值（我们的"复位基线"得到独立验证）；
2. 电源域在 init/start 期间**真正上电**（`POWER_ST` 0 → `0x64646400`），而我们的实现无论怎么写 `FORCE_ON`
   都停在 0；
3. `LPCON+18` 在 start 期间是 `0x7`（bits 0,1,2），之后回到 `0x1`——**我们写的是 `0xF`**（多了 bit3），
   且从未回到 `0x1`；
4. **`MAC_ST = 0x00ff1000` 是工作系统的正常值之一**（bits 12 + 16..23）；我们读到 `0x00fff000` 多出的正是
   bits 13..15，与"引擎忙"一致。

`MODEM_PWR` 整块在 IDF 里**始终为 0**，所以域上电不是它做的。下一步：在 IDF 侧再加 dump
`HP_SYS_CLKRST`（`0x20587000..`，`modem_conf` 在 `0x205871E0`）与 PMU 寄存器，与我们的值逐字对比。

### 顺着 `POWER_ST` 追：两条被排除的路径 + 一处对齐

1. **`esp_wifi_bt_power_domain_on()` 在 S31 上是空函数**：它解除 `RTC_CNTL_DIG_PWC_REG` 的
   `WIFI_FORCE_PD`、脉冲 `SYSCON_WIFI_RST_EN`、解除 `RTC_CNTL_DIG_ISO_REG` 的 `WIFI_FORCE_ISO`——
   但整段在 `#if SOC_PM_MODEM_PD_BY_SW` 里，而 **S31 的 `soc_caps.h` 只定义
   `SOC_PM_SUPPORT_MODEM_PD`，没有 `SOC_PM_MODEM_PD_BY_SW`** ⇒ 那段被编译剔除。
   "我们漏了 RTC_CNTL 的掉电解锁"**不成立**。
2. **标定数据不是差异**：IDF 跑过之后 `phy_init` NVS 分区（flash `0xf000`，4 KB）**整块 0xFF（空）**
   ⇒ IDF 也是当场标定。
3. **`wifi_bt_common_module_enable()` 在 S31 上 = `modem_clock_module_enable(PERIPH_PHY_MODULE)`**，
   deps 正是我们手写的那批时钟位。

**一处对齐**：IDF 的 `LPCON+18` 在 start 期间是 **`0x7`**（bit0/1/2），之后回到 `0x1`；我们此前写
`0b1111`（多开 bit3 `clk_lp_timer`）。已改为 `0b0111` 并上板——`POWER_ST` 仍为 0、自旋照旧，
所以 bit3 不是原因，但对齐本身是对的。

### ★ 收窄：`POWER_ST` 是 **`esp_wifi_init` 期间**变成 `0x64646400` 的

在 IDF 例程里加了 `before/after esp_wifi_init` 两处 dump：

```text
DUMP[before-esp_wifi_init]   SYSCON+0c=0x00000000  LPCON+18=0x1  MAC_ST=0x0000e000
DUMP[after-esp_wifi_init]    SYSCON+0c=0x64646400  LPCON+18=0x1  MAC_ST=0x00000000   ← ★ 就在这里
DUMP[after-esp_wifi_start]   SYSCON+0c=0x64646400  LPCON+18=0x7  MAC_ST=0x00000000
```

**这大幅收窄了范围**：

1. 域上电与 `MAC_ST → 0` **都发生在 `esp_wifi_init` 内部**；`esp_wifi_start` 只额外把 `LPCON+18` 从 `0x1`
   提到 `0x7`（start 期间才开 i2c_mst/coex/wifipwr 时钟）；
2. 我们**也调了同一个 `esp_wifi_init_internal`** 并拿到 rc=0，但 `POWER_ST` 仍是 0 ⇒ 差别不在"调哪个函数"，
   而在**我们传进去的 `wifi_init_config_t`**（IDF 用 `WIFI_INIT_CONFIG_DEFAULT()` 的一整套 Kconfig 值，
   我们手写了一份）。

**下一步**：逐字段对比 `InitConfig` 与 IDF 默认值（重点 `nvs_enable`、`feature_caps`、`tx_buf_type`、
`static/dynamic_*_buf_num`），把差异逐个试——`nvs_enable` 尤其可疑（blob 可能据此跳过 PHY/校准路径）。

### ★ 重要更正：`CLK_CONF_POWER_ST` 是可写的 **ICG 位图**，不是只读状态

`hal/esp32s31/modem_syscon_ll.h:209-241` 里的 `modem_syscon_ll_set_{ieee802154,fe,bt,…}_icg_bitmap`
写的都是 `hw->clk_conf_power_st.*_st_map`——这个寄存器是**各域时钟门控（ICG）的位图**：

| 位    | 域           |
| ----- | ------------ |
| 31:28 | modem_apb    |
| 27:24 | modem_periph |
| 23:20 | wifi         |
| 19:16 | bt           |
| 15:12 | fe           |
| 11:8  | ieee802154   |

IDF 在 init 之后的 `0x64646400` 就是"这些域全部解除门控"；由
`modem_clock_module_enable()` 里的 `modem_clock_module_icg_map_init_all()` 编程
（S31 有 `SOC_PM_SUPPORT_MODEM_CLOCK_DOMAIN_ICG`）。

**我们的探针此前从没写过它**，所以所有域都被门控。已补上（照 IDF 的值）：

```text
wifi-init-probe: ICG_POWER_ST 0x0 -> 0x64646400 (IDF=0x64646400)
wifi-init-probe: CLK_CONF_POWER_ST=0x64646400 apb=6 peri=4 wifi=6
```

**但自旋照旧**（`mac=0x00fff000`）——解除门控是**必要条件但不充分**。

**这条更正推翻了前面"POWER_ST 是只读状态、说明域没上电"的读法**：它是可写位图，我们读到 0 只说明
**我们没解除门控**，不能说"硬件没上电"。

### 三处按 IDF 对齐的实测结果

按 IDF `after-esp_wifi_init` 的 `MODEM_SYSCON` 逐字对齐，并补上 IDF wrapper 的 `coex_init()`：

| 寄存器          | IDF          | 我们（对齐前）          | 结论                                                                                                                                 |
| --------------- | ------------ | ----------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| `+00 test_conf` | `0x00000100` | **已经是 `0x100`**      | ✅ 本来就一致                                                                                                                        |
| `+04 clk_conf`  | `0x00201002` | **已经是 `0x00201002`** | ✅ 本来就一致（模拟前端时钟由 blob 自己设）                                                                                          |
| `+08 force_on`  | `0x00000000` | `0x1c`                  | ⚠ **不能清 0**：清了之后 `phy_open_fe_bb_clk` 的写序列**直接 stall**（日志停在 `write 0x20107C80`）。IDF 的 0 是因为它有别的上电路径 |
| `+0c ICG`       | `0x64646400` | 已补写、读回一致        | ✅ 但自旋不变                                                                                                                        |

另外补上了 **IDF wrapper 的 `coex_init()`**（`wifi_init.c` 的顺序是
`coex_init(); set_log_level(); power_domain_on(); init_internal(config);`）：

```text
wifi-init-probe: calling coex_init() (IDF wrapper 顺序)
wifi-init-probe: coex_init returned
wifi-init-probe: esp_wifi_init_internal rc=0
irq-sample #14336 .. mac=0x00fff000
```

`coex_init` 单独也不解开自旋，但它是 IDF 确实会做、我们此前漏掉的一步，保留。

至此"寄存器/时钟/顺序"这一层能对齐的都对齐了，剩下的差异只剩 **`wifi_init_config_t` 的字段值**。

### 补齐 `wifi_init_config_t` 的字段（按 IDF sdkconfig）：仍自旋

`defaults()` 之前漏设的字段按 IDF 的 `sdkconfig.h` 补齐：

| 字段                  | 值   | 来源                                         |
| --------------------- | ---- | -------------------------------------------- |
| `ampdu_rx_enable`     | 1    | `CONFIG_ESP_WIFI_AMPDU_RX_ENABLED`           |
| `ampdu_tx_enable`     | 1    | `CONFIG_ESP_WIFI_AMPDU_TX_ENABLED`           |
| `rx_ba_win`           | 6    | `CONFIG_ESP_WIFI_RX_BA_WIN`                  |
| `tx_hetb_queue_num`   | 3    | `CONFIG_ESP_WIFI_TX_HETB_QUEUE_NUM`          |
| `sta_disconnected_pm` | true | `CONFIG_ESP_WIFI_STA_DISCONNECTED_PM_ENABLE` |

板侧：`esp_wifi_init_internal rc=0`、ICG 写入生效，**自旋照旧**（`mac=0x00fff000`）。

**还没对齐**：`feature_caps`（`WIFI_FEATURE_CAPS` 位掩码，最可能影响 blob 走哪条初始化分支）、
`cache_tx_buf_num`、`csi_enable`、`amsdu_tx_enable`、`nano_enable`、`wifi_task_core_id`、
`dump_hesigb_enable`、`privacy_enhancements`、`rmac_auto_reset_int`。

**下一步**：让 IDF 例程把 `WIFI_INIT_CONFIG_DEFAULT()` 的每个字段打印出来，照抄进 `defaults()`——尤其 `feature_caps`。

### `wifi_init_config_t` 已与 IDF **逐字段一致**（含 `feature_caps=0x1a1`）——仍自旋

让 IDF 例程打印 `WIFI_INIT_CONFIG_DEFAULT()` 的每个字段：

```text
CFG: static_rx=10 dyn_rx=32 tx_type=1 static_tx=0 dyn_tx=32 rxmgmt_type=0 rxmgmt_num=5
CFG: cache_tx=0 csi=0 ampdu_rx=1 ampdu_tx=1 amsdu_tx=0 nvs=1 nano=0 rx_ba_win=6
CFG: task_core=0 beacon_max=752 mgmt_sbuf=32 feature_caps=0x1a1 sta_pm=1 espnow=7 hetb=3
```

我们此前唯一不同的是 **`feature_caps`（0 vs `0x1a1`）**，已补上。板侧：init rc=0、ICG 生效、**自旋照旧**。

**至此"宿主能提供的输入"已全部对齐**：

| 层                                                  | 状态                                                      |
| --------------------------------------------------- | --------------------------------------------------------- |
| 时钟（`CLK_CONF1` / ICG / LPCON / `HP_SYS_CLKRST`） | ✅ 与 IDF 一致                                            |
| `MODEM_SYSCON +00/+04`                              | ✅ 本来就一致                                             |
| `force_on`                                          | ⚠ 保留 `0x1c`（清 0 会 stall），IDF 为 0 但有别的上电路径 |
| `coex_init()`                                       | ✅ 已按 IDF wrapper 顺序补上                              |
| `wifi_init_config_t`                                | ✅ **逐字段一致**                                         |

所以卡点**不在**这些可对齐的输入里。剩下的差异只能在 IDF 宿主侧的其他部分（`esp_netif` 创建、事件处理器
注册、start 前后的 netif 绑定），或 blob 仍依赖某个我们没实现的 osi 钩子。

**下一步建议**：在 IDF 例程里**不创建 netif、不注册事件**，看 `esp_wifi_start` 是否仍返回 OK——以此隔离
"宿主还提供了什么"。

### 中断注册钩子已真实化，但 blob 在自旋前**没调它们**

三个空桩改成真实实现（对应 IDF 的 ROM 原语）：

| 钩子                             | 实现                                                 |
| -------------------------------- | ---------------------------------------------------- |
| `_set_intr(cpu, src, num, prio)` | `intr_matrix_set(cpu, src, num)`（ROM `0x2f800768`） |
| `_set_isr(n, f, arg)`            | `intr_handler_set(n, f, arg)`（ROM `0x2f800764`）    |
| `_ints_on`/`_ints_off(mask)`     | CLIC 每输入 ctrl bit8（IE）+ `csrs/csrc mie`         |

`rom_syms.ld` 补上 `intr_handler_set`/`intr_matrix_set`/`ets_intr_register_ctx`/`ets_intr_lock/unlock`；
`chain_other_irqs` 本来就是 `true`（非 25 的输入转发给 ROM dispatcher）。

板侧：**trace 里一条 `set_intr`/`set_isr` 都没有** —— blob 在进入自旋之前**从未安装中断处理器**。
所以"中断注册被空桩吞掉"**不解释当前卡点**（实现本身正确，保留）。

**当前状态**：宿主侧能对齐/能实现的都已到位（时钟、ICG、config 逐字段、`coex_init`、中断原语），自旋依旧。
剩下的方向是 `_phy_enable`/`_wifi_clock_enable` 的**语义深度**（IDF 还会 `phy_wifi_enable_set(1)`、
`modem_clock_module_icg_map_init_all()` 等），或某个尚未被观察到调用的钩子。

### 把 `CLK_CONF1`/`FORCE_ON` 推迟到 start 阶段（照 IDF 的相位）：**行不通**

IDF 的 `after-esp_wifi_init` 里 `CLK_CONF1 = 0`（Wi-Fi 时钟要到 start 才开），而我们一直在 init 就写
`0x38e7ff`。于是试了"init 不写、交给 `_wifi_clock_enable`"：

```text
wifi-init-probe: CLK_CONF1 SKIPPED at init (交给 _wifi_clock_enable)
wifi-init-probe: SYSCON_FORCE_ON SKIPPED at init
（日志直接停住：连 calling esp_wifi_start 都没到，无 panic）
```

**结论**：`FORCE_ON` 必须**早于** PHY 的 FE/BB 时钟写序列，否则那条序列直接 stall（与"清 force_on 会让
`phy_open_fe_bb_clk` 卡死"是同一件事）。"相位对齐 IDF"在我们的裸机 bring-up 上不成立——IDF 能等，是因为
它有别的上电路径。

**还没试的真实差异**：IDF 的 `esp_phy_enable_wrapper` 是 `esp_phy_enable(PHY_MODEM_WIFI); phy_wifi_enable_set(1); ...`，
而 **`phy_wifi_enable_set` 定义在 `libphy.a`**（`esp_phy_init.h:288` 只有声明）。若 libphy 按这个标志门控，
我们的 `_phy_enable` 就少了一步。

### 补上 `phy_wifi_enable_set(1)`（IDF wrapper 的真实一步）：仍自旋

`phy_wifi_enable_set` 不在 libphy.a，而是 **ROM `0x2f80145c`**（`esp32s31.rom.phy.ld:176`）。已加进
`_phy_enable`（ICG 写之后）：

```zig
const phy_wifi_enable_set = @extern(*const fn (u8) callconv(.c) void, .{ .name = "phy_wifi_enable_set" });
phy_wifi_enable_set(1);
```

板侧：`esp_wifi_start` 正常进入、无 panic、**自旋照旧**。

**至此 IDF 宿主侧能列举出来的步骤都做了**：时钟（`CLK_CONF1`/ICG/LPCON/`HP_SYS_CLKRST`）、`coex_init`、
`phy_wifi_enable_set(1)`、`register_chipv7_phy`、中断注册原语、`wifi_init_config_t` 逐字段。

**剩下唯一已确认的结构性差异还没消除**：**采样器占着 TIMG0_T0 / CLIC 输入 25，而 blob 的 tick 也是它**
——我们的 ISR 自己 ack 并重装，blob 的 tick ISR 永远不会被服务。要验证这条，必须把采样器挪到
**T1 / 输入 26**（矩阵 `0x20585068`、CLIC `0x10801068`、mie bit26、`t1config +0x24`、
`t1alarmlo +0x28`、`t1alarmhi +0x2c`、`int_*` 的 bit1），让输入 25 转发给 ROM dispatcher。

### 把采样器挪到 T1/输入 26 的尝试：**数据无效（是中断风暴），已回滚**

想把 T0/输入 25 让给 blob 的 tick，把采样器改到 T1/输入 26。板侧看着"输入 25 一次都没触发"，但那份数据
**不可用**：

- 采样数在 ~40 s 内到 **854016**（≈21 kHz，而设定是 2 ms = 500 Hz）；
- 前几条样本 `mepc` 全是 `0x4004a764` —— 典型的**同一 PC 风暴**。

根因是我写错了 T1 的三个常量：

| 我写的                                    | 实际（`timer_group_reg.h` / `hp_sys_clkrst_reg.h`）      |
| ----------------------------------------- | -------------------------------------------------------- |
| `t1alarmlo = +0x28` / `t1alarmhi = +0x2c` | 那是 **T1LO/T1HI（计数器）**；alarm 是 **+0x34 / +0x38** |
| `ctrl_t1_clk_en = 1 << 6`                 | **bit 8**（bit 6 是 `T1_SRC_SEL[0]`，会改时钟源）        |

alarm 目标恒为 0、立刻匹配 → 风暴。**已把这段 T1 支持整体删除**（不留错常量），采样器回到 T0/输入 25
自 ack，并验证基线恢复：`init rc=0`、`calling esp_wifi_start` 到达、`irq-sample #11776 .. mepc=0x2f009206`。

**若以后还要挪采样器**，正确的 T1 参数是：`config +0x24`、`alarm lo/hi +0x34/+0x38`、
`counter lo/hi +0x28/+0x2c`、`update +0x30`、`int_ena/int_st/int_clr` 的 **bit1**、时钟使能 **bit8**。

### 两个真实缺陷已修：`cal_data` 少 10 字节、中断钩子 note id 撞号

1. **`cal_data` 尺寸错**：`esp_phy_calibration_data_t` = `version[4] + mac[6] + opaque[1894]` = **1904 字节**，
   而探针只声明了 `[1894]u8` 并把 `&cal_data` 当结构体起点传给 `register_chipv7_phy`——库会把前 10 字节
   当 version/mac，并**读写数组末尾之后 10 字节**（越界）。已改为 `[1904]u8`、清零，并按 IDF 的路径在
   偏移 4 写入 station MAC。
2. **note id 撞号**：`note(2)` 同时被 `shellSetIntr` 与 `shellMutexLock` 用、`note(4)` 被 `shellSetIsr`
   与 `shellQueueRecv`、`note(5)` 被 `shellIntsOn` 与 `shellQueueSend`。不过这不构成假阴性：两者的 `a0`
   是**小整数**（`(src<<8)|num` / 中断号），而真实的 `mutex_lock`/`queue_recv` 行 `a0` 都是指针
   （`0x2f01d370` 之类），用 `a0=0x0000` 过滤即可确认它们没被调用。仍给三个钩子换成独立 id
   （**31/32/33**）并补齐 `hook_ids`——**未来防错**，不是纠正。

修完后的读数：

```text
_phy_enable(modem=0) -> register_chipv7_phy rc=0     ← 不再越界
（trace 里仍然没有任何 set_intr/set_isr/ints_on）    ← 用独立 id 复核，结论成立
calling esp_wifi_start ... 自旋 mac=0x00fff000
```

两处都是**必须修的正确性问题**，但都不改变卡点。

### 决定性实验：输入 25 **ack 后转发**给 `rom_mtvec` → `instruction access fault`

按"先 ack 再转发"的正确顺序试（`ackT0Interrupt` 清 int_st + 重装 alarm，再 `return true` 让入口跳到
`rom_mtvec & ~3`）：

```text
panic: exception code=1 (instruction access fault) cause=0x8000001
panic: mepc=0x2f8210d2 mtval=0x2f8210d2
```

**`mepc == mtval`** ⇒ 跳过去的目标**不是可执行代码**。这正面证实：`mtvec = 0x2f801703` 的低 2 位是
**CLIC 模式**，掩位后的 `0x2f801700` 是**向量表基址**，不是 common 入口。所以"把中断转发给 ROM 入口"
这条路**在 CLIC 模式下不成立**——要转发必须走 **`mtvt` 向量表里的第 `id` 项**（CSR 号实现相关）。

已回滚（输入 25 恢复自 ack、不转发），基线验证：`calling esp_wifi_start` 到达、无 panic、
`irq-sample #9216 .. mepc=0x2f0091fe mac=0x00fff000`。

### 按 IDF 的形状补上"应用侧 handler 表 + 自己的分发"

IDF 的 `intr_handler_set` **不是 ROM 的**：`components/riscv/interrupt.c:36` 写的是应用静态数组
`s_intr_handlers[core][int_no]`，由应用自己的 `vectors.S` 分发。ROM 的 `PROVIDE(intr_handler_set = 0x2f800764)`
只在符号**未定义**时生效——我们没链接 `components/riscv`，所以 `_set_isr` 一直落到 **ROM 那张表**，
而 ROM 的分发器正藏在我们覆盖掉的 `mtvec` 后面 ⇒ **handler 装上了也永远跑不到，而且那张表我们也读不到**。

已按 IDF 的形状补齐：

| 件                               | 实现                                                          |
| -------------------------------- | ------------------------------------------------------------- |
| 应用侧表                         | `trap.zig` 的 `handlers[64]` + `setHandler`/`getHandler`      |
| `_set_isr(n, f, arg)`            | **同时**写我们的表与 ROM 的 `intr_handler_set`                |
| `trapDispatch`                   | **优先**查我们的表：有 handler 就直接 `f(arg)`（T0 先 ack）   |
| `_set_intr(cpu, src, num, prio)` | `intr_matrix_set` **加** CLIC 每输入 ctrl 的 `[31:24]` 优先级 |

板侧：基线不变（`calling esp_wifi_start` 到达、无 panic、自旋 `0x2f009206`）——因为 blob **至今没调
`_set_isr`**，表是空的。机制现在是正确且可用的。

### ROM 的 handler 表：找到了，而且**运行期整张表是空的**

反汇编 `intr_handler_set`（`0x2f800764` -> `j 0x2f80192c`）拿到硬编码地址：

```asm
2f80192c: lui a5,0x2f07f ; slli a0,a0,3 ; addi a5,a5,112 ; add a5,a5,a0
2f801938: sw  a1,0(a5)   ; sw a2,4(a5)  ; ret
2f80193e: addi a0,a0,-16 ; ... ; lw a4,0(a5) ; beqz a4,ret ; lw a0,4(a5) ; jr a4
```

即**表在 `0x2f07f070`**，每项 `{fn, arg}` 8 字节；紧跟其后的 `0x2f80193e` 是 ROM 的分发器。

**两次读数，结论以 app 侧为准**：

| 方式                                                 | 读数                                                        | 判读                                                      |
| ---------------------------------------------------- | ----------------------------------------------------------- | --------------------------------------------------------- |
| 调试口 esptool 直读                                  | `table[1]=0x2f8117f4`、`table[5]=0x2f00133c`、`table[25]=0` | **不可靠**：连接会复位芯片，读到的是 ROM 启动自装的默认项 |
| **app 侧扫描**（trap 在 `irq_count>=1000` 扫 32 项） | 只打出 `romtbl-scan n=32`，**无任何非空项**                 | **权威**：blob 已初始化完、正卡在自旋，整张表全空         |

**时机也是证据的一部分**：早先用 `irq_count>=1000` 触发扫描，但自旋签名到 #9984 才稳定出现——那次扫的是
**init 中途**的表。改成锚定 `mepc==0x2f009206` 后第一次命中即扫，结果一致，并顺带得到 **`mtvt = 0`**
（CLIC 逐输入向量表基址为 0，硬件没有可用向量表）。

**为什么哨兵自检是必需的**：`0x2f07f070` **在应用链接窗口之外**——`linker/s31.ld:38-40` 记应用可用
SRAM 只到 `0x2F07AFC0`，其上的 `0x2F07AFC0–0x2F07FFFF` 是二级 bootloader 的 `iram_loader_seg`。
所以"app 读到全 0"本来有两种解释：表真的空，或该地址在 app 上下文另有占用。哨兵往返（写
`intr_handler_set(30,..)` -> 同一地址读回 `0x4004c85a/0x5a5a5a5a`）证明**在这个 app 里该地址就是那张表**。

**结论**：blob 在 ROM 表里也**没装**输入 25 的 handler——运行期除我们自装的哨兵外整张表是空的。这与"blob 从未调用
`_set_isr`"一致，并排除了"handler 装上了只是我们调不到"——**根本没有 handler 可调**。

`trapDispatch` 现已三级查找（应用侧表 -> ROM 表 -> 原 ack 逻辑），板侧基线不变（表空，行为等价）。

**方法论教训**：用调试口读 RAM 得到的"运行期状态"必须先证明芯片在运行态——**运行期状态只能在 app 里读**。

### 下标约定：表按**外部中断号**索引（= CLIC ID − 16）

IDF 的权威口径：`components/riscv/interrupt.c` 里 `intr_get_item(mcause - RV_EXTERNAL_INT_OFFSET)`，
`RV_EXTERNAL_INT_OFFSET = 16`；ROM 分发器 `0x2f80193e` 的 `addi a0,a0,-16` 是同一约定，
`_set_isr(n, ...)` 的 `n` 也是外部号。所以 **CLIC 输入 25 对应表项 9**。

先前 `trapDispatch` 用 CLIC ID（25）直接查表——装了 handler 也永远查不到。已改为 `input - 16`；
`_set_intr` 写 CLIC ctrl 的寄存器索引也改成 `num + 16`，并补上触发类型 `trig [18:17]`（0=电平、1=上升沿）。

板侧复核：自旋锚定扫描与哨兵往返结果不变（除哨兵外全空），基线不变。

### `g_timer_func` 装上了、被调用 4096+ 次，自旋不变

`esp32s31.rom.pp.ld:377` 的 `g_timer_func = 0x2f07feb8` 在自旋期间读出来是 **`0x4003012e`**（blob 代码段），
即 ROM WiFi 的定时器回调指针。按外部号 9（= CLIC 输入 25）装进 ROM 表后：

```text
mtvt=0x0 mtvt2=0x0 g_timer_func=0x4003012e
installed g_timer_func at ext#9 (input 25)
romhandler calls=1024 fn=0x4003012e
romhandler calls=4096 fn=0x4003012e
irq-sample #11776 input=25 mepc=0x2f009206 mac=0x00fff000
```

**handler 确实被调用了 4096+ 次，`MAC_ST[15:13]` 仍是 `1`。** ⇒ "tick handler 从未运行"这个假设被**直接证伪**：
它现在会运行，卡点依旧。tick 不是阻塞项。

顺带：**CSR 0x308（mtvt2）在本核不存在**，读它会 `illegal instruction`（`mtval=0x308029f3` 正是
`csrr x19,0x308` 的编码）。

### 自旋的真实结构：写命令字，等硬件清位

反汇编 `0x2f009190`（唯一调用者 `0x2f005cc8`）：

```asm
2f009190: lw a5,-720(a4)      # g_mac_deinit_count++（0x2f07fd30）
2f0091ac: lw a5,[0x20104cac] ; srli 14 ; andi 1 ; sb -> 0x2f07fd2d   # 存 bit14
2f0091b8: lw a5,[0x20104cac] ; srli 13 ; andi 1 ; sb -> 0x2f07fd2c   # 存 bit13
2f0091c6: jal 0x2f00254e      # 谓词
2f0091d2: ... and 0xe000 ; bnez -> 循环                            # 等待 A：bits[15:13] 清零
2f0091ec: or a4,0xff1000 ; sw a4,[0x20104cac]                      # **写命令字**（置 bit12 + bits16..23）
2f0091fe: ... and 0xe000 ; bnez -> 循环                            # 等待 B：bits[15:13] 清零
```

**采样 PC（`0x2f009204`/`0x2f009206`）落在"等待 B"**。注意 `0x00FF1000` = **bit12 + bits16..23**，
**不含 13..15**：所以 `mac=0x00fff000` = 写位 ∪ 复位值 `{13,14,15}` —— **busy 位不是这条命令置的，
它们是复位值 `0xE000`，从没被清过**。

⇒ 这不是"任务不让出"，而是**硬件握手没完成**：blob 发命令（写位不含 busy 位），MAC 侧既没执行、
也没把复位以来一直为 1 的 busy 位清掉。

### `0x20104CAC` 是 **WiFi MAC 自己的寄存器**；复位与时钟都正常

按 IDF `soc/esp32s31/include/modem/reg_base.h`：`MODEM_BASE(0x20100000) + 0x4CAC`
= **`DR_REG_WIFI_MAC_BASE(0x20104000) + 0xCAC`**。所以 blob 写的是 MAC 寄存器，然后等它自己清位。

自旋期间读现场：

```text
rst_conf=0x00000000 (bit1 rst_wifimac=0) clk_conf1=0x0038e7ff icg=0x64646400
```

| 项                                  | 读数         | 判读                              |
| ----------------------------------- | ------------ | --------------------------------- |
| `modem_rst_conf` bit1 `rst_wifimac` | **0**        | MAC **不在复位里**（假设否掉）    |
| `CLK_CONF1`                         | `0x0038e7ff` | bits 0..10 + 13..15 + 19..21 全开 |
| `ICG`                               | `0x64646400` | 与 IDF 工作值一致                 |

**时钟与复位都不是解释。** 剩下的方向是这条命令自身的前置（MAC 的 AHB 时钟域 / enable 序列），
或 blob 期望某处状态由我们喂入——需要 IDF 在同一条命令前后的 `MAC+0xCAC` 逐位对照才能定位。

### 决定性现场：PP 任务已创建，MAC 自报 `rxing=1 txing=1` 且永不排空

```text
rst_conf=0x00000000 (bit9 rst_wifimac=0 bit8 rst_wifibb=0) clk_conf1=0x0038e7ff icg=0x64646400
pp_task_hdl=0x2f01ce60 deinit_count=1 rxing=1 txing=1
```

| 读数                       | 含义                                                          |
| -------------------------- | ------------------------------------------------------------- |
| `pp_task_hdl = 0x2f01ce60` | **PP 任务已创建**——"PP 任务没人跑"这个候选否掉                |
| `deinit_count = 1`         | 第一次进这条 deinit 等待                                      |
| `rxing = 1` / `txing = 1`  | 入口时 MAC_ST 的 **bit14（RX busy）/ bit13（TX busy）都是 1** |
| `MAC_ST = 0x00fff000`      | 命令字已写、MAC 自报 TX/RX 都在忙，**永不排空**               |

⇒ 自旋的语义：**deinit 路径在等 MAC 把 TX/RX 排空，而 MAC 自报一直忙**。卡点不在"谁清状态位"，
而在 **MAC 的 TX/RX 状态机本身没前进**——它以为自己在收/发，但没有东西推进它。

### 问题的真正位置在 **init**，不在 start

把两条时间线并排：

| 阶段        | IDF              | 我们                                            |
| ----------- | ---------------- | ----------------------------------------------- |
| init 前     | `0x0000E000`     | `0x0000E000`（探针 `irq-sample #0` 实测）       |
| **init 后** | **`0x00000000`** | **仍是 `0x0000E000`**（从没到过 0）             |
| start 中    | `0`              | 写命令字后 `0x00FFF000`，deinit 等它清 → 永远等 |

**IDF 的 `esp_wifi_init_internal` 会把 MAC 状态机推到 0（引擎就绪），我们的没有。** 于是 `esp_wifi_start`
走到 `mac_deinit()`（`0x2f005cc4`，函数体只有 `jal 0x2f009190`）时，等的是一个**从来没启动过**的 MAC 的
TX/RX 排空——自旋由此而来，与调度、中断、tick handler 都无关。

下一步的唯一目标：找出 IDF 在 init 期间把 `MAC+0xCAC` 的 bits[15:13] 清到 0 的那一步
（候选入口 `ic_mac_init` = `0x2f800d9c` -> thunk `0x2f817294` 与 `hal_mac_*` 系列）。

### `rst_wifimac` 脉冲实验：**不是机制**

bits 15:13 在 blob 里**没有软件清除路径**，所以 IDF init 后 `MAC_ST 0xE000 -> 0` 只能是**硬件副作用**，
复位脉冲是唯一候选。实测：

```text
pre-pulse  MAC_ST=0x0000e000 rst=0x00000000
post-pulse MAC_ST=0x0000e000 rst=0x00000000 en_bits=0
```

脉冲（`0x20109C10` bit9 置 1 → 延时 → 清 0）**没有改变 MAC_ST**。**复位排除。**

同时 `en_bits=0` 再次确认：**bits 17..19（使能对）在整个 init 期间从未被置起**——blob 里那三个
`or 0x000E0000` 站点（`0x40034d90`/`0x40035664`/`0x40035730`）**在我们的 init 路径上没有执行**。

### 方向明确：我们的 init 走了错误分支

`esp_wifi_init_internal` 返回 0，但内部**没走到 MAC 使能那一步**。这与"init 内部在 `.LANCHOR1`
之后的状态机检查上返回 258"是同一条线——MAC 使能恰恰排在它后面，**那个 258 分支很可能就是短路点**。

### 找到了使能路径的门：blob 全局结构 `0x2f013d30` 的 **+14**

MAC 使能函数在 `0x40034d1a`，开头就是门控：

```asm
40034d1e: lui s0,0x2f014 ; addi a5,s0,-720   # s0 = 0x2f013d30
40034d2c: lbu a4,289(a5)                      # +289
40034d36: bltu a5,a4, 0x40034d40              # 1 < a4 -> 检查 +15
40034d3a: lbu a5,14(s0) ; beqz -> 返回        # **+14 == 0 -> 直接返回**
40034d40: lbu a5,15(s0) ; bnez -> 返回        # +15 == 0 -> 返回
40034d90: or 0x000E0000                       # 置使能位（走到这里才会执行）
```

自旋点实测：`blob_g b1=0 b14=0 b15=1 b16=0 b27=0 b288=0 b289=1`

**判读（已用实验定案）：这个使能函数在我们的流程里一次都没被调用。**

- 成功路径标志全 0：`b16`（`0x40034d0e` 才写）、`b27`（`0x40034d7e`）、`b288`（`0x40034d84`）；
- **提前返回路径也没走过**：那条路在 `0x40034d46` 会 `sb zero,15(s0)` 清 `b15`，而实测 **`b15=1`**；
- 把 `b14` 强制置 1 提到 **init 之前**：`post-init ctx b14=1 b15=0 b16=0 b27=0 b288=0 mac=0x0000e000`
  —— 三个成功标志仍全 0。

⇒ **`b14=0` 是"没人调用"的结果，不是原因。**

### 调用链：调用者自己被 `ctx[15]` 挡住

`0x40034d1a` 全镜像**只有一个调用点**（`0x40035ec4`），调用者入口 `0x40035ea8`：

```asm
40035eb4: lbu a5,15(s0)                       # ctx[15]
40035ebe: beqz a5, 0x40035f10                 # ctx[15]==0 → 跳过
40035ec4: jal 0x40034d1a                       # 只有 ctx[15]!=0 才调
```

实测：**init 前 `b15=0`**（调用被跳过），**自旋时 `b15=1`**（门开了，但没人再调一次）。

⇒ 缺口是：**`ctx[15]` 变 1 之后没有人再次调用 `0x40035ea8`**。

### `0x40035ea8` 的两个调用点

| 调用点       | 上下文                                                                                                                              |
| ------------ | ----------------------------------------------------------------------------------------------------------------------------------- |
| `0x4002938c` | 一条 `jalr` 回调之后的收尾分支（`li a1,0` 后直接调用）——像是异步完成回调里再推一次状态                                              |
| `0x40044762` | **状态迁移函数**：`jal 0x40034c88` 后比较 `lbu a4,0(s4)` 与 `lbu a5,8(s0)`，**相等就跳过**；不等才 `jal 0x40035ea8(0x400443aa, a1)` |

所以使能能否发生取决于**状态机有没有走到那次迁移**。我们卡在 `esp_wifi_start` 内部的 deinit 自旋里，
状态机不会再推进——这就解释了"自旋时 `b15` 已是 1、使能却仍然没发生"。

**完整因果链（全部实测）**：

1. `esp_wifi_init_internal` 返回 0，但 `MAC_ST` 停在复位值 `0xE000`（IDF 的 init 后是 0）；
2. MAC 使能函数 `0x40034d1a` **从未被调用**；
3. 它唯一的调用者 `0x40035ea8` 被 `ctx[15]` 挡住，而 init 时 `b15=0`；
4. `b15` 在 start 阶段变 1，但此时已进入 deinit 自旋，**没人再调用 `0x40035ea8`**。

### 更上游的分歧点：blob 的回调槽 `0x2f011aa8` 从未被注册

```asm
40029366: lui  a5,0x2f012 ; addi a5,a5,-1484   # 0x2f011a34（blob 静态数据）
4002936e: lw   a5,116(a5)                      # *(u32*)0x2f011aa8  ← 回调槽
40029378: beqz a5, 0x4002938a                  # 为 0 → 走兜底
4002937e: jalr s0                              # 非 0 → 回调(0,0)
4002938c: jal  0x40035ea8                      # 兜底，被 ctx[15] 挡住
```

实测（init 前与自旋时各一次）：

```text
wifi-init-probe: pre-init ctx b14=0 b15=0 b288=0 cb_slot=0x0
blob cb_slot[0x2f011aa8]=0x0
```

**但注意：这很可能不是分歧点。** 镜像内对 `0x2f011aa8` **只有读、没有写**，而我们 init 前它就是 0
⇒ IDF 侧起点也是 0；若有 ROM 侧写者，它在我们这边同样会跑。所以 `cb_slot=0` 大概率是**两边的正常状态**，
走兜底是设计路径。它只解释"为什么走兜底"，不解释"为什么卡"。

**段归属已核对**：

```text
.iram_blobs  VMA=0x2f0000b0 SIZE=0x0000f5b0   → 到 0x2f00f660
.data        VMA=0x2f00f660 SIZE=0x00002270   → 到 0x2f0118d0
.bss         VMA=0x2f0118d0 SIZE=0x0000bca0   → 到 0x2f01d570
```

`0x2f011a34` / `0x2f011aa8` / `0x2f013d30` **都落在 `.bss`**——因为把 blob 的 `.o` 链进了自己的镜像，
它们的 `.bss` 被合并进我们的 `.bss`。**不是段重叠/别名问题**，地址语义可信。

### 命名尝试：链接后的 ELF 没有符号表

`riscv32-esp-elf-nm zig-out/bin/app.elf` → **0 个符号**（链接时 strip）。所以 `0x2f013d30` /
`0x2f011aa8` 这两个 blob 静态地址**没法从镜像里直接拿名字**；要命名只能按对象逐个分析
（`/tmp/blobobjs/*.o` 的段内符号 + 段内偏移 + 数据段基址），成本不低。

按价值排序，下一轮优先做**功能判定**而不是命名：在 IDF 侧读 `0x2f011aa8`（blob 静态段地址两侧一致），
非 0 就用那个指针查名字并反推注册路径；仍为 0 则说明分歧点在更早的 init 分支。

### "基址错位"假设：**重定位存在 ⇒ 无错位**

担心的是：blob 代码里那些硬编码绝对地址若打在我们自己的 `.bss` 上，就说明 `.iram_blobs` 加载基址偏了，
读到的"blob 自己的 ctx"其实是 app 内存残渣。

**已证伪**：`/tmp/blobobjs/*.o` 里带**重定位记录**——

```text
esf_buf.o   RELOCATION RECORDS:  00000000 R_RISCV_HI20 .LANCHOR0
hal_ampdu.o:                     00000102 R_RISCV_HI20 .LANCHOR0
hal_coex.o:                      00000004 R_RISCV_HI20 g_osi_funcs_p
```

blob 的静态数据引用是**符号 + 重定位**，由**我们的链接器**解析到最终地址；落在 `.bss`
（0x2f0118d0..0x2f01d570）是合并后的正确位置。`nm` 看不到名字是因为它们是 `.LANCHOR0` 一类的局部符号。

⇒ 段布局不是问题，`0x2f013d30` / `0x2f011aa8` 的读数可信。

### 支持性观察：自旋期间 CPU **从未**进入 blob 任务

采样器在自旋期间的上万次样本里，`mepc` 始终是 `0x2f009202`/`0x2f009204`/`0x2f009206`（deinit 等待循环），
**没有一次**落在 blob 任务代码上。也就是说 `esp_wifi_start` 把主上下文钉在这条循环里之后，
**blob 任务一次都没被调度**（我们的调度器是合作式的，这条循环不调任何 osi 钩子、不会让出）。

这给出与"init 没使能 MAC"并列、且不互斥的第二个解释：

| 解释                                                    | 预测                                                        |
| ------------------------------------------------------- | ----------------------------------------------------------- |
| **A. init 没使能 MAC**（已实测 `MAC_ST` 停在 `0xE000`） | IDF 的 init 后 `MAC_ST=0`，我们的没有 ⇒ 硬件不会自己排空    |
| **B. 合作式调度饿死 blob 任务**                         | 即使使能了，状态机也要 blob 任务推进；这条循环不让出 ⇒ 死锁 |

A 有直接证据；B 是结构性风险（IDF 用 FreeRTOS 抢占，不存在此问题）。**先解决 A，再验证 B 是否仍存在。**

### `ctx[15]` 的时间线：**init 期间就翻到 1**，但使能仍未发生

| 样本              | `mepc`       | `mac`        | `ctx15` | `en`(bits17..19) |
| ----------------- | ------------ | ------------ | ------- | ---------------- |
| `#0`（早期 init） | `0x4004a9a2` | `0x0000e000` | 0       | 0                |
| `#63`             | `0x2f83efd2` | `0x0000e000` | 0       | 0                |
| **`#512`**        | `0x2f83efda` | `0x0000e000` | **1**   | 0                |
| `#11776`（自旋）  | `0x2f009206` | `0x00fff000` | 1       | 7                |

两条要点：

1. **`ctx15` 在 init 期间（~#512）就变成 1**——"init 时 b15=0 导致调用被跳过"只对**更早的**那次调用成立；
   b15 变 1 之后，使能函数**依然没被调用**（`b288` 自旋时仍是 0）。
2. **自旋时的 `en=7` 不能当作"使能发生过"的证据**：deinit 的命令字 `or 0xff1000` 本身就覆盖 bits 16..23
   （含 17..19），区分不了"使能函数置的"和"命令字置的"。

⇒ 缺口更精确了：**b15 已经是 1，但没有任何代码再调用 `0x40035ea8`**。

### `0x40035ea8` 的完整语义（返回码）

```asm
40035eb4: lbu a5,15(s0) ; beqz a5, 0x40035f10   # ctx[15]==0 → li a0,2 ; 返回 2
40035ec4: jal 0x40034d1a                         # **MAC 使能**
40035ec8: lbu a5,14(s0) ; beqz → 返回 0          # ctx[14]==0 → 返回 0
40035ee6: li a0,1                                # 走完 → 返回 1
```

| 返回  | 条件                                     |
| ----- | ---------------------------------------- |
| **2** | `ctx[15]==0`（未就绪），**根本不调使能** |
| 0     | `ctx[14]==0`                             |
| 1     | 走完（使能已执行）                       |

**判定"在 `ctx[15]=1` 之后没被调用过"的硬证据**（不是靠 `b288`）：

使能函数 `0x40034d1a` 在 `ctx[14]==0` 时会走 `0x40034d46: sb zero,15(s0)`——**把 `ctx[15]` 清零**。
实测自旋时 `ctx[15]=1` 且 `ctx[14]=0` ⇒ **若 wrapper 在 `ctx[15]` 变 1 之后被调用过，`ctx[15]` 必然已被清成 0**。

**判决实验**：在 `esp_wifi_init_internal` **之前**把 `ctx[15]` 置 1：

```text
pre-init  ctx b14=0 b15=0 b288=0 cb_slot=0x0
post-init ctx b14=0 b15=1 b16=0 b27=0 b288=0 b289=0 mac=0x0000e000
```

`b16`/`b27`/`b288` 仍全 0、`MAC_ST` 仍是复位值 ⇒ **即使把门打开，init 期间也没有任何代码调用 wrapper**。

⇒ 缺口最终锁定：**`0x40035ea8` 在我们整个流程里根本没有调用者被执行**。最自洽的解释是：
触发源在 blob 任务/状态机里，而它在我们这儿没被调度。

### 泵任务实验：**8 轮全无变化**——任务阻塞在等一条永远不来的消息

在 `esp_wifi_start` 之前对 blob 任务做 8 轮"跑到阻塞为止"：

```text
pump round 0 before: b14=0 b15=1 b16=0 b27=0 b288=0 mac=0x0000e000
pump round 0 after:  b14=0 b15=1 b16=0 b27=0 b288=0 mac=0x0000e000
...（8 轮全部一模一样）
```

**没有任何推进。** 说明任务不是"没被调度"，而是**调度了也没事可做**——它阻塞在 `queue_recv` 上，
而**那条本该唤醒它的消息从来没被投递**。

**限定**：这 8 轮都在 `esp_wifi_start` **之前**，只证明"**那个时刻**任务无事可做"；**自旋期间**
（主上下文被钉在 deinit 循环里）的并发性**尚未验证**。所以"合作式调度饿死任务"这条**不能算已否**，
只是尚未被证实。

### `ppTask` 不能直接调：它是任务体（死循环）

从 trap 里调一次 `ppTask`（`0x2f800fc0`）：

```text
ppTask: calling once from trap (mepc=0x2f009206)
（"ppTask: returned" 永不打印；采样在 #512 后停止）
```

⇒ **它是任务入口（不返回）**，不能直接 `call`。

**给它自己的栈后能正常让出，但 16 轮泵也不推进**：

```text
ppTask pump 0:  b14=0 b15=1 b16=1 b288=0 mac=0x0000e000
ppTask pump 4:  b14=0 b15=1 b16=1 b288=0 mac=0x0000e000
ppTask pump 8:  b14=0 b15=1 b16=1 b288=0 mac=0x0000e000
ppTask pump 12: b14=0 b15=1 b16=1 b288=0 mac=0x0000e000
```

`sched.initContext(&pp_ctx, &pp_stack, ppTask, null)` + `swapContext` 能进入并正常让出，说明"给栈 + 切换"
这条路通；但**状态机不推进**——`b288` 仍 0、`MAC_ST` 不变。已回滚，基线恢复。

### 队列计数：泵期间 `queue_recv` 调用数不变（读数要正确解读）

给 `calls` 加了 `queue_recv`/`queue_send` 计数后：

```text
pump round 0 before: ... recv=5 send=4 delay=1
pump round 0 after:  ... recv=5 send=4 delay=1
...（8 轮全部一样）
```

**注意**：计数是**每次调用**自增，而阻塞等待循环在 `q.recv(...)` **内部**，所以"计数不变"**不能**推出
"任务没运行"。结合"每轮泵都会返回"这一事实，更合理的读法是：**任务每轮都在阻塞循环里转到
`idle_spin_limit`(64) 次上限、没拿到消息、然后让出返回** ⇒ 仍然指向**"没有人投递那条消息"**。

### 任务创建这条缝：只有 **1 个**任务，且 blob **要求**它成功

| 观察                                 | 结果                                                                            |
| ------------------------------------ | ------------------------------------------------------------------------------- |
| `tasks recorded=1`                   | blob 只通过 `_task_create` 建了**一个**任务（entry `0x2f00d70a`），探针已在跑它 |
| 让 `_task_create` 返回 **0(pdFAIL)** | `esp_wifi_init_internal` **rc=257**（`ESP_ERR_NO_MEM`）                         |

⇒ 两个结论：

1. **没有"被漏掉的第二个任务"**——只有那一个，我们已经在跑；
2. blob **要求建任务成功**，没有"失败则就地同步执行"的回退，所以这条捷径不通（已回滚，基线恢复 `rc=0`）。

### 软件定时器：固件里**从未接过** `serviceTimers()`——但 blob 也**从未 arm**

先修了一个真实缺口：`serviceTimers()` 此前**只在 host tests 里被调用**，固件里没有任何让出点推进它
⇒ blob 注册的定时器永不到期。已在 `idleHook` 里接上。

但接上之后实测：

```text
timers fires=0 armed=0
```

| 钩子                             | 次数   |
| -------------------------------- | ------ |
| `timer_setfn`                    | **14** |
| `timer_disarm`                   | **7**  |
| **`timer_arm` / `timer_arm_us`** | **0**  |

⇒ blob 在 init 期间**只注册回调、随后 disarm，从未 arm 过任何定时器**。

**判决实验：人为上膛 + fire 全部 14 个回调**（`forceArmAll()` 设"立即到期、一次性"，由 trap 里新增的
`serviceTimers()` 钩子走**真实路径** fire）：

```text
wifi-init-probe: forceArmAll armed=14
trace timer_fire × 14
timers fires=14 armed=0
irq-sample #11776 input=25 mepc=0x2f009206 mac=0x00fff000   ← 自旋不变
```

⇒ **定时器路径已被实测否掉**：14 个回调全部 fire 过，状态机不推进、`MAC_ST` 不变。

`serviceTimers()` 在 **trap 的 input-25 分支**里接线（自旋期间没有让出点，只有 tick 在跑），保留。

### ⚠ 方法论更正：blob 的静态地址**在两个构建里并不相同**

本来打算"两边 dump `0x2f013d30` 起 512 字节再 diff"。IDF 侧读出来是**全 0**（512 字节、非零行 0 条），
而我们这边同一地址是 `b14=0 b15=1 b289=1` 等非零值。

⇒ **同一个地址在两个构建里指的不是同一个东西**：我们把自己的 blob `.o` 链进镜像，它的 `.data/.bss`
落在**我们的链接器**分配的位置；IDF 构建里布局不同，`0x2f013d30` 在那边是**没被用到的零 RAM**。

**结论（重要）**：跨构建**不能**按地址对比 blob 的静态数据；能对比的只有**硬件寄存器**
（`MAC_ST`、`CLK_CONF1`、`ICG` 等）与 **ROM 表**（ROM 地址两边一致）。

### IDF 侧 ROM 表读数：**entry 9 也是空的**

在 IDF 的 `wifi_init.c` 里于 `esp_wifi_init_internal` 之后扫 ROM 表（`0x2f07f070`，32 项）：

```text
ROMTBL[01] fn=0x00000020  ROMTBL[08] fn=0x400548c4  ROMTBL[10] fn=0x00000020
ROMTBL[17] fn=0x400548b4  ROMTBL[19] fn=0x00000020  ROMTBL[22] fn=0x2f01af18
ROMTBL[26] fn=0x400548a4  ROMTBL[28] fn=0x00000018  ROMTBL[29] fn=0x2f07afc4
ROMTBL[31] fn=0x2f07f14c
ROMTBL-scan done (entry9 fn=0x00000000 arg=0x00000000)     ← **entry 9 空**
ROMGLOB g_timer_func=0x400414e4 pp_task_hdl=0x2f07ec20 mac_st=0x00000000
```

⇒ **"IDF 把 Wi-Fi tick handler 装在 ROM 表 entry 9"被否掉**——两边 entry 9 都是空的，ROM 表不是它的存放处。
（`0x00000020`/`0x00000018` 显然不是函数指针，说明该段在 IDF 上下文里也混着别的数据。）

`g_timer_func` / `pp_task_hdl` 两边不同，是因为**两边链接的是不同的 blob 构建**，这类内部指针不能跨构建对比。
仍可跨构建对比的硬事实只有：**IDF 的 init 把 `MAC_ST` 清成 0，我们的没有**。

### IDF 应用侧 handler 表插桩：只看到 `int_no=2/3`，且打印会把启动搞崩

在 IDF 的 `components/riscv/interrupt.c` 的 `intr_handler_set()` 里加 `printf`：

```text
APPTBL set int_no=2 fn=0x2f00034c arg=0
APPTBL set int_no=3 fn=0x2f0038ae arg=0x2f01cb38
（随后 abort() at PC 0x2f002bab，早于 esp_wifi_init）
```

1. **IDF 早期只注册了外部号 2 与 3 两个 handler**（CLIC 18/19），**没有 9**（= CLIC 25）
   ⇒ 至少在 `esp_wifi_init` 之前，IDF 也没有为 input 25 装 handler。
2. **插桩本身破坏启动**（`printf` 在该路径不安全 → `abort()`），拿不到完整清单。已回滚。

**方法论**：不要在 `intr_handler_set` 这类会被早期/中断上下文调用的函数里 `printf`；
要枚举表项，应在初始化完成后遍历 `s_intr_handlers`（需在同一编译单元里加导出函数）。

### `wifi_init_config_t` 逐字段对照：**完全一致**

IDF 侧在 `esp_wifi_init_internal` 之前逐字段打印：

```text
INITCFG srx=10 drx=32 txtype=1 stx=0 dtx=32 rxmtype=0 rxmn=5 cachetx=0 csi=0
INITCFG ampdu_rx=1 ampdu_tx=1 amsdu_tx=0 nvs=1 nano=0 rx_ba_win=6 core=0 beacon=752 sbuf=32
INITCFG feature_caps=0x1a1 sta_pm=1 espnow=7 hetb=3 dumpsig=0 priv=0 rmac=0 magic=0x1f2f3f4f
```

与我们 `init_config.zig` **逐项相同**（含 `magic=0x1F2F3F4F`）⇒ **配置字段不是差异**。

### 顺带：S31 上 `esp_wifi_bt_power_domain_on()` 是**空操作**

S31 头文件定义了 `SOC_PM_SUPPORT_MODEM_PD`，但**没有** `SOC_PM_MODEM_PD_BY_SW`，也没有
`SYSCON_WIFI_RST_EN_REG` / `MODEM_RESET_FIELD_WHEN_PU` ⇒ 该函数体（清 FORCE_PD → modem 复位脉冲 →
清 FORCE_ISO）**在 S31 上被编译掉**。与二分结论一致（它不清 `MAC_ST`）。

### NVS 轨迹：blob 读 108 字节的键，返回 `0x1102`（NOT_FOUND）

```text
nvs get_blob calls=15 last_want=108 last_rc=4354
```

`4354 = 0x1102` = **`ESP_ERR_NVS_NOT_FOUND`**（不是长度错误）⇒ 该键在全新 NVS 里本就不存在，
IDF 在同样空白的 NVS 上也会得到同一返回码 ⇒ **不是分歧点**。

顺带修了一个真实隐患：`nvs_ram.max_blob` 原来是 **64**，而 `esp_phy_calibration_data_t` 是 **1904 字节**
——PHY 校准数据**根本存不下**。已提到 **2048**，`max_slots` 从 32 降到 8（静态 16 KiB）。
改完重测自旋**不变**，所以它不是当前卡点，但这个容量 bug 是真实存在的。

### `clk_conf_power_st`（+0x0C）**就是**逐域 ICG 控制寄存器

IDF 的 `modem_clock_hal_set_clock_domain_icg_bitmap()` 逐域落到 `hw->clk_conf_power_st.clk_*_st_map`
（`modem_syscon_ll.h:227-272`）：

| 域           | 字段（+0x0C 的 nibble） |
| ------------ | ----------------------- |
| MODEM_APB    | bits 31:28              |
| MODEM_PERIPH | bits 27:24              |
| **WIFI**     | bits 23:20              |
| BT           | bits 19:16              |
| **FE**       | bits 15:12              |
| IEEE802154   | bits 11:8               |

IDF 的初始化（`modem_clock.c:121`）是**逐域**：`new = icg_config[domain] | 当前该域字段`，S31 端口里
`icg_config` = `ICG_NOGATING_ACTIVE|ICG_NOGATING_MODEM`（`BIT(2)|BIT(1)` = **6**）或只有 `ACTIVE`（**4**）
⇒ **这正好解释 IDF 的 `0x64646400`**（wifi/fe/modem_apb = 6，其余 = 4）。

⇒ `+0x0C` **是可写的逐域 ICG 控制**，不是只读状态。我们写 `0x64646400` 不生效需单独查
（时机：modem APB 时钟未开，或写后被别的初始化覆盖）。这与"MAC 域没真正上电"是同一件事的两面。

### S31 上两个"IDF 包装步骤"都是编译期空操作

| 步骤                                             | 守卫宏                                | S31                           | 结论   |
| ------------------------------------------------ | ------------------------------------- | ----------------------------- | ------ |
| `esp_wifi_bt_power_domain_on()` 函数体           | `SOC_PM_MODEM_PD_BY_SW`               | **未定义**                    | 空操作 |
| `esp_clk_tree_enable_src(SOC_MOD_CLK_MODEM_APB)` | `SOC_CLOCK_TREE_MANAGEMENT_SUPPORTED` | **未定义**（只有 esp32c5 有） | 空操作 |

⇒ IDF 在 S31 上不会通过"电源域上电"或"时钟树管理"动 modem 时钟；它能做的只有
`modem_clock_module_icg_map_init_all()`（逐域 ICG）+ `modem_clock_device_control()`（CLK_CONF1 依赖位）+ 把控制权交给 blob。

⇒ "写 `0x64646400` 读回 0"的候选缩小到**写时机/顺序**或**值不被接受**，不是"少开某个时钟源"。

⚠ 因此 **"复位脉冲不是机制"这条标为待重验**：它建立在"对 `MODEM_SYSCON` 的写能生效"这一未验证前提上。

### `+0x0C` 可写 + 逐域 ICG map 实验：写成功、与 IDF 一致，但 `MAC_ST` 仍未清

先纠正一个长期误读：此前"写 `0x64646400` 读回 0"其实是**写 `+0x08`（force_on）、读 `+0x0C`（power_st）**
——两个不同寄存器，证明不了 `+0x0C` 写不进去。

自测（对 `+0x0C` 的 wifi nibble 写 6）：

```text
POWER_ST write test before=0x00000000 after=0x00600000 wifi_nibble=6   ← 可写
```

再照 IDF 的 `modem_clock_module_icg_map_init_all()` 写整张表（apb=6 peri=4 wifi=6 bt=4 fe=6 zb=4）：

```text
ICG map before=0x00000000 after=0x64646400        ← 与 IDF 实测值完全一致
post-init ctx ... mac=0x0000e000                   ← 仍然没清
irq-sample #11776 ... mepc=0x2f009206              ← 自旋不变
```

⇒ **ICG 位图不是缺失的那一步**（至少单独不是）。已回滚该写入。

### LPCON 逐域 ICG：写成功、与 IDF 一致，`MAC_ST` 仍未清 ⇒ **ICG 侧彻底排除**

先纠正寄存器偏移：LPCON 的 `clk_conf_power_st` 在 **`LPCON_BASE + 0x20`**
（`modem_lpcon_reg.h:198`），字段 `wifipwr=[19:16]` / `coex=[23:20]` / `i2c_mst=[27:24]` / `lp_apb=[31:28]`；
我们一直写的 **`+0x18` 是 `MODEM_LPCON_CLK_CONF_REG`**（时钟配置），**从来不是 ICG 图**。

写 `+0x20 = 0x66660000`（四域各 6）：

```text
LPCON ICG +0x20 before=0x00000000 after=0x66660000 (wifipwr=6)
LPCON +0x18 = 0x00000004          ← 我们以前写的是它
post-init ctx ... mac=0x0000e000   ← 仍然没清
```

⇒ 现在 **SYSCON(+0x0C = 0x64646400) 与 LPCON(+0x20 = 0x66660000) 两侧 ICG 都与 IDF 对齐**，`MAC_ST` 依旧停在复位值
⇒ **ICG 逐域门控不是缺失的那一步**（彻底排除）。已回滚。

### `_phy_enable` 补齐 IDF 第三步（`set_bb_wdg`）：**无变化**

IDF 的 `esp_phy_enable_wrapper` 是三步：

```c
esp_phy_enable(PHY_MODEM_WIFI);
phy_wifi_enable_set(1);
// disable bb idle check(max: 139ms) for temporary to avoid unexpected RXTXPANIC
set_bb_wdg(true, false, 0x18, 0xaa, false, false, false);
```

我们此前只做第②步，已补第③步（`set_bb_wdg` 在已链接的 `libphy.a` 里）：

```text
post-init ctx ... mac=0x0000e000      ← 仍然没清
irq-sample #11776 ... mepc=0x2f009206 ← 自旋不变
```

⇒ **BB 看门狗不是缺失的那一步**（单独补上无效）。改动保留（与 IDF 一致）。

> 第①步 `esp_phy_enable(PHY_MODEM_WIFI)` 是 IDF 的 C 层函数（含 NVS 校准加载），我们走自己的
> `register_chipv7_phy` 路径——这一条的等价性仍未逐项验证。

### `_phy_enable` 还差 IDF 的第①步：`modem_clock_module_enable(PERIPH_PHY_MODULE)`

IDF 的 `esp_phy_enable()`（`phy_init.c:324`）在 `phy_get_modem_flag()==0` 时做：

```c
esp_phy_common_clock_enable();   // = wifi_bt_common_module_enable()
phy_module_enable();             // = modem_clock_module_enable(PERIPH_PHY_MODULE)
if (!s_is_phy_calibrated) esp_phy_load_cal_and_init();
```

在 `SOC_MODEM_CLOCK_IS_INDEPENDENT = 1` 的 S31 上，`wifi_bt_common_module_enable()` 就是
`modem_clock_module_enable(PERIPH_PHY_MODULE)`（`periph_ctrl.c:98`）。

其时钟依赖（`port/esp32s31/modem_clock_impl.c:20`）：

```c
#define PHY_CLOCK_DEPS  ( MODEM_CLOCKS(MODEM_ADC_COMMON_FE, MODEM_PRIVATE_FE, SOC_PLL_SOURCE_CG) | I2C_ANA_MST_CLOCK_DEPS )
```

⇒ **我们的 `_phy_enable` 从来没有打开 `MODEM_ADC_COMMON_FE` / `MODEM_PRIVATE_FE` / `I2C_ANA_MST`**
（只写了 CLK_CONF1 的 fe/wifibb 位与 ICG 图）。这是 `_phy_enable` 里唯一还没对齐的部分。

### `_phy_enable` 的时钟依赖核对：**已全部覆盖**

| 依赖                  | IDF 落点                                                               | 我们                             |
| --------------------- | ---------------------------------------------------------------------- | -------------------------------- |
| `MODEM_ADC_COMMON_FE` | CLK_CONF1 `fe_apb`(15) + `fe_80m`(13)                                  | ✅                               |
| `MODEM_PRIVATE_FE`    | CLK_CONF1 `fe_160m`(14) + `fe_dac`(21) + `fe_pwdet`(19) + `fe_adc`(20) | ✅                               |
| `SOC_PLL_SOURCE_CG`   | `HP_SYS_CLKRST.modem_conf = 0x3d`                                      | ✅                               |
| `I2C_ANA_MST`         | `MODEM_LPCON.clk_conf.clk_i2c_mst_en`（+0x18 **bit2**）                | ✅（我们写 0x4→0x7 含 bit0/1/2） |

⇒ **`_phy_enable` 的时钟依赖已与 IDF 对齐**，不是缺失的那一步。

### 软件面已对齐清单

config、ICG（SYSCON+LPCON）、CLK_CONF1/依赖位、`phy_wifi_enable_set`、`set_bb_wdg`、
`register_chipv7_phy`（FULL）、中断注册、任务、定时器 —— 全部对齐，而 **`esp_wifi_init_internal` 依旧不清 `MAC_ST`**。

⇒ 剩余空间只剩两种：① blob 内部某个我们喂的**数据**（NVS 的 108 字节键在两边都是 NOT_FOUND，已排除）；
② **硬件面**（PHY/RF 的真实就绪状态）。这与路线图 R3.2「需要真实 AP / 真 RF」一致。

### 补上 `SOC_PLL_SOURCE_CG`（`modem_conf = 0x3d`）：**无变化**

`PHY_CLOCK_DEPS` 四项里唯一没写的是 `SOC_PLL_SOURCE_CG`
（`modem_clock_hal.c:125`：`HP_SYS_CLKRST.modem_conf.val = enable ? 0x3d : 0x25`）。补上后：

```text
post-init ctx ... mac=0x0000e000      ← 仍然没清
irq-sample #11776 ... mepc=0x2f009206 ← 自旋不变
```

⇒ **PHY 时钟依赖不是缺失的那一步**（四项现已全覆盖）。改动保留。

### 仍未做：**通用 osi 钩子的语义对拍**

此前只对拍了"哪些钩子被调用"，**没有逐项比对语义**。已发现一处明确差异：

| 钩子                                            | IDF（FreeRTOS）                                     | 我们                                                |
| ----------------------------------------------- | --------------------------------------------------- | --------------------------------------------------- |
| `_queue_recv(q, item, OSI_FUNCS_TIME_BLOCKING)` | `xQueueReceive(..., portMAX_DELAY)` —— **无限阻塞** | 有界自旋（`idle_spin_limit`=64 次让出）后**返回 0** |

这类差异（超时单位 tick vs ms/us、返回码 `pdPASS`/`pdFAIL` vs 0/1、阻塞语义）**可能在 MAC 使能之前
就让 `init_internal` 走到不同分支**。下一步对拍 `queue_*` / `semphr_*` / `mutex_*` / `malloc*` 四族。

### 队列阻塞语义：上限 64 → 20000，**无变化**

```text
post-init ctx ... mac=0x0000e000      ← 仍然没清
irq-sample #11776 ... mepc=0x2f009202 ← 自旋不变
```

⇒ **"有界自旋 vs 无限阻塞"不是缺失的那一步**（上限放大 300 倍仍无变化）。

顺带核对了一条**曾被怀疑的返回码**：FreeRTOS 的 `xQueueReceive()` 返回 **`pdTRUE`(1)/`pdFALSE`(0)**，
**不是拷贝字节数**（`freertos/queue.h` 文档注释原文）⇒ 我们成功时 `return 1` **本来就是对的**。
（曾有建议改成 `return self.item_size`，核对后**否决**——改了反而引入 bug。）

真正的差异只剩：IDF 用 `portMAX_DELAY`（永不返回 0），我们是有限上限后返回 0。要真做到"无限阻塞"，
阻塞点必须**切回 main 上下文**，而那又要求从 trap 的 tick 里驱动泵——两件事需配套。

### 队列句柄核对：`queue_send` 与 `queue_recv` **是同一个队列**（`0x2f021300`）

"任务在等一条永远不来的消息"这个说法需要修正。实测：

```text
trace queue_send a0=0x2f021300 a1=0x00000006   × 5
trace queue_recv a0=0x2f021300 a1=0xffffffff   × 4~5
```

**收发用的是同一个句柄 `0x2f021300`** ⇒ 队列 shim **没有句柄错配**，消息**确实投到了**任务等的那个队列
（`a1=6` 是载荷首字，不是指针）。

⇒ "blob 任务收不到消息"这条**要改**：消息**被投递过**，任务也**调用了接收**。剩下的解释是**时序或消费后处理**。

⇒ 下一步：在 `shellQueueRecv` 命中数据时打点（记录取到的载荷首字），与那 5 次 `a1=6` 对账——
能对上 ⇒ 消息确实被消费，问题在消费之后；对不上 ⇒ 消息在队列里丢了（容量/覆盖 bug）。

### ⚠ 未解异常：`queue_send` 之后 `queue_recv` 仍读到 `count=0`

```text
307: trace queue_send a0=0x2f021300 a1=0x00000006     ← 载荷首字 = 6
313: trace queue_recv a0=0x2f021300 a1=0xffffffff
314: trace recv_probe a0=0x00000000 a1=0x00000008     ← **count=0，item_size=8**
```

同一条队列、send 在前、recv 在后，recv 却看到队列为空。代码上 `shellQueueSend` 传的
`bytes[0..q.item_size]` 长度必然等于 `item_size`，尺寸检查必然通过 ⇒ `count` 应当变成 1，实测为 0。
`unwrapQueue` 的两条路径（wrapper 首字 → inner / 直接是 inner）都已核对，都返回同一对象。

⇒ **已解决**：加了 `send_ok`/`recv_ok`/`last_recv_count` 计数器后读出
`send_ok=5 recv_ok=5 last_recv_count=1` ⇒ **5 发 5 收，队列通路完全正常**。
`recv_probe` 只记录**前 6 次** recv 的 `count`，而那几次发生在 send **之前**——所以那条"异常"是误读。

**追加**：尝试在 `Queue.send` 成功分支用 `note(17, …)` 打点，但**插错了 `hook_ids` 的位置**——该数组的
**下标就是 note id**，中间插入会把之后所有 id 移位，打印出来的是错位值（实测 `a0=0x64646400`）。已回滚。

**教训**：`hook_ids` 按 id 索引，新增条目**必须追加到末尾**并同步 `note_id_max`。

### ★★ IDF 侧消息流对拍：**与我们完全相同**（`QS type=6`）

给 IDF 的 `esp_adapter.c` 加 `QS`/`QR` 打印，并在 `wifi_init.c` 的 init 前后加 `HOOKTRACE begin/end`：

```text
HOOKTRACE begin
QR queue=0x2f07e504
QS queue=0x2f07e504 type=6
QR queue=0x2f07e504
QS queue=0x2f07e504 type=6
...（重复）
HOOKTRACE end
```

**IDF 在 init 期间也是在同一队列上反复投递 `type=6`**，与我们那 5 条 `type=6` **完全一致**
（队列指针不同只是跨构建地址差异）。

⇒ **消息流不是分歧点**（彻底排除）：消息类型、顺序、收发配对都相同。

⇒ 分歧只能落在**消息处理之后**：同一个 `type=6`，IDF 的处理器推进了状态机、我们的没有 ——
即处理器读写的**某个状态**或它调用的**某个钩子**不同。

### ★★ IDF 钩子计数对拍（init 窗口内）：**我们多调了 `_wifi_reset_mac`**

```text
IDFCNT qsend=1 qrecv=2 clken=1 rstmac=0
```

| 钩子                  | IDF   | 我们  | 差异                                   |
| --------------------- | ----- | ----- | -------------------------------------- |
| `_queue_send`         | 1     | 5     | 我们多 4 次（窗口边界可能不同）        |
| `_queue_recv`         | 2     | 4~5   | 同上                                   |
| `_wifi_clock_enable`  | 1     | 2     | 我们多 1 次                            |
| **`_wifi_reset_mac`** | **0** | **1** | **IDF 在 init 里根本不调它，我们调了** |

**⚠ 更正**：上一版把"IDF 的 **init 窗口**计数"与"我们**整个运行期**的计数"直接比，**口径不同**。
加了 init 窗口快照后，同口径结果是：

```text
我们的 INITWIN: qsend=1 qrecv=0 rstmac=0 clken=0
IDF 的 IDFCNT : qsend=1 qrecv=2 rstmac=0 clken=1
```

| 钩子                     | IDF（init 窗口） | 我们（init 窗口） | 判读                                               |
| ------------------------ | ---------------- | ----------------- | -------------------------------------------------- |
| `_queue_send`            | 1                | **1**             | ✅ 一致                                            |
| `_wifi_reset_mac`        | 0                | **0**             | ✅ 一致（**此前的"差异"是窗口假象**）              |
| `_queue_recv`            | 2                | **0**             | 差异（窗口边界/任务是否在窗口内跑）                |
| **`_wifi_clock_enable`** | **1**            | **0**             | **真差异：IDF 在 init 里开了 WiFi 时钟，我们没开** |

⇒ **目前唯一同口径下的行为差异**：**IDF 的 init 会调用 `_wifi_clock_enable` 一次，我们的 init 没有**。
（我们的 `wifi_clk_en` 共 2 次，都在 init 之外。）

⇒ 既然 blob 是同一份，"init 里不调它"说明**我们的 init 在更早处走了不同分支**，或那次调用被某个钩子返回值挡掉了。

### tick 驱动的任务泵：**在 init 期间会 panic**（`mepc=0xffffffa0`）

把泵挂到 trap 的 input-25 分支（带重入保护）、从 `sched.start` 后就武装：

```text
panic: exception code=1 (instruction access fault)
panic: mepc=0xffffffa0 mtval=0xffffffa0
panic: ra=0xffffffa0 a0=0x2f014bb4 a1=0x2f014ba8
（采样在 #512 就停了）
```

⇒ **任务在 init 阶段还不能被泵**：上下文尚未初始化到"可安全恢复"的状态，在 ISR 里 `swapContext` 会崩。
已回滚，基线恢复。

**正确做法**：泵的开关要放到 **`esp_wifi_init_internal` 返回之后**（即 start/自旋期间）——那才是 IDF 里
blob 任务与 `esp_wifi_start` 真正并发的时间窗。**这条还没试**。

### 更正：init 期间**已经有**合作式任务切换（`swap#1..#8`）

此前推断"init 期间没有并发"。查日志否掉了：`idleHook` 里本来就有双向 `swapContext`
（`in_task` 时切回 main、否则切到 task），实测 init 期间就在来回切：

```text
swap#1 in_task=true  hooks=150
swap#2 in_task=false hooks=158
swap#3 in_task=true  hooks=162
...
```

⇒ **"init 期间没有并发"不成立**：blob 任务在 init 的每个阻塞点都被切进去运行过。

⇒ init 窗口 `qrecv=0`（IDF 是 2）的差异**不是"任务没被调度"**，而是**任务跑起来后没有去 `queue_recv`**
——即任务在 init 期间走的分支与 IDF 不同。问题因此收窄到"**任务运行时的分支决策**"。

### 判决：真阻塞 + 泵 PP worker = **活锁**

IDF 的 `xSemaphoreTake(sem, portMAX_DELAY)` 是**真等到被 give**。我们把 `Semphr.take` 的无限阻塞改成
近似无限（上限 2,000,000 次让出），同时把 **ROM 的 PP worker** 挂到自己的栈、从 tick 里泵：

```text
idle_calls=16000 in_task=false hooks=17
idle_calls=17000 in_task=false hooks=17
idle_calls=18000 in_task=false hooks=17
idle_calls=19000 in_task=false hooks=17
idle_calls=20000 in_task=false hooks=17
idle budget exhausted (20001), halting
```

**`hooks` 从 17 起冻结，`idle_calls` 一路涨到上限** —— 正是旧注释描述过的活锁。

⇒ **实验直接证明的只是**：在 init 期间泵 blob 任务与 PP worker，**blob 的等待都没有被满足**；
而且 **`hooks` 冻结在 17** ⇒ **泵 PP worker 的整个过程里，它一次 osi 钩子都没调用**。

⇒ 更准确的说法：**PP worker 仍可能是那个生产者，只是它自己卡在某个前置条件上**
（`hooks 17 → 17` 说明它没做任何 osi 动作，多半在等某个事件/条件）。
"泵它没效果"只排除了"泵一下就能推进"，**没有**排除"它才是生产者"。

⇒ 下一步：泵前后各读一次 `event_count` 把"17 → 17"变成显式证据，再查**它在等什么**
（最可能仍是 PHY/RF 就绪——我们从未真正完成过标定）。

⇒ 这也解释了为什么"有界让出"是必要的。两条都已回滚，基线恢复。

### 自旋期间的 tick 泵：**不再 panic，但无任何推进**

上一轮的 tick 泵 panic（`mepc=0xffffffa0`）纯粹是**武装时机**问题——那时泵在 `sched.start` 后就生效，
会在 **init 期间**切进尚未就绪的任务上下文。把武装改到 **`esp_wifi_init_internal` 返回之后**：

```text
INITWIN qsend=1 qrecv=0 rstmac=0 clken=0
post-init ctx ... mac=0x0000e000
queue send_ok=5 recv_ok=5 last_recv_count=1
irq-sample #11776 ... mepc=0x2f009206
panic 0
```

⇒ **不再崩溃**（武装顺序确实修好了），但**自旋期间从 tick 泵 blob 任务没有任何推进**。

⇒ 至此"泵"这条线全部走完：主上下文 8/16 轮、tick 泵（init 期崩、自旋期无效果）、真阻塞+PP worker（活锁）。
**唯一的正面结论**：**泵本身不是解法** —— 缺的是被泵者需要的前置条件。

### ★ ROM 侧反汇编：`ppTask` 的第一条动作是 `_semphr_give(s_pp_task_create_sem)`

`ppTask`（`0x2f800fc0`）是**跳板**（`j 0x2f831f9e`），真体在 `0x2f831f9e`：

```asm
2f831fa6: lw   a5,-188(s0)      # osi_funcs 基址（0x2f07ff44）
2f831fae: lw   a0,-236(a4)      # a0 = *(0x2f07ff14) = s_pp_task_create_sem
2f831fb2: lw   a5,64(a5)        # osi_funcs[16]
2f831fd2: jalr a5               # ← 第一条动作
```

`osi.zig` 第 16 项是 **`_semphr_give`** ⇒ **`ppTask` 一启动就 `give(s_pp_task_create_sem)`**，
用它通知"PP 任务已起来"。

**这与我们的一个已知特例直接相关**：`shellSemphrGive` 里有

```zig
if (p == null) { null_give += 1; return 0; }   // 空句柄的 give 被丢弃
```

⇒ 如果 `*(0x2f07ff14)` 在我们这边是 **null**，**这次 give 就被丢掉** ⇒ 等它的那一侧永远不醒。

⇒ 下一步（很具体）：在探针里读 **`*(0x2f07ff14)`**，并查 `null_give` 计数是否 > 0。

### ★★ 决定性读数：`s_pp_task_create_sem = 0x0`，且有 1 次空句柄 give 被丢弃

在自旋点读 ROM 全局与 give 计数：

```text
romglob s_pp_task_create_sem=0x0
semphr give_total=4 null_give=1
```

⇒ **`ppTask` 首条动作要 give 的那个信号量是 NULL**，而我们的 `shellSemphrGive` 对空句柄**直接丢弃并返回 0**
⇒ 那 1 次 `null_give` 就是它。

⇒ 这条链闭合了一半：

1. `pp_task_hdl` 非空 ⇒ PP 任务**被创建了**；
2. 但 **`s_pp_task_create_sem`（0x2f07ff14）是 NULL** ⇒ "PP 任务已起来"的通知**发不出去**。

### `pp_create_task` 的前半段（`pp.o` 反汇编）

```asm
12: lw   s5,52(g_wifi_menuconfig)
1e: lw   a5,168(a5)      # osi_funcs[42] = _task_get_max_priority
2a: jalr a5
30: lw   a5,pp_task_hdl
36: beqz a5,.L640         # hdl 为空才跳到 .L640
56: lw   a5,152(a5)      # osi_funcs[38]
5a: jalr a5
5c: .L640: lw a5,s_wifi_queue ; beqz a5,.L641
```

⇒ 下一步：① 查 `osi_funcs[42]`（`_task_get_max_priority`）我们是否真实现、返回值多少；
② 继续反汇编 `.L640` 之后，找 `sw a5,0(s_pp_task_create_sem)` 的位置与前置条件。

### app 侧创建 `s_pp_task_create_sem`：**被 blob 清回 0**

在 `esp_wifi_init_internal` 之前创建并存入：

```text
wifi-init-probe: s_pp_task_create_sem <- 0x2f020ad0     ← 写入成功
romglob s_pp_task_create_sem=0x0                        ← 自旋时读回 0
semphr give_total=4 null_give=1                         ← 仍然丢弃
```

⇒ **blob 会把它清零**（`pp_create_task` 先清、再期望某个钩子填）⇒ **单纯"app 侧创建"无效**。
`pp.o` 里只有 `lw a0, s_pp_task_create_sem; beqz`（只读），写者不在 `pp.o`。

⇒ 下一步：找出**清零它的那条指令**（`sw zero, …` 到 `0x2f07ff14`）及紧随其后的"填值"路径。

### ★★ 找到了写者：`0x40048f08`，而它写出的值**不可能是 0** ⇒ 那条路没执行

全镜像里只有一处**写** `s_pp_task_create_sem`：

```asm
40048eee: li   a0,1
40048ef0: li   a1,0
40048ef6: jalr ...            # → 0x4004c728   （create(1,0)）
40048efa: seqz a1,a0          # a1 = (ret == 0) ? 1 : 0
40048f02: add  a0,a0,a1       # a0 = ret + (ret==0)   ← 保证结果 >= 1
40048f08: sw   a0,-236(s0)    # ← 写 s_pp_task_create_sem
```

⇒ **写入值恒 >= 1（绝不可能是 0）**。实测读回 **0** ⇒ **这条 store 从未执行过**。

⇒ 结论：**blob 里"创建 PP 任务信号量"的那段代码在我们的 init 里没被走到**——某个更早的分支把它跳过了。
**这就是 init 分歧的具体位置。**

⇒ 下一步：反汇编 `0x40048ed8` 之前，找**进入这段代码的条件**（哪个分支决定了走不到这里），
再看那个条件读的是哪个全局/返回值。

### ★★ 建与删的两个站点

**建**（`0x40039892..0x4003989e`）：

```asm
4003989a: lw a5,52(a5)     # osi_funcs[13] = _semphr_create
4003989c: jalr a5          # create(1, 0)
4003989e: sw a0,-236(s2)   # ← s_pp_task_create_sem = 返回值
400398a2: bnez a0, ...     # 非空才继续
```

**删**（`0x40039910..0x40039920`）：

```asm
40039918: lw a5,56(a5)     # osi_funcs[14] = _semphr_delete
4003991a: jalr a5
40039920: sw zero,-236(s2) # ← 清零
```

⇒ `s_pp_task_create_sem` 的生命周期：**`_semphr_create(1,0)` → 存入 → … → `_semphr_delete` → 清零**。
我们读到 **0** ⇒ **要么"建"没执行，要么"删"执行了**。

⇒ 下一步：定位这两个站点所属的函数入口，看进入"建"的条件，以及"删"被谁调用。

### 建点的门是 `bnez *(s_wifi_queue)`——实测它非空，矛盾

```asm
40039820: lw a5,376(a5)      # osi_funcs[94] = _wifi_create_queue
40039826: sw a0,-228(s3)     # s_wifi_queue = 包装体
40039844: lw a5,0(a0)        # a5 = *(包装体) = 内部队列指针
40039852: bnez a5,0x40039892 # ★ 非空才跳到**建点**
  ... 否则错误日志 → _wifi_delete_queue → sw zero,s_wifi_queue（拆除）
```

⇒ 门的判据是 **`*(_wifi_create_queue 的返回值)` 非空**。

我们的实测：`wrapper=0x2f021994 inner=0x2f021330` —— **两者都非空** ⇒ 门应该放行。

**但 `s_pp_task_create_sem` 实测是 0** ⇒ **矛盾**。可能解释：

1. 这个函数在我们的流程里**根本没被调用**；
2. 建点执行了，但之后被 `_semphr_delete` 清掉（`0x40039920`）。

⇒ 下一步：确认该函数的入口与调用者，以及它在我们的 init 里是否被走到。

### ★★ 矛盾解开：`_semphr_create` 调了 2 次都没返回 null，`ppsem` 仍是 0

```text
INITWIN ... semcreate=2 semnull=0
ROMGLOB swq=0x2f021330 ppq=0x2f0203b0 ppsem=0x0
```

| 读数                        | 含义                                                         |
| --------------------------- | ------------------------------------------------------------ |
| `semcreate=2` / `semnull=0` | `_semphr_create` 在 init 窗口内**被调了两次、从未返回 null** |
| `swq=0x2f021330`            | `s_wifi_queue`（内部队列指针）**非空** ⇒ 建点的门会放行      |
| `ppq=0x2f0203b0`            | `pp_task_hdl` 非空                                           |
| **`ppsem=0x0`**             | **`s_pp_task_create_sem` 仍是 0**                            |

⇒ **`0x4003989e` 那条 `sw` 所在的函数，在我们的 init 流程里根本没被执行**（否则门放行、store 必然发生，
且写出的值恒 ≥ 1）。

⇒ **这就是 init 分歧的最终位置**：blob 里"创建 PP 任务 + 建信号量 + 起任务"的那一整段
（`0x40039820..0x40039920`）在我们的流程里没被走到。

⇒ 下一步：找出谁写 `pp_task_hdl`，以及**谁应该调用 `0x40039820` 所在的那个函数**。

### `pp_task_hdl` 在全镜像里**只有清零的 store** ⇒ 非零值来自 ROM

```text
400386ee: sw zero,-232(s0)
4003988c: sw zero,-232(s1)
2f00d804: sw zero,-232(a5)      # blob 的 IRAM
```

**没有任何一处写入非零值** ⇒ 我们读到的 `0x2f0203b0` 只能来自 **ROM 代码**（不在我们镜像里）。

⇒ **⚠ 这条判读已撤回**：`0x4003989e` 与 `0x40039794` 的偏移差 `0x10a` **不落在指令边界**，
所以"那段没执行"是把不同函数的指令混读了。`pp_create_task` 实际是**删除段**（删信号量、清 `s_wifi_queue`），
建点+存值在 `0x40048eee..0x40048f08`。⇒ **`s_pp_task_create_sem` 恒 0 的真正原因仍未定**。

⇒ **这就是 init 分歧的最终位置**。下一步：找它的**调用者**，再看那条路径的前置条件。

### `ic_create_wifi_task` → `pp_create_task`：**无条件尾调用**

```asm
00000000 <ic_create_wifi_task>:
   0: auipc t1,0x0
      R_RISCV_CALL pp_create_task
   4: jr    t1            # ← 尾调用，无任何条件判断
```

⇒ **只要 `ic_create_wifi_task` 被调用，`pp_create_task` 就必然执行**。

而 pdFAIL 实验里 `_task_create` 返回 0 ⇒ init 返回 **257**，当时的判读是"错误来自 `ic_create_wifi_task`"
⇒ **说明它在 init 路径上被调用过**。

⇒ **这与"`s_pp_task_create_sem` 的 store 没执行"矛盾**。

**最可能的解释**：把 `0x40039794` 当成 `pp_create_task` 的**链接后地址**这一步**没有验证过**
（我们的 ELF 无符号表，`.o` 段内偏移 ≠ 链接后地址）。

⇒ 下一步（必须先做）：用 `.o` 的段内偏移 + 段基址算出 `pp_create_task` 的真实链接地址，
再核对 `0x40039794` 是不是它——否则后面"这段代码没执行"的结论都建立在错误的地址映射上。

### 地址映射核对：`0x40039794` 是 `pp_create_task`，但它**删**信号量而不是建

`pp.o` 的 `.text.pp_create_task` 偏移 `0xfa..0x108`：

```asm
 fa: lw   a0,0(s2)        # a0 = s_pp_task_create_sem
 fe: beqz a0,108          # 为空就跳过
102: lw   a5,56(a5)       # osi_funcs[14] = _semphr_delete
106: jalr a5              # 删掉它
108: sw   zero,0(s1)      # 清 s_wifi_queue
```

⇒ **`pp_create_task` 是"先删旧的再重建"里的删除段**（删信号量、清队列），**不是建点**。
**建点 + 存值**在另一个函数（`0x40048eee..0x40048f08`，那里有 `ret + (ret==0)` 的防空技巧）。

**⚠ 撤回一条判读**：`0x4003989e − 0x40039794 = 0x10a`，**不落在 `.o` 里任何指令的起点** ⇒ 之前
"`0x4003989e` 的 store 没执行"那条把**不同函数的指令混在一起**读了，**作废**。

**教训**：把 `.o` 段内偏移加到函数入口上，**必须先验证偏移落在指令边界**。

### ⚠ 方法学定论：`.o` 段内偏移**不能**直接加到链接后地址

想在 `pp.o` 里定位 `s_pp_task_create_sem` 的 store（`0x11a: sw a0,0(s2)`，确实在 `.text.pp_create_task` 段），
按"入口 + 偏移"推算：

```text
假设入口 = 0x40039794  ⇒  0x40039794 + 0x11a = 0x400398ae
实测 0x400398ae 处：  lw a5,-188(s0)     ← **不是 sw**
```

⇒ **"入口 + `.o` 偏移"不成立**（链接器会重排/合并段）。

**更正（同日）**：这个"定论"下得太宽。逐条指令对齐验证：

| `.o` 偏移 | `.o` 指令                  | 链接地址     | 链接后指令            |
| --------- | -------------------------- | ------------ | --------------------- |
| 0x0       | `addi sp,sp,-48`           | `0x40039794` | `addi sp,sp,-48` ✅   |
| 0x2       | `lui a5,g_wifi_menuconfig` | `0x40039796` | `lui a5,0x2f016` ✅   |
| 0x6       | `sw s0,40(sp)`             | `0x4003979a` | `sw s0,40(sp)` ✅     |
| 0x8       | `mv a5,a5`                 | `0x4003979c` | `addi a5,a5,-1920` ✅ |
| 0xc       | `lui s0,g_osi_funcs_p`     | `0x400397a0` | `lui s0,0x2f080` ✅   |
| 0x10      | `sw s5,20(sp)`             | `0x400397a4` | `sw s5,20(sp)` ✅     |
| 0x12      | `lw s5,52(a5)`             | `0x400397a6` | `lw s5,52(a5)` ✅     |

⇒ **入口 `0x40039794` 确实是 `pp_create_task`，前段映射成立**；但**后段对不上**
（`0x11a` 处 `.o` 是 `sw`，链接后 `0x400398ae` 是 `lw`）⇒ **链接器对后段做了重排/切分**。

**修正后的规则**：`.o` 偏移 → 链接地址**前段可用、后段不可假定**——**每条都要按内容对齐验证**。

### `pp_create_task`（`0x40039794`）的分支图（链接后，已逐条核对）

```asm
40039820: lw a5,376(a5)            # osi_funcs[94] = _wifi_create_queue
40039826: sw a0,-228(s3)           # s_wifi_queue（包装体）
4003982a: bnez a0, 0x40039844      # 非空 → 继续
40039842: j 0x4003994c             # 否则 return 257
40039844: lw a5,0(a0)              # 内部队列指针
4003984e: sw a5,-244(a4)           # 存到 0x2f07ff0c
40039852: bnez a5, 0x40039892      # ★ 非空 → **建信号量块**
40039866: jal 0x40009ae8           # 否则错误日志
40039870: lw a5,380(a5)            # osi_funcs[95] = _wifi_delete_queue
4003987a: sw zero,-228(s3)
40039890: j 0x4003983e             # return 257
--- 建块 ---
4003989a: lw a5,52(a5)             # osi_funcs[13] = _semphr_create
4003989c: jalr a5                  # create(1,0)
4003989e: sw a0,-236(s2)           # ★ 存 s_pp_task_create_sem
400398a2: bnez a0, 0x400398ae
--- 删块（另一条路） ---
40039914: lw a0,-236(s2)
40039918: lw a5,56(a5)             # osi_funcs[14] = _semphr_delete
4003991a: jalr a5
40039920: sw zero,-236(s2)         # ★ 清零
```

**矛盾仍在**：实测 `*(0x2f07ff0c)=0x2f021330`（非空）⇒ `bnez` 应放行 ⇒ `0x4003989e` 应写入非 0；
但 `0x2f07ff14` 读回 0。

⇒ 两种可能：① **删块在之后执行过**；② 我们读 `0x2f07ff0c` 的**时机**晚于它被改写。

⇒ 下一步：**在 init 窗口结束后立刻读 `0x2f07ff14`**（现在只在自旋时读），区分"从来没写"与"写了又被清"。

### ★★ 关键分支：`pp_task_hdl` 非零 ⇒ 走"删除已有任务"路径

```asm
400397c4: lw a5,-232(s1)       # a5 = pp_task_hdl (0x2f07ff18)
400397ca: beqz a5, 0x400397ec  # ★ 为 0 → 直接去创建；非 0 → 走下面
400397e2: lw a0,-232(s1)       # a0 = pp_task_hdl
400397e6: lw a5,152(a5)        # osi_funcs[38] = _task_delete
400397ea: jalr a5              # **删掉"已有"的任务**
```

**我们的 `pp_task_hdl = 0x2f0203b0`（非零）** ⇒ **走"先删已有任务"这条路径**。

而 `0x2f0203b0` 很可能是我们 `_task_create` 写出的 **`task_dummy`** 地址（假任务对象），不是真正的 PP 任务句柄
⇒ **`_task_delete` 作用在假对象上**，可能把后续流程带偏。

⇒ **这是"我们的 init 与 IDF 走不同分支"的一个具体、可修的点**：
IDF 那边 `pp_task_hdl` 在 init 时应为 0（首次创建），我们却带着上次 `_task_create` 留下的假句柄。

⇒ 下一步：在 `esp_wifi_init_internal` 之前把 **`pp_task_hdl` 清零**（或让 `_task_delete` 对假对象安全），看分支是否改变。

### 清零 `pp_task_hdl`：**无效**（init 里又被写回 `task_dummy`）

```text
INITWIN ... semcreate=2 semnull=0
ROMGLOB swq=0x2f021330 ppq=0x2f0203b0 ppsem=0x0    ← ppq 又变回 task_dummy
```

⇒ init 期间我们的 `_task_create` 又把它写成 `task_dummy` ⇒ "清零让它走首次创建分支"这个思路不成立。

⇒ **更根本的问题在我们的 `_task_create` 语义**：它把 `handle_out` 写成固定的 `&task_dummy`（不是每次新建对象）
⇒ blob 侧"句柄非零 ⇒ 已有任务"的判断**恒为真**。

⇒ 下一步：让 `_task_create` 返回**每次不同的**句柄（或让 `_task_delete` 对 `task_dummy` 安全无害），
再看 `pp_create_task` 的分支与 `ppsem`。

### ★★ 判决：`_semphr_create(1,0)` **确实被调用过** ⇒ 值是被之后清掉的

```text
semcreate args: #0=0x00010000  #1=0x00000001
```

- `#0 = 0x00010000` ⇒ **max=1, init=0** ⇒ **`(1, 0)`** —— 正是 `pp_create_task` 建块里的调用形态
  （`li a0,1; li a1,0`）；
- `#1 = 0x00000001` ⇒ (0,1)，另一个信号量。

⇒ **建块确实执行了** ⇒ `0x4003989e` 的 store 必然写入非 0 值 ⇒ **`s_pp_task_create_sem` 是之后被清成 0 的**。

⇒ 全镜像只有两处写：`0x40039920`（`_semphr_delete` 后 `sw zero`）与 `0x40048f08`（另一个函数，恒写 ≥1）
⇒ **只能是 `0x40039920` 那条删除路径**。

⇒ 下一步：找它的**调用者与触发条件**。

### ★★★ 完整序列找到了：**take（等 PP 任务报到）→ delay(1) → delete → 清零**

```asm
40039900: lw a5,60(a5)        # osi_funcs[15] = _semphr_take
40039902: jalr a5             # ★ **等 PP 任务 give（报到）**
40039908: li a0,1
4003990a: lw a5,156(a5)       # osi_funcs[39] = _task_delay
4003990e: jalr a5             # delay(1)
40039914: lw a0,-236(s2)      # s_pp_task_create_sem
40039918: lw a5,56(a5)        # osi_funcs[14] = _semphr_delete
4003991a: jalr a5             # 删掉信号量
40039920: sw zero,-236(s2)    # ★ 清零
```

⇒ 这是 `pp_create_task` 的正常收尾：建信号量 → 起 PP 任务 → **`take` 等它 give（报到）** → delay(1) → 删除 → 清零。

⇒ **关键**：我们的 `Semphr.take` 在 `time_blocking` 下**只让出 64 次就返回 0**（提前"超时"）⇒ blob 直接
走到删信号量 + 清零 ⇒ `ppsem = 0` ⇒ PP 任务之后 `give` 一个**已删除**的信号量 ⇒ 被空句柄特例丢弃（`null_give=1`）。

**整条链**：

> **bounded take 提前返回 ⇒ blob 删掉信号量 ⇒ PP 任务的"报到"give 落空 ⇒ 依赖它的状态机不推进。**

⇒ 下一步：`Semphr.take` 改**真阻塞**，**同时**保证阻塞期间 PP 任务能被调度
（`on_idle` 目前只切 blob 任务，不切 PP 任务）。

### ⚠ 撤回一条判读：曾经的「真阻塞 + idleHook 泵 PP worker ⇒ init 直接挂住」

**曾经的写法**（本节原文）：三处配套改动后 init 挂住（无 INITWIN、无 post-init、`panic 0`）
⇒ 结论写成"PP worker 被切进去了，但始终没有 `give`"、"PP worker 在我们这个环境里跑不到它的 `give`"。

**真相**：那次实验同样跑在 **`g_osi_funcs_p` 仍为 NULL** 的环境里（见下方「★★★ 崩溃根因」）。
`ppTask` 入口第一条 `lw a5,64(a5)` 就 fault ⇒ **`give` 根本没机会执行** ⇒ "跑不到 give"**从未被验证**。
init 挂住的原因是 `take` 等一个**永远到不了的** give，而 give 缺席的原因是 NULL 槽位，不是"PP worker 跑不到"。

⇒ 结论要改成：**"NULL 槽位下，任何形式的泵都只会 fault 或空等"**。泵本身没有被否定。

### ★★ 重新解读：`s_pp_task_create_sem` 在 init 之后为 0 是**设计如此**

```asm
40039900: take(sem)          # 等 PP 任务报到
4003990a: task_delay(1)
4003991a: semphr_delete(sem) # **无条件删除**
40039920: sw zero,s_pp_task_create_sem   # 清空全局
```

⇒ 它是一个**一次性的"握手信号量"**：建 → 起任务 → `take` 等报到 → 删掉 → 清空。

⇒ **所以 init 结束后它为 0 是正常状态，不是异常**。之前"没建/被误清"的判读**撤回**——我们一直在追一个**非异常**。

⇒ 真正的信号是 **`null_give=1`**：PP 任务的 `give` **在信号量被删除之后才到**（因为 `take` 提前返回）。

⇒ 问题收敛成一句话：**`take` 必须真的等到 PP 任务的 `give`**。而"真阻塞 + 泵 PP worker"实测会让 init 挂死
⇒ **下一步是查"PP worker 为什么跑不到它的 give"**，而不是继续追信号量本身。

### ⚠ 撤回一条判读：曾经的「进入 `ppTask` 直接崩溃 ⇒ 泵线彻底关闭」

**曾经的写法**（本节原文）：用包装入口泵一次 → 182 次 `load access fault`、"ppEntry entered" 从未打印
⇒ 结论写成"崩溃在上下文/栈切换这一步"、"`ppTask` 在我们的合成栈上根本跑不起来"、"泵 PP worker 这条路彻底关闭"。

**真相**（见下方「★★★ 崩溃根因」）：崩溃发生在 **`ppTask` 内部**的 `lw a5,64(a5)`——基址
`g_osi_funcs_p`（ROM 槽位 `0x2F07FF44`）**在 init 之前是 NULL**，于是从地址 `0x40` 读。装好槽位后，
**同一个合成栈上 `ppTask` 跑得好好的**（不崩，而且真的调到了 `_semphr_give` / `_queue_recv`）。

⇒ 三条都要撤：**不是**"上下文/栈切换崩"、**不是**"合成栈跑不起来"、**不是**"泵线彻底关闭"。
准确的说法是 **"泵得太早"**：init 之前槽位为空、队列也不存在。

同理，早先那条"真阻塞 + 泵 PP worker ⇒ init 挂死 ⇒ PP worker 跑不到它的 give"也是被同一个 NULL 槽位
污染的——`give` 在 `ppTask` 的**第一条 osi 调用**处就 fault 了，根本没机会执行 ⇒ "跑不到 give"**从未被验证**。

### ⚠ 撤回一条判读：曾经的「`tp`（x4）不是崩溃原因」

`swapAsm` 只保存/恢复 `ra` + `s0..s11`（64 字节帧），**从不保存/设置 `tp`（x4）**——
若 `ppTask` 用 tp 相对寻址，tp=0 就会 `load access fault`，这是首要嫌疑。

实验：给包装入口一个清零的 4 KB TLS 区并 `mv tp` 之后再转 `ppTask`。

```text
（"ppEntry(no-tp)" 仍未打印）
panic: exception code=5 (load access fault)
（仍 182 次 panic）
```

**曾经的结论**："设 tp 无效，tp 不是（唯一）原因"。

**撤回理由**：包装入口的**第一行都没执行到**，`mv tp` 压根没跑过 ⇒ 这个实验**根本没测到 tp**，
不是"否定了 tp"。真正的崩因是 NULL `g_osi_funcs_p`（见下节），与 tp 无关——所以 tp 这条既没被证实、
也没被证伪，**是无效实验**。

### ⚠ 撤回一条判读：曾经的「`mtval` 拿不到」

`trap.zig` 的 panic 行本应打 `mepc=… mtval=… mstatus=…`，但 ROM 启动横幅**插进同一行**：

```text
panic: mepc=��SP-ROM:esp32s31-20251218
```

⇒ 故障地址被横幅覆盖。

**曾经的结论**："要拿到必须把 panic 信息先缓存、稍后再打，或换独立通道。"

**撤回理由**：不需要那么麻烦——把三元组**放在第一行、不带长标签**就够了（`log.line("!! {x} {x} {x}", …)`），
短行能活下来。已入库（`23a28b4`），并据此拿到 `!! 2f00d726 40 3801` ⇒ 根因闭合。

### ★★★ 崩溃根因：`g_osi_funcs_p` 为 NULL（`lw a5,64(a5)` 从 0x40 读）

把 panic 输出改成**先打三元组**（长标签行会被 ROM 横幅截断）后拿到现场：

```text
!! 2f00d726 40 3801        # mepc=0x2f00d726  mtval=0x40  mstatus=0x3801
```

反汇编 `0x2f00d71e` 正是 `ppTask` 的入口：

```asm
2f00d712: lw a5,-188(s0)   # a5 = g_osi_funcs_p   (0x2f07ff44)
2f00d71a: lw a0,-236(a4)   # a0 = s_pp_task_create_sem (0x2f07ff14)
2f00d71e: lw a5,64(a5)     # ★ osi_funcs[16] = _semphr_give  ← a5 是 NULL ⇒ 读 0x40
```

⇒ **`mtval=0x40` = 64 = `osi_funcs[16]` 偏移**，基址是 0。

⇒ 根因：**`g_osi_funcs_p`（ROM 槽位 `0x2F07FF44`）在 init 之前是 NULL**。`osi.install()` 在生产代码里
**从未被调用**，表由 `esp_wifi_init_internal` 自己注册。

### 验证：先装槽位，崩溃消失

```text
wifi-init-probe: slot installed prev=0x0 now=0x2f0206c0
（panic 0 次）
wifi-init-probe: trace semphr_give a0=0x00000000 a1=0x2f00d73c
wifi-init-probe: trace queue_recv a0=0x00000000 a1=0xffffffff
```

⇒ `prev=0x0` 证实槽位原本是空。装好后 `ppTask` 不崩了，**真的调到了我们的钩子**。

⇒ 第二个问题：`queue_recv` 句柄是 **0**——因为是在 init **之前**泵的，`pp_create_task` 还没跑，队列不存在。

### 结论：`ppTask` 不能在 init 之前泵（两条独立理由）

1. `g_osi_funcs_p` 还是 NULL ⇒ 入口第一条 `lw` 就 fault；
2. 它的队列还没被 `_wifi_create_queue(200, 8)` 建出来 ⇒ 即使不崩也阻塞在空队列上。

⇒ 正确做法：**泵 blob 自己 `_task_create` 出来的那个真任务**（队列已存在时），而不是另起合成上下文跑它的入口。
这正是 `_task_create` 要补的能力——现在它只记录，不运行。

### 下一步实现清单（根因闭合之后，泵线重开）

泵"合成入口"无效，但**泵 blob 自己 `_task_create` 出来的真实任务**仍然成立，而且接缝都在：

1. **先装表再泵**：`osi.install(&osi_table)` 必须在 `makeTable()` **之后**（表之前是 `undefined`）。
   目前 `install` 只在主机用例里被调用，**生产路径从未调用**。
2. **`_task_create` 要能真跑**：`shellTaskCreatePinned` 现在把 `stack_depth` 丢掉，只记
   `tasks[n] = .{entry, arg}`。要跑真任务得按 `stack_depth` 从 arena 分栈（先确认单位：IDF `xTaskCreate`
   是字节，ROM 这条 osi 变体可能是字），再 `sched.initContext(ctx, stack, entry, arg)`。
3. **切走落在阻塞路径里**：`Semphr.take` 与 `Queue.recv` 的阻塞循环里**已经有** `hooks.on_idle`
   （`osi_impl.zig:172` / `:265`）——把 `on_idle` 从"泵合成上下文"改成"切到下一个可运行的真实任务"即可。
4. **`Queue.recv` 的返回 0 要撤**：注释自己写了"IDF 语义永不返回 0"，但自旋 `queue_block_spin_limit` 次后
   仍 `return 0`——blob 会把"空"当合法答复走进错误分支。空队列+永久阻塞必须是**切回来源上下文**。
5. **记账别覆盖**：`sched.zig` 的 `main_context` 是单一全局，两层交替（main ↔ PP）够用；被泵任务内部再进
   `on_idle` 时**不能覆盖**它，否则 trampoline 切回时跳错栈。先做两任务交替。
6. **别顺手改句柄**：`tasks[]` 现在共享一个 `task_dummy` 句柄；握手只认 `s_pp_task_create_sem`。

### ★★★★ 修复落地：泵真实任务 ⇒ **握手 give 落到活句柄 + 队列句柄变真**

> [!warning] 不是"init 首次成功"
> `INIT OK` 在本章**更早**就已出现过（`arena free=385376/389232`、`385264/389120` 那两轮），
> 归档里也有 `s31-firmware/logs/wifi-init-ok-boot.log`——**init 早期就能返回 rc=0**。
> 本轮真正新的是**握手真的成了**：`give` 第一次落在**活句柄**上（`null_give` 由 1 变 0），
> 以及 PP 任务的**队列句柄变真**（`queue_recv a0` 由 `0` 变 `0x2f0213b0`）。
> 以前那些 `INIT OK` 时握手是**坏的**（give 落在空/已删句柄上被丢弃），这次是**好的**。

按上面的清单做了最小实现：

1. `Task` 增加 `stack` / `ctx` / `started`，`ensureTaskContext()` 按 `stack_depth` 从 arena 分栈
   （夹在 4 KiB..64 KiB），`shellTaskCreatePinned` 不再丢弃 `stack_depth`；
2. `idleHook` 改成 **round-robin 泵真实任务上下文**，任务侧 `on_idle` 时**切回主上下文**（RTOS 式 block）。

板侧结果：

```text
pump#1 hooks=20  give=1 null_give=0
pump#2 hooks=20  give=1 null_give=0
pump#3 hooks=149 give=2 null_give=0
wifi-init-probe: INITWIN qsend=1 qrecv=2 rstmac=0 clken=1 semcreate=2 semnull=0
wifi-init-probe: INIT OK, arena free=315208/353392 B, bad_handle=0, blocking_refused=4
wifi-init-probe: tasks recorded=1
panic 0
```

| 指标                 | 修复前                 | 修复后             |
| -------------------- | ---------------------- | ------------------ |
| `qrecv`              | 0                      | **2**              |
| `clken`              | 0                      | **1**              |
| `give` / `null_give` | 1 / 1                  | **2 / 0**          |
| `INIT OK`            | 早期就有（握手是坏的） | 仍有（握手是好的） |

⇒ **`null_give=0` 是关键**：PP 任务的 `give` 这次落到了一个**还活着**的信号量上（以前落在已删除的句柄上被丢弃）。
⇒ `take` 拿到 1 → blob 正常走完"删信号量 + 清零" → 状态机继续推进（`qrecv 0→2`、`clken 0→1`）。

### 遗留（已定位并修好）：任务侧让出切不回主上下文

原来卡住的原因不是"任务不该被跑"，而是**记账漏洞**：任务侧 `on_idle` 时 `cur_task` 为空
（`pump round` 走的是旧 `task_ctx`，不经过 `pumpRealTask`），代码直接 `return` 不切回主上下文
⇒ 任务空转、主上下文永远回不去。回退到 `task_ctx` 切换后打通。

**修好后**：控制流到达 `esp_wifi_start`，消息泵工作（`send_ok=5 recv_ok=5`）、无 panic。

**仍未解决**：`esp_wifi_start` 未返回；blob 状态机未推进（`MAC_ST` 未清）；`tasks recorded=1`
说明 **S31 上 blob 就只建这一个任务**（`ic_create_wifi_task` → `pp_create_task` 是**无条件尾调用**，
且 pdFAIL 实验证明它就在 init 路径上）——**不是漏建第二个**；`entry=0x2f00d70a` 就是 PP worker。

### 队列句柄现在是真的（`_wifi_create_queue` 成功）

去掉重复的 `sched.start(&task_ctx, …)`（同一 entry 建两份上下文会让 `cur_task` 记账错位）后：

```text
wifi-init-probe: INITWIN qsend=1 qrecv=2 rstmac=0 clken=1 semcreate=2 semnull=0
wifi-init-probe: INIT OK, arena free=315208/353392 B, bad_handle=0, blocking_refused=4
wifi-init-probe: trace queue_recv a0=0x2f0213b0 a1=0xffffffff
wifi-init-probe: trace recv_probe a0=0x00000000 a1=0x00000008
panic 0
```

⇒ **`queue_recv` 的句柄从 `0` 变成 `0x2f0213b0`**（arena 地址，与 `table=0x2f020730` 同一片）——
`pp_create_task` 的 `_wifi_create_queue(200, 8)` **这次真的成功了**（init 成功注册表之后才调用它，
所以不需要我们手动 `install`）。

⇒ 剩下的挂点是**语义**问题：PP 任务在**空队列 + 无限超时**上等，而 init 已返回、没人会再 post。
`Queue.recv` 自旋 `queue_block_spin_limit` 次后 `return 0`，违反 IDF 语义
（`xQueueReceive(portMAX_DELAY)` 永不返回 0），blob 于是把"空"当合法答复。

⇒ 下一个动作：init 成功之后**直接调 `esp_wifi_start`**，让 `idleHook` 在 start 的阻塞里泵任务。

### 判决（负）：`Queue.recv` 改真阻塞后**仍然挂住**

把 `Queue.recv` 的 `portMAX_DELAY` 路径改成真阻塞（不返回 0，放弃上限 50,000,000 次），
并把 `idle` 预算从 20,000 放大到 4,000,000：

```text
wifi-init-probe: INITWIN qsend=1 qrecv=2 rstmac=0 clken=1 semcreate=2 semnull=0
wifi-init-probe: INIT OK, arena free=315192/353376 B, bad_handle=0, blocking_refused=4
wifi-init-probe: pump round 0 before: … recv=5 send=4 delay=1
wifi-init-probe: trace queue_recv a0=0x2f0213c0 a1=0xffffffff
wifi-init-probe: idle budget exhausted (4000001), halting
panic 0
```

⇒ 握手仍然成功，但主上下文**走不到 `esp_wifi_start`**：`recv=5 send=4 delay=1` 说明还在消息泵里，
而 PP 任务在空队列上永久阻塞。

⇒ 结论：**只改 `recv` 的语义不够**。缺的是"谁该被调度"——主上下文此刻应该在跑 `esp_wifi_start`，
而探针还停在 init 之后那段手动泵里。**下一个动作是让控制流真的到 `esp_wifi_start`**。

### ★★★★ 里程碑：控制流**到达 `esp_wifi_start`**

上一条负判决的原因是记账漏洞：`pump round` 走旧的 `task_ctx`（不经过 `pumpRealTask`），而新的任务侧让出
只看 `cur_task` ⇒ `cur_task` 为 null 时**直接 return、不切回主上下文** ⇒ 任务空转、主上下文永远回不去。

修法：任务侧让出时，`cur_task` 为空就**回退到旧的 `task_ctx` 切换**。

```text
wifi-init-probe: INITWIN qsend=1 qrecv=2 rstmac=0 clken=1 semcreate=2 semnull=0
wifi-init-probe: INIT OK, arena free=315192/353376 B, bad_handle=0, blocking_refused=4
wifi-init-probe: calling esp_wifi_start (idle_calls=20, tracing hooks)
queue send_ok=5 recv_ok=5 last_recv_count=1
nvs get_blob calls=15 last_want=108 last_rc=4354
pp_task_hdl=0x2f020340 deinit_count=1 rxing=1 txing=1
romhandler calls=27648 fn=0x4003012e
panic 0
```

⇒ **`esp_wifi_start` 首次被真正调到**（此前主上下文一直卡在 init 之后的手动泵里，永远走不到）。
⇒ 消息泵在工作（`send_ok=5 recv_ok=5`）、NVS 在被访问、ROM tick 持续运行、**无 panic**。

⇒ 下一步：看 `start` 是否返回、`MAC_ST` 的使能位（`b16`/`b288`）是否被置起。

### 结构性修正：entry/arg 搬进 `Context`、arena 按自然对齐申请

两个隐患都会在"多任务泵"下咬人：

1. **`pending_entry`/`pending_arg` 是模块级单槽**：round-robin 下"先建 N 个、再逐个启动"会让**所有栈跑最后一个
   注册的 entry**。改法：`Context` 增加 `entry`/`arg`，`trampoline` 从 `enterAs(ctx)` 指好的目标上下文里读。
2. **`arena_state.alloc(bytes, 16)` 会失败**：arena 只接受**自然对齐**的请求，第一个块之后全被跳过。
   改成 `@alignOf(usize)`；栈顶 16 对齐由 `initContext` 的 `alignBackward` 负责。

回归与修复：改完第一次上板**回退到 `esp_wifi_start` 之前**（`hooks` 冻在 154），原因是 `sched.start()`
没调 `enterAs` ⇒ 自测路径的 `trampoline` 拿不到 entry。补上后恢复。

### ★ 新判读：start 的等待**不走我们的让出原语**

`idle_calls` 停在 **20**（`calling esp_wifi_start` 之后**再没有一条 idle 心跳行**），而 ROM tick 仍在跑。

⇒ `esp_wifi_start` 的等待**不调 `on_idle`** ⇒ 任务在 start 期间**永远不会被泵** ⇒ start 永等。

⇒ 下一步：找到 start 的**真实等待原语**（task notification？哪个 `_queue_recv` 变体？），
必要时把"泵"挂到 tick ISR 或那个原语上。

### `Semphr.take` 也改成真阻塞（与 `Queue.recv` 同一套语义）

`take` 此前仍是有界的（自旋 64 次就 `return 0`，`blocking_refused += 1`）——blob 的
`semphr_take(ack, BLOCKING)` 拿到 **0（假装超时）**，状态机走错分支。现在生产者（PP 任务）已能被泵起来并
give（`null_give=0`），"真等会活锁"那条旧结论的前提已不成立。

改成：`count == 0` 且 `time_blocking` 时循环 `serviceTimers()` + `on_idle()`，**永不返回 0**
（放弃上限 50,000,000 次，`semphr_block_giveup` 计数，正常应为 0）。

板侧无回归：

```text
wifi-init-probe: INITWIN qsend=1 qrecv=2 rstmac=0 clken=1 semcreate=2 semnull=0
wifi-init-probe: INIT OK, arena free=315144/353328 B, bad_handle=0, blocking_refused=4
wifi-init-probe: calling esp_wifi_start (idle_calls=20, tracing hooks)
panic 0
```

> [!note] 长期证据已归档
> 板侧日志已落 `s31-firmware/logs/ch25-start-boot.log`（`INITWIN qrecv=2 clken=1` / `INIT OK` /
> `calling esp_wifi_start`），不再只存在于 `/tmp`。

### ★★★★ `esp_wifi_start` 的挂点定位：`while ((MAC_ST & 0xE000) != 0)` 死循环

start 期间 IRQ 采样器的 `mepc` **全落在同一个环上**（50 次 `0x2f009202`、31 次 `0x2f009206`）：

```asm
2f0091fe: addi a5, a3, -852      # a5 = 0x20104CAC  ← MAC_ST
2f009202: lw   a5, 0(a5)         # ★ 读 MAC_ST
2f009204: and  a5, a5, a4        # a4 = 0xE000（bits 13..15）
2f009206: bnez a5, 0x2f0091fe    # ★ 这三位非 0 就一直转
```

⇒ **`esp_wifi_start` 在等 `MAC_ST` 的 bits 13–15 变成 0**。我们板子上 `MAC_ST = 0x0000E000`
⇒ 这三位**全 1** ⇒ **死循环**。（IDF 侧是 0，所以它能过——与"IDF init 清 MAC_ST 而我们没清"那条硬事实完全对上。）

### 但软件写不掉：写 0 之后读回仍是 `0xE000`

```text
wifi-init-probe: MAC_ST before start = 0x0000e000 (spin mask 0xE000)
wifi-init-probe: MAC_ST cleared -> 0x0000e000
```

⇒ 这三位是**硬件状态位**（只读或被别的寄存器即时重设），**写 MAC_ST 清不掉**。

⇒ 下一步：找**谁驱动这三位**（时钟/复位域？`0x20100800`？`0x20109C18`？），或找 IDF 里把它变 0 的**真实动作**。

### MAC_ST 的三处软件写入都只碰 bits 17–19，**bits 13–15 没人写**

反汇编里所有触及 `0x20104CAC` 的写点：

| 地址                     | 动作 | 掩码                              |
| ------------------------ | ---- | --------------------------------- |
| `0x40034594..0x4003459e` | 清   | `0xFFF1FFFF`（清 **bits 17–19**） |
| `0x40034D98..0x40034DA0` | 置   | `lui 0xe0`（置 **bits 17–19**）   |
| `0x4003566C..0x40035674` | 置   | `lui 0xe0`                        |
| `0x40035738..0x40035740` | 置   | 同一组                            |

⇒ **没有任何一处写 bits 13–15**（`0xE000`）——而 `esp_wifi_start` 的自旋判据正是 `MAC_ST & 0xE000`。

⇒ **bits 13–15 是硬件状态位**，软件（含我们写 0）都动不了。`esp_wifi_start` 在等一个**硬件条件**。

⇒ 下一步两条路：① 找硬件侧让这三位变 0 的条件（时钟/复位域 `0x20100800`、`0x20109C18`、MAC 复位寄存器）；
② 在它之前把 MAC 域带到"这三位本来就为 0"的状态（IDF 的 `bootloader_init_mem()` 做的多半就是这个）。

### 两个自旋：一个**有闸门**、一个**无条件**；闸门为 0 ⇒ 卡在无条件那个

闸门函数 `0x2f00254e`：

```asm
2f00254e: lui  a5, 0x2f017
2f002552: addi a5, a5, 736       # a5 = 0x2F0172E0
2f002556: lbu  a0, 450(a5)       # a0 = b[0x2F0174A2]
2f00255a: bnez a0, 0x2f002560
2f00255c: lbu  a0, 740(a5)       # 否则 b[0x2F0175C4]
2f002560: ret
```

板侧读数：

```text
wifi-init-probe: gate b[2F0174A2]=0 b[2F0175C4]=0
wifi-init-probe: MAC_ST before start = 0x0000e000 (spin mask 0xE000)
```

⇒ 闸门返回 **0** ⇒ `0x2f0091d2` 那个等待**本应被跳过**。

⇒ 但采样到的是**另一个自旋** `0x2f0091fe`，**没有闸门**：

```asm
2f0091e6: lui  a3, 0xff1         # 0x0FF10000（bits 12 + 16-23）
2f0091ec: or   a4, a4, a3        # ★ 置 MAC_ST 高位（0x0FF10000）
2f0091ee: sw   a4, 0(a5)
2f0091f4: jalr -436(ra)          # 调 ROM 0x2f80003c
2f0091fe: addi a5, a3, -852      # MAC_ST
2f009202: lw   a5, 0(a5)
2f009204: and  a5, a5, a4        # & 0xE000
2f009206: bnez a5, 0x2f0091fe    # ★ 无条件死等
```

⇒ 顺序是：**置 MAC_ST 高位 → 调 ROM 函数 → 等 bits 13–15 自己清 0**。它们**一直不清**
⇒ **MAC 域根本没起来**（时钟没真开 / MAC 还在复位），等的是**硬件**。

> [!warning] 不要过度收口
> 自旋 `0x2f0091fe` **不让出** ⇒ **ROM 的 PP worker 在 `esp_wifi_start` 期间仍然一次都跑不到**。
> 所以"MAC 域没起来"这个结论**仍带着旧前提**（"任务从未被调度"）。
> 准确表述：**调度这条线在 init 期间已打通；start 期间的自旋仍不让出 ⇒ PP worker 仍跑不到，
> 两种可能（硬件没起来 / 任务没跑到）尚未分离。**

⇒ 下一步两条并行：① 查 `clken=1` 之后 MAC 时钟是否真送到、复位是否已释放；
② 让自旋里**让出**（`0x2f0091f0` 的 `auipc+jalr` 在可写 DRAM `.iram_blobs` 里，可运行时改写成 yield 桩），
看 PP worker 跑起来后 bits 13–15 清不清。

### 那个 ROM 调用是 `ets_delay_us(20)`——「触发 → 等 20 µs → 等硬件清零」

`0x2f80003c` 在链接脚本里 `PROVIDE(ets_delay_us = 0x2f80003c)`（`rom_syms.ld:14`、`s31.ld:200`），
调用前 `li a0, 20`。所以那段完整语义是：

```asm
or  a4, a4, 0x0FF10000   # 置 MAC_ST 高位（触发；与 IDF after_start 实测 0x00FF1000 同族）
sw  a4, 0(a5)
ets_delay_us(20)         # 等 20 µs
loop: lw a5, 0(MAC_ST)
      and a5, a5, 0xE000
      bnez a5, loop      # ★ 无条件等 bits 13-15 变 0
```

⇒ **"写触发位 → 等 20 µs → 等硬件把状态位清 0"** 的握手。bits 13–15 **一直不清**
⇒ **MAC 硬件根本没响应这次触发**（没时钟 / 还在复位 / 没上电）。这与"软件写不掉这三位"完全自洽。

### 三处口径更正（核对归档日志后）

1. **`lui a3, 0xff1` = `0x0FF10000`**（bits 12 + 16–23），不是 `0xFF100000`——与 IDF `after_start` 实测命令字
   `0x00FF1000` 同族。**命令写法两边一样，差别只在命令前的 MAC_ST 底色**（IDF=0，我们=`0xE000`）。
2. **`semcreate=65536` 不是计数器**：`semcreate args: 0x00010000 0x00000001` 说明 blob 调的是
   `_semphr_create(max=0x10000, initial=1)`；那个 `65536` 是**信号量 max 参数**被误打进 "semcreate" 标签。
3. **`null_give` 要注明口径**：**泵期间**是 0，**运行末**是 `give_total=6 null_give=1`——
   `semphr_give a0=0x00000000 a1=0x2f00d73c`（`a1` 是 ROM PP worker 返回地址）就是**迟到的 give 落在已删句柄上**。
   所以"`null_give` 1→0"只对 **init 窗口内**成立。

### 判决（负）：`rst_wifimac` 脉冲（已加宽到 20 µs）**清不掉** MAC_ST bits 13–15

```text
wifi-init-probe: MAC_ST before start = 0x0000e000 (spin mask 0xE000)
wifi-init-probe: after rst_wifimac pulse MAC_ST=0x0000e000 (was 0x0000e000)
```

手动脉冲 `_wifi_reset_mac`（`0x20109C10` bit9，set → `ets_delay_us(20)` → clear）之后，那三位**一位都没变**。

⇒ 两条假设同时被否：

1. **"复位脉冲太窄，异步域采不到"** —— 已加宽到 20 µs，仍无变化；
2. **"bits 13–15 属于 `rst_wifimac` 复位域"** —— 不属于。

结合此前"直写 MAC_ST 不粘"：这三位既**写不动**、也**复位不动** ⇒ 由**另一条路径**驱动
（更可能是某个使能/时钟序列完成后由硬件自己置位，而不是等软件清）。

⇒ 下一个判别点应转向**"谁把这三位置成 1"**，而不是"怎么清"。

### ⚠⚠ 撤回一条**错误**判读：「offset%4==2 ⇒ 32 位指令不可能」是**错的**

**ISA 前提写错了。** 带 **C 扩展**的 RV32（本核 `generic_rv32+m+a+c+f+…`）`IALIGN = 16`，
指令只需 **2 字节对齐**——32 位指令出现在 `offset % 4 == 2` 处**完全合法**。

反例就在本仓反汇编里：

```text
2f00d716: 2f080737  lui a4,0x2f080      ← 32 位，地址 2 mod 4
40034d9a: 000e06b7  lui a3,0xe0         ← 32 位，地址 2 mod 4
```

⇒ "线性反汇编错位"这个结论**作废**。**真实边界就是原来那套**，且环头自证
（`ffe5` 解出 imm=-8，`0x2f009206 - 8 = 0x2f0091fe`）：

```text
2f0091fe: addi a5,a3,-852      # 4 字节
2f009202: lw   a5,0(a5)        # 2 字节
2f009204: and  a5,a5,a4        # 2 字节
2f009206: bnez a5,0x2f0091fe   # 2 字节，回跳 -8
```

⇒ **自旋让出补丁恢复为"可做"**。真正的坑是：改写后 `ra` 语义要补（或改用不依赖 `ra` 的跳转）、
以及写完必须 `fence.i`。

### ⚠⚠ 撤回上一条判决：那次实验**根本没泵任务**，判决无效

**先记错**：把 `idle_calls=4,000,000` 当成"桩让出 400 万轮、PP worker 被泵 400 万次"，据此宣布
"让 PP worker 跑起来也清不掉 MAC_ST"。

**真相**（两个数对不上，日志末尾也写着）：

```text
idle_calls=4000000 in_task=true hooks=57 tasks=1 e0=0x2f00d70a
wifi-init-probe: idle budget exhausted (4000001), halting     ← 是 **idleHook 自己的预算**在停机
```

1. **`hooks` 只从 20 涨到 57（37 次）**——PP worker 每被泵一次都会 `note()`；真泵 400 万次应在百万量级。
2. **`in_task` 一直 true** ⇒ `idleHook` 每轮走"从任务切回主上下文"那个分支，**`pumpRealTask()` 根本没被调用**。
3. 更糟：那时我们在**主上下文的桩里**，`in_task` 却是 true ⇒ 每轮都在**用错误基址**做 `swapContext`
   ⇒ 这 400 万次不是"让出"，是**400 万次错位切换**。

⇒ **"让 PP worker 在 start 期间跑起来就能清 MAC_ST"这个假设，至今仍未被测过。**

⇒ 要先修 `in_task` 记账（桩里应视为主上下文），再加"实际切任务次数"计数器；
三个数（`idle_calls` / `switches` / `hooks` 增量）同量级才算让出真生效。

### 已否掉的清位路径（订正后）

1. 直写 `MAC_ST`：**bits 13–15 是只读硬件状态位**（写 0、写 1 读回都是 1；复位值 `0xE000`，只能硬件清）；**bits 12 与 16–23 是普通 R/W**（命令字能粘住）。详见下方「★ 写语义定稿」。
2. `rst_wifimac` 脉冲（bit9，20 µs 宽）；
3. `rst_wifibb` 脉冲 + `clk_conf1=0x17b` + `clk_wifibb_80x1_en`（ADR 实验 9 早已判负）；
4. ~~让 PP worker 在 start 期间跑~~ —— **未测**（上节误记，已撤回）。

### 判决（负）：自旋让出补丁**不安全**，已回滚

从桩里直接调 `pumpRealTask()`：

```text
!! 3d306120 3d306120 80007881          # mepc = mtval = 0x3d306120（垃圾地址）
panic: exception code=1 (instruction access fault)
```

| 走法                  | 结果                                                                                 |
| --------------------- | ------------------------------------------------------------------------------------ |
| `idleHook()`          | `in_task` 是残留 true ⇒ 走"从任务切回主"分支 ⇒ **用错基址 swap**（400 万次错位切换） |
| `pumpRealTask()` 直调 | **`instruction access fault`**，跳到 `0x3d306120`                                    |

**根因**：`main_ctx` 只由 `sched.start()` 登记过一次。从 main 的**任意点**（blob 自旋桩）让出时
**没有对应的 main 帧**可存 ⇒ 切回来必然错位。

⇒ 要真正做"在 start 的自旋里让出"，必须先让**每个让出点登记自己的 main 帧**
（每处一个 `Context`，或 `setjmp` 式保存）——**不是改几个字节就能解决的**。
⇒ 补丁已回滚，基线恢复（`INITWIN qrecv=2 clken=1` / `INIT OK` / `calling esp_wifi_start`、无 panic）。

---

## 当前状态总表（本轮结束时）

### 已打通（有板侧证据）

| 能力                            | 证据                                                                    |
| ------------------------------- | ----------------------------------------------------------------------- |
| osi 表注册                      | `osi.install()` 补上后 `g_osi_funcs_p` 不再为 NULL                      |
| **init 期握手**                 | `null_give=0`、`qrecv 0→2`、`clken 0→1`、`INIT OK`                      |
| **任务真被调度（init 期）**     | `_task_create` 按 `stack_depth` 分栈；`idleHook` round-robin 泵真实任务 |
| **队列句柄变真**                | `queue_recv a0` 由 `0` 变 `0x2f0213b0`                                  |
| **控制流到达 `esp_wifi_start`** | `calling esp_wifi_start (idle_calls=20)`                                |

### 阻塞点

`esp_wifi_start` 自旋在 `while ((MAC_ST & 0xE000) != 0)`，而 `MAC_ST = 0x0000E000`，那三位**从不清**。

### 已否掉的清位路径

1. 直写 `MAC_ST`：**写 0 不粘**（写后**立即**读回仍是 `0xE000`，机制未明）；而 start 期命令字的 OR 位（bits 12+16–23）**能粘住**（实测 `0x00fff000`）⇒ **寄存器可写性与 bits 13–15 的行为尚未统一解释**。
2. `rst_wifimac` 脉冲（bit9，20 µs 宽）；
3. `rst_wifibb` 脉冲 + `clk_conf1=0x17b` + `clk_wifibb_80x1_en`（实验 9，早已判负）；
4. 从自旋桩里让出 —— **技术前提不具备**（`main_ctx` 只登记一次，从 main 任意点让出会错位：
   `idleHook` 走错分支 / `pumpRealTask` 直调跳到 `0x3d306120`）。

### 下一步（按性价比）

1. **对比 IDF 侧的寄存器轨迹**：在已知正常的 S31 上读同址 `MAC_ST`（init 前/后），确认那三位在 IDF 上
   何时变 0——这是唯一能直接回答"谁清它"的证据。
2. 若必须在裸机上做：先让**每个让出点登记自己的 main 帧**，再做自旋让出实验。
3. 不要再来回试寄存器/脉冲变体（已连试三项全负）。

### ★ 里程碑（更硬的证据）：**init 窗口的 osi 调用计数与 IDF 四项全同**

| 项       | IDF 侧（`IDFCNT`） | 我们（`INITWIN`） |
| -------- | ------------------ | ----------------- |
| `qsend`  | 1                  | 1                 |
| `qrecv`  | **2**              | **2**             |
| `clken`  | **1**              | **1**             |
| `rstmac` | 0                  | 0                 |

修复前我们是 `qrecv=0 clken=0`。**现在四项逐项相同** ⇒ **init 阶段的 osi 调用行为与 IDF 完全一致**。
这比"握手成了"更强，也是同口径、任何人可复核的两组数。

### 证据归档（不再只存在于 `/tmp`）

| 日志                                              | 内容                                                                                                                                             |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `s31-firmware/logs/ch25-start-boot.log`           | `INITWIN qrecv=2 clken=1` / `INIT OK` / `calling esp_wifi_start`                                                                                 |
| `s31-firmware/logs/ch25-spinpatch-yield-boot.log` | 自旋让出那次：`idle_calls` 涨到 4,000,000 而 `hooks` 冻在 57                                                                                     |
| `s31-firmware/logs/ch25-spinpatch-panic-boot.log` | 桩里直调 `pumpRealTask` 的 `!! 3d306120` 垃圾跳转（回滚依据）                                                                                    |
| `s31-firmware/logs/ch25-clock-readback-boot.log`  | 时钟八寄存器 × 三时刻读回表（`icg=0x64646400` / `clk_conf1=0x0038e7ff` / `lpcon+18=0x7` / `rst_conf=0`；`force_on` 在 init→start 之间变 `0x1c`） |
| `s31-firmware/logs/ch25-lpcon-icg-boot.log`       | LPCON 侧 ICG 位图写入生效（`lpcon+20_icg=0x66660000`）但 `MAC_ST` 仍 `0xE000`                                                                    |

### 取证：`0x3d306120` **不在镜像的任何段里**——"把数据当地址跳"

```text
.flash.text    0x40000020      .iram_blobs  0x2f0000b0
.flash.rodata  0x40100020      .data        0x2f00f660
.trap_ram      0x2f000000      .bss         0x2f014e80
```

⇒ `0x3d306120` **落在所有这些段之外**（`0x3D000000` 一带是 flash 的 **DROM 数据映射区，不可取指**）。

⇒ 那次 `instruction access fault`（`mepc = mtval = 0x3d306120`）是**把数据当代码跳**，
与"上下文记账错位后恢复出被栈残值顶掉的返回地址"一致 ⇒ **修好账本再重做是唯一正路**。

### ★★★★ 时钟八寄存器 × 三时刻读回表 ⇒ **时钟请求全部生效**（"时钟没开"尚未完全闭合）

| 寄存器           | before-init  | after-init       | before-start     |
| ---------------- | ------------ | ---------------- | ---------------- |
| `clk_conf(+04)`  | `0x00201002` | `0x00201002`     | `0x00201002`     |
| `force_on(+08)`  | `0x00000000` | `0x00000000`     | **`0x0000001C`** |
| `icg(+0C)`       | `0x00000000` | **`0x64646400`** | `0x64646400`     |
| `rst_conf(+10)`  | `0x00000000` | `0x00000000`     | `0x00000000`     |
| `clk_conf1(+14)` | `0x00000000` | **`0x0038E7FF`** | `0x0038E7FF`     |
| `lpcon+18`       | `0x00000004` | **`0x00000007`** | `0x00000007`     |

⇒ **所有时钟位都真的写进去了**：`icg=0x64646400` 正是 IDF 实测值、`lpcon=0x7` 对上 IDF 锚点、
`rst_conf=0`（不在复位里）。

⇒ **"钩子被调 ≠ 位生效"这个唯一未验证环节，现在验证了：位确实生效。**
⇒ **"MAC 时钟没开 / 在复位里" 被排除**——时钟域配置与 IDF 一致，`MAC_ST` 仍不清。

⇒ 剩下唯一站得住的候选：**`MAC_ST[15:13]` = TX/RX「仍在活动」忙位**，要等 blob 的
**stop/deinit 路径真跑起来**才清，而那条路径在 `esp_wifi_start` 之后。

⇒ 新差异：`force_on(+08)` 在 after-init 与 before-start 之间从 `0` 变成 `0x1C`（bits 2,3,4），
**不含 `clk_wifimac_fo`(bit1) 与 `clk_wifibb_fo`(bit0)**——这是唯一还没和 IDF 对齐的时钟位。

> [!warning] 这条结论的两个口子（别当已闭合）
> ① **`force_on(+08)=0x1C` 是 blob 自己在 init→start 之间写的**（我们的钩子从不碰 +0x08），
> 而 IDF 侧全程是 0 ⇒ **两边走的是不同的上电路径**，这是已知分歧，不是"已对齐"。
> ② IDF 侧 `icg`/`force_on` 的 **after-init 值从未实测**；若 IDF 在握手完成后把请求位清掉、
> 而我们停在 `0x64646400`，那恰好是"握手 FSM 没跑完"的签名。
> ⇒ 准确说法：**时钟请求全部生效、部分锚点一致**；IDF 侧同表 diff 仍是必做步骤。

### 补上 LPCON 侧 ICG 位图（`0x2010F020`）——写入生效，但 MAC_ST 仍不清

**新发现的差异**：IDF 的 `modem_clock_hal_set_clock_domain_icg_bitmap()`
（`hal/esp32s31/modem_clock_hal.c:53-64`）对 **SYSCON 侧与 MODEM_LPCON 侧都写**，
而我们只写了 SYSCON 侧（`0x20109C0C=0x64646400`），**LPCON 侧位图 `0x2010F020` 一直是 0**。

IDF 确切值（`modem_clock_impl.c:371-393` + `pmu_types.h:34-36`）：
`LP_APB`/`I2C_MASTER`/`COEX`/`WIFIPWR` 四域**全是** `ICG_NOGATING_ACTIVE|ICG_NOGATING_MODEM = 0x6`
（`ACTIVE=BIT(2)`、`MODEM=BIT(1)`），位段 `[31:28]/[27:24]/[23:20]/[19:16]` ⇒ **`0x66660000`**。

```text
wifi-init-probe:   lpcon+20_icg=0x66660000     ← 写进去了（原来是 0）
wifi-init-probe: MAC_ST before start = 0x0000e000
wifi-init-probe: calling esp_wifi_start (idle_calls=20, tracing hooks)
panic 0
```

⇒ **位图写入生效，但 `MAC_ST` 仍是 `0xE000`**。这条也是"补上了、但不够"。
⇒ 而且"blob 因为 wifipwr 没开才去 force-on"这个解释也站不住（`lpcon+1C_fo` 仍从 `0x4` 变 `0x5`）。

⇒ 到此**时钟侧能对的都对了**（SYSCON ICG / clk_conf1 / LPCON clk_conf / LPCON ICG 四张图全在 IDF 值上），
`MAC_ST[15:13]` 依旧不动 ⇒ 剩下唯一方向：**IDF init 内部哪一步让这三位归零**（逐 osi 调用点插桩）。

### ★★ 决定性读数：bits 13–15 被**硬件强制置 1**

```text
wifi-init-probe: MAC_ST before start = 0x0000e000 (spin mask 0xE000)
wifi-init-probe: after W1C write 0xE000 -> 0x0000e000        # 写 1 不清（不是 W1C）
wifi-init-probe: after write 0x00FF1000 -> 0x00fff000        # ★ 写 0 进去，读回仍是 1
```

`0x00FF1000 | 0xE000 = 0x00FFF000`——**读回值恰好等于"写入值 | 0xE000"**。

⇒ 这三位**既不是 W1C，也不是普通可写位**：**硬件驱动**，写 0 写 1 都改不了，读出来恒为 1。

⇒ IDF start 后是 **`0x00FF1000`**（bits 13–15 = **0**）⇒ **IDF 侧这三位是 0**。

⇒ 差异是**硬件状态本身**：IDF 的 init 把 MAC 带到了"这三位为 0"的状态，我们的没有。
时钟四张图（SYSCON ICG / clk*conf1 / LPCON clk_conf / LPCON ICG）**全部已在 IDF 值上**
⇒ 缺的不是时钟位，而是**某条 MAC 级操作**（`ic_mac_init` / `hal_mac*\*` / MAC 复位序列）。

⇒ 唯一还没试的：`rstmac=0` 说明 blob 在我们的运行里**从未调用 `_wifi_reset_mac`**，而 IDF 的 init 会调
⇒ 下一步要在 **init 期间**（不是 init 之后）补这个复位，或让被 b14 挡掉的使能函数（`0x40034d1a`）真正跑起来。

### 判决（负，带范围限定）：在 `0x2f013d30+14/+21` 写 1 **无效**

> [!warning] 范围限定（别写成"b14/b21 门无效"）
> 这两次写入落在**探针那个 blob 上下文** `0x2f013d30` 的 `+14` / `+21`。而闸门函数 `0x2f00254e` 用的是
> **另一个基址** `0x2f0172e0`；使能函数 `0x40034d94` 附近的 `lbu 22(s0)`/`lbu 21(s0)` 用的是**它自己的 `s0`**，
> 那个 `s0` 指向哪块**尚未确认**。⇒ 只能表述为「**在 `0x2f013d30+21` 处写 1 无效**」，
> **不能**表述为「b21 门无效」——否则就是用一个可能没打到位的写入去否掉一个门。

旧实验（握手还没修好时）得出"置 b14 无效"，但那时 blob 任务根本没被调度。握手成立后原样重跑：

| 实验              | 结果                                                                                |
| ----------------- | ----------------------------------------------------------------------------------- |
| `b14=1`           | `post-init b14=1 b15=1 b16=0 b27=0 **b288=0**`，`MAC_ST=0x0000e000`，`INITWIN` 不变 |
| `b14=1` + `b21=1` | 同上：`b288=0`、`MAC_ST=0x0000e000`、`INITWIN` 不变                                 |

（板侧读数 `b21=0 b22=0`；按 `0x40034d94` 附近反汇编，`lbu 22(s0)` 需 ==0、`lbu 21(s0)` 需 !=0。
b22 本来满足，b21 补成 1 后**仍没走到** `sb 1,288(s0)`。）

⇒ 两条门都不是解锁点。使能函数 `0x40034d1a` 还有别的前置条件，或它压根不是清这三位的那条路。

### ★ 写语义定稿：bits 13–15 只读、只能硬件清；bits 12+16–23 可 R/W

| 位段      | 语义                                                      | 证据                                                                           |
| --------- | --------------------------------------------------------- | ------------------------------------------------------------------------------ |
| **13–15** | **只读状态位**，复位值 `0xE000`，写 0/写 1 读回**都是 1** | `after W1C write 0xE000 -> 0x0000e000`；`after write 0x00FF1000 -> 0x00fff000` |
| 12, 16–23 | 普通 R/W，命令字能粘住                                    | 读回 = 写入值 \| `0xE000`                                                      |

**重要澄清**：忙位在 **before-start 之前就已是 `0xE000`**（开机就是），所以 `0x00fff000` 只是
「写进去的位 + 本来就为 1 的 13–15」叠出来的，**并没有新置位**。

⇒ ① **写命令字不触发忙位**——忙位复位起就在、一直没被硬件清过；② 与 IDF 的差别就是
「**硬件那次清零动作在我们这儿没发生**」（IDF：`0xE000 → 0 → 0x00FF1000`）。

⇒ 定位路径只剩一条：**IDF 侧 `wifi_init.c` 每个 osi 调用点后读 `MAC_ST`**。
**基建现成**（`examples/wifi/getting_started/station` 插桩 + PROBE/PROBE2/PROBE3 三轮二分都在同一块板跑过），
是加打印，不是从零工程投入。

### 判决（负）：LPCON ICG 位图挪到 init 期写，**仍不清 MAC_ST**

```text
wifi-init-probe:   lpcon+20_icg=0x66660000        # after-init 就已是 0x66660000 ✓
wifi-init-probe: MAC_ST after init = 0x0000e000   # ★ 仍不清
panic 0
```

⇒ **时序对了、位置也对了，`MAC_ST` 依旧不动** ⇒ LPCON ICG 位图不是缺的那一步（保留改动，与 IDF 一致）。

### 更正：IDF 侧对照**不是新工程**，装置早就跑过

前面"需要真正的 IDF WiFi app、是主要工程投入"这句**写错了**。ADR 自己记着两处：

- **:1993-1997**：IDF 的 `examples/wifi/getting_started/station`（`idf.py --preview set-target esp32s31` 可直接构建）
  加一个每秒打印寄存器的小任务，烧到**同一块板**；实测 `DIAG: MAC_ST=0x00000000 CLK_CONF1=0x00000000
RST_CONF=0x00000000 POWER_ST=0x64646400`。
- **:2930-2933**：**同一个 example** 插桩（读 `0x20104CAC`/`0x20109C10`/`0x20109C14`/`0x20109C0C`）后同板跑。

⇒ 下一步是**把那套再跑一遍、多加几个 dump 点**：拷 example → `app_main` 里 `esp_wifi_init()` 前后读
`0x20104CAC`（更细就在 `esp_wifi_init_internal()` 各步之后插读）→ build → flash → 抓日志。

⇒ `idf-bootstrap` 的 stub `app_main` **不影响**它（只负责给链接一个入口、产 bootloader/分区表/flash_args）。

> [!warning] 跑前对齐两件事
> ① **同一份 sdkconfig / 分区表**（WiFi blob 版本与 NVS 布局要一致，否则对比不成立）；
> ② 读**同一个地址 `0x20104CAC`**，别用 IDF 的寄存器别名。

### ★★★ 决定性静态结论：**133 个 blob 目标文件里没有一处写 `MAC_ST` bits 13–15**

把 `components/esp_wifi/lib/esp32s31/*.a` 全部解开（`ar x`，133 个 `.o`），逐个反汇编搜 `20104cac`：

| 目标文件          | 命中 | 内容                                                                                                |
| ----------------- | ---- | --------------------------------------------------------------------------------------------------- |
| `hal_mac.o`       | 5    | 掩码 `0xFF0…` / `0xFF1…`（bits 16–23 那一组）                                                       |
| `pm.o`            | 4    | `hal_pm_unblock_txq` **清 bits 17–19**（`and 0xFFF1FFFF`）；另三处**置 bits 17–19**（`or 0xE0000`） |
| `ieee80211_api.o` | 1    | **只读**（诊断日志路径，`li a1,64` / `li a0,6`）                                                    |

⇒ **没有任何一处 `sw` 到 `MAC_ST` 的 bits 13–15。软件从不写这三位。**

⇒ 加上"我们写 0 清不掉、写 1 也不清"（只读硬件状态）⇒ 这三位**只可能由硬件清零**。

⇒ 于是"IDF 侧 init 里哪一步清掉它"这个问法要改：**IDF 那边也没有软件去写它**，
它一定是**硬件在某个操作完成后自己清的** ⇒ 差别根源不在"少写一个寄存器"，
而在**我们没执行到那个能让硬件完成动作的序列**。

### 同时修正：`esp_wifi_init_internal` 无法按源码插桩

它定义在 **`libnet80211.a:ieee80211_api.o`**（二进制 blob，`nm` 确认 `T esp_wifi_init_internal`），
IDF 源码里**只有声明**（`include/esp_private/wifi.h:437`）⇒ "在它各步之后插读"**做不到**。
可行替代：① 反汇编那个 `.o`（本轮已做）；② 在 IDF 侧**源码函数**上插桩（`esp_phy_enable`、`esp_clock_*`）；
③ 调试口对 `0x20104CAC` 设写监视点。

### 由静态扫描得出的**方向性修正**（并避免了一次重复实验）

| 寄存器       | 哪些 blob 目标文件碰它 |
| ------------ | ---------------------- |
| `0x20100800` | **无**                 |
| `0x20109C18` | **无**                 |
| `0x20109C10` | **无**                 |

⇒ 这三处**一个 blob 目标文件都不碰** ⇒ 那条路走的是 **ROM 代码**（blob 调 ROM 函数，ROM 再写这些寄存器）。

⇒ 而 ADR 早前已记：**ROM 的 `ic_mac_init()`（`0x2f800d9c`）试过并判负**
（调用前后 `is_lmac_idle` 仍 1、`mac` 仍 `0x0000e000`、自旋照旧）。

> [!warning] 差点重复实验
> 本轮本来准备"直接调 `ic_mac_init` 试试"——查候选清单才发现**早就做过**。
> 这就是那条纪律存在的理由：**改寄存器/调 ROM 函数前先查候选清单实验表**。

⇒ 到此**所有零成本/低成本路径都已走完**：

| 已否                                                              | 证据                             |
| ----------------------------------------------------------------- | -------------------------------- |
| 写 `MAC_ST`（0 或 1）                                             | 只读硬件状态位                   |
| `rst_wifimac` / `rst_wifibb` 脉冲                                 | 20 µs 宽仍无变化                 |
| 时钟四张图（SYSCON ICG / clk_conf1 / LPCON clk_conf / LPCON ICG） | 全部已在 IDF 值上                |
| `b14` / `b21` 置 1                                                | `b288` 仍 0                      |
| ROM `ic_mac_init`                                                 | 早前已判负                       |
| 从自旋桩让出                                                      | 记账模型不支持从 main 任意点切入 |
| 找 blob 里写 bits 13–15 的代码                                    | **不存在**                       |

⇒ **剩下唯一手段**：在 IDF 侧用调试探针对 `0x20104CAC` 设**写监视点**，直接抓"哪条 PC 让它变 0"
（需要 JTAG 探针；当前只有 `/dev/ttyUSB0` 串口，无 openocd）。
次优：在 IDF 侧**源码函数**上插桩，或起高优先级任务轮询 `MAC_ST` 拿时间点再与串口日志对齐。

### 合并校准：今天的结论**与本章 `§最终结论` 的既有结论是同一件事**

> [!warning] 先读这段，别把今天的推导当成新结论
> 本章**更早的「最终结论」**（`MAC deinit 在等 TX/RX 硬件忙位`那节）早就写着：这些位**复位即为 1、软件不可写**，
> 只有**真正完成 MAC/PHY 上电与初始化（DMA 环 + RF 前端）**才会清；裸机探针没有真实 PHY 收发链路，
> 所以永远不清——**这不是宿主钩子能修的问题**。
> 另有一节给了现成判据：**`hal_mac_is_dma_enable()`（ROM `0x2f800d4c`，无参）= `0`** ⇒ **DMA 环没建**。

⇒ 今天这条「bits 13–15 只读、全库无人写、只可能由硬件清零」**正是那条结论的独立验证**
（静态侧 133 个 `.o` 无一处写这三位；板侧写 0/写 1 都读回 1）。

⇒ 而"唯一候选 = 等 stop/deinit"（写在 `esp_wifi_start` 之后）**是弱化的重推导，且有逻辑洞**：
IDF 在 **start 之前**这三位就已经是 0，那时板子还没发过任何 TX/RX ⇒ 不存在"等收发停止"的阶段。
**正确框架**：IDF 的 init 期间完成了 **MAC/PHY 上电初始化（DMA 环 + RF 前端）**，我们没做。

### 更正：openocd 与 target cfg 都在，但**传输通道不在**

| 项                           | 状态                                                                                         |
| ---------------------------- | -------------------------------------------------------------------------------------------- |
| `openocd` 二进制             | ✓ 存在                                                                                       |
| `target/esp32s31.cfg`        | ✓ 存在                                                                                       |
| `interface/esp_usb_jtag.cfg` | ✓ 存在                                                                                       |
| **`/dev/ttyUSB0`**           | **CP2102N USB-to-UART**（`ID_VENDOR_ID=10c4` `ID_MODEL_ID=ea60`）——**不是**芯片内置 USB-JTAG |
| USB-JTAG 设备（VID `303a`）  | **未枚举**                                                                                   |

⇒ **工具与配置齐全，但没有 JTAG 传输通道** ⇒ 写监视点这条路**缺硬件**（需 ESP-Prog 或接出板子的 USB-JTAG 口）。

### 下一步（两条并行，主次明确）

| 线                                | 内容                                                                                                                                                                                                                                         | 判据 / 成本                                                                          |
| --------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| **主线：IDF 侧 osi adapter 插桩** | 在 IDF 的 **osi adapter 低频函数**（`wifi_reset_mac` / `wifi_clock_enable` / `wifi_clock_disable` / `wifi_on`）各加一行 `MAC_ST` printf；blob 按序调它们，**第一个打出 0 的函数名就是清位者**。⚠️ 别给 malloc/timer/queue 这类高频钩子加打印 | 基建现成（PROBE/PROBE2/PROBE3 + `/tmp/idf-station-probe`）；测完 `git checkout` 还原 |
| **并行：MAC 使能链实现**          | 补 **DMA 环 + RF 前端**的上电初始化                                                                                                                                                                                                          | `hal_mac_is_dma_enable()` 现读 **0**，是现成状态位判据                               |
| 备选：JTAG 写监视点               | `openocd -f interface/esp_usb_jtag.cfg -f target/esp32s31.cfg` → `break esp_wifi_init` → `awatch *0x20104cac`                                                                                                                                | **缺硬件**（无 303a 设备）                                                           |

> [!note] 实操提醒
> ① 烧 IDF app 会覆盖板上的 Zig 探针镜像 ⇒ 实验后刷回；
> ② 同板对比前**两边都擦 NVS 分区**（`nvs get_blob calls=15` 就是痕迹）；
> ③ 每条 dump 带**递增序号 + 时间戳**，缺号能看出流程没走到那一步。

### ★★★★★ 定位成功：**`wifi_clock_enable` 就是清位者**（IDF 侧 osi adapter 插桩）

按主线做法：在 IDF 的 S31 osi adapter（`components/esp_wifi/esp32s31/esp_adapter.c`）三个低频 wrapper 里
各加两行 `MAC_ST` printf，用现成的 `/tmp/idf-station-probe` 重建、烧板、抓串口。

```text
PROBE mac_st before_init=0x0000e000 rst=0x00000000 clk1=0x00000000 icg=0x00000000
PROBE MAC_ST before clock_en=0x0000e000
PROBE MAC_ST after  clock_en=0x00000000     ← ★★★ 就在这里清的
PROBE MAC_ST before clock_dis=0x00000000
PROBE MAC_ST after  clock_dis=0x00000000
PROBE mac_st after_init=0x00000000
PROBE MAC_ST before reset_mac=0x00000000
PROBE MAC_ST after  reset_mac=0x00000000
PROBE mac_st after_start=0x00ff1000
```

⇒ **`MAC_ST` 从 `0xE000` 变 `0` 的唯一一步是 `wifi_clock_enable` → `wifi_module_enable()`。**
⇒ `reset_mac` 之后**没变**（仍 0）⇒ **`rst_wifimac` 与这三位无关**，这解释了为什么手动脉冲一直无效。

### 但把它的整条链复刻过来，**仍不清**

`wifi_module_enable` 的汇编只有 `li a0,5` + 一次 `modem_clock_module_enable(5)`。其内部两件事：

1. `modem_clock_module_icg_map_init_all()`（逐 domain 的 ICG 图）
2. `modem_clock_device_control(WIFI_CLOCK_DEPS, true)`（7 个 device 各 `configure()`）

复刻了 2 的全部 7 个 device（含**从未写过的** `0x205871E0 = 0x3D`，即 `SOC_PLL_SOURCE_CG`）⇒ `MAC_ST` 仍 `0xE000`。

### ★ 机制差异：IDF 写 **ICG 的每个子字段**，我们**整寄存器覆盖**

`0x20109C0C`（`clk_conf_power_st`）是**多个 ICG 子字段共用**的：

```c
modem_syscon_ll_set_wifi_icg_bitmap(hw, b)      → hw->clk_conf_power_st.clk_wifi_st_map      = b;
modem_syscon_ll_set_modem_apb_icg_bitmap(hw, b) → hw->clk_conf_power_st.clk_modem_apb_st_map = b;
```

⇒ IDF **逐字段 RMW**（`set(domain, config|get)`）；我们是 `icg.* = 0x64646400` **整寄存器覆盖**，
把其他子字段（`clk_modem_apb_st_map` / `clk_modem_periph_st_map` / `clk_bt_st_map` / `clk_modem_fe_st_map` …）
**一起写成了常数撞上的值** ⇒ 单字段可能没错，但整域 ICG 握手配不起来。

⇒ **下一步（精确）**：查出每个 `set_*_icg_bitmap` 的位段，按"读该字段 → OR 配置值 → 只写回该字段"重写；
LPCON 侧（`0x2010F020`）同理。**不要再整寄存器赋值。**

### ★★★★★ IDF 侧 `wifi_clock_enable` 的八寄存器 before/after 快照（决定性 diff 表）

在 IDF 的 `wifi_clock_enable_wrapper` 里加 `dump_clk("BEFORE"/"AFTER ")`（八寄存器 + `0x205871E0` + `MAC_ST` + `dma`），
重编 station probe、烧板、抓串口。第一次 enable：

| 寄存器                | IDF BEFORE   | IDF AFTER        | 我们（对齐后）                  |
| --------------------- | ------------ | ---------------- | ------------------------------- |
| `c04` clk_conf        | `0x00201002` | `0x00201002`     | `0x00201002` ✓                  |
| `c08` force_on        | `0x0`        | `0x0`            | `0x1C`（blob 在 init→start 写） |
| `c0C` ICG             | `0x0`        | `0x64646400`     | `0x64646000`（差 zb nibble）    |
| `c10` rst_conf        | `0x0`        | `0x0`            | `0x0` ✓                         |
| `c14` clk_conf1       | `0x0`        | **`0x000007FF`** | **`0x000007FF`** ✓              |
| `f018` LPCON clk_conf | `0x1`        | **`0x00000003`** | **`0x00000003`** ✓              |
| `f020` LPCON ICG      | `0x0`        | `0x66660000`     | `0x66660000` ✓                  |
| `205871E0`            | `0x25`       | **`0x3D`**       | `0x3D` ✓                        |
| **`MAC_ST`**          | `0xE000`     | **`0x00000000`** | **仍 `0xE000`**                 |
| `dma`（`0x2f800d4c`） | `0`          | **`0`**          | `0`                             |

**三条硬结论**：

1. **`dma` 在 IDF 的 enable 前后都是 `0`** ⇒ **"DMA 环没建"不是这次清位的原因**
   （早前把忙位归因于 DMA/RF 上电，这条要收窄）。
2. **IDF 的 `clk_conf1` 只写 `0x7FF`**（我们原来 `0x38E7FF` 多 12 位）；`LPCON+0x18` 只写 `0x3`（我们原来 `0x7`）
   ⇒ 已按 IDF 收窄。
3. **八格全对上之后 `MAC_ST` 仍 `0xE000`** ⇒ **清位不是这些寄存器写造成的**。

### 两处我自己的实现 bug（都已修）

1. **ICG 值改到了另一个函数**（第 1090 行 vs 第 1187 行）⇒ `shellWifiClockEnable` 一直写旧值；
2. **`LPCON clk_conf`（`0x2010F018`）的写入整段被我删掉了** ⇒ 读回一直 `0x4`。

⇒ 所以之前"blob 把 ICG 写回"的判读**撤回**——是我们自己写回去了。

⇒ 下一步（唯一）：在 IDF 侧抓 `wifi_module_enable()` 的**调用轨迹**
（给 `modem_clock_module_enable` / `modem_clock_device_control` / 各 `configure` 各加一行打点）。
**寄存器已经对齐，剩下的差异只能在调用上。**

### 判决（负）：在 `modem_clock_device_control` 里 printf ⇒ **重启循环**

按"抓调用轨迹"的思路给 `modem_clock_module_enable` / `modem_clock_device_control` / `configure` 各加 `TRACE` printf，
重建 + 烧板 + 抓串口：

```text
TRACE enter modem_clock_module_enable(5)
TRACE deps=0x000003ec icg_init_done
（"TRACE device_control done" 0 条、"TRACE configure dev=" 0 条）
（"PROBE mac_st before_init" 出现 24 次 ⇒ 板子一直在重启）
```

⇒ **`device_control` 内部（持临界锁 + IRAM 上下文）的 printf 直接把板子搞崩，进入重启循环。**

⇒ 半截信息有用：**`deps = 0x000003EC`** = `WIFI_CLOCK_DEPS` 位图（7 个 device），且 `icg_map_init_all` 能跑完。

⇒ **这条路要用"先记录、后打印"的静态环形缓冲**（在 `device_control` 里只写数组，等 `esp_wifi_init()`
返回后再统一打印），**不能在里面 printf**。

⇒ IDF 树已还原；板子已刷回 Zig 探针（`INITWIN qsend=1 qrecv=2 clken=1` / `INIT OK` / `calling esp_wifi_start` 正常）。

### ★★★ IDF 的 enable 只改 **3 个寄存器**（都早已复刻）+ 一个方法学发现

整块 dump `MODEM_SYSCON`（`0x20109C00` 起 13 字）+ `0x205871E0`，enable 前后：

| 偏移                        | BEFORE   | AFTER            |
| --------------------------- | -------- | ---------------- |
| `0x00`/`0x04`/`0x08`        | 不变     | 不变             |
| **`0x0C` ICG**              | `0x0`    | **`0x64646400`** |
| `0x10` rst_conf             | `0x0`    | `0x0`            |
| **`0x14` clk_conf1**        | `0x0`    | **`0x000007FF`** |
| `0x18`/`0x1C`/`0x24`/`0x28` | 不变     | 不变             |
| `0x20`/`0x2C`/`0x30`        | 不变     | 不变             |
| **`hp1e0`**                 | `0x25`   | **`0x3D`**       |
| **`MAC_ST`**                | `0xE000` | **`0`**          |

⇒ **只有三个寄存器变化，而这三个我们早就都写了** ⇒ **内容层面完全对齐，`MAC_ST` 仍不清。**

**更正：那个 `0x38e7ff` 是故意写的，不是"污染"**（`init_probe.zig:69` 写明"关掉会让 FE/BB 时钟写序列 stall"）：

```text
CLKDMP[after-init]   icg=0x64646000  clk_conf1=0x000007ff  hp1e0=0x3d   ← 与 IDF 一致 ✓
CLKDMP[before-start] icg=0x64646400  clk_conf1=0x0038e7ff  hp1e0=0x3d   ← 被改回去了
```

| 时点           | `clk_conf1`  | 谁写的                                           | 意义                                         |
| -------------- | ------------ | ------------------------------------------------ | -------------------------------------------- |
| `after-init`   | `0x000007FF` | 我们的 `_wifi_clock_enable`（已对齐 IDF）        | 与 IDF 的 enable **逐位相同** ✓              |
| `before-start` | `0x0038E7FF` | 探针的 PHY/FE 时钟序列（**故意**，关掉会 stall） | 裸机没有 IDF 的 `esp_phy_enable`，只能自己补 |

⇒ **"我们的寄存器与 IDF 不同"要按行读**：`after-init` 那行**完全相同**；`before-start` 的差异来自
"裸机得自己做 PHY 时钟"这件事本身，**不是配置错误**。

⇒ "内容已对齐但 `MAC_ST` 仍不清"这条结论**成立**。下一步二选一：
① 把 PHY 段挪到 start 之后，让 `before-start` 保持 `after-init` 的值，做**干净对照**；
② 或抓 `wifi_module_enable()` 的**调用轨迹**（环形缓冲版）。

### ★★★★★ 环形缓冲轨迹：**清位的是 `dev=7` = `MODEM_CLOCK_WIFI_MAC`**

用**非打印环形缓冲**（`device_control` 里只写数组、不 printf，避开临界区崩溃）：

```text
TRC dump n=14 done=1
TRC 0 dev=2 en=1 mac_b=0000e000 mac_a=0000e000
TRC 1 dev=3 en=1 mac_b=0000e000 mac_a=0000e000
TRC 2 dev=5 en=1 mac_b=0000e000 mac_a=0000e000
TRC 3 dev=6 en=1 mac_b=0000e000 mac_a=0000e000
TRC 4 dev=7 en=1 mac_b=0000e000 mac_a=00000000   ← ★ 就是这一步清的
TRC 5 dev=8 en=1 mac_b=00000000 mac_a=00000000
TRC 6 dev=9 en=1 mac_b=00000000 mac_a=00000000
```

设备编号（`modem_clock_impl.h:48-70`）：

| idx   | 枚举                | configure                                   |
| ----- | ------------------- | ------------------------------------------- |
| 2     | `SOC_PLL_SOURCE_CG` | `HP_SYS_CLKRST.modem_conf = 0x3D`           |
| 3     | `COEXIST`           | LPCON ICG 位图                              |
| 5     | `WIFI_APB`          | `clk_conf1` 位                              |
| 6     | `WIFI_BB_44M`       | `clk_conf1` 位                              |
| **7** | **`WIFI_MAC`**      | **`clk_conf1.clk_wifimac_en = 1`（bit 0）** |
| 8     | `WIFI_BB`           | `rst_wifibb` 脉冲 + BB 时钟组               |
| 9     | `WIFI_BB_80X1`      | `clk_conf1` 位                              |

⇒ **清位动作 = 写 `clk_conf1` 的 bit 0（`clk_wifimac_en`）**，而它是设备循环里的**第 5 个**。

### 判决（负）：**严格照这个顺序重写，`MAC_ST` 仍不清**

```text
wifi-init-probe: MAC_ST after init = 0x0000e000     # 仍不清
panic 0
```

⇒ **同样的写、同样的顺序、同样的底色（`clk_conf1` 写前都是 `0`），IDF 清、我们不清。**

⇒ 寄存器/写序层面已穷尽。剩下的唯一解释是**调用时机**：`_wifi_clock_enable` 在 init 序列中的**相对位置**
可能与 IDF 不同（`clken=1` 两边一致，但位置未必）。

⇒ 下一步（最后一条）：在钩子里记录"当前 `event_count`"（我们已有），与 IDF 侧同一钩子的值对比——
不同则是时机差；相同则说明还有别的前置状态。

### 位号修正（重要 bug）+ ICG 回归 IDF 值

**`clk_conf1` 的位号我之前写错了**（`modem_syscon_struct.h:130-140`）：

| bit    | 字段                              |
| ------ | --------------------------------- |
| 0      | `clk_wifibb_22m_en`               |
| **2**  | **`clk_wifibb_44m_en`**           |
| 5      | `clk_wifibb_80x_en`               |
| **7**  | **`clk_wifibb_80x1_en`**          |
| 8      | `clk_wifibb_160x1_en`             |
| **9**  | **`clk_wifimac_en`** ← **清位点** |
| **10** | **`clk_wifi_apb_en`**             |
| 11     | `clk_fe_20m_en`                   |

⇒ 我之前写的"MAC=bit0 / APB=bit9"是**错的**：`bit0` 是 `clk_wifibb_22m_en`，MAC 是 **bit 9**、APB 是 **bit 10**。

同时 **ICG 回退到 `0x64646400`**：那个 zb nibble 的 `4` 是 **IEEE802154 域**的码
（`set_clock_domain_icg_bitmap` 把 802154 映射到 `clk_zb_st_map[11:8]`）⇒ `0x64646400` **本来就是 IDF 对齐值**，
我改成 `0x64646000` 反而制造了偏差。

修正后：

```text
wifi-init-probe: MAC_ST after init = 0x0000e000     # 仍不清
panic 0
```

⇒ **寄存器内容、位号、写序、ICG 全部对齐/修正后，`MAC_ST` 依旧不清。**

### 结论：寄存器层面**彻底穷尽**

两边跑的是**同一份 blob** ⇒ blob 调 `_wifi_clock_enable` 之前做的事**相同** ⇒
"调用时机不同"其实是"**启动环境底色不同**"的另一种说法：
**IDF 在 `app_main` 之前（bootloader / 早期启动）已经把某些 MAC/PHY 前置配好了，我们裸机没有。**

⇒ **唯一还没做的决定性实验**：把 IDF 的 `before_init` 打印扩成**全表 CLKDMP**
（八寄存器 + `0x205871E0` + MAC 块窗口），与我们的 `CLKDMP[before-init]` **逐格 diff**——
**底色不同的那一格，就是缺的那一拍。**

### ★★★★★ 全表 diff：找到唯一差异 `LPCON+0x18`，对齐后**仍不清**

把 IDF station 的 `before_init` 打印扩成全表（八寄存器 + `0x205871E0` + MAC 块），逐格对比：

| 寄存器                    | **IDF**          | **我们**         |                |
| ------------------------- | ---------------- | ---------------- | -------------- |
| `MAC_ST`                  | `0x0000E000`     | `0x0000E000`     | ✓              |
| `c04` clk_conf            | `0x00201002`     | `0x00201002`     | ✓              |
| `c08`/`c0C`/`c10`/`c14`   | 全 `0x0`         | 全 `0x0`         | ✓              |
| **`f018` LPCON clk_conf** | **`0x00000001`** | **`0x00000004`** | **✗ 唯一差异** |
| `f01C` LPCON force_on     | `0x00000004`     | `0x00000004`     | ✓              |
| `f020` LPCON icg          | `0x0`            | `0x0`            | ✓              |
| `hp1e0`                   | `0x00000025`     | `0x00000025`     | ✓              |
| `mac_c00`                 | `0x0`            | `0x0`            | ✓              |
| `mac_c10`                 | `0xf7c40000`     | `0xf7c40000`     | ✓              |

`f018` 字段：bit0 `clk_wifipwr_fo`（WiFi 电源域 force-on）/ bit1 `clk_coex_fo` / bit2 `clk_i2c_mst_fo` …

⇒ **IDF 的启动环境给的是 `clk_wifipwr_fo`（bit0）；我们被给成 `clk_i2c_mst_fo`（bit2）。**

对齐它（pre-init 置 bit0、清 bit2）：

```text
LPCON+18 fixed pre-init 0x4 -> 0x1 (IDF=0x1)
MAC_ST after init = 0x0000e000     # 仍不清
```

### 最终结论：差异**不在任何 init 前可观测的寄存器**

⇒ `before_init` 全表（10 寄存器 + MAC 块 + `hp1e0`）现在与 IDF **逐格相同**，`MAC_ST` 依旧 `0xE000`。

⇒ 只剩两个"非寄存器"方向：

1. **调用时点**：`_wifi_clock_enable` 在 init 序列里的位置不同（`clken=1` 只是计数相同，位置未必）；
2. **不可观测状态**：时钟树内部 FSM、或 IDF 的 bootloader 在 `app_main` 之前跑的 ROM 代码留下的、不落在这些寄存器上的副作用。

⇒ 判据很明确：**若两侧 `before_init` 相同、写序列也相同，而结果不同，必然有一个我们看不见的状态参与**——
这时只有**调试探针写监视点**或 **IDF 侧逐调用时间戳**能推进。

⇒ 寄存器层面的调查**已完全穷尽**。

### 补最后一格：`test_conf(+0x00) = 0x00000100` 也与 IDF 相同

```text
CLKDMP[before-init]  test_conf(+00)=0x00000100     # IDF c00 = 0x00000100  ✓
                     clk_conf(+04)=0x00201002     # IDF        0x00201002  ✓
CLKDMP[after-init]   test_conf(+00)=0x00000100     # 不变
```

⇒ **`before_init` 的可观测面（11 寄存器 + MAC 块 + `hp1e0`）现在全部与 IDF 一致**，
`lpcon+18` 那格也已用 pre-init 写 `0x1` 对齐过，`MAC_ST` 仍不清。

### 边界声明：寄存器层面的调查**到此为止**

| 已穷尽                          | 结论                          |
| ------------------------------- | ----------------------------- |
| boot 底色（11 寄存器 + MAC 块） | **与 IDF 逐格相同**           |
| IDF enable 的写集               | **只有 3 个寄存器**，全已复刻 |
| 写序（device 枚举 2→9）         | 已照抄                        |
| 位号（`clk_wifimac_en`=bit9）   | 已修正                        |
| ICG 两侧                        | 已对齐                        |
| 复位脉冲 / ROM `ic_mac_init`    | 无效 / 早前判负               |
| 133 个 `.o` 搜写 bits 13-15     | **不存在**                    |
| 自旋让出                        | 记账模型不支持                |

⇒ **剩下的只有"不可观测状态"**：时钟树内部 FSM / PMU 影子状态 / IDF bootloader 在 `app_main` 前留下的、
不落在这些寄存器上的副作用。

⇒ 唯一能推进的手段：**调试探针写监视点**（`openocd` 与 `target/esp32s31.cfg` 都在，缺的只是传输通道：
`/dev/ttyUSB0` 是 CP2102N UART 桥，无 VID 303a 设备 ⇒ 需 ESP-Prog 或接出板子的 USB-JTAG 口）。

### ★★ 新线索：`wifi_clock_enable` 的**调用次数**差很多

| 侧   | 次数                              | 来源                   |
| ---- | --------------------------------- | ---------------------- |
| IDF  | **9 次**（`CLKEN BEFORE` 行数）   | 覆盖 init + start 全程 |
| 我们 | **init 窗口内 1 次**（`clken=1`） | `INITWIN` 计数         |

⇒ 口径不同（IDF 是全程、我们只算 init 窗口），不能直接相减；但**定性差别清楚**：
IDF 在 init 期间就**连着调了多次**（前 4 次成对、第一次就把 `MAC_ST` 从 `0xE000` 清到 `0`），我们只调 1 次。

⇒ **blob 在两个环境里走的路径确实不同**——这解释了"寄存器全对齐却结果不同"。

**实测全程计数**：

```text
wifi-init-probe: CLKEN total=1 (IDF=9 over init+start)
```

⇒ **我们的 blob 只调 `_wifi_clock_enable` 一次，IDF 侧九次** —— 这是"blob 走不同路径"的**第一个直接读数**。

⇒ IDF 的 init/start 里有 **8 次额外的"取 WiFi 时钟"动作**（PHY / coex / 其他模块各自 acquire），
我们这边全部没发生 ⇒ **调用方不同，不是被调实现不同**。

⇒ 这也和"寄存器全对齐却结果不同"自洽：不是写错了，而是**多出来的那 8 次调用里有一次带来了
真正让 MAC 状态机启动的东西**。

⇒ 下一步：在 IDF 侧给每次 `wifi_clock_enable` 记 `__builtin_return_address(0)`，拿到 9 个调用者列表，
与我们的 1 次对照 ⇒ **缺的那 8 个调用者就是缺的那一拍**。

### ⚠ 更正：init 窗口内**两边都只调 1 次**（"9 次"是全程计数）

在 IDF 的 wrapper 里记 `__builtin_return_address(0)` + 调用前后 `MAC_ST`：

```text
CLKCALLER n=1
CLKCALLER 0 ra=4005700c mac_b=0000e000 mac_a=00000000
```

⇒ **IDF 在 init 窗口内也只调用 1 次**，且这一次就把 `MAC_ST` 清到 `0`。

⇒ 上一节"1 vs 9"是**口径错误**（那 9 次是全程）⇒ "缺 8 个调用者"**作废**。

### 很尖锐的悖论

| 项                | IDF                         | 我们         |
| ----------------- | --------------------------- | ------------ |
| init 窗口调用次数 | 1                           | 1            |
| 调用者            | `0x4005700c`（同一份 blob） | 同一份 blob  |
| 调用前寄存器全表  | 与我们**逐格相同**          | —            |
| 调用后的写        | `c0C`/`c14`/`hp1e0`         | 同（已对齐） |
| **`MAC_ST` 结果** | **`0x00000000`**            | **`0xE000`** |

⇒ **输入状态相同、调用相同、写相同、结果不同** ⇒ 只剩 **blob 自身在那一刻的不可见状态**
（内部变量、或它此前读过的 efuse/其他寄存器），**不是时钟寄存器**。

⇒ 下一步：**逐条对比 init 期间完整的 osi 钩子调用序列**（我们已有 `event_count` 与事件环；
IDF 侧用同样的钩子表插桩即可）。两边序列一旦出现分叉，分叉点就是答案——
比继续猜寄存器/efuse 更直接。

### ⚠⚠ 撤回"调用者不同"：两边是**同一个函数** `pm_attach`

我先看地址不同（IDF `0x4005700c` vs 我们 `0x40036f12`）就判"调用者不同"——**错**。反汇编对照**逐字节相同**：

| IDF（`pm_attach` 基址 `0x40056e20`，偏移 `0x1EC`） | 我们（基址推定 `0x40036d26`，偏移 `0x1EC`） |
| -------------------------------------------------- | ------------------------------------------- |
| `40056ff8: sb zero,289(s0)`                        | `40036efe: sb zero,289(s0)`                 |
| `40056ffc: li a6,0`                                | `40036f02: li a6,0`                         |
| `40056ffe: lw a5,248(a5)`                          | `40036f04: lw a5,248(a5)`                   |
| `40057002: sw a6,428(s0)`                          | `40036f08: sw a6,428(s0)`                   |
| `40057006: sh zero,398(s0)`                        | `40036f0c: sh zero,398(s0)`                 |
| `4005700a: jalr a5`                                | `40036f10: jalr a5`                         |
| `4005700c: li a5,3`                                | `40036f12: li a5,3`                         |

⇒ **同一个函数 `pm_attach`**（`lw a5,248(a5)` = osi 表偏移 248 = index 62），
地址不同**只因链接顺序**（我们的 `.flash.text` 从 `0x40000020` 起）。

⇒ "调用者不同"**作废**。悖论回到原样：

> **同一份 blob、同一个函数、同一个调用点（同一段指令）、同一份寄存器底色、同样的写序列 ——
> `MAC_ST` 一个清一个不清。**

⇒ 唯一解释只剩 **blob 自身在那个时刻的内部状态**（`pm_attach` 的 `s0` 上下文、它之前读过的 efuse /
其他寄存器、或此前的调用历史）。

⇒ 下一步：**对比 init 期间完整的 osi 钩子调用序列**。两边表同构（hook id 就是 IDF 表下标），
我们已有事件环；IDF 侧在 `esp_adapter.c` 给每个 entry 记下标即可 ⇒ **序列的分叉点就是答案**。

### 拿到我们侧完整的 osi 调用序列：**init 窗口内 152 次**

把事件环从 8 扩到 64：

```text
wifi-init-probe: OSISEQ n=152 (ring=64)
OSI 0  timer_setfn    a0=0x2f0173d0 a1=0x40034698
...
OSI 9  queue_send_ok  a0=0x0 a1=0x64646400      ← a1 就是 ICG 值
OSI 10 coex_rel       a0=0x0 a1=0x604
OSI 11 wifi_clk_en    a0=0x0 a1=0x0             ← 我们的 `_wifi_clock_enable` 在第 11 位
OSI 12 calloc / 13 zalloc / 14 alloc
OSI 15 coex_interval / 16-17 timer_setfn / 18 timer_disarm / 19 semphr_give
```

（环 64 条、`n=152` ⇒ 只剩前 64 条可见；完整序列需再放大或分段记录。）
归档：`s31-firmware/logs/ch25-osi-seq-boot.log`。

⇒ 这条序列现在可与 IDF 侧逐条 diff —— **IDF 侧需给 `esp_adapter.c` 那张表的每个 entry 加"记下标"包装**
（128 个 entry，机械工作；或只包前 30 个高频项，因为分叉点通常很早）。

⇒ 附带一个解释：**`OSI 9 queue_send_ok a1=0x64646400`** —— blob 自己把 `0x64646400` 传出去，
所以**我们写 `0x64646000` 之后读回变成 `0x64646400` 是 blob 又写了一次**，不是我们写错。

### ⚠ 更正：`wifi_clk_en` 实际在 **139/152** 位（不是 11）

"第 11 位"是**环里最后 64 条窗口内的相对索引**——环只保最后 N 条，而 dump 循环从 `events[0]` 读，
整体错位了 88。

修正两处：

1. **环 64 → 256**（init 实测 152 条，一次装下；`HookEvent` 12 B ⇒ 3 KB `.bss`）；
2. **dump 起点改为 `event_count - n`**（环语义是"最后 n 条"）。

修正后：

```text
wifi-init-probe: OSISEQ n=152 ring=256 base=0
OSI 0 mutex_create / 1 mutex_lock / 2 calloc / 3 zalloc / 4 alloc / 5 calloc …
OSI 139 wifi_clk_en a0=0x0 a1=0x0        ← **`_wifi_clock_enable` 在 139/152 位**
```

⇒ **`wifi_clock_enable` 发生在 init 的接近末尾**（139/152），不是开头。之前"前 20 条里就有"的判读作废。

⇒ 顺带撤一条**伪线索**：`OSI 9 queue_send_ok a1=0x64646400` 里的 `a1` 只是 `note()` 记的参数，
与 `0x20109C0C` 内容无关；静态扫描也已证明 blob 从不写 ICG ⇒ **"blob 自己写 ICG"不成立**。

归档：`s31-firmware/logs/ch25-osi-seq-boot.log`（完整 152 条）。

### ★ 闭环：ICG 的 `0x64646400` 是**我们自己写的**（`shellPhyEnable`），且正是 IDF 的值

**① 静态扫描证明 blob 从不写 ICG**：133 个 blob `.o` 全扫 `0x20109C0C` —— **无任何 `.o` 命中**。

**② 那是谁写的？我们自己的 `_phy_enable` 钩子**：

```zig
fn shellPhyEnable(modem: u32) callconv(.c) usize {
    const icg: *volatile u32 = @ptrFromInt(0x2010_9C0C);
    icg.* = 0x6464_6400;      // ← 这里
```

⇒ `shellPhyEnable` 在 init 期间把 ICG 写成 `0x64646400` —— **正是 IDF 的实测值**
⇒ **ICG 一直是对的**，"写 `0x64646000` 读回变 `0x64646400`"就是这一步覆盖。

⇒ **ICG 这条线彻底关闭**（blob 不写、我们写的就是 IDF 值）；`queue_send_ok a1=0x64646400` 那条伪线索一并作废。

### ★★★ 修掉一个 instrumentation bug + 实现真·`clock_disable`

**① 标签错位**：`hook_ids` 下标与 clock/coex 里的 `note()` id **系统性错开一位**：

| 函数                        | 原 id | 实际标签           | 改成              |
| --------------------------- | ----- | ------------------ | ----------------- |
| `shellWifiClockDisable`     | `21`  | `wifi_clk_en` ❌   | **`22`**          |
| `shellWifiResetMac`         | `22`  | `wifi_clk_dis` ❌  | **`23`**          |
| `shellWifiClockEnable` 入口 | 无    | —                  | **补 `note(21)`** |
| ICG 写入                    | `20`  | `queue_send_ok` ❌ | **`33`**          |

⇒ **之前"OSI 139 `wifi_clk_en`"其实是 `clock_disable`**；修正后是 `OSI 137 wifi_clk_en` → `OSI 140 wifi_clk_dis`
⇒ **两边 init 都做了 enable→disable 一对**（与 IDF 一致）。

**② `shellWifiClockDisable` 原来是空桩**（只 `note` 不做事），而 IDF 的 `wifi_module_disable()` 会**真断电**
（deps 反向 `configure(false)` + `SOC_PLL_SOURCE_CG` 写 `0x25`）。已按 IDF 反向顺序实现：
`80x1 off → BB 组清 + rst_wifibb 脉冲 → MAC(bit9) off → 44M/APB off → LPCON ICG 清零 → hp1e0=0x25`。

**结果**：

```text
MAC_ST after init = 0x0000e000     # 仍不清
irq-sample … mac=0x00fff000         # start 仍在自旋
panic 0
```

⇒ **补上真·断电后仍不清** ⇒ 这条也不是（但标签修复保留，否则后续序列对照全读错）。

### 标签全部修好 + **真断电确实生效**（`hp1e0` 走 `0x3d → 0x25 → 0x3d`）

修掉剩下的 id 冲突（`shellCoexInit` 的 `23`→**`24`**；`hook_ids` 追加 **`icg_write`（下标 35）**，
`note_id_max` → `35`），板侧序列现在正确：

```text
OSI 137 wifi_clk_en a0=0x0 a1=0x0
OSI 138 icg_write   a0=0x0 a1=0x64646400      ← 原来错标成 queue_send_ok
OSI 140 wifi_clk_dis a0=0x0 a1=0x0
```

**`hp1e0`（`SOC_PLL_SOURCE_CG`）三时刻**：

```text
before-init  0x00000025
after-init   0x00000025     ← 我们的 disable 真写进去了（IDF disable 值就是 0x25）
before-start 0x0000003D     ← 之后又被 enable 回 0x3D
```

⇒ **`enable → disable → 再 enable` 的完整周期确实发生了**（`0x25 → 0x3D → 0x25 → 0x3D` 链条可见）。

⇒ **而 `MAC_ST` 仍是 `0x0000E000`** ⇒ **真·断电/上电周期也不是答案。**

⇒ **"时钟域"这条线（门、源、顺序、断电周期）已全部实测且全部无效。**
⇒ 剩下更偏向 **LMAC 固件/启动状态**（bits 13-15 = "LMAC 未启动"），而不是任何时钟寄存器配置。

### ★★★★★ MAC 块 4 KB 全窗口 diff：差异精确定位到 **`0x201044EC` 的 bit 6 / bit 9**

逐级用分段 hash 缩小（逐字 dump 1 KB 个字会淹掉串口）：

| 层级              | 结果                                                               |
| ----------------- | ------------------------------------------------------------------ |
| 整窗              | IDF `fda046e5`/`1d7b2820` vs 我们 `499d6ebe`/`bd8c0cdc` ⇒ **不同** |
| 4 个 quarter      | Q0 ✓、Q2 ✓、**Q1 ✗**、**Q3 ✗**（Q3 含 `MAC_ST`，已知）             |
| Q1 的 16 个 block | block 0-2 ✓、**block 3 ✗**、block 4-15 ✓                           |
| block 3 的 16 字  | **只有 `0x201044EC` 不同**                                         |

| 地址         | IDF          | 我们         | 差                                                     |
| ------------ | ------------ | ------------ | ------------------------------------------------------ |
| `0x201044EC` | `0x000102C0` | `0x00010080` | xor `0x240` ⇒ **bit 6 与 bit 9 在 IDF 为 1、我们为 0** |
| 其余 15 字   | —            | —            | **完全相同**                                           |

⇒ **整个 4 KB MAC 块里，与我们不同的就只有这一个字、这两位**（外加 `MAC_ST` 忙位）。

⇒ `0x20104xxx` 是 **Wi-Fi MAC 私有寄存器块**（IDF 的 `soc/esp32s31/**` 头文件里没有定义），只能反查写者。

**静态搜索结果**：`201044ec` 直接常量**无人命中**（`base+offset` 访问）；`201044` 前缀见
`hal_mac_ctl.o`(45)/`hal_debug.o`(22)/`hal_mac_tx.o`(10) 等；`addi …,236`（= `+0xEC`）只出现在
`hal_debug.o`，而那是 **`lw`（读）**，不是写 ⇒ **写者仍未定位**。

⇒ 下一步：在 `0x20104400` 基址 + 偏移的访问里找**写 `+0xEC`**；或对该地址设写监视点（缺 JTAG）。

⇒ **已拿到的硬事实**：MAC 域状态差异 = **两个具体的位**，不再是模糊判断。

### ★★★★ 判决：`0x201044EC` **写不粘**（只读状态位）⇒ 它是**症状**，不是病因

把全 4 KB 里唯一不同的那个字补上 IDF 的 bits 6/9：

```text
wifi-init-probe: 0x201044EC fixed 0x10080 -> 0x10080 (IDF=0x102C0)
```

⇒ **写入完全没生效**（读回仍是 `0x10080`，bit 6/9 仍为 0）。

⇒ 它和 `MAC_ST[15:13]` 一样是**只读状态位**：**反映** MAC 内部状态，而不是**配置**它。
⇒ **这唯一一个"不同的字"也不是病因**，而是"MAC FSM 没启动"的另一个表征。

### 寄存器层面**全部关闭**

| 层                                | 状态                                     |
| --------------------------------- | ---------------------------------------- |
| 时钟寄存器（门/源/顺序/断电周期） | 全部对齐，全部无效                       |
| MAC 块 4 KB                       | 唯一差异 `0x201044EC` ⇒ **只读，写不进** |
| `MAC_ST[15:13]`                   | 只读，写不进                             |
| blob 软件写点                     | 133 个 `.o` 无人写这两处                 |
| osi 调用序列                      | 两边同构（enable→disable，无 reset_mac） |

⇒ **所有可观测且可写的状态都已对齐；所有仍不同的量都是只读状态位。**

⇒ 这只能是 **MAC/PHY 层面某个我们没执行的动作**（LMAC 固件加载/启动，或 ROM 在 IDF bootloader 阶段做的某事），
它在寄存器空间里**只留下只读的状态痕迹，不提供配置入口**。

### 判决（负）：新前提下重测 ROM `ic_mac_init(0)`（正确 ABI），仍不清

```text
wifi-init-probe: ic_mac_init(0) rc=0 MAC_ST=0x0000e000
panic 0
```

⇒ **`ic_mac_init(0)` 返回 0（成功），但 `MAC_ST` 仍是 `0xE000`** ⇒ 真正缺的不是这个调用本身。

### 全部已否路径（新前提下的干净完整清单）

| #   | 路径                                                   | 结果                                     |
| --- | ------------------------------------------------------ | ---------------------------------------- |
| 1   | 直写 `MAC_ST`（0 / 1 / 全 1）                          | 只读，读回恒为 1                         |
| 2   | 直写 `0x201044EC`（唯一差异字）                        | 只读，读回不变                           |
| 3   | `rst_wifimac` / `rst_wifibb` 脉冲（20 µs，含 in-hook） | 无效                                     |
| 4   | 时钟八寄存器对齐（门 / 源 / ICG 两侧 / `hp1e0`）       | 全部已是 IDF 值                          |
| 5   | 时钟写序（IDF device 枚举 2→9）                        | 已照抄                                   |
| 6   | `clk_conf1` 位号（MAC=bit9 / APB=bit10）               | 已修正                                   |
| 7   | 真·`clock_disable`（enable→disable→enable 完整周期）   | `hp1e0` 走 `0x3d→0x25→0x3d`，仍不清      |
| 8   | `b14` / `b21` 置 1                                     | `b288` 仍 0                              |
| 9   | **ROM `ic_mac_init(0)`（新前提 + 正确 ABI）**          | **rc=0，仍不清**                         |
| 10  | 从 `esp_wifi_start` 自旋里让出                         | 记账模型不支持                           |
| 11  | 133 个 `.o` 静态搜写 bits 13-15 / `0x201044EC`         | **无人写**                               |
| 12  | osi 调用序列对照                                       | 两边同构（enable→disable，无 reset_mac） |

⇒ **结论收敛为一句**：

> **所有可写且可观测的状态都已与 IDF 一致；所有仍不同的量（`MAC_ST[15:13]`、`0x201044EC` 的 bit6/9）
> 都是只读状态位**，只能由硬件/固件改变。裸机上缺的是一个**无法通过任何寄存器写触发的 MAC/PHY 启动动作**
> （LMAC 固件加载/启动，或 ROM 在 IDF 二级 bootloader 阶段完成的初始化）。

### 收尾：两个待落档项的确认 + 下一轮零成本抓手

**① `station before_init` 全表 diff 的判读**（已归档于上节）：唯一差异是 `f018`
（IDF `0x1`=`wifipwr_fo` vs 我们 `0x4`=`i2c_mst_fo`）；**pre-init 对齐成 `0x1` 后 `MAC_ST` 仍 `0xE000`**
⇒ 该差异**不是**病因。

**② ICG 语义更正**（已归档）：blob 从不写 `0x20109C0C`（133 `.o` 扫描）；写它的是我们自己的 `shellPhyEnable`
（`0x64646400` = IDF 值）⇒ **ICG 一直是对的**。

**③ 实验开关归位**：`ic_mac_init(0)` 已收进既有开关 `probe_manual_ic_mac_init`（默认 `false`），
不再有第二个无条件调用点 —— 复跑时翻开关即可。

**下一轮零成本抓手**：`hal_mac_is_dma_enable()`（ROM `0x2f800d4c`，无参）两边都是 `0`，
但它与清位动作的**时间相关性**还没测过 —— 在 IDF 侧把它也进环形缓冲，看它是否在 `dev=7` 清位的**同一拍**变化。
若 IDF 侧它在清位后变 `1`（而我们永远 `0`），它就是比 `MAC_ST` 更早的"LMAC 起来了"信号。

### 判决（负）：`hal_mac_is_dma_enable()` 在 IDF 的**每一次** configure 里都是 `0`

在 IDF 的 `modem_clock_device_control` 循环里，每次 `configure` 前记 `hal_mac_is_dma_enable()`（ROM `0x2f800d4c`）与 `MAC_ST`：

```text
DMASEQ n=14
0 dev=2 dma_enable=0 mac_before=0000e000
1 dev=3 dma_enable=0 mac_before=0000e000
2 dev=5 dma_enable=0 mac_before=0000e000
3 dev=6 dma_enable=0 mac_before=0000e000
4 dev=7 dma_enable=0 mac_before=0000e000   ← 清位就发生在这里
5 dev=8 dma_enable=0 mac_before=00000000
6 dev=9 dma_enable=0 mac_before=00000000
7..13（disable 路径）dma_enable=0
```

⇒ **`dma_enable` 全程 `0`，包括 `dev=7` 清位之后。**

⇒ **IDF 在 init 期间也从未建起 DMA 环** ⇒ **DMA 环既不是清位原因，也不是两边差异的判据。**

⇒ 早前"忙位要等 DMA 环 + RF 前端上电"这条假设**正式排除**；
`hal_mac_is_dma_enable()` 也不是"LMAC 起来了"的更早信号（IDF 侧同为 0）。

### ⚠ 撤回：「malloc 5 vs 23」**不可比**（数的是不同表项）

在 IDF 的 `wifi_malloc` / `wifi_zalloc_wrapper` / `wifi_calloc` / `mutex_lock_wrapper` 里加计数器：

```text
HCNT malloc=5 zalloc=6 calloc=6 mutex_lock=28
```

与我们直方图 `malloc=23 / zalloc=10 / calloc=4 / mutex_lock=25` 相比，`malloc` 差 4.6 倍 —— **看似重大分叉，其实不成立**：

```zig
// 我们的 note(8, ...)（标签 "malloc"）在 shellMallocInternal 里
fn shellMallocInternal(size: usize) callconv(.c) ?*anyopaque {
    note(8, size, 0);          // ← 我们数的是 _malloc_internal
```

⇒ **IDF 的计数器挂在 `_wifi_malloc`，我们数的是 `_malloc_internal` —— 两个不同表项** ⇒ 这条对比**作废**。

⇒ **教训**：做两侧计数/序列对比前**必须确认是同一个表项**——
这已是本课题**第三次**因"标签/表项错位"产生的假线索（前两次：ring 起点错位、`note` id 与 `hook_ids` 错位）。

⇒ 要做对：计数器挂在我们**同样标注**的表项上，或更稳 —— **两侧都按"表下标"计数**，不靠名字。

### ⚠ 一次假警报：**不能用文本解析比对 `wifi_os_adapter.h` 字段序**

用新加的 `osi.indexOf()` 验证"我们的 128 字段镜像与 IDF 头是否同序"，对头文件做正则提取：

```text
IDF 128 个函数指针 / 我们 127 个（去掉 _version）
首个分叉 @53: IDF=_phy_common_clock_enable  我们=_phy_update_country_info
（后续整体错位 2 项）
```

⇒ 表面像"我们的表从第 53 项起整体错位 2 位"——**但这是假警报**。

该头文件有 **9 处 `#if`**，其中至少 3 处按目标裁剪，含 **S31 专属**字段：

```c
#if CONFIG_IDF_TARGET_ESP32S31
    int (* _coex_configure_preemption_end_cb)(bool is_register, int(*cb)(uint32_t));
#endif
```

⇒ **纯文本解析取到的是"所有分支全算"的顺序**，必然与实际 S31 生效顺序不同。
这正是 `osi.zig` 注释里早就写过的坑（"**不要**用文本解析"）—— 我这次又踩了一遍。

**独立证据表明布局是对的**：`INITWIN … clken=1` ⇒ blob 调 `_wifi_clock_enable` 时**确实落到了我们的
`shellWifiClockEnable`**；若从第 53 项起错位 2 位，那次调用会落到别的槽位，`clken` 就不会是 1。

⇒ **正确做法**：用 `riscv32-esp-elf-gcc -E -P` 带真实 `sdkconfig.h` 预处理再取字段（命令在 `osi.zig` 注释里）。
⇒ 结论：**布局无需修改**；`indexOf()` 仍有用（读的是我们自己的结构，无裁剪问题），但**不能与未预处理的头文件比对**。

### ✅ 用正确方法验证：128 字段镜像**完全正确**

按 `osi.zig` 注释里的正确做法（`riscv32-esp-elf-gcc -E -P` + 真实 `sdkconfig.h` + S31 头路径）取**实际生效**字段序：

```text
S31 生效函数指针数: 126
我们的函数指针数:   127（去掉 `_version` 后）
✅ 前 126 项完全一致
```

|          | 末 4 项                                                                                        |
| -------- | ---------------------------------------------------------------------------------------------- |
| IDF(S31) | `_wifi_bb_sleep_retention_attach` / `_detach` / `_wifi_mac_sleep_retention_attach` / `_detach` |
| 我们     | 同上 4 项 **+ `_magic`**                                                                       |

⇒ 我们的布局 = **`_version` + 126 个函数指针 + `_magic` = 128** —— 与 IDF 的 S31 生效结构**完全一致**。
⇒ **布局问题彻底排除**（"错位 2 项"确认为文本解析假警报）。

> [!note] 可复核的正确方法
> `$GCC -E -P -I firmware/idf-bootstrap/build/config -I $IDF/components/esp_wifi/include … -include sdkconfig.h`
> 然后**按 `;` 切分声明语句、每条取第一个 `(*name)`**（否则嵌套函数指针参数 `int (*cb)(int)` 会被误当字段）。

### ★★★ 完整子序列对照：**两边逐项一致**（osi 层正式关闭）

补上 `esp_coex` 侧的两个记录点（共用同一个环）后：

```text
IDF  (46): 1, 3, 1×23, 2×12, 5, 6, 2, 2, 3, 1, 1, 2, 1, 1, 3
我们 (43): 1, 3, 1×23, 2×12, 5, 4, 6, 2, 2, 3, 1
```

（`1=mutex_lock 2=timer_setfn 3=semphr_give 4=coex_wifi_release 5=clk_en 6=clk_dis`）

| 段     | IDF          | 我们           |
| ------ | ------------ | -------------- |
| 开头   | `1, 3`       | `1, 3` ✓       |
| 中段   | `1 × 23`     | `1 × 23` ✓     |
| 再中段 | `2 × 12`     | `2 × 12` ✓     |
| 时钟段 | `5, 6`       | `5, [4], 6`    |
| 收尾   | `2, 2, 3, 1` | `2, 2, 3, 1` ✓ |

**那个 `4` 是标签问题**：我们序列里的 coex 条目只有 `coex_rel` 与 `coex_interval`（**没有** `coex_req`、**没有**
`coex_wifi_release`），而 `hook_ids[29]="coex_rel"` 对应的 `note(29)` 实际写在 **`shellCoexSchmIntervalSet`** 里
⇒ 我们的 "coex_rel" = **`coex_schm_interval_set`**，与 IDF 的 `_coex_wifi_release` **不是同一个钩子**。

⇒ **排除该项后，两边 6 个可比钩子的序列与计数逐项相同** ⇒ **`osi` 调用层同构，正式关闭。**

⇒ 课题剩余解释压缩成一句：

> **osi 层完全同构、所有可写寄存器完全同构，而 `MAC_ST[15:13]`（及 `0x201044EC` bit6/9）这些只读状态位仍不同**
> ⇒ 差异发生在 **osi 之下、寄存器可见面之外**（MAC/PHY 内部固件，或 ROM 的早期初始化）。

### 判决（负）：`_coex_init` 返回失败后，coex 簇仍在、`MAC_ST` 仍不清

动机：我们序列里有 coex 调度簇（`timer_setfn` 连发 + `coex_schm_interval_set`），IDF 侧没有——
怀疑"我们的 coex 桩一律返回成功"让 blob 走了 coex 分支。把 `shellCoexInit` 改成返回 `1`
（仍调用真 `coex_init()`，只改返回值）：

```text
INITWIN qsend=1 qrecv=2 rstmac=0 clken=1 semcreate=2 semnull=0
INIT OK, arena free=312168/350352 B, bad_handle=0, blocking_refused=4
（timer_setfn / coex 相关条目仍有 16 条）
MAC_ST after init = 0x0000e000
panic 0
```

⇒ **三态判据落在第二态**：coex 簇**不消失**、`MAC_ST` **不清**、init 照常成功
⇒ **`coex` 是旁支，不是门闩**（blob 容忍 `coex_init` 失败并照常走完 init）。

⇒ 开关已翻回 `false`。⇒ "coex 分支"假设排除 —— 与 osi 层同构的结论一致（那条 `4` 本就是标签错位）。

### 排除：`.data` 初始化不是缺口（镜像段核对）

怀疑过一条：我们的 `start.zig` 步骤 ①–⑥ 里**只有清 `.bss`、没有显式 `.data` 拷贝**——
若 blob 的已初始化全局变量因此是垃圾，它的状态机就可能走不同分支。

核对镜像段（`esptool image-info`）：

```text
Segments: 5
  1  0x000a8  0x2f000000  DRAM/IRAM
  2  0x0cbe0  0x2f0000b0  DRAM/IRAM
  4  0x081f0  0x2f00cc90  DRAM/IRAM     ← 0x2f00cc90 + 0x81f0 = 0x2f014e80
```

而 `.data` 在 ELF 里 `VMA 0x2f00f660`、size `0x5820` ⇒ `+0x5820 = 0x2f014e80` **正好等于段 4 的终点**。

⇒ **`.data` 确实被打进 flash 镜像（段 4），由 IDF 二级 bootloader 拷到 RAM** ⇒ **不是缺口**。
⇒ `.bss` 由 `start.zig` 步骤 4 清零，也在镜像 `memsz > filesz` 覆盖内 ⇒ 同样没问题。

⇒ 本节把 `.data`/`.bss` 这条判负（见上），与本章 §已排除的假设 表中已有的
「tick handler 没跑 / 软件定时器没人 fire / 时钟没给」等项并列；其中**定时器**一项本章早有两级证据：
弱观测——blob 在 init 期间只注册回调（`timer_setfn` **14** / `timer_disarm` **7**）而从未 arm
（`timer_arm` · `timer_arm_us` **均为 0**）；**强判决**——`forceArmAll()` 把 14 个回调全部强制上膛，
经 trap 的 `serviceTimers()` 走真实路径 fire（`forceArmAll armed=14`、`trace timer_fire × 14`、
`timers fires=14`），**状态机不推进、`MAC_ST` 不变** ⇒ 定时器路径判负。
