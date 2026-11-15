const std = @import("std");

// ch21-cwnd-emac-lab：形态 B 的构建入口（链路层来自 ch17，TCP 来自 ch20，控制律来自 ch21）。
//
// 没有 CMake、没有 IDF 组件、没有静态库：Zig 把 src/start.zig 链接成一个
// ELF，段布局完全由 linker/s31.ld 决定。IDF 只负责二级 bootloader 与
// 分区表（见 idf-bootstrap/）。
//
// 构建：
//   zig build -Dtarget=riscv32-freestanding-eabihf \
//     -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
// 产物：zig-out/bin/app.elf → esptool elf2image → zig-out/bin/app.bin。
//
// 构建选项：
//   -Dskip-mdio=true   跳过 MDIO 扫描（PHY 还没接线时先验证“不会卡在忙等”）
//
// 主机侧单测（x86_64，不碰硬件）：
//   zig build test
// 覆盖 src/descs.zig、src/regs.zig、src/phy.zig、src/pins.zig 与
// src/emac.zig 里的纯逻辑，外加本章的 sender.zig 与 cong.zig。
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const skip_mdio = b.option(bool, "skip-mdio", "skip the MDIO/PHY scan stage") orelse false;
    // 确定性丢包：把第 N 个数据段"忘掉"（组好帧但不交给 DMA）。
    // 用来在**不需要 root/iptables** 的前提下验证重传路径：Conn 仍把它当在途，
    // 主机的 dup-ACK 或 RTO 会触发重发，而重发的字节来自 socket 的 tx_buf
    // （`drainTx` 只在 ACK 之后调，所以数据还在）。
    const drop_tx = b.option(usize, "drop-tx", "pretend the Nth data segment was lost on the wire (0 = off)") orelse 0;
    // 熵源冒烟：开机读两次 32 字节，打印十六进制并 halt。用来在板上确认
    // LP TRNG 的使能/读取序列（0x20814000）真的出数，而不是等 TLS 握手时才暴露。
    const rng_smoke = b.option(bool, "rng-smoke", "read two 32-byte TRNG blocks and halt") orelse false;
    // PIN：证书 DER 以十六进制串传入（`-Dpin-cert-hex=$(xxd -p certs/server-cert.der)`）。
    // 不走文件读取，是为了不依赖 build.zig 侧 fs API 的版本差异；证书/私钥由
    // tools/gen-cert.sh 现场生成并 gitignore，仓库里不留密钥。传空则不钉（trust=null）。
    const pin_hex = b.option([]const u8, "pin-cert-hex", "pinned server cert DER as hex") orelse "";
    // 同一份 DER 的两种用法：`-Dtrust-chain=true` 当作**信任锚**走链校验，
    // 否则当作 PIN（叶证书必须逐字节相同）。
    const trust_chain = b.option(bool, "trust-chain", "treat the injected DER as a trust anchor (chain mode)") orelse false;
    // 板侧没有可信时钟。这里允许显式注入一个 **Unix 秒**当作“现在”，
    // 目的是让有效期检查能在真机上**失败**（用未来的 epoch 跑一次会看到
    // CertificateExpired）。日志会写明 clock=build-epoch（untrusted）。
    const epoch = b.option(i64, "epoch", "unix seconds to use as 'now' for certificate expiry (untrusted)") orelse 0;
    // 应用层：默认 HTTP GET（ch23 主线）；`-Dmqtt=true` 改为 MQTT CONNECT + PUBLISH
    // （R2.4 的第一段），对端用 tools/mqtt_stub.py。
    const mqtt = b.option(bool, "mqtt", "send an MQTT CONNECT/PUBLISH instead of an HTTP GET") orelse false;
    // 跑几轮完整会话后收工：1 = 只验证单轮（默认），2 = 再验证一次重连（见 README）。
    const sessions = b.option(u32, "sessions", "how many completed sessions before halting") orelse 1;
    // OTA：GET /firmware.bin 并把响应体写进 storage 分区，回读校验（与 mqtt 互斥）。
    const ota = b.option(bool, "ota", "download the response body into the storage partition") orelse false;
    // 失败侧演示：不确认 PENDING_VERIFY，下一次复位应被 bootloader 判 ABORTED 并回滚。
    const ota_noconfirm = b.option(bool, "ota_noconfirm", "skip the boot-time otadata confirmation") orelse false;
    // 断电安全的确定性注入：第 N 个扇区擦写完成后立刻复位（0 = 关闭）。
    // 用它代替"抢时机"，判据是复位后启动槽**没变**（otadata 还没写）。
    const ota_fail_after_sectors = b.option(u32, "ota_fail_after_sectors", "reset after writing N sectors (0 = off)") orelse 0;
    // 可信时钟切片的第一步：只读/写 RTC_TIMER 寄存器，打印量纲与可写性。
    const rtc_probe = b.option(bool, "rtc_probe", "probe RTC_TIMER date/counter registers and halt") orelse false;
    // 镜像签名（步骤 1–3，不烧 efuse）：镜像尾部 80 字节 = magic + r||s。
    // 用生产 session.zig（出货客户端）驱动 MQTT，而不是 lab 手写流程。
    const session_lib = b.option(bool, "session_lib", "drive MQTT through the production session.zig") orelse false;
    // 生产 OTA 模块（Ed25519 清单 + A/B 回滚）在板上跑：OTA 模式下额外校验 manifest。
    const prod_ota = b.option(bool, "prod_ota", "verify the downloaded blob with the production ota.zig manifest") orelse false;
    // 生产 Rollback 状态机在板上做决策（输入来自真实 otadata）。
    const rollback_demo = b.option(bool, "rollback_demo", "run the production A/B rollback state machine on boot") orelse false;
    // 跨复位计数：把连续失败次数写进 flash（ch09 的 kv 记录），到预算后判废当前槽。
    const failcount = b.option(bool, "failcount", "persist a failure counter across resets and fail the slot at budget") orelse false;
    // 窗口压力：SUBACK 之后一次发 N 条 QoS1，看 max_inflight 饱和时的行为。
    const burst = b.option(u32, "burst", "publish N QoS1 messages on SUBACK (window pressure)") orelse 1;
    // 吊销检查：CRL 的 DER 以 hex 注入（构建期），链校验后按序列号查。
    const crl_hex = b.option([]const u8, "crl_hex", "CRL (DER) as hex; empty = no revocation check") orelse "";
    // 信任库：多条 DER 直接拼接后的 hex（每条以 0x30 开头，可按 TLV 长度切开）。
    const anchors_hex = b.option([]const u8, "anchors_hex", "concatenated anchor DERs as hex (trust store)") orelse "";
    // 真实运行版本：从 nvs 记录里取（首次无记录按 0），替代 -Dcurrent_version 常量。
    const real_version = b.option(bool, "real_version", "compare manifests against the version persisted in nvs") orelse false;
    const current_version = b.option(u32, "current_version", "version reported as currently running (downgrade check)") orelse 0;
    const require_signature = b.option(bool, "require_signature", "refuse images whose ECDSA trailer does not verify") orelse false;
    const pubkey_hex = b.option([]const u8, "pubkey_hex", "ECDSA P-256 public key, 64-byte X||Y as hex") orelse "";
    // 可信时钟：连接 #1 取时写 RTC，连接 #2 用运行期 epoch 验有效期。
    const clock = b.option(bool, "clock", "two-phase trusted clock: fetch time, then validate expiry") orelse false;
    const clock_skew_days = b.option(u32, "clock_skew_days", "add N days to the fetched epoch (negative case)") orelse 0;
    var pin_cert: []const u8 = &.{};
    if (pin_hex.len > 0) {
        const buf = b.allocator.alloc(u8, pin_hex.len / 2) catch @panic("OOM");
        pin_cert = std.fmt.hexToBytes(buf, pin_hex) catch @panic("pin-cert-hex: not valid hex");
    }

    const options = b.addOptions();
    options.addOption(bool, "skip_mdio", skip_mdio);
    options.addOption(usize, "drop_tx", drop_tx);
    options.addOption(bool, "rng_smoke", rng_smoke);
    options.addOption([]const u8, "pin_cert", pin_cert);
    options.addOption(bool, "trust_chain", trust_chain);
    options.addOption(i64, "epoch", epoch);
    options.addOption(bool, "mqtt", mqtt);
    options.addOption(u32, "sessions", sessions);
    options.addOption(bool, "ota", ota);
    options.addOption(bool, "ota_noconfirm", ota_noconfirm);
    options.addOption(u32, "ota_fail_after_sectors", ota_fail_after_sectors);
    options.addOption(bool, "rtc_probe", rtc_probe);
    options.addOption(bool, "session_lib", session_lib);
    options.addOption(bool, "prod_ota", prod_ota);
    options.addOption(bool, "rollback_demo", rollback_demo);
    options.addOption(bool, "failcount", failcount);
    options.addOption(u32, "burst", burst);
    options.addOption([]const u8, "crl_hex", crl_hex);
    options.addOption([]const u8, "anchors_hex", anchors_hex);
    options.addOption(bool, "real_version", real_version);
    options.addOption(u32, "current_version", current_version);
    options.addOption(bool, "require_signature", require_signature);
    options.addOption([]const u8, "pubkey_hex", pubkey_hex);
    options.addOption(bool, "clock", clock);
    options.addOption(u32, "clock_skew_days", clock_skew_days);

    const app = b.addExecutable(.{
        .name = "app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/start.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    app.root_module.addOptions("build_options", options);

    // 链接脚本是形态 B 的核心：ENTRY(_start)、两个 flash 装载段、.trap_ram。
    app.setLinkerScript(b.path("linker/s31.ld"));

    const install = b.addInstallArtifact(app, .{ .dest_sub_path = "app.elf" });
    b.getInstallStep().dependOn(&install.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/host_tests.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "host-side unit tests (EMAC + TCP + sender + congestion)");
    test_step.dependOn(&run_tests.step);
}
