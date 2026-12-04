# S31 Thread Border Router（thread-lab）

ESP32-S31-Korvo-1 上的 Thread Border Router：Wi-Fi STA 接手机热点，802.15.4 跑 Thread，HTTP 提供设备列表，UDP 应答 App 的发现请求。套件总览与联调步骤见 [practice/thread-lab](../README.md)，接口契约见 [PROTOCOL.md](../PROTOCOL.md)。

## 关键实现

| 文件                     | 作用                                                 |
| ------------------------ | ---------------------------------------------------- |
| `main/esp_ot_br.c`       | Wi-Fi STA、共存、Thread 启动、骨干网、HTTP、UDP 发现 |
| `main/Kconfig.projbuild` | 热点 SSID / 密码（存进 gitignore 的 `sdkconfig`）    |
| `main/esp_ot_config.h`   | OpenThread 平台配置（取自 IDF `ot_br` 示例）         |
| `partitions.csv`         | nvs + 4 MB app                                       |

- 共存：`esp_coex_wifi_i154_enable()` 在 `esp_wifi_init()` 之后、`esp_wifi_start()` 之前调用，顺序同 IDF `ot_br` 示例。
- 省电：`esp_wifi_set_ps(WIFI_PS_NONE)` 只为降低延迟；开省电时 ping 均值约 64 ms，关后约 26 ms，Wi-Fi 一侧都不丢包。但常开会让 Thread 一侧明显丢帧：三块板实验里发往本机的帧只有约 57% 一次成功，改成 `WIFI_PS_MIN_MODEM` 后 86% 以上（对照见[抓包说明](../sniff/README.md)）。量 Thread 时先改这一行。
- 断线：`WIFI_EVENT_STA_DISCONNECTED` 时自动 `esp_wifi_connect()`，热点开关无需重启。
- 设备列表：本机 + `otThreadGetNextNeighborInfo()`；邻居里的 Leader 通过与 Leader RLOC 比较标出。
- `DIAG_NO_THREAD=1`：编出不含 Thread 的诊断固件，用来区分 Wi-Fi 问题和共存问题。
- 抓包：`idf.py --preview menuconfig` 打开「Thread lab: 802.15.4 frame tap」，串口会输出每一帧的 `OT-TAP` 行和每次发送的结果，用法见 [抓包说明](../sniff/README.md)。抓包量大时带上 `sdkconfig.defaults.tap`（tap 打开、串口 2 Mbaud）：每次构建都加 `-DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.tap"`；`sdkconfig` 里有热点凭据，不要删它。

## 构建与烧录

```bash
idf.py --preview set-target esp32s31
idf.py --preview menuconfig # Thread lab: S31 border router → 填热点 SSID / 密码
idf.py --preview -p /dev/ttyUSB0 build flash monitor
```

S31 是 preview target，`idf.py` 必须带 `--preview`。新增 Kconfig 选项后要先 `idf.py --preview reconfigure`。

## 预期日志

```text
I (4887) s31_br: Wi-Fi STA up: SSID=test ip=10.64.93.219
I (4887) s31_br: Discovery responder listening on UDP 49199
I(5557) OPENTHREAD:[N] Mle-----------: Role detached -> leader
I (10047) s31_br: Thread state: role=leader network=OpenThread-5832 panid=0x5832 channel=24 neighbors=1
I (5987) s31_br: Discovery probe from 10.64.93.4:57050
```

`BorderRouting-: Failed to send RS` 是热点不下发 IPv6 RA 导致的骨干侧 ND 失败，不影响设备列表。
