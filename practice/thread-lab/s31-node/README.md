# S31 Thread 节点（thread-lab）

ESP32-S31-Korvo-1 上的 Thread 节点固件，和 `c6-node` 是同一份代码：只开 802.15.4，不开 Wi-Fi，串口打印角色与地址，CLI 保留。套件总览见 [practice/thread-lab](../README.md)。

它和 `s31-br` 用的是同一种板，区别是不跑 Border Router：三块板做 A → B → C 两跳实验时，它当末端节点，让 Border Router 居中转发（见 [抓包说明](../sniff/README.md)）。

## 与 c6-node 的差异

只有配置不同，源码逐字节相同：

| 文件                 | 差异                                                                                                                                  |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| `sdkconfig.defaults` | `CONFIG_ESPTOOLPY_FLASHSIZE_16MB`（Korvo-1 是 16 MB）、`CONFIG_OPENTHREAD_FTD`、`CONFIG_OPENTHREAD_RADIO_NATIVE`、日志标签 `S31-NODE` |
| `partitions.csv`     | 应用分区 4 MB（C6 是 1500 KB）                                                                                                        |
| `CMakeLists.txt`     | 工程名 `s31_thread_node`                                                                                                              |

节点逻辑（自动入网、抓帧、`lab send`）在 [common/lab_ot_node](../common/README.md)，串口提示符是 `esp32s31>`。

## 构建与烧录

```bash
idf.py --preview set-target esp32s31
idf.py --preview -p /dev/ttyUSB2 build flash
```

抓包用的固件（帧 tap 打开、串口 2 Mbaud）要带上场景变体生成：

```bash
idf.py --preview -DSDKCONFIG_DEFAULTS="sdkconfig.defaults;sdkconfig.defaults.tap" build flash -p /dev/ttyUSB2
```

之后每次 `idf.py build` 都带同一个 `-DSDKCONFIG_DEFAULTS=...`，否则重新加载默认值时串口波特率会被改回 115200。控制台波特率随之变成 2 Mbaud：`idf.py monitor -B 2000000`、`ot_tap.py --baud 2000000`。

## 预期日志

```text
I (1490) ot-tap: 802.15.4 frame tap enabled (queue 64, tx results on)
I (1490) S31-NODE: extaddr <- factory EUI-64: OK
I (1500) OPENTHREAD:[N] Mle-----------: Role disabled -> detached
I (1520) S31-NODE: state=detached rloc16=0x5000 partition_id=0 extaddr=1c2904fffed072e8
```

启动日志里的 `extaddr` 就是这块板的出厂 802.15.4 EUI-64，Border Router 靠它认节点。

## CLI

串口保留 OpenThread CLI（`ot state`、`ot rloc16`、`ot ipaddr`、`ot mode`）。要把它固定成子设备、让流量必须经过 Border Router，用 `ot mode r`（只保留 rx-on-when-idle，不再是 Full Thread Device）；这个设置写进 NVS，重启后仍然有效。

`lab send` 的用法见 [抓包说明](../sniff/README.md)。
