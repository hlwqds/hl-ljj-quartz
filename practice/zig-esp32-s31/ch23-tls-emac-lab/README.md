# ch23-tls-emac-lab：真实链路上的 TLS 1.3 客户端

> 所属章节：[[ch23-tls-http|第二十三章：TLS 与 HTTP]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!warning] 状态：**已上板，握手密钥与 openssl keylog 逐字节一致；证书飞行卡在接收路径**（2026-11-15）
>
> 已达成（真实板 + 真实 `openssl s_server -tls1_3`）：
>
> - TCP 主动握手、ClientHello 经 `Socket.send` 上线、ServerHello 解析；
> - 客户端算出的握手流量密钥与服务器 keylog **逐字节相同**：
>
> ```text
> 板侧  tls: hs_secret s=b0889b1e c=239672ba shared=b53f9ee9 th=bd54fa4b
> keylog SERVER_HANDSHAKE_TRAFFIC_SECRET b0889b1e…
> keylog CLIENT_HANDSHAKE_TRAFFIC_SECRET 239672ba…
> ```
>
> 已打通：加密飞行能解密（EE 45 B、Certificate 461 B 记录都过了 AEAD），说明
> 密钥调度与记录保护在真实链路上都成立。
>
> **未完成**：Certificate 消息解析报 `BadCertificate`，随后 CV/Finished 级联失败。
> 下一个定位点是把解密后的 Certificate 明文 hex 打出来，与主机的 `cert.der` 对拍。
>
> 已修的两个真 bug（都在这一轮板上暴露）：
>
> - 去重期望值不能用 `Socket.rcv_nxt`——它在压入与 `recv()` 交付两处都推进，drain
>   之后期望翻倍，下一段被判乱序丢弃（实测 `want=1024 seq=512`）。改用驱动自持的
>   `rx_expected`。
> - 读完必须补发窗口更新（`rx_cap` 小的时候窗口在 0↔cap 之间循环，靠"变大"触发的
>   条件永远不成立）。
>
> 证据：`logs/ch23-tls-board.log`（板侧）、`logs/ch23-tls-keylog.txt`（服务器端的
> 同名密钥，来自 keylog 的 client_random `427d9ed2…` 那一轮）。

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

## 板侧复现（待跑）

```bash
# 主机侧：证书必须是 ECDSA P-256——ClientHello 只通告 0x0403
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout key.pem -out cert.pem -days 2 -subj "/CN=ch23-stub.local" \
  -addext "subjectAltName=DNS:ch23-stub.local"
openssl x509 -in cert.pem -outform DER -out cert.der
openssl s_server -tls1_3 -cert cert.pem -key key.pem -accept 4433 -www

# 板侧
zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB --flash-freq 80m \
  -o zig-out/bin/app.bin zig-out/bin/app.elf
sh tools/flash.sh /dev/ttyUSB1
python3 tools/capture.py --port /dev/ttyUSB1 --seconds 30 --out /tmp/ch23.log
```

判据（跑后填实测值，不预填）：`tcp: established` → `tls: ClientHello` →
`tls: client Finished` → `tls: TLS established` → `ch23: response ... halting`。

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
