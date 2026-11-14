# ch17 以太网 MAC/PHY 驱动：从 MDIO 读到第一帧

> 所属章节：[[ch17-ethernet-mac-phy-driver|第十七章：以太网 MAC/PHY 驱动]] · 系列：[[zig-esp32-s31|Zig × ESP32-S31 全栈开发]]

> [!success] 验证状态：**已上板七轮（2026-11-14）**，TX/RX 闭环（含线上 TX：主机 `rx_packets` 0→1）。
> 第五轮纠正了引脚与时钟（PHY 应答、125 MHz ref clock、link 建立）；
> 第六轮找到 DMA 不取描述符的根因——**APM 控制过滤器**（`FUNC_CTRL`）。
> 原始输出：`../logs/ch17e-boot.log`（时钟/MDIO）、`../logs/ch17s-linkup.log`（link）、
> `../logs/ch17t-apm.log`（本轮）。
>
> **根因**：本工程由 IDF 二级 bootloader 加载，而
> `bootloader_support/src/bootloader_mem.c` 里关闭 APM 的代码被
> `#if !BOOTLOADER_BUILD` 排除；默认 `FUNC_CTRL`（HP=0x7f / MEM=0x3f / LP=0x0f）
> 只允许 TEE master，GMAC 的 AXI master 属 REE，DIRAM 描述符读被静默拒绝。
> IDF app 在 `bootloader_init_mem()` 里把三个寄存器写 0。驱动补
> `emac.enableApmForDma()`（`0x205044c4` / `0x205048c4` / `0x20706cbc`）后：
>
> ```text
> apmctl: before hp=0x0000007f mem=0x0000003f lp=0x0000000f
> apmctl: after  hp=0x00000000 mem=0x00000000 lp=0x00000000
> tx: done in 14us des0=0x70100000 err=0x00000000 status=0x00660405
> rx: frame#1 len=94 dst=33:33:00:00:00:16 src=c8:53:09:d0:6d:85 type=0x86dd
> rx: frames=2 errs=0 timeouts=9 status=0x00664405
> ```
>
> **本轮通过**：TX 一帧（OWN 约 15 µs 内被清、err=0）、RX 两帧（94 B IPv6 组播、err=0）。
> **边界**：TX 证据包含线上：修复 YT8531 RGMII 延迟后，主机 `rx_packets` 0→1；日志 `../logs/ch17t-yt8531.log`。
> 前几轮的 MDIO/PHY ID、APLL 125 MHz、SWR 自清、TXC/RXC 翻转、link（1000M/full）保持通过。
>
> 静态验收仍全绿：`zig build` 退出 0、`elf2image` 两个 flash 段、`zig build test` 21/21、
> `sh -n tools/flash.sh` 退出 0。

## 验证清单（2026-11-14 第六轮）

| #   | 项目         | 判据                                                 | 状态                                                                        |
| --- | ------------ | ---------------------------------------------------- | --------------------------------------------------------------------------- |
| 1   | MDIO 通路    | 扫到 PHY，ID 不是 `0x0000`/`0xffff`                  | **通过**：`ident=0x4f51e91b`                                                |
| 2   | PHY ID / OUI | OUI 与原理图厂商一致                                 | **通过**：`oui=0x13d47a` Motorcomm，model 17 rev 11（YT8531）               |
| 3   | MDC 分频     | 读 ID 稳定不飘（示波器量 MDC 更好）                  | **通过**：`csr_div=5`（/124），48 次读稳定                                  |
| 4   | 引脚组别     | RGMII 与 MDC/MDIO 按原理图                           | **通过**：RGMII=GPIO8–19，MDC=5 / MDIO=6 / RST=7                            |
| 5   | TXC 125 MHz  | GPIO13 上 125 MHz、占空比 ≈50%                       | **部分通过**：20 k 采样翻转 10001 次（高速时钟；精确频率/占空比需示波器）   |
| 6   | 自协商       | `bmsr.link=1`、1000M 全双工                          | **通过**：restart 后 link=1、ANLPAR=0xcde1、SSR=0xbc00/0xbc40（1000M/full） |
| 7   | 描述符环     | TX 后 `TDES0.own` 被清、err=0；RX `des0` 由 DMA 清零 | **通过**：`tx: done in 16us`、`err=0`                                       |
| 8   | 收包         | 插网线后 RX 至少进一包                               | **通过**：RX 环进 IPv6 组播帧，`errs=0`                                     |
| 9   | 线上 TX      | 主机 `rx_packets` 因本工程广播帧增长                 | **通过**：修复 YT8531 延迟后 0→1（`ch17t-yt8531.log`）                      |
| 10  | ping 验收    | 接 18 章 ARP/ICMP 后从 PC ping 通                    | **未开始**（18 章范围）                                                     |

