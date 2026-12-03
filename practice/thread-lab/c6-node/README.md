# C6 Thread 节点（thread-lab）

ESP32-C6 上的 Thread 节点固件，基于 ESP-IDF `ot_cli` 示例：开机用固定 Active Dataset 自动入网，串口打印角色与地址，CLI 保留。节点逻辑和 S31 节点共用同一份代码（[common/lab_ot_node](../common/README.md)），本工程只有板级初始化。套件总览见 [practice/thread-lab](../README.md)。

## 与示例的差异

- 开机自动入网：`otDatasetSetActiveTlvs` + `otIp6SetEnabled` + `otThreadSetEnabled`，dataset 与 S31 相同（见 [PROTOCOL.md](../PROTOCOL.md)）。
- 扩展地址固定为出厂 802.15.4 EUI-64（`otLinkSetExtendedAddress`），S31 靠它把本机认成 `C6-NODE`；必须在 Thread 使能前调用。
- 角色或地址变化时打印 `state=<role> rloc16=0x.... partition_id=... extaddr=...` 和全部 IPv6 地址。
- `lab send`：发一个大 UDP 报文并等接收端校验，见 [抓包说明](../sniff/README.md)。
- 抓包：默认关。打开的方法有两种，`idf.py menuconfig` 里选「Thread lab: 802.15.4 frame tap」，或者直接用抓包场景变体重建配置（同时把串口提到 2 Mbaud）：

  ```bash
  idf.py -DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.tap" build flash
  ```

  之后每次 `idf.py build` 都带同一个 `-DSDKCONFIG_DEFAULTS=...`，否则重新加载默认值时波特率会被改回 115200。

## 构建与烧录

```bash
idf.py set-target esp32c6
idf.py -p /dev/ttyUSB0 build flash monitor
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

串口保留 OpenThread CLI，可用 `ot state`、`ot ipaddr`、`ot neighbor table` 等命令查看网络。要把它固定成子设备、让流量必须经过 Border Router，用 `ot mode r`（只保留 rx-on-when-idle）；这个设置写进 NVS，重启后仍然有效。
