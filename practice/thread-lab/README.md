# Thread 实验室（S31 Border Router + 节点 + Android App）

两块或三块 Espressif 板子组成一个 Thread 网络：ESP32-S31 做 Border Router（Wi-Fi STA 接手机热点），节点是 ESP32-C6，或者再加一块 S31；手机上的 App 自动发现 S31 并展示网络里的设备。三块板时 Border Router 居中转发，用来做 A → B → C 两跳实验（见 [抓包说明](sniff/README.md)）。

## 拓扑

```text
Pixel 8a ──热点── S31 (Wi-Fi STA + Thread BR) ──802.15.4 ch24── C6 (Thread 节点)
   App ──HTTP 80 / UDP 49199──▶ S31 的 DHCP 地址
```

| 路径          | 说明                                                                                         |
| ------------- | -------------------------------------------------------------------------------------------- |
| `s31-br/`     | S31 Border Router 固件（HTTP `/devices`、`/status`，UDP 发现）                               |
| `c6-node/`    | C6 Thread 节点固件（开机自动入网）                                                           |
| `s31-node/`   | S31 Thread 节点固件，和 `c6-node` 同一份代码，只有板级配置不同                               |
| `android/`    | Android App（自动发现 + 2 秒轮询设备列表）                                                   |
| `PROTOCOL.md` | 固件与 App 的共同契约（发现报文、JSON 字段、dataset）                                        |
| `SPEC.md`     | 需求、设计决策与实测结论                                                                     |
| `common/`     | 各工程共用的固件代码：节点逻辑、抓帧导出、`lab send` 大报文测试，见 [说明](common/README.md) |
| `sniff/`      | Thread 空口抓包：工具、五个流程的抓包文件和串口原文，见 [抓包说明](sniff/README.md)          |

## 复现步骤

1. 手机开热点。
2. 配置 S31 的热点凭据并烧录两块板：

   ```bash
   cd s31-br
   idf.py --preview set-target esp32s31
   idf.py --preview menuconfig # Thread lab: S31 border router → SSID / 密码
   idf.py --preview -p /dev/ttyUSB0 build flash monitor

   cd ../c6-node
   idf.py set-target esp32c6
   idf.py -p /dev/ttyUSB1 build flash monitor
   ```

   S31 串口出现 `Wi-Fi STA up: SSID=<热点> ip=<地址>` 和 `Discovery responder listening on UDP 49199` 即接入成功；两块板在约 10 秒内完成入网（`Role detached -> router/leader`）。

3. 编译并安装 App：

   ```bash
   cd android
   ./gradlew :app:testDebugUnitTest :app:assembleDebug
   adb install -r app/build/outputs/apk/debug/app-debug.apk
   ```

4. 打开 App，地址框留空。首次启动授权「本地网络」权限后，App 状态行显示 `2 node(s)`，列表出现 `S31-BR` 与 `C6-NODE`。

热点凭据只写在本机的 `s31-br/sdkconfig`（已 gitignore），不进仓库。

## 实测结论

S31 的 Wi-Fi 和 802.15.4 共用一条射频，数据见 [SPEC.md](SPEC.md)：

- SoftAP 与 Thread 不能同时开，Border Router 的骨干网只能用 STA。
- 共存接口不是故障原因：把第二次 `esp_coex_wifi_i154_enable()`、`esp_coex_preference_set()` 分别加回，实测都无影响。
- Wi-Fi 省电影响延迟，也影响 Thread 一侧：Wi-Fi 侧同一信道背靠背各测 200 个 ping 和 20 次 HTTP，都 0 丢包，开省电 ping 均值 64 ms，关省电 26 ms。Thread 侧相反：Border Router 常开时，三块板实验里发往它的帧只有约 57% 一次成功，一个 32 KB 报文约 19 秒；改成 `WIFI_PS_MIN_MODEM` 后 86% 以上、约 8–9.5 秒，刷回后又恢复（常开、省电、刷回、再省电交替各测一组，见[抓包说明](sniff/README.md)）。固件关省电是为了让 App 轮询更快；量 Thread 时应先改成开省电。
- 调试早期（热点在信道 11 时）出现过两次严重丢包，之后关省电的同时热点切到了信道 4，没能再复现，原因没有定位。

App 侧：开热点的手机上 mDNS 解析不出下游设备，S31 的 DHCP 地址每次开热点都可能变，所以用 UDP 子网广播做发现（见 [PROTOCOL.md](PROTOCOL.md)）。

## 证据

- `logs/s31-boot.log`、`logs/c6-boot.log`：两块板的启动与入网日志。
- `logs/app-devices.png`：App 设备列表截图。