## 目的

这是形态 B 的第十二个工程，骨架沿用 `ch15-observability-testing-stability`
（同一套 `linker/s31.ld` + `_start` + `esptool elf2image`，IDF 只提供二级
bootloader 与分区表）。**没有调度器、没有中断、没有 netif**：`MIE` 恒为 0，
DMA 中断使能全 0，收发全靠轮询。

本章要回答的是“以太网到底难在哪”，答案不是“发一个包”，而是三件事：

1. **MDIO 是唯一能证明“PHY 活着”的通道**。没有它，后面所有现象都无法区分
   “MAC 没配对”和“PHY 没插线”。
2. **描述符环的所有权只有一个同步点**（OWN 位）。这一位错，症状是 DMA
   永远不碰描述符，而串口上什么都看不到。
3. **cache 维护的边界**：P4 明确经 L1 D-cache，交权前后必须写回/失效；
   S31 的 caps 没声明该宏，本章只保留 `fence`——这是未验证充分的选择，
   不是“S31 不需要维护”的结论。

### 九个阶段

| 阶段 | 动作                                              | 串口前缀        |
| ---- | ------------------------------------------------- | --------------- |
| 0    | banner + 构建选项 + 关 RTC WDT                    | `wdt:`          |
| 1    | 时钟门控 + GMAC 复位 + 版本寄存器                 | `clk:` / `rst:` |
| 2    | RGMII 引脚（IO_MUX）+ MDC/MDIO（GPIO 矩阵）       | `pin:`          |
| 3    | MDIO 分频 + 扫 PHY + ID/BMSR/ANAR/ANLPAR/千兆状态 | `mdio:`         |
| 4    | MACCR / MACFF / MAC 地址                          | `mac:`          |
| 5    | DMA 软复位 + BUSMODE / OPMODE                     | `dma:`          |
| 6    | 描述符环地址与 OWN 位                             | `ring:`         |
| 7    | 发一帧最小以太网帧                                | `tx:`           |
| 8    | 轮询 RX 环                                        | `rx:`           |
| 9    | 统计 + 验证清单                                   | `sum:`          |
| 8b   | RX FIFO 活性（link up 后 15 s）                   | `rxfifo:`       |

### 工程不做的事

- **不实现 ARP/ICMP**：本章保证“能读 PHY、能建立 link、能发一帧、能收一帧”；
  `ping` 属于 18 章（本章的 TX/RX 已闭环，ARP/ICMP 只是上层）。
- **ref clock 用 APLL**：MPLL 的 `CAL_END` 在本板裸机下恒 0；改由 APLL
  500 MHz 倍频 / o_div=0 出 125 MHz，ref 选 2、分频 0。GPIO13/14 的翻转
  计数证明 pad 上有高速时钟（精确频率与占空比需示波器）。
- **不开中断**：`DMA.INTRENABLE = 0`、`MAC.INTMASK = 0xFFFFFFFF`。
  中断路径（中断源 98 = `ETS_SBD_INTR_SOURCE`；CLIC 输入由中断矩阵
  路由到 16..47）在 17.8 里作为对照讨论，代码里不启用。
- **cache 维护**：S31 的 `soc_caps.h` 没有
  `SOC_CACHE_INTERNAL_MEM_VIA_L1CACHE`，本工程只保留 `fence rw, rw`；
  这不等于“S31 一定不需要维护”（真机上 `Cache_Disable_L1_DCache` 会直接
  CPU_LOCKUP，说明缓存属性不能只凭 caps 下结论）。P4 的对照做法写在 17.7 的表里。
- **不分配内存**：描述符环、缓冲、统计全在 `.bss`。

## 硬件与接线

