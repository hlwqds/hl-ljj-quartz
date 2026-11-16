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
    // 顺序服务多少个客户端（默认 1 = 既有行为）。>1 时每条连接结束后回到 listen，
    // 用来验证"连接关掉后 fd 被释放并可复用"（复用与否取决于 socket 层状态，见 README）。
    const serves = b.option(usize, "serves", "how many sequential clients to serve (default 1)") orelse 1;
    // 并发连接数（默认 1 = 既有单连接行为）。>1 时驱动按对端端口路由、轮转服务，
    // 用来在真实链路上验证 socket 层的多连接服务与公平性。
    const children = b.option(usize, "children", "concurrent connections to drive (default 1)") orelse 1;

    const options = b.addOptions();
    options.addOption(bool, "skip_mdio", skip_mdio);
    options.addOption(usize, "drop_tx", drop_tx);
    options.addOption(bool, "rng_smoke", rng_smoke);
    options.addOption(usize, "serves", serves);
    options.addOption(usize, "children", children);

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
