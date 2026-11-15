# 测试用证书（生成物，不入库）

`certs/` 里的证书与私钥由 `sh tools/gen-cert.sh` 现场生成，**已 gitignore**：

- `server-cert.pem` / `server-cert.der`：自签 ECDSA P-256，`CN=ch23-stub.local`，
  SAN `DNS:ch23-stub.local`；
- `server-key.pem`：**本机测试私钥**，只用于起一个满足 PIN 的 `openssl s_server`。

为什么不在仓库里放证书：PIN 语义要求"对端出示的叶证书与固件里钉住的 DER 逐字节相同"，
所以**证书与固件必须来自同一次生成**。做法是构建期注入：

```bash
sh tools/gen-cert.sh
zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall \
  -Dpin-cert=certs/server-cert.der
```

`-Dpin-cert` 读不到文件时 PIN 为空，固件会打 `trust=null (no identity check)` 并继续
（只验证书自洽与 Finished），便于先跑通链路。
