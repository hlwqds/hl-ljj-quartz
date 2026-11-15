# 测试用证书（**仅用于 lab**）

- `server-cert.pem` / `server-cert.der`：自签 ECDSA P-256，`CN=ch23-stub.local`，
  SAN `DNS:ch23-stub.local`。`src/testdata/server-cert.der` 是同一份（构建期 `@embedFile`
  作为 **PIN**）。
- `server-key.pem`：**TEST-ONLY 私钥**，只为让 `openssl s_server` 能起一个与 PIN 匹配的
  本机服务端。不要用于任何真实场景。

固定提交这组文件是为了**可复现**：PIN 语义要求"对端出示的叶证书与钉住的 DER 逐字节相同"，
每次现场重新生成证书会让握手停在 `CertificatePinMismatch`，看起来像客户端 bug。

## 重新生成（会改变 PIN，必须同步嵌入文件）

```bash
# 需要绝对路径的 openssl（本机不在 PATH 上）
OS=$(ls -d /nix/store/*openssl-3*/bin/openssl | head -1)

$OS req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
  -keyout certs/server-key.pem -out certs/server-cert.pem -days 3650 \
  -subj "/CN=ch23-stub.local" -addext "subjectAltName=DNS:ch23-stub.local"
$OS x509 -in certs/server-cert.pem -outform DER -out certs/server-cert.der
cp certs/server-cert.der src/testdata/server-cert.der   # 让 PIN 与证书一致
zig build ...                                            # 重新编译并烧录
```

指纹（对拍板侧日志 `trust=PIN (… sha256 first4=…)`）：

```bash
$OS x509 -in certs/server-cert.pem -noout -fingerprint -sha256
```
