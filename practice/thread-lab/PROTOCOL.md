# Thread Lab 协议 v1

本页是 `s31-br` 固件与 `android` App 的共同契约：改字段先改这里，再改两端。

## 拓扑

手机开热点；S31 作为 Thread Border Router 以 Wi-Fi STA 接入热点；App 运行在**开热点的同一台手机**上，经热点链路访问 S31。

```text
Pixel 8a（热点 10.64.93.4）
   │ 热点链路（HTTP 80 / UDP 49199）
   ▼
S31 Border Router（STA，DHCP 地址）──802.15.4── C6 节点
```

S31 不开 SoftAP：Wi-Fi 与 802.15.4 共用一条射频，SoftAP 与 Thread 同时开启时 beacon 可见但手机关联/DHCP 不通（实测）；改为 STA 后两者可共存。

## Wi-Fi 接入

| 项   | 值                                                                                        |
| ---- | ----------------------------------------------------------------------------------------- |
| 角色 | S31 为 STA，连手机热点                                                                    |
| 凭据 | Kconfig `CONFIG_LAB_WIFI_SSID` / `CONFIG_LAB_WIFI_PASSWORD`（值在本地 sdkconfig，不入库） |
| 地址 | 热点 DHCP 分配，**每次开热点都可能变**（实测 `10.64.93.219`）                             |
| 断线 | 自动重连（`WIFI_EVENT_STA_DISCONNECTED` → `esp_wifi_connect`）                            |

## UDP 发现

S31 地址不固定，App 不知道地址时向**热点子网定向广播**发探测，S31 单播应答自己的 HTTP 端口。

| 方向 | 地址                                                 | 端口           |
| ---- | ---------------------------------------------------- | -------------- |
| 请求 | 热点子网广播地址（`10.64.93.4/24` → `10.64.93.255`） | UDP `49199`    |
| 应答 | 请求方 `ip:port`（单播）                             | 源端口 `49199` |

- 请求负载：任意 1 字节。
- 应答负载：`{"device":"s31-thread-br","port":80}`（UTF-8 JSON）。
- App 校验 `device` 字段且 `port ∈ 1..65535`，其它来源的数据报丢弃。
- 1 s 无应答视为未找到，下一个轮询周期重试；已发现的地址一旦请求失败即丢弃并重新发现。
- App 的探测 socket 绑定到热点 Network，发子网广播地址；同一个 socket 改发 `255.255.255.255` 时 S31 收不到探测（实测）。
- 不用 mDNS：开热点的手机解析不出自己下游链路上的 `esp-ot-br.local`（实测 `DNS_PROBE_FINISHED_NXDOMAIN`）。

## Thread 网络

固定 Active Operational Dataset（与 ESP-IDF `ot_cli` README 示例一致）：

```text
0e080000000000010000000300001835060004001fffe00208fe7bb701f5f1125d0708fd75cbde7c6647bd0510b3914792d44f45b6c7d76eb9306eec94030f4f70656e5468726561642d35383332010258320410e35c581af5029b054fc904a24c2b27700c0402a0fff8
```

- Network Name：`OpenThread-5832`，Channel：24，PAN ID：`0x5832`。
- S31 BR 与 C6 必须使用同一 dataset。

## `GET /status`

```json
{
  "device": "s31-thread-br",
  "fw": "0.1.0",
  "network": "OpenThread-5832",
  "panid": 22578,
  "channel": 24,
  "role": "leader",
  "nodes": 2
}
```

## `GET /devices`

```json
{
  "network": "OpenThread-5832",
  "panid": 22578,
  "channel": 24,
  "role": "leader",
  "nodes": [
    {
      "name": "S31-BR",
      "role": "leader",
      "rloc16": "0x4c00",
      "extaddr": "a691b287a99ebf8a"
    },
    {
      "name": "C6-NODE",
      "role": "router",
      "rloc16": "0x6000",
      "extaddr": "90649bfffe90cdfc"
    }
  ]
}
```

字段约束：

- `rloc16`：`0x` + 4 位十六进制。
- `extaddr`：16 位十六进制，无分隔符。
- `role`：`leader|router|child|detached|disabled`；邻居中的 Leader 通过与 Leader RLOC 地址比较标为 `leader`。
- `nodes`：本机 + 邻居表（子节点和有直连链路的路由器）；未知/未入网节点不出现。
- Thread 未启动时（`DIAG_NO_THREAD` 诊断固件）两端点返回 200，`role:"off"`、`network:"n/a"`、`nodes` 为空。
- 响应带 `Access-Control-Allow-Origin: *` 与 `Connection: close`。

## 固定节点名

| 节点 | 名称      | 识别方式                                                                                                        |
| ---- | --------- | --------------------------------------------------------------------------------------------------------------- |
| S31  | `S31-BR`  | 本机                                                                                                            |
| C6   | `C6-NODE` | 扩展地址 = 出厂 802.15.4 EUI-64 `90649bfffe90cdfc`；C6 固件开机用 `otLinkSetExtendedAddress` 固定，不用随机地址 |

S31 按 EUI-64 的前 3 字节 + 后 3 字节匹配。未命中的邻居由 App 用 `node-<extaddr 后 4 位>` 兜底。
