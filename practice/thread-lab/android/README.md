# Thread 设备列表 App（thread-lab）

Android App：在开热点的手机上自动发现 S31 Border Router，每 2 秒拉取 `/devices` 并展示 Thread 网络里的设备。套件总览见 [practice/thread-lab](../README.md)，接口契约见 [PROTOCOL.md](../PROTOCOL.md)。

## 行为

- 地址框留空：自动发现。App 找到系统的热点网络（Wi-Fi 且带 `LOCAL_NETWORK` 能力），把探测 socket 绑定到该网络，向热点子网广播地址发 UDP 49199 探测，S31 应答自己的 HTTP 端口。
- 地址框填了 URL：直接使用，例如 `http://10.64.93.219`。
- 轮询固定 2 秒一拍；上一拍请求未返回则跳过本拍，单次请求 `callTimeout` 5 秒。
- 已发现的地址只要一次请求失败就丢弃，下一拍重新发现（S31 重启后地址可能变）。
- URL 非法时在状态行提示，不崩溃。

## 构建

需要 JDK 21 和 Android SDK 37（`local.properties` 里写 `sdk.dir`）。

```bash
./gradlew :app:testDebugUnitTest :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
adb shell am start -n com.s31.thread/.MainActivity
```

Android 17 首次启动会请求「本地网络」权限（`ACCESS_LOCAL_NETWORK`）。

## 结构

| 文件                                                | 作用                             |
| --------------------------------------------------- | -------------------------------- |
| `app/src/main/java/com/s31/thread/MainActivity.kt`  | 发现、轮询、渲染                 |
| `app/src/main/java/com/s31/thread/DevicesParser.kt` | `/devices` JSON 与发现应答的解析 |
| `app/src/main/java/com/s31/thread/Subnet.kt`        | IPv4 子网广播地址计算            |
| `app/src/test/java/com/s31/thread/`                 | 解析与子网计算的 JVM 单元测试    |

NixOS 上如果 Gradle 报 `GLIBC_2.43 not found`，是图形会话的 `LD_LIBRARY_PATH` 污染了 JVM：用 `env -u LD_LIBRARY_PATH ./gradlew ...`。