| 项              | 事实                                                                     |
| --------------- | ------------------------------------------------------------------------ |
| 目标板          | ESP32-S31-Function-CoreBoard-1                                           |
| 模组            | ESP32-S31-WROOM-3（N16R16V），16 MB Flash + 16 MB PSRAM                  |
| 以太网          | 板载 1G MAC + RGMII PHY + RJ45（见 `practice/zig-esp32-s31/SPEC.md:82`） |
| 控制台          | UART0，GPIO58（TX）/ GPIO59（RX），115200 8N1                            |
| 下载模式        | BOOT = GPIO61                                                            |
| RGMII 数据/时钟 | GPIO8–19（IDF `emac_periph.c` 第一组），IO_MUX 功能号 2                  |
| MDC / MDIO      | 原理图：MDC=GPIO5、MDIO=GPIO6、PHY_RST=GPIO7（`src/pins.zig` 顶部）      |
| 观测            | 串口 + （推荐）示波器看 GPIO13 的 125 MHz TXC                            |

`src/pins.zig` 的 RGMII 表：

| 信号      | GPIO              | 方向 | IO_MUX |
| --------- | ----------------- | ---- | ------ |
| TXD0–TXD3 | 8 / 9 / 10 / 11   | 出   | 2      |
| TX_CTL    | 12                | 出   | 2      |
| TXC       | 13                | 出   | 2      |
| RXC       | 14                | 入   | 2      |
| RX_CTL    | 15                | 入   | 2      |
| RXD3–RXD0 | 16 / 17 / 18 / 19 | 入   | 2      |

## 寄存器速查

全部来自 `~/esp/esp-idf/components/soc/esp32s31/register/soc/`：

| 名字                     | 地址                          | 关键位                                                                                |
| ------------------------ | ----------------------------- | ------------------------------------------------------------------------------------- |
| GMAC MAC 块              | `0x2035_0000`                 | `reg_base.h:16`                                                                       |
| GMAC DMA 块              | `0x2035_0000 + 0x1000`        | `gmac_reg.h:3351`                                                                     |
| MACCR                    | +0x000                        | TE bit3、RE bit2、DM bit11、PS bit15、FES bit14                                       |
| MACFF                    | +0x004                        | PM bit0、RA bit31、DBF bit5（置 1 = 丢广播）                                          |
| GMIIADDR                 | +0x010                        | busy bit0、write bit1、csrclk[5:2]、reg[10:6]、dev[15:11]                             |
| GMIIDATA                 | +0x014                        | data[15:0]                                                                            |
| VERSION                  | +0x020                        | SNPSVER[7:0]（本核默认 0x37）                                                         |
| BUSMODE                  | +0x1000                       | SWR bit0、DSL[6:2]、ATDS bit7、PBL[13:8]、USP bit23、PBLX8 bit24、AAL bit25、MB bit26 |
| STATUS                   | +0x1014                       | TI bit0、RI bit6、AIS bit15、NIS bit16、RS[19:17]、TS[22:20]                          |
| OPMODE                   | +0x1018                       | SR bit1、OSF bit2、ST bit13、FTF bit20、RSF bit25                                     |
| RXDESC/TXDESC            | +0x100c / +0x1010             | 环基址（低 2 位被硬件忽略）                                                           |
| CNNT_SYS                 | `0x2035_9000`                 | RST_EN +0x3c bit1、PHY_INTF_SEL +0x60 [4:2]、REF_CLK_DIV +0x40 [15:8]                 |
| HP_SYS_CLKRST EMAC_CTRL0 | `0x2058_7000 + 0xc8`          | bit0 = EMAC_SYS_CLK_EN                                                                |
| IO_MUX                   | `0x2058_2000 + 4*n`           | MCU_SEL[14:12]、FUN_IE bit9、FUN_DRV[11:10]                                           |
| GPIO 矩阵输出            | `0x2058_3000 + 0xaf4 + 4*n`   | OUT_SEL[8:0]、OEN_SEL bit10                                                           |
| GPIO 矩阵输入            | `0x2058_3000 + 0x2f4 + 4*sig` | IN_SEL[7:0]、SIG_IN_SEL bit9                                                          |

## 构建、测试、烧录

