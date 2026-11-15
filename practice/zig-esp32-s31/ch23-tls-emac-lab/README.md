# ch23-tls-emac-lab：真实链路上的 TLS 1.3 客户端

> 所属章节：[[ch23-tls-http|第二十三章：TLS 与 HTTP]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 状态：**已上板跑通（2026-11-15）**
>
> 对 `openssl s_server -tls1_3`（ECDSA P-256，证书以 PIN 方式嵌入）完成 TLS 1.3 握手、
> 发出 HTTP GET、收到 3761 字节响应。
>
> ```text
> tcp: state=ESTABLISHED
> tls: ClientHello 141 bytes queued
> tls: hs_secret s=b0889b1e c=239672ba …     # 与 openssl keylog 逐字节一致
> tls: client Finished 58 bytes queued
> tls: TLS established (cert_trusted=true self_signed=true); GET queued 82 bytes
> tls: app data 3761 bytes first=48 54
> ch23: response 3761 bytes received, halting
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

## 给生产组件的结论

`socket.rx_cap` 的 **256 字节装不下一张 TLS 证书记录**（~450 B）：本 lab 临时改为 1024
（文件头有标注）。生产值要不要改，需要单独评估——改它要同步 ch22 的窗口证据。

## 常驻服务端（已跑通）

```bash
# 每次测试前重启一个新鲜实例（s_server 单线程，卡住就不再 accept）
sh tools/serve-tls.sh 4433
```

证书与 **TEST-ONLY** 私钥在 `certs/`，`src/testdata/server-cert.der` 是同一份并作为 PIN
嵌入固件——PIN 要求"叶证书与钉住的 DER 逐字节相同"，所以**不要**现场重新生成证书
（会停在 `CertificatePinMismatch`）。重新生成流程与指纹命令见 `certs/README.md`。

```bash
# 板侧
zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB --flash-freq 80m \
  -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1

# 注意：烧录会自启一次并占用 s_server 的单次 accept；等 8–10 s 再重启服务端，
# 然后用 capture.py 复位板子，让本轮的连接成为服务端看到的第一个连接。
sleep 9 && sh tools/serve-tls.sh 4433 &
python3 tools/capture.py --port /dev/ttyUSB1 --seconds 20 --out /tmp/ch23.log
```

判据（实测值）：`tcp: state=ESTABLISHED` → `tls: ClientHello 141 bytes queued` →
`tls: client Finished 58 bytes queued` → `tls: TLS established (cert_trusted=true …)` →
`tls: app data 3761 bytes first=48 54` → `ch23: response 3761 bytes received`。

## 约束（来自 ch22 的实测）

- `Socket.rx_cap = 256`：证书链会被切成多轮窗口更新（~145 ms/轮），驱动必须持续
  drain，否则窗口自己关死；
- `tls_scratch` / `tls_in` 都放 `.bss`（rv32 栈 16 KiB）；
- 记录重组缓冲按 4 KiB 准备，超过即报错而不是静默截断。

## 文件

| 文件                                       | 说明                                                       |
| ------------------------------------------ | ---------------------------------------------------------- |
| `src/main.zig`                             | TCP 客户端 + TLS 接线（本文件）                            |
| `src/tls_client.zig` …                     | `s31-firmware/components/net-tls-http` 快照                |
| `src/socket.zig` / `wire.zig` / …          | `s31-firmware/components/net-sockets` 快照（含客户端形状） |
| `src/tcp.zig` / `frame.zig` / `emac.zig` … | ch20/ch21/ch22 快照                                        |
