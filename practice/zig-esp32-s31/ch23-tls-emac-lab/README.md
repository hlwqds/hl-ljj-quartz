# ch23-tls-emac-lab：真实链路上的 TLS 1.3 客户端

> 所属章节：[[ch23-tls-http|第二十三章：TLS 与 HTTP]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 状态：**已上板跑通（2026-11-15）**
>
> 对 `openssl s_server -tls1_3`（ECDSA P-256，证书以 PIN 方式嵌入）完成 TLS 1.3 握手、
> 发出 HTTP GET、收到约 3.9 KB 响应（`-www` 页面长度会变）。
>
> ```text
> tcp: state=ESTABLISHED
> tls: ClientHello 141 bytes queued
> tls: hs_secret s=b0889b1e c=239672ba …     # 与 openssl keylog 逐字节一致
> tls: client Finished 58 bytes queued
> tls: TLS established (cert_trusted=true self_signed=true); GET queued 82 bytes
> tls: app data 3937 bytes first=48 54
> ch23: response 3937 bytes received, halting
> ```
>
> 证据：`logs/ch23-tls-board.log`（板侧）、`logs/ch23-tls-server.log`（服务端）、
> `logs/ch23-tls-keylog.txt`（握手密钥对拍）。

## 这一节 wires 什么

| 层       | 组件                            | 职责                                                            |
| -------- | ------------------------------- | --------------------------------------------------------------- |
| 线上真相 | `tcp.Conn`                      | `activeOpen` 主动握手、`snd_nxt`/RTO/重传                       |
| API 表面 | 生产 `Socket`/`Table`           | `Table.connect()` → `syn_sent`；TLS 字节走 `Socket.send`/`recv` |
| 适配     | `wire.zig`（`Bases`）           | 真实序号 ⇄ socket 偏移                                          |
| TLS      | `tls_client.Client`             | CH→SH→飞行→client Finished、记录保护、应用密钥                  |
| 熵       | `boards/.../rng.zig`（LP TRNG） | `Reader{ .secure = true }`                                      |

**序号方向与 ch22 相反**：客户端没有入向 SYN 可学，`peer_iss` 必须取
**SYN-ACK 的 `seq + 1`**，`local_iss` 是自己选的 `iss + 1`。错一位的表现是
"第一个 TLS 字节是垃圾"，而不是握手报错。

## 驱动循环（`src/main.zig`）

1. ARP → `conn.activeOpen(iss)`；
2. 收到 SYN-ACK：`peer_iss = seq + 1`，`wire.fromTcp` 投给 socket → `syn_sent` 变 `established`；
3. socket 建立后：`tls.start()` 的 ClientHello 写进 `Socket.send`，由 `fillWindow`
   在窗口内交给 `Conn`（段由 `Conn` 分配序号）；
4. 收到 TCP 数据：镜像去重后 `Socket.recv` 进 `tls_in`，按 5 字节记录头切出完整记录
   喂 `tls_client.onRecord`（记录可跨 TCP 段）；
5. `ready_client_finished` → `buildClientFinished()` 写回 socket；`established` →
   `sealApplication(GET /)`；
6. 收到应用数据即打印长度与首字节，`appClose` 后 halt。

## 信任边界（重要）

`tls_client.Options.trust_cert_der` 是 **PIN 单张证书**：叶证书必须与钉住的 DER
逐字节相同，CertificateVerify 用该密钥验；**不做**根 CA、域名、有效期判断。

lab 当前 `trust_cert_der = null`，日志会打：

```text
ch23: trust=null (pinned-cert not configured: no identity check)
```

这表示：握手能证明"对端持有其出示证书的私钥"（以及 Finished 覆盖了整条转录），
**不能**证明"对端是它声称的那台服务器"。接真实服务器前必须先钉证书或补信任锚。

## 复现时的两个操作要点（实测踩过）

- `openssl s_server` **单线程**：一次 `SSL_accept` 卡住（上一个客户端半途退出）就不会再
  `accept()`，后续连接只会在内核队列里排队（`ss -tn` 看到 `Recv-Q 141`）。**每次测试前
  重启 s_server**，并避免"烧录自启 + 抓取复位"造成两次连接。
- 主机若把该网卡设为 `ipv4.method=shared`，NetworkManager 会丢弃 4433 的入站 SYN；
  需要在测试期间放行（本机用 `iptables -I INPUT 1 -i enp0s31f6 -p tcp --dport 4433 -j ACCEPT`，
  测试完删除）。

## 分区表（OTA 槽）的生成命令

`idf-bootstrap/build/partition_table/partition-table.bin` 是**生成物**（`build*/` 已 gitignore），
所以新克隆必须先从 `partitions.csv` 生成一次，`tools/flash.sh` 才会把带 `ota_0`/`otadata`
的表烧到 `0x8000`：

```bash
python3 ~/esp/esp-idf/components/partition_table/gen_esp32part.py \
  --flash-size 16MB --offset 0x8000 \
  idf-bootstrap/partitions.csv \
  idf-bootstrap/build/partition_table/partition-table.bin
```

`partitions.csv` 一改就要重跑这条命令；`sdkconfig.defaults` 里的
`CONFIG_PARTITION_TABLE_CUSTOM=y` + `CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="partitions.csv"`
保证将来重跑 IDF 构建时不会退回 `single-app-large`。

**回滚还需要重建 bootloader**：`sdkconfig.defaults` 里的
`CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE=y` 只在 IDF 构建时生效，仓库里的
`idf-bootstrap/build/` 是生成物（gitignore）。重建命令（NixOS 上 `export.sh` 会因缺
`openocd-esp32` 失败，可直接用 venv 的 python 调 `idf.py`）：

```bash
export IDF_PATH=$HOME/esp/esp-idf
export IDF_PYTHON_ENV_PATH=$HOME/.espressif/python_env/idf6.1_py3.13_env
export ESP_IDF_VERSION=6.1
export PATH=$HOME/.espressif/tools/riscv32-esp-elf/esp-15.2.0_20251204/riscv32-esp-elf/bin:$PATH
cd idf-bootstrap && mv build build.old 2>/dev/null || true
python $IDF_PYTHON_ENV_PATH/bin/python $IDF_PATH/tools/idf.py --preview set-target esp32s31
python $IDF_PYTHON_ENV_PATH/bin/python $IDF_PATH/tools/idf.py build
```

新的 `build/flash_args` 会多一行 `0x490000 ota_data_initial.bin`（`tools/flash.sh` 原样保留，
只替换 `0x10000` 那行），于是每次烧录都会把 otadata 复位成空白。

## R2.4 第一段：MQTT over TLS（已上板）

`-Dmqtt=true` 把应用层从 HTTP GET 换成 MQTT CONNECT + PUBLISH（复用
`app-mqtt-ota` 的 `mqtt.zig` 快照）。对端是 `tools/mqtt_stub.py`——一个只用
`ssl` 写的最小 MQTT-over-TLS 服务端，读 CONNECT 回 CONNACK，读 PUBLISH 打印后退出。

```bash
sh tools/gen-cert.sh
python3 tools/mqtt_stub.py --port 8883 &
zig build ... -Dpin-cert-hex="$HEX" -Dtrust-chain=true -Dmqtt=true
```

```text
# 板侧（logs/ch23-mqtt-tls.log）
tls: TLS established (cert_trusted=true expiry_checked=false); MQTT CONNECT queued 22 bytes
mqtt: CONNACK session_present=false return_code=0
mqtt: SUBSCRIBE id=1 filter=s31/cmd queued 14 bytes
mqtt: SUBACK id=1 granted0=0
mqtt: PUBLISH qos1 id=7 queued 22 bytes
mqtt: downstream PUBLISH topic=s31/cmd payload=hello-board
mqtt: PUBACK id=7
mqtt: PINGREQ queued
mqtt: PINGRESP received
mqtt: DISCONNECT queued
ch23: mqtt exchange complete (connect/connack/subscribe/suback/downlink/publish/puback/pingreq/pingresp/disconnect) pending=0 all_acked=true

# 桩侧（logs/ch23-mqtt-stub.log）
mqtt-stub: CONNECT client_id='s31-ch23'
mqtt-stub: SUBSCRIBE id=1 filter='s31/cmd'
mqtt-stub: PUBLISH downstream topic='s31/cmd' payload=b'hello-board'
mqtt-stub: PUBLISH qos1 id=7 topic='s31/status' payload=b'online'
mqtt-stub: PUBACK id=7
mqtt-stub: PINGREQ
mqtt-stub: PINGRESP
mqtt-stub: DISCONNECT
```

**保活路径**也走了一遍：板侧 `PINGREQ`（0xC0 0x00）→ 桩侧 `PINGRESP`（0xD0 0x00）
→ 板侧收到后才发 DISCONNECT，两端日志都记到了这一对包。

**双向**都验证了：板侧订阅 `s31/cmd` 收到 SUBACK（`granted0=0`），桩侧主动下推的
`PUBLISH s31/cmd/hello-board` 被板侧用 `mqtt.decodePublish` 解出 topic 与载荷；
板侧 QoS1 `PUBLISH id=7` 收到 `PUBACK id=7`；两端都看到 DISCONNECT。

收工行 `pending=0 all_acked=true` 顺带验证了一个**真缺陷的修复**：lab 之前从不调用
`Socket.drainTx`，发送缓冲会保留所有发过的字节（`tx_cap=1024`）——本轮 MQTT 只有
几十字节所以照常工作，但再发约 1 KB 后 `Socket.send` 会一直返回 `.again`，会话停死。
现在每收到推进 `snd_una` 的 ACK 就按增量消费，`pending` 归零。

## OTA 落盘：下载 → 写 flash → 回读校验（已上板）

`-Dota=true` 把 HTTP 请求换成 `GET /firmware.bin`，响应体不再只打印，而是写进 flash
并回读比对。**没有 `ota_0` 分区时**（旧 `single-app-large` 表）落盘区从活表推出来，
写的是表外无主 flash；有 `ota_0` 时走下一节的可启动路径。下表是旧表下的 scratch 分支：

```text
ota: table[0] nvs off=0x9000 size=0x6000
ota: table[1] phy_init off=0xf000 size=0x1000
ota: table[2] factory off=0x10000 size=0x177000
ota: scratch disjoint from all partitions: true (base 0x187000 >= max_end 0x187000)
ota: scratch base=0x187000 size=65536 (past the last partition, 3 entries)
ota: response header 97 bytes content_length=16381
ota: wrote 16381 bytes in 4 sector(s) at 0x187000
ota: sha256 stream=7909482cf138c70df571b2aa6bad6764815c5dc499d34f6b222c2c4f8e50f71d
ota: sha256 readback=7909482cf138c70df571b2aa6bad6764815c5dc499d34f6b222c2c4f8e50f71d match=true
ch23: readback verified (sha256 of flash == sha256 of stream)
```

主机侧（`tools/ota_server.py`）打印同一份载荷的完整摘要：

```text
ota-server: payload 16381 bytes sha256=7909482cf138c70df571b2aa6bad6764815c5dc499d34f6b222c2c4f8e50f71d
ota-server: request GET /firmware.bin HTTP/1.1
ota-server: sent 16381 bytes in 6 chunk(s)
```

三方一致，且板侧打印的是**完整 32 字节摘要**，可与服务端日志逐字对比。载荷特意取
16381 B（非 4 的倍数）以覆盖回读的尾字处理：ROM 读必须整字，哈希只取 `content_length`
个字节。证据：`logs/ch23-ota-flash.log`、`logs/ch23-ota-flash-server.log`。

### 三个必须遵守的细节

| 细节                              | 原因                                                                                        |
| --------------------------------- | ------------------------------------------------------------------------------------------- |
| 服务端**分块**发（3000 B/条记录） | 板侧记录重组缓冲是 4096 B；`sendall(16 KiB)` 是一条 16 KiB 记录，直接 `tls: record too big` |
| `Content-Length` 必给             | 板侧按它判断"收完"，也按它截断回读哈希                                                      |
| 攒满 4 KiB 再擦+写                | 每来一条 record 就擦一次会把 flash 寿命和吞吐一起烧掉                                       |

## 可启动 OTA：写 ota_0 + otadata，复位后从新槽启动（已上板）

`idf-bootstrap/partitions.csv` 换成带 OTA 的布局（由 `gen_esp32part.py` 生成
`partition-table.bin`，随 `tools/flash.sh` 烧到 `0x8000`）：

| 分区      | 偏移       | 大小       |
| --------- | ---------- | ---------- |
| `factory` | `0x10000`  | `0x180000` |
| `ota_0`   | `0x190000` | `0x180000` |
| `ota_1`   | `0x310000` | `0x180000` |
| `otadata` | `0x490000` | `0x2000`   |

`ota.zig` 读 otadata 选出当前活动槽，写**另一个**槽（回读校验同前），再把 `seq+1`
写进**另一个** otadata 扇区，然后调用 ROM `software_reset`（`0x2f800094`）。bootloader
复位后按 otadata 选槽——单槽表下是 `0x190000`，A/B 表下两个槽交替（见本节末）。

实测（一次启动内完成升级并复位启动）：

```text
I (155) boot: Loaded app from partition at offset 0x10000          ← 升级前：factory
ch23-tls-emac-lab | TLS 1.3 client over EMAC
ota: target ota_0 base=0x190000 size=1572864; otadata at 0x310000
ota: response header 98 bytes content_length=216448
ota: wrote 216448 bytes in 53 sector(s) at 0x190000
ota: sha256 stream=67ee6c4e7f79df516ba543c3fb6a115a3fe56d99d7bfa86cc024e30feb94d666
ota: sha256 readback=67ee6c4e7f79df516ba543c3fb6a115a3fe56d99d7bfa86cc024e30feb94d666 match=true
ota: otadata seq=1 state=NEW(0) crc=0x4743989a readback=true
ch23: resetting; bootloader should boot ota_0
I (176) boot: Loaded app from partition at offset 0x190000         ← 复位后：ota_0
ch23-tls-emac-lab | TLS 1.3 client over EMAC
```

载荷是**本工程自己的 `app.bin`**（216448 B），服务端日志里同一摘要（`67ee6c4e…`）逐字一致。
关键判据是最后那行 `Loaded app from partition at offset 0x190000`：不是"写成功"，
而是 bootloader **真的从新槽启动**。证据：`logs/ch23-ota-rollback-ok{,-server}.log`（首次启动后由应用确认成 `VALID`，见下节）。

otadata 条目（IDF `esp_ota_select_entry_t`，32 B）三个容易**静默失败**的点：

| 点           | 正确值                                                                                 | 写错的后果                                                                                                    |
| ------------ | -------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| CRC 覆盖范围 | 只覆盖 `ota_seq` 4 字节，初值 `0xFFFFFFFF`                                             | 覆盖整条会被判 CRC 错 → 条目忽略 → 退回 factory                                                               |
| `ota_state`  | `NEW`(0) / `PENDING_VERIFY`(1) / `VALID`(2) / `ABORTED`(4)（`esp_flash_partitions.h`） | 写入方直接写 `VALID` 会跳过确认窗口；`INVALID`(3)/`ABORTED`(4) 会被直接判无效，未知值不被拒但永远进不了确认链 |
| 槽位         | `(ota_seq - 1) % ota_app_count`：`seq=1/3/5…` → `ota_0`，`seq=2/4/6…` → `ota_1`        | 算错槽位会写进正在运行的那一个；A/B 下还会把旧的好条目擦掉（见下文）                                          |

### 回滚闭环（bootloader 侧，`CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE=y`）

| 步骤                                                    | 谁做的                      | `ota_state`                       |
| ------------------------------------------------------- | --------------------------- | --------------------------------- |
| 写入新镜像                                              | `ota.zig`（写入方）         | `NEW`(0)                          |
| 首启：NEW → PENDING_VERIFY，把控制权交给应用            | bootloader                  | `PENDING_VERIFY`(1)               |
| 启动后确认（本 lab 在链路起来前就确认；IDF 也建议尽早） | 应用（`ota.confirmBoot()`） | `VALID`(2)                        |
| 应用没确认就重启                                        | bootloader                  | `ABORTED`(4) → 退回上一个可启动槽 |

`-Dota_noconfirm=true` 构建的应用跳过确认，专门用来演示最后一行。

### 回滚闭环的实测（两次运行）

**成功侧**（`logs/ch23-ota-rollback-ok.log`）——一次真实 OTA + 复位 + 确认：

```text
ota: no pending entry to confirm (sector0 seq=4294967295 state=OTHER(4294967295))   ← 升级前 otadata 空白
ota: otadata seq=1 state=NEW(0) crc=0x4743989a readback=true                        ← 写入方只写 NEW
ch23: resetting; bootloader should boot ota_0
I (188) boot: Loaded app from partition at offset 0x190000                          ← 首启：新槽
ota: boot confirmed seq=1 state=PENDING_VERIFY(1) -> VALID(2)                       ← 应用确认
```

再复位一次（`logs/ch23-ota-rollback-persist.log`）：

```text
I (150) boot: Loaded app from partition at offset 0x190000
ota: no pending entry to confirm (sector0 seq=1 state=VALID(2))
```

仍在 `ota_0`——确认生效，没有被回滚。

**失败侧**（`logs/ch23-ota-rollback-fail.log`）——把 otadata 写成未确认的
`PENDING_VERIFY(1)` 再复位，模拟"新固件启动后没来得及确认"：

```text
I (154) boot: Loaded app from partition at offset 0x10000                           ← bootloader 回滚到 factory
ota: no pending entry to confirm (sector0 seq=1 state=ABORTED(4))                   ← 条目已被判 ABORTED
```

**前提**：bootloader 必须带 `CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE=y`（本 lab 的
`idf-bootstrap/sdkconfig.defaults` 已加）。不加这个配置时 bootloader 不会把
`PENDING_VERIFY` 判成 `ABORTED`，未确认的条目会被一直当成可启动——本切片最初就是这样，
所以"能启动"并不等于"有回滚"。

### 断电安全：确定性注入（已上板）

不靠"抢时机"，而是加一个构建期注入点：`-Dota_fail_after_sectors=N` 在第 N 个扇区
擦写完成后、**写 otadata 之前**立刻复位。判据是"复位后启动槽没变"：

```text
ota: target ota_0 base=0x190000 size=1572864; otadata at 0x310000
ota: response header 98 bytes content_length=216576
ota: power-loss injection after 3 sector(s) at 0x192000; otadata NOT written
I (179) boot: Loaded app from partition at offset 0x10000        ← 仍启动 factory
ota: no pending entry to confirm (sector0 seq=4294967295 state=OTHER(4294967295))
```

复位后用 esptool 读 otadata 的 32 字节（**旧表**在 `0x310000`，A/B 表在 `0x490000`）：
**全是 `0xFF`**——一个字节都没被写过，所以 bootloader 继续选 factory。`ota_0` 里留着 3 个扇区的半截镜像，但它没有被任何条目
指向，永远不会被选中。证据：`logs/ch23-ota-powerloss.log`。

这条性质来自顺序而不是运气：**先写镜像、回读校验，最后才写 otadata**。把 otadata 提前
写，半截镜像就会被选中——这正是 IDF 要求"写非活动槽、最后翻 otadata"的原因。

### A/B 轮换：写非活动槽、保留上一条好记录（已上板）

分区表加 `ota_1`（`0x310000/1.5 MiB`），`otadata` 移到 `0x490000`。`ota.zig` 读 otadata
选出**当前活动槽**，然后写**另一个**槽，`seq` 递增、写进**另一个扇区**——上一条好记录
必须留着，否则 A/B 就退化成单槽（断电窗口变大、回滚目标消失）。

两次连续升级的实测（`logs/ch23-ota-ab-{1,2}.log`）：

```text
# 第 1 次：factory → ota_1
ota: A/B active=ota_0 -> target=ota_1 base=0x310000 size=1572864 next_seq=2
ota: otadata seq=2 -> ota_1 sector=0 state=NEW(0) crc=0x55f63774 readback=true
I (197) boot: Loaded app from partition at offset 0x310000
ota: boot confirmed seq=2 state=PENDING_VERIFY(1) -> VALID(2)

# 第 2 次：ota_1 → ota_0
ota: A/B active=ota_1 -> target=ota_0 base=0x190000 size=1572864 next_seq=3
ota: otadata seq=3 -> ota_0 sector=1 state=NEW(0) crc=0xed4a5011 readback=true
I (193) boot: Loaded app from partition at offset 0x190000
ota: boot confirmed seq=3 state=PENDING_VERIFY(1) -> VALID(2)
```

复位后 esptool 读两个扇区，**两条记录都在**：

```text
sector0: seq=2 state=VALID(2) crc_ok=True slot=1   ← 上一版（ota_1），可回滚
sector1: seq=3 state=VALID(2) crc_ok=True slot=0   ← 当前（ota_0）
```

**回退到另一个槽**（`logs/ch23-ota-ab-fallback.log`）——把 sector1 的条目改成
`PENDING_VERIFY`（模拟"新固件启动后没确认"），复位后 bootloader 判 `ABORTED` 并选
**另一个槽**，不是 factory：

```text
I (157) boot: Loaded app from partition at offset 0x310000        ← ota_1，不是 0x10000
ota: no pending entry to confirm (sector0 seq=2 state=VALID(2))
# esptool 读两个扇区：
sector0: seq=2 state=VALID(2)      ← 上一版，仍在
sector1: seq=3 state=ABORTED(4)    ← 被判废的那次
```

复现时注意：`write-flash` 结束会自动复位，bootloader 当场就把 `PENDING_VERIFY` 改成
`ABORTED`，所以写完立刻读会看到 `state=4` 而不是 `1`——这是预期，不是写失败。

写另一个扇区这一点是刻意做的：早期实现恒写 sector 0，第二次升级会先擦掉当前活动条目，
断电窗口从"0"变成"整段擦写期"，回滚目标也从上一版退化为 factory。

## 镜像签名（步骤 1–3，**不烧 efuse**）

镜像尾部追加 80 字节签名块：`magic[8]="S31SIGN1"` + `pad[8]` + `r[32]` + `s[32]`，
签名是对**前面所有字节**的 SHA-256 摘要做 ECDSA P-256（`openssl dgst -sha256 -sign`
的语义）。板侧边收边算两个哈希：整份响应体（与回读、服务端对齐）和**只含载荷**的那份
（供 `verifyPrehashed`），所以不需要把 217 KB 驻留内存。

```bash
python3 tools/sign_image.py keygen --out /tmp/s31sign          # 生成 sign-key.pem + sign-pub.hex
python3 tools/sign_image.py sign --key /tmp/s31sign/sign-key.pem \
  --in zig-out/bin/app.bin --out /tmp/app.signed.bin
python3 tools/sign_image.py verify --pub-hex "$(cat /tmp/s31sign/sign-pub.hex)" --in /tmp/app.signed.bin
# 板侧构建：-Drequire_signature=true -Dpubkey_hex="$(cat /tmp/s31sign/sign-pub.hex)"
```

**正例**（`logs/ch23-ota-sign-ok.log`）：

```text
ota: sha256 stream=703390a9… match=true
ota: signature verified (trailer_len=80 magic=ok)
ota: otadata seq=2 -> ota_1 sector=0 state=NEW(0) … readback=true
I (198) boot: Loaded app from partition at offset 0x310000
```

**反例**（把载荷里一个字节翻转，`logs/ch23-ota-sign-bad.log`）：

```text
ota: sha256 stream=5e006b2a… match=true          ← 字节确实一致（写进去的就是收到的）
ota: signature invalid (trailer_len=80 magic=ok)
ota: refusing to commit an unsigned/invalid image (otadata NOT written)
ch23: ota complete match=true bootable=false …
```

注意 `match=true` 与 `bootable=false` 同时出现才是正确语义：**字节完整 ≠ 可安装**。
被拒后 otadata 不写、不复位，板子继续跑当前槽。

主机侧复核（esptool 读回，`ota: … NOT written` 不只是一行自述）：

```text
otadata sector0: seq=2 state=VALID(2)      ← 仍是升级前的条目（指向 ota_1）
otadata sector1: seq=4294967295 (blank)    ← 没被写过
ota_0 头部: e9 05 02 4f …                   ← 被拒的镜像确实写进了非活动槽（magic 0xE9）
```

也就是说：**镜像写进去了、字节也对，但 otadata 没翻**，所以 bootloader 仍选旧槽——
安全性的来源是"最后才写 otadata"，不是"没写 flash"。

### 这一步**没有**做什么

`CONFIG_SECURE_BOOT` 没启用、efuse 没烧，bootloader 仍然接受未签名镜像——所以这是
"应用层验签"，不是"设备只能跑签名固件"。真正启用 secure boot 是不可逆的（烧 efuse），
属于独立的第四步，需要先确认这块板可牺牲。

### chunked 响应：没有 Content-Length 也能收（已上板，含签名闸）

OTA 的响应体此前只认 `Content-Length`。服务端换成 `Transfer-Encoding: chunked`
（`tools/ota_server.py --chunked`）后，板侧把原始字节攒起来，**每来一批就问生产
`http.zig` 的 `decodeChunked` 一次**：`Incomplete` 就等下一批，其他错误直接判响应坏了。
不做 `0\r\n\r\n` 子串扫描——载荷里出现这四个字节会误判，也扫不到 trailer 语义。

关键点是**解码发生在安全闸之前**，所以要用带清单的镜像证明闸门没被绕过：

```text
http: chunked body decoded 4204 bytes (raw=4243)      ← 4204 = 108 B 清单 + 4096 B 镜像
prod_ota: manifest verified version=3 image_len=4096
ota: otadata seq=2 -> ota_1 sector=0 state=NEW(0) crc=0x55f63774 readback=true
ch23: ota complete match=true bootable=true bytes=4204 sectors=2 base=0x310000
```

坏分帧必须拒收（服务端 `--bad-chunk-size` 把首个长度行改成 `zz`）：

```text
http: chunked decode BadChunkSize
# 没有 otadata 提交，也没有 ota complete
```

证据：`logs/ch23-prodota-chunked{,-bad}{,-server}.log`。

**容量提醒**：板侧 chunked 原始缓冲上限 8192 字节，`ota_server.py` 默认 `--bytes 16384`
会直接 `TooLarge`；跑 chunked 时用 `--file` 或把 `--bytes` 压到 ~8000 以下。

### 真实运行版本：降级判定不再用构建常量（`-Dreal_version=true`）

五档判决里的 `-Dcurrent_version=2` 是编译期常量——它证明"比较逻辑对"，但没证明"比较的是
板上真正在跑的版本"。`-Dreal_version` 改成从 **nvs 的持久记录**取当前版本：每次成功提交后
把清单版本写进 nvs，下一次升级读回来比。

```text
# 第一次（nvs 空）→ 接受 v3，并记录 3
prod_ota: manifest verified version=3 image_len=4096
prod_ota: current version=0 (source=nvs)
prod_ota: version ok (current=0 -> candidate=3)
# 第二次（运行版本已是 3）→ v1 被拒
prod_ota: current version=3 (source=nvs)
prod_ota: version check Downgrade (current=3 candidate=1)
prod_ota: refusing to commit (otadata NOT written)
```

证据：`logs/ch23-revver-{m_v3,m_v1}{,-server}.log`。

**操作陷阱（本轮踩到）**：只刷 `factory`（`tools/flash.sh`）不会更新 `ota_0`/`ota_1`。
如果 otadata 还指向某个槽，复位后启动的是**那个槽里的旧镜像**——本轮第一次跑就因此启动了
旧的 failcount 镜像，nvs 里出现 `(slot<<16)|failures` 的记录，被误读成"当前版本 65537"。
换切片测试前要么把新镜像同时写进两个槽，要么擦掉 otadata 强制从 factory 启动：

```bash
esptool write-flash 0x190000 zig-out/bin/app.bin
esptool write-flash 0x310000 zig-out/bin/app.bin
esptool erase-region 0x490000 0x2000     # otadata 归零 → 从 factory 启动
```

### 边界：secure boot（efuse）与防降级仍未做

现在已经做到：下载 → 写非活动槽 → 回读校验 → **ECDSA 验签** → 写 `otadata`（`NEW`）→
复位后 bootloader 标 `PENDING_VERIFY` 并从新槽启动 → 应用确认成 `VALID`；不确认则
bootloader 标 `ABORTED` 并**回退到另一个槽**（A/B 下实测落到 `0x310000`，不是 factory）；
擦写中途掉电也不会改变启动槽。
**没有**做：`CONFIG_SECURE_BOOT`（烧 efuse、不可逆）与防降级（anti-rollback）。
应用层验签已上板，但**不等于** secure boot——bootloader 仍接受未签名镜像。

## 保活超时 → 自动重连（已上板）

桩用 `--drop-pingresp-on 1`：第一轮收到 PINGREQ 后**保持连接打开但不回 PINGRESP**，
专门用来排除"对端 FIN 触发重连"这个替代解释。

```text
mqtt: PINGREQ queued
ch23: mqtt keepalive timeout (no PINGRESP in 2s), state=ESTABLISHED   ← 没有 FIN，纯计时器
ch23: RST sent, dropping the connection and reconnecting
ch23: connection #2 iss=0x16fa15a3 port=38736 (fresh Client/socket/ISS)
mqtt: PINGRESP received
ch23: mqtt session 1 complete pending=0 all_acked=true
ch23: done (1 session(s) over 2 connection(s))
```

`state=ESTABLISHED` 是关键判据：收到 FIN 时状态会是 `CLOSE_WAIT`。超时动作与对端关闭相同——
`resetSession()` 重建 Client/socket/ISS，而不是在旧连接上继续发。真实 MQTT 的超时值是
CONNECT 里协商 keepalive 的 1.5 倍（与本仓 `app-mqtt-ota/src/session.zig` 引用 esp-mqtt
`process_keepalive` 的做法一致）：本实验协商 **30 s** → 45 s，实验里缩到 **2 s** 便于观测。

超时后板子先发一个 **RST** 再重建连接——不发 RST 的话旧连接会半开挂着，对端要等它自己的
超时才释放，重连测试里还会让桩卡在 `recv` 上。

桩侧对应：`accepted session 1/2` → `PINGREQ (silent: no PINGRESP, connection held open)`
→ 板子自己断开 → `accepted session 2/2` → 完整会话。

## 会话轮数开关

`-Dsessions=N` 决定收工前要完成几轮会话（默认 1）。验证"连跑两轮重连"用 `-Dsessions=2`；
超时重连那组用默认值，收工行会写明 `1 session(s) over 2 connection(s)`。

## QoS2 与 retained（已上板）

QoS1 之外再跑一遍完整的 QoS2 四步握手，两个方向都做，并把 retained 位带上：

```text
# 板侧（logs/ch23-mqtt-qos2.log）
mqtt: downstream PUBLISH topic=s31/cmd payload=retained-qos2 qos=2 retain=true dup=false
mqtt: PUBREC id=21 queued            ← 入向：先 PUBREC
mqtt: PUBREL id=21 received          ← 对端回 PUBREL
mqtt: PUBCOMP id=21 queued           ← 我们收尾
mqtt: PUBLISH qos2 id=8 queued 27 bytes
mqtt: PUBREC id=8 received           ← 出向：对端先 PUBREC
mqtt: PUBREL id=8 queued
mqtt: PUBCOMP id=8 received
mqtt: PINGREQ queued                 ← 保活改由 PUBCOMP 触发（QoS1 的 PUBACK 不再触发）
```

桩侧带方向、逐条对齐（`logs/ch23-mqtt-qos2-stub.log`）：

```text
PUBLISH qos2 retain id=21 sent (stored)      ← 下推并存进 retained 字典
PUBREC id=21 recv                            ← 收到板子的 PUBREC
PUBREL id=21 sent                            ← 回 PUBREL
PUBREC id=8 sent                             ← 板子发布 QoS2，桩回 PUBREC
PUBCOMP id=21 recv                           ← 收到板子的 PUBCOMP（入向完成）
PUBREL id=8 recv                             ← 收到板子的 PUBREL
PUBCOMP id=8 sent                            ← 回 PUBCOMP（出向完成）
```

### retained 的语义：跨连接投递（已上板）

板侧用 `-Dsessions=2` 跑两轮，桩把 `retain=1` 的消息存进字典，**第二轮不再 fresh
publish**，只从存储投递：

```text
# session 1
mqtt-stub: PUBLISH qos2 retain id=21 sent (stored)
mqtt: downstream PUBLISH topic=s31/cmd payload=retained-qos2 qos=2 retain=true dup=false
# session 2（新连接、新 TLS 握手）
mqtt-stub: PUBLISH qos2 retain id=21 sent (delivered from retained store)
mqtt: downstream PUBLISH topic=s31/cmd payload=retained-qos2 qos=2 retain=true dup=false
```

两轮的 `retained-qos2` 都到达板侧，且第二轮**没有** `(stored)` 那行——这才证明
retained 的跨连接语义，而不是"每次都无条件重发"。

两个实现要点：

| 点              | 说明                                                                                      |
| --------------- | ----------------------------------------------------------------------------------------- |
| PUBREL 的固定头 | flags 必须是 `0b0010`（`0x62`），`encodeAck` 已按类型处理；写成 `0x60` 会被对端当协议错误 |
| 保活触发点      | 从 QoS1 的 PUBACK 挪到 QoS2 的 PUBCOMP——否则 QoS2 还在途就发 PINGREQ，顺序证据会乱        |

## 生产 `session.zig` 上板（`-Dsession_lib=true`）

前面那些 MQTT 流程都是 lab 手写的。这一节换成**出货的那份客户端**：
`s31-firmware/components/app-mqtt-ota/src/session.zig` 快照进本 lab，用真实 TLS socket
当它的 `Sink`，`onPacket` 分发、`tick` 管保活：

```text
tls: TLS established (cert_trusted=true expiry_checked=false); session.zig CONNECT emitted
mqtt: session CONNACK session_present=false return_code=0
mqtt: session SUBACK id=1 granted0=0
mqtt: session PUBLISH qos1 id=2 (inflight=1)          ← inflight 窗口由会话自己管
mqtt: session PUBLISH in topic=s31/cmd payload=retained-qos2 dup=false
mqtt: session PUBACK id=2 (inflight=0)
mqtt: session keepalive due (tick will send PINGREQ)
mqtt: session PINGRESP
mqtt: session DISCONNECT emitted
ch23: session.zig exchange complete, halting
```

桩侧逐条对齐（`logs/ch23-mqtt-sessionlib-stub.log`）：`PUBACK id=2 sent`、
`PUBREC id=21 recv` → `PUBREL id=21 sent` → `PUBCOMP id=21 recv`、`PINGREQ`/`PINGRESP`、
`DISCONNECT`。

**三条只有生产客户端才有的证据**（lab 手写路径没有）：

| 证据           | 怎么跑                                                                                                     | 日志                                       |
| -------------- | ---------------------------------------------------------------------------------------------------------- | ------------------------------------------ |
| inflight 窗口  | 单会话即可：`PUBLISH qos1 id=2 (inflight=1)` → `PUBACK id=2 (inflight=0)`                                  | `ch23-mqtt-sessionlib.log`                 |
| **QoS2 去重**  | 桩 `--dup-qos2` 用**同一个 packet id** 发两遍：第一遍 `dup=false`，第二遍 `dup=true`，收工行 `qos2_dups=1` | `ch23-mqtt-sessionlib-dup{,-stub}.log`     |
| 会话恢复       | `-Dsessions=2` + 桩 `--accepts 2`：第二轮 `session_present=true`，并补投 `queued-while-offline`            | `ch23-mqtt-sessionlib.log`                 |
| **重传与 DUP** | 桩 `--drop-first-puback`：第一次 QoS1 PUBLISH 不回 PUBACK，5 s 后会话自己重传                              | `ch23-mqtt-sessionlib-retrans{,-stub}.log` |

去重那条尤其说明问题：去重表在 `Session` 内部，**每次重连都会重建**，所以跨连接的
"重复"不会被抑制（第二轮那条 `retained-qos2` 仍是 `dup=false`）——这是协议上正确的
语义（会话内的去重），也让"去重已验证"这个说法有了明确边界。

重传那轮的双方证据：

```text
# 桩侧
PUBLISH qos1 id=2 dup=0 topic='s31/status' payload=b'online'
PUBACK suppressed (waiting for the retransmission)
PUBLISH qos1 id=2 dup=1 topic='s31/status' payload=b'online'   ← 会话自己重传，DUP 位置位
PUBACK id=2 sent
# 板侧
ch23: session.zig session 1 complete inflight=0 retransmits=1 qos2_dups=0 pingreq=1
```

判据是**双向**的：板侧计数器 `retransmits=1` 是自报，桩侧 `dup=1` 是报文事实——两者
同时成立才说明"5 s 没等到 PUBACK 就重发同一个 packet id 并置 DUP"。

**窗口压力（inflight 饱和，已上板）**：`-Dburst=6` 让板子在 SUBACK 后连发 6 条 QoS1，
生产客户端的 `max_inflight`（默认 4）在第 5 条开始拒绝：

```text
mqtt: session PUBLISH qos1 #4 id=5 (inflight=4)
mqtt: session publish #5 rejected: InflightFull (inflight=4)
mqtt: session publish #6 rejected: InflightFull (inflight=4)
mqtt: session PUBACK id=2 (inflight=3) … → inflight=0
```

拒绝不是失败而是**背压**：应用看到 `InflightFull` 应当稍后重试，而会话本身继续把在途的
四条发完并随 PUBACK 回收槽位。证据：`logs/ch23-mqtt-sessionlib-burst{,-stub}.log`。

**字节流重组（已上板）**：`onPacket` 要求"一次喂恰好一个完整报文"，而一条 TLS record
未必正好是一个 MQTT 包。`session_lib` 路径现在先把应用数据 `push` 进
`mqtt.StreamReader`，再逐包 `take`/分发/`consume`；桩加 `--coalesce` 把**两个 MQTT 报文
塞进一条 TLS record** 来验证：

```text
tls: app data 53 bytes first=30 14
mqtt: session PUBLISH in topic=s31/cmd payload=hello-board dup=false
mqtt: session PUBLISH in topic=s31/cmd payload=second-in-one-record dup=false
```

一条 53 字节的 record 被拆成两次分发，载荷完整。证据：
`logs/ch23-mqtt-sessionlib-coalesce{,-stub}.log`。

反方向（**一个报文跨两条 record**）由桩的 `--split` 验证：先发半个 PUBLISH，50 ms 后发剩下半：

```text
tls: app data 11 bytes first=30 14      ← 前半包（固定头 + 部分 topic）
tls: app data 11 bytes first=68 65      ← 后半包（"he" 开头）
mqtt: session PUBLISH in topic=s31/cmd payload=hello-board dup=false
```

半包不会触发分发，`StreamReader` 缓冲到完整才 `take`——只分发一次、载荷完整。
证据：`logs/ch23-mqtt-sessionlib-split{,-stub}.log`。

极端分片也测了：桩 `--split-bytes 1` 把 22 字节的 PUBLISH **按 1 字节一条 record** 滴 22 次，
板侧仍然只分发一次：

```text
mqtt-stub: PUBLISH dripped in 22 record(s) of 1 B
mqtt: session PUBLISH in topic=s31/cmd payload=hello-board dup=false
```

证据：`logs/ch23-mqtt-sessionlib-drip{,-stub}.log`。

接线时踩到一个坑：`Delivered.packet.payload` 指向流缓冲内部，**必须在打印之后再
`consume`**——先 consume 会把日志里的载荷移位成下一条报文的内容（第一次跑出来的是
`second-in-o` 这种被截断的假象）。

两个接线点：

| 点         | 做法                                                                                                                                                |
| ---------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Sink`     | `sessionSinkWrite()` 把会话吐出的明文 `sealApplication` 成 TLS 记录再 `Socket.send`                                                                 |
| 旧手写路径 | `session_lib` 模式下所有旧 nibble 分支都必须 `!build_options.session_lib` 门掉；否则 SUBSCRIBE 双发、retained 双投，日志里会出现 `UnexpectedPacket` |

顺带把 `clean_session` 参数化并**同步回生产仓**（默认 `true`，行为不变）：lab 的会话
恢复能力现在出货客户端也有，而不是"lab 领先于生产"。

## 生产 `Rollback` 状态机在板上做决策（`-Drollback_demo=true`）

清单校验回答"能不能信"，回滚状态机回答"信了但跑不起来怎么办"。生产
`prod_ota.zig` 的 `Rollback` 是**纯内存模型**（`active` + 两个 `SlotInfo` + `AbConfig`，
不碰 flash），这一节把它的输入换成**真实 otadata**，看它给出什么决策：

```text
rollback: otadata active=ota_0 seq=3 state=2        ← 输入来自板上真实条目
rollback: onBoot #1 state=pending_verify active=a
rollback: onBoot #2 state=pending_verify active=a
rollback: onBoot #3 state=valid active=b            ← 超过 max_boot_attempts(2) → aborted + 回滚
rollback: scenario A decided active=b rollbacks=1
rollback: noteFailure #1 state=pending_verify active=a
rollback: noteFailure #2 state=pending_verify active=a
rollback: noteFailure #3 state=valid active=b       ← 连续失败 3 次 → invalid + 回滚
rollback: scenario B decided active=b rollbacks=1
rollback: applied decision -> otadata seq=4 slot=ota_1 sector=0
```

随后 esptool 读回：`sector0 seq=4 VALID` / `sector1 seq=3 VALID`——决策被写进
**另一个扇区**，旧的好条目（seq=3）保留，与 A/B 的写入规则一致。

两个语义要点（来自状态机本身）：

| 点                                     | 说明                                                                                 |
| -------------------------------------- | ------------------------------------------------------------------------------------ |
| `onBoot()` 只在 `pending_verify` 计数  | `valid` 槽位不计数，所以正常启动不会把自己"数"成 aborted                             |
| `noteFailure()` 只在**连续**失败时升级 | 中间调用 `noteHealthy()`（或 `markValid()`）会清零，避免偶发一次超时就把好固件回滚掉 |

注意：demo 每次启动都会把决策落到 otadata（这是它的目的），跑完想复位就重刷一次
`tools/flash.sh`（会写入 `ota_data_initial.bin`）。

### 跨复位的失败计数：真正让 bootloader 换槽（`-Dfailcount=true`）

上一节说明计数只在 RAM。这一节把它落到 **flash**（`nvs` 分区里的 ch09 kv 追加记录，
CRC 保护），于是"连续失败 → 回退"能跨复位生效，判据是 **bootloader 自己换槽**：

```text
# 起始：otadata seq=3(ota_0,VALID) / seq=2(ota_1,VALID)，nvs 已擦净
boot 1: I (135) boot: Loaded app from partition at offset 0x190000
        failcount: persisted failures=0 (records=0) → 0 -> 1
boot 2: Loaded app from partition at offset 0x190000
        failcount: persisted failures=1 (records=1) → 1 -> 2
boot 3: Loaded app from partition at offset 0x190000
        failcount: persisted failures=2 (records=2)
        failcount: state machine decided state=valid active=b rollbacks=1
        failcount: otadata seq=3 in sector=0 -> ABORTED
        failcount: budget reached, active otadata entry marked ABORTED; resetting
boot 4: I (160) boot: Loaded app from partition at offset 0x310000   ← bootloader 换到 ota_1
```

三件事同时成立才算数：计数跨复位增长（`records` 从 0 到 2）、到预算时生产状态机给出
回滚决策、**bootloader 的启动偏移从 `0x190000` 变成 `0x310000`**。

证据：`logs/ch23-failcount-{1,2,3}.log`。

**计数带槽位、换槽即清零**：记录里存的是 `(slot << 16) | failures`，所以 bootloader 换过槽
之后计数会归零，而不是把上一槽的失败次数算到新槽头上：

```text
boot 4: I (160) boot: Loaded app from partition at offset 0x310000
        failcount: slot changed ota_0 -> ota_1, counter reset
        failcount: persisted failures=0 slot=ota_1 (records=2)
        failcount: persisted 0 -> 1, halting (reset to continue)
```

**复现前要擦 nvs**：计数存在 `nvs` 分区（`0x9000`），而 `tools/flash.sh` 只写
bootloader / 分区表 / `ota_data_initial` / 应用——不碰 nvs。想从零开始计数：

```bash
esptool --chip esp32s31 --port /dev/ttyUSB1 erase-region 0x9000 0x6000
```

否则上一次的计数会让"第一次启动就超预算"。

**边界（区分两节）**：本节的计数器是**自己持久化到 flash** 的（`nvs` 分区的 kv 追加记录，
CRC 保护），所以"跨复位的回退"在真机上确实闭环——bootloader 依据 otadata 把启动偏移从
`0x190000` 换到 `0x310000` 就是证据。

上一节那个生产 `Rollback` **内存模型**的 `boot_attempts` / `failures` 仍在 RAM：otadata 的
32 字节条目只有 `ota_seq` / `seq_label` / `ota_state` / `crc`，放不下计数。生产要达到同样
效果，需要 NVS/RTC 计数器，或按 IDF 的做法由应用侧记账后调用
`esp_ota_mark_app_invalid_rollback_and_reboot()`。

## 证书链：锚 → 中间证书 → 叶（均已上板）

`chain.zig` 一直支持"叶证书由中间证书签发、中间证书由锚签发"这条路径，但没有真机证据。
现在用本地生成的两级链（root → intermediate → leaf，全 ECDSA P-256）跑通：

```bash
sh tools/gen-chain.sh        # certs/{root.der,chain.pem,leaf-key.pem,rogue-chain.pem}
# 板侧：-Dpin-cert-hex="$(od -An -v -tx1 certs/root.der | tr -d ' \n')" -Dtrust-chain=true
python3 tools/time_server.py --port 4433 --cert certs/chain.pem --key certs/leaf-key.pem
```

```text
# 正例（logs/ch23-chain2-ok.log）
tls: TLS established (cert_trusted=true expiry_checked=true chain_len=2 self_signed=false)

# 反例：中间证书由**另一棵** root 签发（logs/ch23-chain2-untrusted.log）
tls: onRecord CertificateUntrustedAnchor ct=23 len=855 …
```

正例里 `chain_len=2` 与 `self_signed=false` 同时出现，说明走的不是"叶直接由锚签发"的捷径；
反例里板侧在 Certificate 消息处就停下，服务端日志没有 `GET /`；错误名是
`CertificateUntrustedAnchor`（客户端把 `chain.Error.UntrustedAnchor` 单独映射出来），
所以日志能区分"锚没签发这张中间证书"与"签名本身坏了"——后者仍报 `CertificateChainFailed`。

三个实现要点：

| 点         | 说明                                                                              |
| ---------- | --------------------------------------------------------------------------------- |
| 锚         | 只信构建期注入的 root；对端链里的中间证书只作**候选签发者**，不因为"链里有"就信任 |
| 有效期     | 叶与中间证书都要在窗口内（`validityContains` 各查一次）                           |
| 反例的构造 | 同一张 leaf + 一棵"错 root"签发的中间证书：叶签名本身有效，只有链的根不对         |

### 信任库：多根锚（`-Danchors_hex`，已上板）

`-Danchors_hex` 传**多条 DER 拼接**的锚列表（每条以 `0x30` 开头，按 TLV 长度切开）；
语义是"任一路径终结于库中任一锚即信任"（RFC 5280 的 trust store）。同一份 `rogue-chain.pem`
在两种配置下结论相反，正好当证据：

```text
# 单锚 {root}（logs/ch23-anchors-single.log）
tls: onRecord CertificateUntrustedAnchor ct=23 len=856 …
# 双锚 {root, rogue-root}（logs/ch23-anchors-store.log）
tls: TLS established (cert_trusted=true expiry_checked=true chain_len=2 self_signed=false)
```

反例的服务端没有 `GET /`，正例有——两端同时成立才算数。生产侧同一实现在固件仓 `c917830`。

三个实现要点：

| 点       | 说明                                                                                        |
| -------- | ------------------------------------------------------------------------------------------- |
| 注入格式 | 多条 DER 直接拼接，不需要容器；`cert.nextTlv` 天然能逐条切                                  |
| 失败语义 | 任一根"找到了签发者但到不了它"→ `CertificateUntrustedAnchor`；否则 `CertificateChainFailed` |
| 提前返回 | 过期/主机名不符是叶的属性，与锚无关，遇到就立即返回                                         |

### 三级链：>1 层中间证书（已上板）

`chain.zig` 原先只认"叶直接由锚签发"或"恰好一层中间证书"，两层以上会被误报成
`UntrustedAnchor`。现在改成沿 `issuers` 逐跳向上走（层数上限 5，防环），`chain_len`
就是真正走过的证书数：

```text
# root → mid1 → mid2 → leaf3（logs/ch23-chain3-ok.log）
tls: TLS established (cert_trusted=true expiry_checked=true chain_len=3 self_signed=false)
```

生成：`sh tools/gen-chain.sh` 现在同时产出 `certs/chain3.pem`（leaf3 + mid2 + mid1）；
服务端 `--cert certs/chain3.pem --key certs/leaf3-key.pem`。生产侧同一改动在固件仓 `095faa9`。

### 吊销检查：CRL 验签 + 序列号命中（已上板）

`-Dcrl_hex=<CRL DER hex>` 注入一张 CRL；链校验通过后，客户端用**签发叶证书的那张证书**
（不是锚）验 CRL 的签名，再按序列号查表：

```text
# 吊销了 leaf 的 CRL（logs/ch23-crl-revoked.log）
tls: onRecord CertificateRevoked ct=23 len=850 …
# 同一张 leaf、空 CRL（正例对照，logs/ch23-crl-clean.log）
tls: TLS established (cert_trusted=true expiry_checked=true chain_len=2 self_signed=false)
```

正例对照是必须的：没有它，反例只能证明"某处拒绝了"，不能证明"拒绝是因为吊销"。
反例里服务端日志没有 `GET /`——拒绝发生在握手内，不是"连上再放弃"。

三个实现要点：

| 点         | 说明                                                                                                  |
| ---------- | ----------------------------------------------------------------------------------------------------- |
| 用谁验 CRL | 签发叶证书的证书（`chain.Result.issuer_der`）；锚的公钥验不了中间证书签的 CRL                         |
| 序列号比较 | 原始 INTEGER 字节（去前导 0），支持 >64 位                                                            |
| 版本字段   | openssl 写裸 INTEGER（v1 风格），RFC 5280 的 v2 是 `[0] EXPLICIT`——两种都要吃，否则真 CRL 报 `BadDer` |

生成：`sh tools/gen-chain.sh` 会产出 `certs/revoked.crl.der` 与 `certs/empty.crl.der`
（由中间证书签发）。生产侧同一实现在固件仓 `4e57930` / `82af440`。

叶证书的序列号取自 `Cert.serial`：`cert.zig` 之前解析完即丢（`_ = serial`），上游 `58bd53`/lab 现已保留原始字节供 CRL 比对。

## 生产 OTA 模块上板：Ed25519 清单 + 降级检查（`-Dprod_ota=true`）

lab 自己的 `ota.zig` 做的是"写非活动槽 + otadata 状态机"；生产
`s31-firmware/components/app-mqtt-ota/src/ota.zig` 是**另一条密码学路径**：108 字节
清单（`S31O` + version + image_len + SHA-256 + Ed25519 签名，签名覆盖前 44 字节）。
这一节把它快照进 lab（`src/prod_ota.zig`）在真板上跑：

```text
# 正例（logs/ch23-prodota-good.log）
ota: A/B active=ota_0 -> target=ota_1 base=0x310000 next_seq=2
prod_ota: manifest verified version=3 image_len=4096
prod_ota: version ok (current=2 -> candidate=3)
ota: otadata seq=2 -> ota_1 sector=0 state=NEW(0) … readback=true

# 签名覆盖的版本号被改（logs/ch23-prodota-badver.log）
prod_ota: manifest rejected: BadSignature
prod_ota: refusing to commit (otadata NOT written)

# 镜像内容被改（logs/ch23-prodota-badimg.log）
prod_ota: manifest rejected: Sha256Mismatch
prod_ota: refusing to commit (otadata NOT written)

# 载荷被截断（logs/ch23-prodota-trunc.log）
prod_ota: manifest rejected: LengthMismatch (declared=4096 got=3996)
prod_ota: refusing to commit (otadata NOT written)

# 合法签名的低版本（logs/ch23-prodota-down.log）
prod_ota: manifest verified version=1 image_len=4096
prod_ota: version check Downgrade (current=2 candidate=1)
prod_ota: refusing to commit (otadata NOT written)
```

**四种判决 + 降级全部有板侧日志**：accepted / `LengthMismatch` / `Sha256Mismatch` /
`BadSignature` / `Downgrade`。长度那一关必须在摘要之前比——`verifyDigest` 的文档把
"声明长度 vs 实际字节数"划给调用方，漏掉它的话截断载荷会先在摘要上报成 `Sha256Mismatch`，
把"半包"误诊成"内容被改"。

**"签名错"与"摘要错"必须分得开**：改版本号落在签名覆盖范围（前 44 B）内，摘要却仍
匹配，所以只有 Ed25519 能拦住它——这两条日志正是这个区别的证明。

三个实现要点：

| 点         | 说明                                                                                                            |
| ---------- | --------------------------------------------------------------------------------------------------------------- |
| 不给整镜像 | 生产 API 新增 `verifyDigest(manifest, digest)`（已上游，`8c2054f`）：板侧分块回读算 SHA-256，216 KB 不驻留 SRAM |
| 校验位置   | 在**写 otadata 之前**：验不过就不提交，启动槽不变                                                               |
| 密钥       | `trust_seed`/`trusted_key` 是 RFC 8032 §7.1 TEST 1 的**公开测试向量**（fixture）；私钥不进固件这条规矩不变      |

## 会话恢复：`clean_session=false` + 离线排队（已上板）

CONNECT 现在带 `clean_session=false`，桩按 MQTT 的会话语义维护状态：第一轮结束后
把一条消息排进离线队列；第二轮 CONNACK 回 `session_present=1`，随后在板子**重新
SUBSCRIBE 之后**把离线队列补投（本 lab 的板子每轮都会重新订阅，所以补投骑在 SUBACK 上；
真实 broker 也可以在 CONNACK 后立即补投——顺序不同，语义都是"会话内的离线消息"）：

```text
# 板侧（logs/ch23-mqtt-session-resume.log）
mqtt: CONNACK session_present=false return_code=0        ← 第一轮：新会话
ch23: connection #2 …                                    ← 第二轮：新 TLS 握手
mqtt: CONNACK session_present=true return_code=0         ← 会话被恢复
mqtt: downstream PUBLISH topic=s31/cmd payload=queued-while-offline qos=0 …

# 桩侧（-stub.log）
CONNECT client_id='s31-ch23' clean_session=False
CONNACK session_present=0
SUBSCRIBE id=1 filter='s31/cmd' → SUBACK
DISCONNECT
queued a message for the offline period                  ← 离线期间入队
CONNECT client_id='s31-ch23' clean_session=False
CONNACK session_present=1
SUBSCRIBE id=1 filter='s31/cmd' → SUBACK                 ← 板子每轮都重订阅
PUBLISH qos0 sent (delivered from session queue)         ← 紧接着补投离线队列
PUBLISH qos2 retain id=21 sent (delivered from retained store)   ← retained 走另一条路径
```

两条投递的标记不同（`session queue` vs `retained store`），顺序也固定：**先离线队列、
后 retained**——前者是"会话里排队的"，后者是"主题上留存的"。

判据有三条：第二轮 `session_present=true`、补投的载荷是离线期间产生的那条、
且桩侧没有在第二轮重新"fresh publish"它。

## 断线重连（已上板）

stub 用 `--accepts 2`，板侧在第一轮会话收工后**不复用任何握手状态**，而是重建连接：

```text
ch23: trust=CHAIN anchor=425 B … expiry=unverified (no trusted clock)
tls: hs_secret s=a945409 c=4d02061 …                 ← 第一轮
ch23: mqtt session 1 complete pending=0 all_acked=true
ch23: connection #2 iss=0x93cef396 port=41033 (fresh Client/socket/ISS)
tls: TLS established (cert_trusted=true …)            ← 第二轮：全新握手
ch23: mqtt session 2 complete pending=0 all_acked=true
ch23: done (2 session(s) over 2 connection(s))
```

桩侧对应：`accepted session 1/2` → CONNECT → DISCONNECT，`accepted session 2/2` → CONNECT → DISCONNECT。

**三条必须新建、不能"重置复用"的状态**（写进 `resetSession()`）：

| 状态           | 原因                                                             |
| -------------- | ---------------------------------------------------------------- |
| TLS `Client`   | `Transcript`/`Flight` 属于单次握手，复用会把两次握手混进同一转录 |
| socket fd      | `Table.connect()` 重新分配；旧 fd 停在被对端关闭的状态           |
| ISS 与本地端口 | 重新从 TRNG 取；否则撞主机侧自身 TIME_WAIT 的四元组              |

第一次实现漏了 `tcp_started` 这个"只发一次 SYN"的局部标志，重连后不发 SYN——现象是
"日志里出现 connection #2 然后再无输出"。它已移入 `resetSession()`。

证据：`logs/ch23-mqtt-reconnect.log`（板）、`logs/ch23-mqtt-reconnect-stub.log`（桩）。

## 信任两种模式（都已上板）

| 模式 | 构建                                  | 语义                                                           | 板上证据                                                                        |
| ---- | ------------------------------------- | -------------------------------------------------------------- | ------------------------------------------------------------------------------- |
| PIN  | `-Dpin-cert-hex=…`                    | 叶证书必须与钉住的 DER **逐字节相同**                          | `trust=PIN (426 B der, sha256 first4=15 35 f7 ca)`（`logs/ch23-tls-board.log`） |
| 链   | `-Dpin-cert-hex=… -Dtrust-chain=true` | 注入的 DER 当**信任锚**：叶证书由它签发即可；CV 用叶证书公钥验 | `trust=CHAIN anchor=426 B … expiry=unverified`（`logs/ch23-tls-chain.log`）     |

> [!note] 锚长度随证书重新生成而变
>
> 上表的 `426 B` 来自最早那批证书；`tools/gen-cert.sh` 重新生成后锚变成 `425 B`
> （`sha256 first4=62 7 9d 2a`，见 `logs/ch23-tls-chain-expiry-ok.log` 与 `logs/ch23-tls-chain-expired.log`）。
> 两个数字都在库里有对应日志——引用时以当日 `logs/` 里的实际行为准，不要当成常量。

### 可信时钟：两阶段取时 → 运行期 epoch 验有效期（已上板）

`-Dclock=true`（构建：`zig build … -Dpin-cert-hex="$HEX" -Dtrust-chain=true -Dclock=true`）：
连接 #1 用 PIN/锚认证取回主机时间（此时 `now=null`，有效期跳过），
写进 `RTC_TIMER.date` 并置 `clk_en`；然后 **RST 掉 #1、新建连接 #2**，用运行期 epoch
重握手——这时 `expiry_checked` 才可能是 true。`date` 只有 31 位，存的是**秒**，
所以这套实现到 2038-01-19 前后回绕（`0x7FFFFFFF` 秒）；要更长的刻度就得换字段语义。
连接 #2 的 `now` 是从 RTC **读回**的值（`rtc.nowSecs()`），不是内存里的变量——
"写进去 → 读出来 → 拿它验有效期"是一条闭合的链。

### 时间自己走：`counter` 折秒（已上板）

`date` 只是一个基准；真正推进时间的是 `counter`。启动时用 `hw.nowUs()` 当尺子标定
（2 s），之后 `nowSecs() = date + (counter - base_counter) / tick_hz`：

```text
clock: fetched epoch=1794758918 skew_days=0 -> rtc date=0x6af9d906
clock: counter tick_hz=137271 (calibrated over 2 s)
clock: rtc now=1794758922 date=1794758918 advanced=true (counter drives now)
clock: connection #2 now=1794758922 (read back from RTC, expiry now checkable)
```

**速率以标定值为准**：探针那次算出 ~710k tick/s，但那次**没有可信尺子**（用
`esp_rom_delay_us` 估间隔），710366 只能证明"计数器会走"，换不成速率。标定用
`hw.nowUs()` 当参考、跨 2 s 取样，稳定给出 **≈137 kHz**，与 RTC 慢时钟量级一致。
注意它只是**相对 `nowUs` 的比值**（`nowUs` 来自 APB÷40 的 1 MHz timer），误差继承
`nowUs` 的时钟误差；绝对锚点仍是主机取回的 epoch。

仍未做：掉电保时（`date` 与 `counter` 在复位后都不可靠，需要 RTC 域供电或每次取时），
以及 `counter` 32 位低位在 ~137 kHz 下约 8.7 小时回绕（`nowSecs()` 用 `-%`，跨回绕仍正确，
但跨越多个回绕的长会话未实测）。

```text
# 正例（logs/ch23-clock-ok.log；epoch 每次跑都不同，按形状对照）
tls: TLS established (cert_trusted=true expiry_checked=false …); GET queued 82 bytes
clock: fetched epoch=<N> skew_days=0 -> rtc date=0x…
clock: counter tick_hz=137271 (calibrated over 2 s)
clock: rtc now=<N+4> date=<N> advanced=true (counter drives now)
clock: connection #2 now=<N+4> (read back from RTC, expiry now checkable)
tls: TLS established (cert_trusted=true expiry_checked=true …); GET queued 82 bytes

# 反例（-Dclock_skew_days=4000，logs/ch23-clock-expired.log）
clock: connection #2 now=<N+4000d> (read back from RTC, expiry now checkable)
tls: onRecord CertificateExpired ct=23 len=455 …        ← 握手停在证书
```

反例的判据是**双重的**：板侧出现 `CertificateExpired`，且服务端日志里第二条连接
**只有握手、没有 `GET /`**（`logs/ch23-clock-expired-server.log`）。

两个坑（都真实踩过）：

| 坑                                                      | 现象                                                                                     | 修法                                      |
| ------------------------------------------------------- | ---------------------------------------------------------------------------------------- | ----------------------------------------- |
| `resetSession()` 会重新 `Client.init`                   | 先设 `opts.now` 再 reset，会被构建期 `-Depoch`（默认 null）覆盖回 `expiry_checked=false` | 在 `resetSession()` **之后**设 `opts.now` |
| 证书 notAfter 是 2036-11-12，`skew=3650` 天正好落在边界 | `validityContains` 对 notAfter **含等号**，所以 3650 天仍判有效                          | 用 4000 天；边界语义本身写进结论          |

### RTC_TIMER 探针：`date` 可写，但 `clk_en` 不置位计数器不走（已上板）

可信时钟的第一步不是"取时间"，而是先弄清 S31 的 RTC 到底给什么。`-Drtc_probe=true`
只读/写 `RTC_TIMER`（`0x20800000`）并停机，实测（`logs/ch23-rtc-probe.log`）：

```text
rtc: date=0x2508050 (38830160) clk_en=0 update=0x0 target0=0x0
rtc: counter0=0x0:3af3 counter1=0x0:3aea
rtc: after 1s counter0=0x0:3af3 counter1=0x0:3aea      ← 1 s 后一点没动
rtc: date write=0x1234567 read=0x1234567 writable=true  ← date 是可写的
rtc: clk_en=1 counter0=0x0:3af3 -> 0x0:b11d1 delta_lo=710366
rtc: date with clk_en=1 = 0x82508050                    ← 写回原值 + bit31
```

四条结论：

| 事实                                 | 含义                                                             |
| ------------------------------------ | ---------------------------------------------------------------- |
| `date` 复位值 `38830160`，1 s 内不变 | 它不是"日历秒"，是软件负责维护的 31 位字段（可当 epoch 秒存）    |
| `date` 写入 `0x1234567` 读回同值     | **可写**，能把可信时间写进去                                     |
| `clk_en=0` 时 `counter[2]` 完全不走  | 必须先置 `date.bit31`，否则计数器是死的                          |
| `clk_en=1` 后约 1 s 涨 `710366` tick | 单调时基可用；该数没有可信尺子，**速率以标定值为准（≈137 kHz）** |

所以"可信时钟"的可行结构是：**用一次 PIN 认证的 TLS 通道取回主机时间 → 写进
`date` → 之后用 `counter` 推进**。证书有效期校验必须在这之后、在第二条连接上做，
否则就是"用待验证的通道给自己发时间"。这条链路已按两阶段实现（见上一节），
探针只证明了寄存器可用。

### 有效期闸门：真机上的正反两例

板侧的 RTC 墙钟已经能用起来，但只到"存一个 epoch"这一步：`date` 可写
（`logs/ch23-rtc-probe.log`），两阶段切片把取回的 epoch 写进了它
（`logs/ch23-clock-ok.log`）。仍未做的是 `counter` 速率标定与掉电保时，所以
`now` 的**推进**还不由 RTC 负责。本节仍用 `-Depoch=<unix 秒>` 注入一个**标注为不可信**
的时间，让有效期检查在没有网络时也能正反两验。
**两个 epoch 由 `tools/gen-cert.sh` 算出**（写进 `certs/epochs.txt`）：

| 用途 | 取值                | 板侧结果                                                        |
| ---- | ------------------- | --------------------------------------------------------------- |
| 正例 | 生成当天（窗口内）  | `expiry_checked=true` → 握手完成 → `response 3937 bytes`        |
| 反例 | **notAfter + 1 天** | `tls: onRecord CertificateExpired` → 握手停在证书，**不发 GET** |

```bash
sh tools/gen-cert.sh              # 同时打印：pin 命令 + 两个 -Depoch 值
source certs/epochs.txt
zig build ... -Dpin-cert-hex="$HEX" -Dtrust-chain=true -Depoch=$valid_epoch
zig build ... -Dpin-cert-hex="$HEX" -Dtrust-chain=true -Depoch=$expired_epoch
```

**别写死年份**：证书有效期是生成时决定的（当前 10 年），写死的年份可能正好落在窗口内，
负例就会静默变成正例。脚本按 `openssl x509 -enddate` 取 notAfter 再 +1 天。

证据：`logs/ch23-tls-chain-expiry-ok.log`、`logs/ch23-tls-chain-expired.log`。
不传 `-Depoch` 时 `now = null`，日志写 `expiry=unverified (no trusted clock)`。

## 常驻服务端与 PIN（已跑通）

证书与私钥由脚本现场生成（`certs/` 已 gitignore，仓库不留密钥），固件通过构建期
`-Dpin-cert-hex` 钉住同一份 DER：

```bash
sh tools/gen-cert.sh                     # 生成 certs/server-cert.{pem,der} 与测试私钥
HEX=$(od -An -v -tx1 certs/server-cert.der | tr -d ' \n')

zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall \
  -Dpin-cert-hex="$HEX"

esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB --flash-freq 80m \
  -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1

# s_server 单线程：烧录自启会占用它唯一的一次 accept。
# 等 9 s 再起服务端，然后 capture.py 复位板子 → 本轮连接是服务端看到的第一个。
sleep 9 && sh tools/serve-tls.sh 4433 &
python3 tools/capture.py --port /dev/ttyUSB1 --seconds 20 --out /tmp/ch23.log
```

不传 `-Dpin-cert-hex` 时 PIN 为空，固件打印 `trust=null (no identity check)`，只验证书自洽
与 Finished——用来先把链路跑通，不能当作身份认证。

判据（实测值）：`tcp: state=ESTABLISHED` → `tls: ClientHello 141 bytes queued` →
`tls: client Finished 58 bytes queued` → `tls: TLS established (cert_trusted=true …)` →
`tls: app data 3937 bytes first=48 54` → `ch23: response 3937 bytes received`。

## 关于 `rx_cap=256`（更正一次误诊）

早前一轮记录过"生产 `rx_cap=256` 装不下一张 TLS 证书记录（~450 B）"，**那是误诊**：
当时的真正原因是对端段被去重逻辑丢弃（`want=1024 seq=512`）与 drain 后没有补窗口更新。
两处修好后，本 lab 用**与生产逐字节相同**的 `socket.zig`（`rx_cap=256`）重跑，
握手、PIN 验证、GET 与 3937 B 响应全部照常——socket 是**流**，记录层跨 `recv` 重组，
256 B 只要求驱动在下一段到达前 drain 并及时通告窗口。

## 约束（来自 ch22 的实测）

- `Socket.rx_cap = 256`：证书链会被切成多轮窗口更新（~145 ms/轮），驱动必须持续
  drain，否则窗口自己关死；
- `tls_scratch` / `tls_in` 都放 `.bss`（rv32 栈 16 KiB）；
- 记录重组缓冲按 4 KiB 准备，超过即报错而不是静默截断。

## 文件

| 文件                                       | 说明                                                                                      |
| ------------------------------------------ | ----------------------------------------------------------------------------------------- |
| `src/main.zig`                             | TCP 客户端 + TLS 接线（本文件）                                                           |
| `src/tls_client.zig` …                     | `s31-firmware/components/net-tls-http` 快照                                               |
| `src/socket.zig` / `wire.zig` / …          | `s31-firmware/components/net-sockets` 快照（含客户端形状）                                |
| `src/tcp.zig` / `frame.zig` / `emac.zig` … | ch20/ch21/ch22 快照                                                                       |
| `src/flash.zig` / `partition.zig`          | ch09 快照（OTA 落盘：ROM 读/写/擦 + 分区表解析）                                          |
| `src/ota.zig`                              | HTTP 头解析、4 KiB 攒批、双 SHA-256（整份/载荷）、回读比对、签名块解析 + ECDSA P-256 验签 |
| `tools/ota_server.py`                      | OTA 用 TLS 1.3 服务端（确定性载荷 + Content-Length + 分块）                               |
| `tools/sign_image.py`                      | 镜像签名工具：keygen / sign（DER→r‖s）/ verify（宿主侧自检）                              |