```bash
cd practice/zig-esp32-s31/ch17-ethernet-mac-phy-driver
. /tmp/idfenv.sh

# 1) 交叉编译（Zig 0.17.1）
zig build -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall

# 2) ELF → 镜像
python -m esptool --chip esp32s31 elf2image --flash-mode dio --flash-size 16MB \
  --flash-freq 80m -o zig-out/bin/app.bin zig-out/bin/app.elf

# 3) 段表必须正好两行 DROM, IROM
python -m esptool --chip esp32s31 image-info zig-out/bin/app.bin

# 4) 主机侧单测（不需要开发板）
zig build test

# 5) 烧录（偏移只从 IDF 的 flash_args 来；见下）
sh tools/flash.sh /dev/ttyUSB0
```

PHY 还没接线时，可以先跑一遍“不碰 MDIO”的形态，确认时钟/复位/IDLE 路径正常：

```bash
zig build -Dskip-mdio=true -Dtarget=riscv32-freestanding-eabihf \
  -Dcpu=generic_rv32+m+a+c+f+zicsr+zifencei -Doptimize=ReleaseSmall
```

`tools/flash.sh` 的前置条件与 ch15 相同：先在 `idf-bootstrap/` 里完成一次
IDF 构建，产出 `build/{bootloader,partition_table}/…` 与 `build/flash_args`。
脚本把 `flash_args` 里的 `0x10000` 应用行替换成 `zig-out/bin/app.bin`，
bootloader 与分区表行原样保留。

```bash
cd idf-bootstrap
idf.py --preview set-target esp32s31
idf.py build
```

## 源码地图

| 文件                 | 内容                                                               |
| -------------------- | ------------------------------------------------------------------ |
| `src/start.zig`      | `_start`（关中断/栈/gp/关 WDT/清 .bss/装 mtvec）+ `esp_app_desc_t` |
| `src/hw.zig`         | MMIO、`fence rw, rw`、CSR、TIMG0 1 MHz、RTC WDT disarm             |
| `src/log.zig`        | 串口输出（ROM `esp_rom_printf`，栈上格式化）                       |
| `src/trap.zig`       | trap 入口（`.trap_ram`）+ panic dump                               |
| `src/regs.zig`       | 寄存器地图与位域编码（**纯常量 + 纯函数**）                        |
| `src/descs.zig`      | 32 字节增强描述符、OWN 位、帧长/错误解码                           |
| `src/phy.zig`        | IEEE 802.3 第 22 条寄存器解码（ID/OUI/BMSR/ANAR/千兆）             |
| `src/pins.zig`       | RGMII IO_MUX + MDC/MDIO GPIO 矩阵                                  |
| `src/emac.zig`       | 时钟/复位/MDIO/MAC/DMA/环/一发一收                                 |
| `src/main.zig`       | 九个阶段的编排与打印                                               |
| `src/host_tests.zig` | 主机侧单测入口                                                     |
| `linker/s31.ld`      | 两个 flash 装载段 + `.trap_ram` + 堆栈边界                         |
| `idf-bootstrap/`     | 只产 bootloader / 分区表 / flash_args 的 IDF 工程                  |

## 判读顺序（上板后照着这个顺序看）

1. `clk:` / `rst:` —— 门控位为 1、`snps=0x37`。**这两行不对，后面全部无意义。**
2. `pin:` —— `mcu_sel=2`（RGMII）、输出脚 `ie=0`、输入脚 `ie=1`。
3. `mdio:` —— 分频档位先看，再看扫到的地址与 ID。`no PHY responded` 说明
   要么脚号错、要么 PHY 无供电；**不要**在这一步就去怀疑驱动逻辑。
4. `mac:` / `dma:` —— `te=1 re=1`、`busmode` 的 `atds=1`、`swr=0`。
5. `ring:` —— 描述符地址必须落在 SRAM（`0x2f….`），`rx[i].des0 = 0x80000000`
   （OWN = 1）。
6. `tx:` —— `own` 被清、`err=0`；`status` 里的 `TI(bit0)` 应该被置起来。
7. `rx:` —— link 已 up 时没有帧说明 RX DMA 描述符没被取走（不是“正常”）；有帧时先看 `err=0x0` 与 `type`。
8. `sum:` —— 验证清单（已验证/待验证），逐条核对才算本章收尾。
