# C6 Thread 节点（thread-lab）

ESP32-C6 上的 Thread 节点固件，基于 ESP-IDF `ot_cli` 示例：开机用固定 Active Dataset 自动入网，串口打印角色与地址，CLI 保留。套件总览见 [practice/thread-lab](../README.md)。

## 与示例的差异

- `c6_thread_auto_start()`：`otDatasetSetActiveTlvs` + `otIp6SetEnabled` + `otThreadSetEnabled`，dataset 与 S31 相同（见 [PROTOCOL.md](../PROTOCOL.md)）。
- 扩展地址固定为出厂 802.15.4 EUI-64（`otLinkSetExtendedAddress`），S31 靠它把本机认成 `C6-NODE`；必须在 Thread 使能前调用。
- 角色或地址变化时打印 `state=<role> rloc16=0x.... partition_id=... extaddr=...` 和全部 IPv6 地址。
- 抓包：`idf.py menuconfig` 打开「Thread lab: 802.15.4 frame tap」，串口会输出每一帧的 `OT-TAP` 行，用法见 [抓包说明](../sniff/README.md)。

## 构建与烧录

```bash
idf.py set-target esp32c6
idf.py -p /dev/ttyUSB1 build flash monitor
```

## 预期日志

```text
I (1579) C6-NODE: extaddr <- factory EUI-64: OK
I (1629) C6-NODE: network channel=24 panid=0x5832 extpanid=fe7bb701f5f1125d
I(2579) OPENTHREAD:[N] Mle-----------: Role detached -> router
I (2599) C6-NODE: state=router rloc16=0x6000 partition_id=2021825475 extaddr=90649bfffe90cdfc
```

先启动的一方会成为 Leader，角色以实际日志为准。

## CLI

串口保留 OpenThread CLI，可用 `ot state`、`ot ipaddr`、`ot neighbor table` 等命令查看网络。
