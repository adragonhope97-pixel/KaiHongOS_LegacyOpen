# KaiHongOS_LegacyOpen

把 **KaiHongOS x86**（开鸿，基于 OpenHarmony 的 PC 发行版）从 **UEFI 引导**改造为 **Legacy BIOS (CSM) 引导**，让它在没有 UEFI 的老机器上启动。

> 本仓库只包含**改造方法与脚本**，不包含任何厂商系统镜像或二进制。

**语言 / Language / 語言：**
[简体中文](#简体中文) · [English](#english) · [繁體中文（中國台灣省）](#繁體中文中國台灣省)

---

<a id="简体中文"></a>

## 简体中文

### 为什么不能直接「GPT 转 MBR」

这是整个项目最关键的一点，也是绝大多数教程会踩的坑。

这块盘原本的分区布局：

| # | PARTLABEL | 大小 | 挂载点 |
|---|---|---|---|
| 1 | `EFI` | 1 GiB | ESP（FAT32，放 grub + 内核） |
| 2 | `system` | 10 GiB | `/usr` (ro) |
| 3 | `vendor` | 2 GiB | `/vendor` (ro) |
| 4 | `sys_prod` | 5 GiB | `/sys_prod` (ro) |
| 5 | `chip_prod` | 2 GiB | `/chip_prod` (ro) |
| 6 | `data` | 99 GiB | 用户数据 |

启动链：

```
UEFI 固件
  └─ \EFI\boot\bootx64.efi        (grubx64.efi, 140 KB)
      └─ \grub\grub.cfg           菜单：Intel / AMD / NVIDIA / VMware / QEMU
          ├─ linux  /bzImage      (28 MB, x86_64)
          └─ initrd /ramdisk.img  (2.8 MB, OpenHarmony init)
```

内核命令行是这样挂载分区的：

```
ohos.required_mount.system=PARTLABEL=system@/usr@ext4@ro,barrier=1@wait,required
ohos.required_mount.vendor=PARTLABEL=vendor@/vendor@ext4@ro,barrier=1@wait,required
ohos.required_mount.sys_prod=PARTLABEL=sys_prod@/sys_prod@ext4@ro,barrier=1@wait
ohos.required_mount.chip_prod=PARTLABEL=chip_prod@/chip_prod@ext4@ro,barrier=1@wait
```

**`PARTLABEL` 是 GPT 独有的分区名字段，MBR 分区表根本没有这个概念。**

所以一旦把分区表转成 MBR：

- `PARTLABEL=system` 解析不到 → `/usr` 挂不上 → init 直接失败
- 6 个分区在 MBR 下只能放 4 个主分区，剩余必须做成扩展/逻辑分区，需要整体重排分区表

**结论：分区表必须原样保留 GPT。**

#### 那 Legacy BIOS 怎么引导 GPT 盘

可以。BIOS 只读 LBA0 的 512 字节然后跳转，**后面的分区表解析是 GRUB 自己干的**，与 BIOS 无关。GRUB 的 `i386-pc` 目标完全支持 GPT。

唯一硬性要求：磁盘上要有一个 **BIOS Boot Partition（GPT 类型 `ef02`，1 MiB，无文件系统）**，用来存放 GRUB 的 `core.img`。

### 方案

```
LBA 2048 ─────────────────────── 空闲 1 MiB（GPT FirstUsable 到第 1 分区之间）
        ↓ 新建 1 MiB ef02
MBR(LBA 0) 写入 GRUB i386-pc
  └─ core.img (在 ef02 里) → prefix=(hd0,gpt1)/grub
      └─ ESP:/grub/grub.cfg   ← 换成 UEFI/BIOS 双平台通用版
          └─ /bzImage + /ramdisk.img   ← 完全不动
```

**为什么不用动任何现有分区**：GPT 表头里写着 `First usable sector = 2048`，而第 1 分区（ESP）起始于 LBA 4096。**LBA 2048–4095 这 1 MiB 是天然空闲的**，正好够放一个标准的 1 MiB ef02 分区，起点 2048 天然 1 MiB 对齐。不移动、不缩放、不格式化任何已有分区。

> 注意：不要想当然用 LBA 34 —— 虽然物理上 34–2047 也是空的，但它落在 GPT 表头声明的可用范围之外，`sgdisk` 会直接拒绝在那里建分区。

**改动清单：**

| 位置 | 改动 | 可回滚 |
|---|---|---|
| LBA 0 字节 0–439 | 写入 GRUB BIOS 引导代码 | 清零即可 |
| LBA 2048–4095 | 新建 `ef02` 分区（1 MiB） | 还原 GPT 备份即可 |
| ESP `\grub\i386-pc\` | 新增 297 个 BIOS 模块 | 删目录 |
| ESP `\grub\grub.cfg` | 换成双平台通用版 | 有 `.uefi-orig` 备份 |
| ESP `\EFI\boot\bootx64.efi` | **不动** | — |
| ESP `\bzImage` `\ramdisk.img` | **不动** | — |
| 分区 2–6 | **完全不动** | — |

因为 UEFI 链路完整保留，**BIOS 里切回 UEFI 就能还原**，不用改任何文件。

**grub.cfg 只改了一处**（原配置无条件 `insmod efi_gop` / `efi_uga`，这两个模块在 BIOS 下不存在）：

```diff
 function load_video {
-  insmod efi_gop
-  insmod efi_uga
+  if [ "$grub_platform" = "efi" ]; then
+    insmod efi_gop
+    insmod efi_uga
+  fi
   insmod video_bochs
   insmod video_cirrus
   insmod all_video
 }
```

菜单项、超时、内核命令行**逐字节未变**。

### 脚本

| 文件 | 用途 |
|---|---|
| `convert-to-legacy.sh` | 主脚本：安全检查 → 备份 → 建 ef02 → `grub-install` → 校验 |
| `rollback-to-uefi.sh` | 还原 GPT、清空 MBR 引导代码、恢复原厂 grub.cfg |
| `verify.sh` | 改造后逐项校验（分区表、MBR、core.img、模块数、文件大小） |
| `grub-universal.cfg` | UEFI/BIOS 双平台通用 grub.cfg |
| `tools/make-image.sh` | 把系统部分导出为分卷压缩镜像（自用备份） |
| `tools/restore.sh` | 把镜像还原到磁盘（自用） |
| `docs/DESIGN.md` | 完整方案、实测数据与风险清单 |

**环境要求**：需要 Linux（推荐 SystemRescue 或任意带 `grub-pc-bin` 的发行版）：

- `grub-pc-bin`（提供 `/usr/lib/grub/i386-pc` 和 `grub-install`）
- `gdisk`（提供 `sgdisk`）、`parted`（提供 `partprobe`）
- `util-linux`（`lsblk` / `blkid` / `mount` / `findmnt`）

Debian/Ubuntu：`apt install grub-pc-bin gdisk parted`

**用法：**

```bash
# 先体检，不写盘
sudo ./convert-to-legacy.sh --auto --dry-run

# 体检通过后执行
sudo ./convert-to-legacy.sh --auto
```

**务必用 `--auto`，不要手写 `/dev/sdX`。** 设备名不可靠，写错一块盘就是灾难。

`--auto` 不认设备名，而是扫描所有磁盘，找出**同时具备** `EFI` / `system` / `vendor` / `sys_prod` / `chip_prod` / `data` 六个 PARTLABEL 的那一块，并显式排除当前根盘。

> **真实踩坑记录**：在 WSL2 里把物理盘裸挂进来时，设备名会在会话之间变化 —— 第一次是 `/dev/sde`，第二次变成 `/dev/sdd`，而 WSL 自己的根盘正好从 `sdd` 变成了 `sde`。第一次执行时脚本的「目标盘不能是根盘」检查直接拦下了，否则写的就是 WSL 的根盘。

**在 WSL2 里操作物理盘：**

```powershell
wsl -d Ubuntu -u root -- apt-get install -y grub-pc-bin gdisk parted

# 磁盘从 Windows 释放
Get-Disk -Number 1 | Set-Disk -IsOffline $true

# 裸挂进 WSL（只给块设备，不挂文件系统）
wsl --mount '\\.\PHYSICALDRIVE1' --bare

# 在 WSL 里执行
wsl -d Ubuntu -u root -- bash ./convert-to-legacy.sh --auto

# 卸下并恢复
wsl --unmount '\\.\PHYSICALDRIVE1'
Set-Disk -Number 1 -IsOffline $false
```

### 改造后校验

```bash
sudo ./verify.sh /dev/sdX
```

实测输出（本机一块 128 GB 的盘）：

| 检查项 | 结果 |
|---|---|
| 分区数 | 7，第 7 个 `BIOS boot`（`21686148-6449-6E6F-744E-656564454649`），LBA 2048–4095 |
| 分区 1–6 | 起始 LBA / 大小 / PARTLABEL / 类型与原状完全一致 |
| `sgdisk -v` | No problems found |
| MBR 首字节 | `eb 63 90`（GRUB2 `boot.img` 跳转指令） |
| 保护性 MBR | `ee` 类型 + 起始 LBA 1 + 长度 250069679，结尾 `55 aa` |
| ef02 内 core.img | 353,264 字节（1 MiB 分区装得下） |
| ESP `grub/i386-pc/` | 297 个模块 |
| `bzImage` / `ramdisk.img` / `bootx64.efi` | 大小未变 |

### 回滚

**最简单**：BIOS 里把启动模式改回 UEFI。UEFI 链路一个字节都没动。

**彻底还原**：

```bash
sudo ./rollback-to-uefi.sh /dev/sdX /root/kaihong-backup-<时间戳>
```

### 已知问题

**`default_boot_device=sdc` 是写死的**：内核命令行里有 `default_boot_device=sdc`，指的是原机器上的第 3 块 SCSI 盘。换到别的机器上单盘一般是 `sda`。挂载本身走 `PARTLABEL`，与设备名无关，理论上不受影响；但 OpenHarmony 的 init 可能用它建 `/dev/block/by-name` 映射。

> 如果 GRUB 菜单之后黑屏：在菜单上按 `e`，把 `default_boot_device=sdc` 改成 `sda`，`Ctrl-X` 启动。

**老 CPU 指令集**：`bzImage` 是 x86_64 内核，但编译基线未知。若按 `x86-64-v2` / `v3` 编译，在早期 Core 2 / 老 Athlon64 上会 **GRUB 之后瞬间重启，无任何日志**。这种情况无解。

**极老 BIOS 不接受 GPT 盘**：2010 年后的 BIOS 基本都能从 GPT 盘做 Legacy 启动（分区解析是 GRUB 做的）。个别 2006–2008 年的型号会拒绝 `0xEE` 保护性 MBR。真遇到只能换机器 —— 因为转 MBR 会破坏 PARTLABEL，这条路本身是死的。

### 免责声明

本项目只包含**工具脚本与文档**，不包含、也不分发任何厂商的系统镜像、内核、引导程序二进制或其它受版权保护的内容。

`KaihongOS` / 开鸿 相关的一切知识产权归其权利人所有。使用本脚本改造你自己的设备，风险自负。**改造会写入磁盘引导扇区，操作不当可能导致数据丢失，请务必先备份。** 脚本本身可自由使用与修改。

---

<a id="english"></a>

## English

### Why you cannot just convert GPT to MBR

This is the single most important point in this project, and the trap most tutorials fall into.

Original partition layout of the disk:

| # | PARTLABEL | Size | Mount point |
|---|---|---|---|
| 1 | `EFI` | 1 GiB | ESP (FAT32, holds grub + kernel) |
| 2 | `system` | 10 GiB | `/usr` (ro) |
| 3 | `vendor` | 2 GiB | `/vendor` (ro) |
| 4 | `sys_prod` | 5 GiB | `/sys_prod` (ro) |
| 5 | `chip_prod` | 2 GiB | `/chip_prod` (ro) |
| 6 | `data` | 99 GiB | user data |

Boot chain:

```
UEFI firmware
  └─ \EFI\boot\bootx64.efi        (grubx64.efi, 140 KB)
      └─ \grub\grub.cfg           menu: Intel / AMD / NVIDIA / VMware / QEMU
          ├─ linux  /bzImage      (28 MB, x86_64)
          └─ initrd /ramdisk.img  (2.8 MB, OpenHarmony init)
```

The kernel command line mounts partitions like this:

```
ohos.required_mount.system=PARTLABEL=system@/usr@ext4@ro,barrier=1@wait,required
ohos.required_mount.vendor=PARTLABEL=vendor@/vendor@ext4@ro,barrier=1@wait,required
ohos.required_mount.sys_prod=PARTLABEL=sys_prod@/sys_prod@ext4@ro,barrier=1@wait
ohos.required_mount.chip_prod=PARTLABEL=chip_prod@/chip_prod@ext4@ro,barrier=1@wait
```

**`PARTLABEL` is a GPT-only partition-name field. An MBR partition table has no such concept at all.**

So converting the partition table to MBR means:

- `PARTLABEL=system` cannot be resolved → `/usr` fails to mount → init dies immediately
- Six partitions cannot fit as four primary entries in MBR; the rest must become extended/logical, requiring a full table rewrite

**Conclusion: the partition table must stay GPT, untouched.**

#### So how can Legacy BIOS boot a GPT disk?

It can. The BIOS only reads the 512 bytes at LBA 0 and jumps there. **Parsing the partition table afterwards is GRUB's job**, not the BIOS's. GRUB's `i386-pc` target supports GPT fully.

The one hard requirement: the disk needs a **BIOS Boot Partition (GPT type `ef02`, 1 MiB, no filesystem)** to hold GRUB's `core.img`.

### The approach

```
LBA 2048 ─────────────────────── 1 MiB free gap (between GPT FirstUsable and partition 1)
        ↓ create 1 MiB ef02
MBR (LBA 0) gets GRUB i386-pc
  └─ core.img (in ef02) → prefix=(hd0,gpt1)/grub
      └─ ESP:/grub/grub.cfg   ← replaced with UEFI/BIOS universal version
          └─ /bzImage + /ramdisk.img   ← completely untouched
```

**Why no existing partition needs to change**: the GPT header says `First usable sector = 2048`, while partition 1 (ESP) starts at LBA 4096. **LBA 2048–4095 is a natural 1 MiB gap**, exactly enough for a standard 1 MiB ef02 partition, with start LBA 2048 already 1 MiB-aligned. Nothing is moved, resized, or reformatted.

> Note: do not assume LBA 34. Although sectors 34–2047 are physically empty, they fall outside the usable range declared in the GPT header, and `sgdisk` will refuse to create a partition there.

**Change list:**

| Location | Change | Reversible |
|---|---|---|
| LBA 0 bytes 0–439 | Write GRUB BIOS boot code | Zero it out |
| LBA 2048–4095 | Create `ef02` partition (1 MiB) | Restore GPT backup |
| ESP `\grub\i386-pc\` | Add 297 BIOS modules | Delete directory |
| ESP `\grub\grub.cfg` | Replace with universal version | `.uefi-orig` backup kept |
| ESP `\EFI\boot\bootx64.efi` | **Untouched** | — |
| ESP `\bzImage` `\ramdisk.img` | **Untouched** | — |
| Partitions 2–6 | **Completely untouched** | — |

Because the UEFI chain is fully preserved, **switching the BIOS back to UEFI restores it** — no file changes needed.

**Only one part of grub.cfg changed** (the original unconditionally ran `insmod efi_gop` / `efi_uga`, modules that do not exist under BIOS):

```diff
 function load_video {
-  insmod efi_gop
-  insmod efi_uga
+  if [ "$grub_platform" = "efi" ]; then
+    insmod efi_gop
+    insmod efi_uga
+  fi
   insmod video_bochs
   insmod video_cirrus
   insmod all_video
 }
```

Menu entries, timeout, and the kernel command line are **byte-for-byte unchanged**.

### Scripts

| File | Purpose |
|---|---|
| `convert-to-legacy.sh` | Main script: safety checks → backup → create ef02 → `grub-install` → verify |
| `rollback-to-uefi.sh` | Restore GPT, clear MBR boot code, restore original grub.cfg |
| `verify.sh` | Post-conversion verification (table, MBR, core.img, module count, file sizes) |
| `grub-universal.cfg` | UEFI/BIOS universal grub.cfg |
| `tools/make-image.sh` | Export the system portion as a split compressed image (personal backup) |
| `tools/restore.sh` | Restore that image to a disk (personal use) |
| `docs/DESIGN.md` | Full design notes, measured data, and risk list |

**Requirements**: Linux (SystemRescue recommended, or any distro with `grub-pc-bin`):

- `grub-pc-bin` (provides `/usr/lib/grub/i386-pc` and `grub-install`)
- `gdisk` (provides `sgdisk`), `parted` (provides `partprobe`)
- `util-linux` (`lsblk` / `blkid` / `mount` / `findmnt`)

Debian/Ubuntu: `apt install grub-pc-bin gdisk parted`

**Usage:**

```bash
# Dry run first — no writes
sudo ./convert-to-legacy.sh --auto --dry-run

# Run for real once checks pass
sudo ./convert-to-legacy.sh --auto
```

**Always use `--auto`. Never hardcode `/dev/sdX`.** Device names are unreliable; writing to the wrong disk is catastrophic.

`--auto` ignores device names and instead scans all disks for the one carrying all six PARTLABELs — `EFI` / `system` / `vendor` / `sys_prod` / `chip_prod` / `data` — explicitly excluding the current root disk.

> **Real incident**: when attaching a physical disk to WSL2 in bare mode, its device name changed between sessions — first `/dev/sde`, then `/dev/sdd`, while WSL's own root disk changed from `sdd` to `sde`. The script's "target must not be the root disk" check caught it; otherwise it would have written to the WSL root disk.

**Operating on a physical disk from WSL2:**

```powershell
wsl -d Ubuntu -u root -- apt-get install -y grub-pc-bin gdisk parted

# Release the disk from Windows
Get-Disk -Number 1 | Set-Disk -IsOffline $true

# Attach to WSL bare (block device only, no filesystem mount)
wsl --mount '\\.\PHYSICALDRIVE1' --bare

# Run inside WSL
wsl -d Ubuntu -u root -- bash ./convert-to-legacy.sh --auto

# Detach and bring back online
wsl --unmount '\\.\PHYSICALDRIVE1'
Set-Disk -Number 1 -IsOffline $false
```

### Post-conversion verification

```bash
sudo ./verify.sh /dev/sdX
```

Measured results on a local 128 GB disk:

| Check | Result |
|---|---|
| Partition count | 7, #7 is `BIOS boot` (`21686148-6449-6E6F-744E-656564454649`), LBA 2048–4095 |
| Partitions 1–6 | Start LBA / size / PARTLABEL / type identical to original |
| `sgdisk -v` | No problems found |
| First MBR bytes | `eb 63 90` (GRUB2 `boot.img` jump) |
| Protective MBR | type `ee` + start LBA 1 + length 250069679, ending `55 aa` |
| core.img in ef02 | 353,264 bytes (fits in 1 MiB) |
| ESP `grub/i386-pc/` | 297 modules |
| `bzImage` / `ramdisk.img` / `bootx64.efi` | sizes unchanged |

### Rollback

**Simplest**: switch the BIOS boot mode back to UEFI. The UEFI chain was not modified by a single byte.

**Full restore**:

```bash
sudo ./rollback-to-uefi.sh /dev/sdX /root/kaihong-backup-<timestamp>
```

### Known issues

**`default_boot_device=sdc` is hardcoded**: the kernel command line contains `default_boot_device=sdc`, referring to the third SCSI disk on the original machine. On another machine with a single disk, it is usually `sda`. Mounting itself uses `PARTLABEL` and is independent of device names, so it should be fine in theory; however, OpenHarmony's init may use it to build `/dev/block/by-name` mappings.

> If the screen stays black after the GRUB menu: press `e` on the menu entry, change `default_boot_device=sdc` to `sda`, then `Ctrl-X` to boot.

**Old CPU instruction set**: `bzImage` is an x86_64 kernel, but its compile baseline is unknown. If built for `x86-64-v2` / `v3`, early Core 2 or Athlon64 CPUs will **instantly reboot right after GRUB with no log output**. There is no workaround.

**Very old BIOS refuses GPT disks**: post-2010 BIOSes generally boot GPT disks in Legacy mode (GRUB does the partition parsing). A few 2006–2008 models reject the `0xEE` protective MBR. If that happens, the only option is different hardware — converting to MBR breaks PARTLABEL, so that path is closed.

### Disclaimer

This project contains **tool scripts and documentation only**. It does not include or distribute any vendor system image, kernel, bootloader binary, or other copyrighted material.

All intellectual property related to `KaihongOS` / Kaihong belongs to its respective rights holders. Use these scripts to modify your own device at your own risk. **Conversion writes to the disk boot sector; incorrect operation may cause data loss — always back up first.** The scripts themselves may be freely used and modified.

---

<a id="繁體中文中國台灣省"></a>

## 繁體中文（中國台灣省）

> 本節採用中國台灣省慣用之繁體中文與資訊技術用語。

將 **KaiHongOS x86**（開鴻，以 OpenHarmony 為基礎的 PC 發行版）從 **UEFI 開機**改造為 **Legacy BIOS (CSM) 開機**，使其能在沒有 UEFI 的舊電腦上啟動。

> 本儲存庫僅包含**改造方法與指令稿**，不包含任何廠商系統映像檔或二進位檔。

### 為什麼不能直接「GPT 轉 MBR」

這是整個專案最關鍵的一點，也是大多數教學會踩的坑。

該磁碟原始的分割區配置：

| # | PARTLABEL | 大小 | 掛載點 |
|---|---|---|---|
| 1 | `EFI` | 1 GiB | ESP（FAT32，存放 grub + 核心） |
| 2 | `system` | 10 GiB | `/usr` (ro) |
| 3 | `vendor` | 2 GiB | `/vendor` (ro) |
| 4 | `sys_prod` | 5 GiB | `/sys_prod` (ro) |
| 5 | `chip_prod` | 2 GiB | `/chip_prod` (ro) |
| 6 | `data` | 99 GiB | 使用者資料 |

開機流程：

```
UEFI 韌體
  └─ \EFI\boot\bootx64.efi        (grubx64.efi, 140 KB)
      └─ \grub\grub.cfg           選單：Intel / AMD / NVIDIA / VMware / QEMU
          ├─ linux  /bzImage      (28 MB, x86_64)
          └─ initrd /ramdisk.img  (2.8 MB, OpenHarmony init)
```

核心命令列是這樣掛載分割區的：

```
ohos.required_mount.system=PARTLABEL=system@/usr@ext4@ro,barrier=1@wait,required
ohos.required_mount.vendor=PARTLABEL=vendor@/vendor@ext4@ro,barrier=1@wait,required
ohos.required_mount.sys_prod=PARTLABEL=sys_prod@/sys_prod@ext4@ro,barrier=1@wait
ohos.required_mount.chip_prod=PARTLABEL=chip_prod@/chip_prod@ext4@ro,barrier=1@wait
```

**`PARTLABEL` 是 GPT 獨有的分割區名稱欄位，MBR 分割區表根本沒有這個概念。**

因此一旦把分割區表轉成 MBR：

- `PARTLABEL=system` 無法解析 → `/usr` 掛不上 → init 直接失敗
- 六個分割區在 MBR 下只能放四個主分割區，其餘必須做成延伸／邏輯分割區，需要整個重排分割區表

**結論：分割區表必須原樣保留 GPT。**

#### 那 Legacy BIOS 要怎麼開機 GPT 磁碟

可以。BIOS 只讀取 LBA0 的 512 位元組然後跳轉，**後面的分割區表解析是 GRUB 自己處理的**，與 BIOS 無關。GRUB 的 `i386-pc` 目標完整支援 GPT。

唯一的硬性要求：磁碟上必須有一個 **BIOS Boot Partition（GPT 類型 `ef02`，1 MiB，無檔案系統）**，用來存放 GRUB 的 `core.img`。

### 做法

```
LBA 2048 ─────────────────────── 空閒 1 MiB（GPT FirstUsable 到第 1 分割區之間）
        ↓ 新建 1 MiB ef02
MBR(LBA 0) 寫入 GRUB i386-pc
  └─ core.img (在 ef02 裡) → prefix=(hd0,gpt1)/grub
      └─ ESP:/grub/grub.cfg   ← 換成 UEFI/BIOS 雙平台通用版
          └─ /bzImage + /ramdisk.img   ← 完全不動
```

**為什麼不用動任何現有分割區**：GPT 表頭寫著 `First usable sector = 2048`，而第 1 分割區（ESP）起始於 LBA 4096。**LBA 2048–4095 這 1 MiB 是天然空閒的**，剛好夠放一個標準的 1 MiB ef02 分割區，起點 2048 也剛好是 1 MiB 對齊。不移動、不縮放、不格式化任何既有分割區。

> 注意：不要想當然用 LBA 34 —— 雖然物理上 34–2047 也是空的，但它落在 GPT 表頭宣告的可用範圍之外，`sgdisk` 會直接拒絕在那裡建立分割區。

**變更清單：**

| 位置 | 變更 | 可回滾 |
|---|---|---|
| LBA 0 位元組 0–439 | 寫入 GRUB BIOS 開機程式碼 | 清零即可 |
| LBA 2048–4095 | 新建 `ef02` 分割區（1 MiB） | 還原 GPT 備份即可 |
| ESP `\grub\i386-pc\` | 新增 297 個 BIOS 模組 | 刪目錄 |
| ESP `\grub\grub.cfg` | 換成雙平台通用版 | 有 `.uefi-orig` 備份 |
| ESP `\EFI\boot\bootx64.efi` | **不動** | — |
| ESP `\bzImage` `\ramdisk.img` | **不動** | — |
| 分割區 2–6 | **完全不動** | — |

因為 UEFI 鏈路完整保留，**在 BIOS 裡切回 UEFI 就能還原**，不用改任何檔案。

**grub.cfg 只改了一處**（原設定無條件執行 `insmod efi_gop` / `efi_uga`，這兩個模組在 BIOS 下不存在）：

```diff
 function load_video {
-  insmod efi_gop
-  insmod efi_uga
+  if [ "$grub_platform" = "efi" ]; then
+    insmod efi_gop
+    insmod efi_uga
+  fi
   insmod video_bochs
   insmod video_cirrus
   insmod all_video
 }
```

選單項目、逾時、核心命令列**逐位元組未變**。

### 指令稿

| 檔案 | 用途 |
|---|---|
| `convert-to-legacy.sh` | 主指令稿：安全檢查 → 備份 → 建 ef02 → `grub-install` → 驗證 |
| `rollback-to-uefi.sh` | 還原 GPT、清空 MBR 開機程式碼、恢復原廠 grub.cfg |
| `verify.sh` | 改造後逐項驗證（分割區表、MBR、core.img、模組數、檔案大小） |
| `grub-universal.cfg` | UEFI/BIOS 雙平台通用 grub.cfg |
| `tools/make-image.sh` | 把系統部分匯出為分割壓縮映像檔（自用備份） |
| `tools/restore.sh` | 把映像檔還原到磁碟（自用） |
| `docs/DESIGN.md` | 完整做法、實測數據與風險清單 |

**環境需求**：需要 Linux（建議 SystemRescue，或任何附帶 `grub-pc-bin` 的發行版）：

- `grub-pc-bin`（提供 `/usr/lib/grub/i386-pc` 與 `grub-install`）
- `gdisk`（提供 `sgdisk`）、`parted`（提供 `partprobe`）
- `util-linux`（`lsblk` / `blkid` / `mount` / `findmnt`）

Debian/Ubuntu：`apt install grub-pc-bin gdisk parted`

**用法：**

```bash
# 先健檢，不寫入磁碟
sudo ./convert-to-legacy.sh --auto --dry-run

# 健檢通過後再執行
sudo ./convert-to-legacy.sh --auto
```

**務必使用 `--auto`，不要手寫 `/dev/sdX`。** 裝置名稱不可靠，寫錯磁碟就是災難。

`--auto` 不認裝置名稱，而是掃描所有磁碟，找出**同時具備** `EFI` / `system` / `vendor` / `sys_prod` / `chip_prod` / `data` 六個 PARTLABEL 的那一顆，並明確排除目前的根目錄磁碟。

> **真實踩坑紀錄**：在 WSL2 裡以裸掛方式接上實體磁碟時，裝置名稱會在不同工作階段之間變化 —— 第一次是 `/dev/sde`，第二次變成 `/dev/sdd`，而 WSL 自己的根目錄磁碟正好從 `sdd` 變成 `sde`。第一次執行時，指令稿的「目標磁碟不得為根目錄磁碟」檢查直接攔下，否則就會寫到 WSL 的根目錄磁碟。

**在 WSL2 裡操作實體磁碟：**

```powershell
wsl -d Ubuntu -u root -- apt-get install -y grub-pc-bin gdisk parted

# 從 Windows 釋放磁碟
Get-Disk -Number 1 | Set-Disk -IsOffline $true

# 裸掛進 WSL（只給區塊裝置，不掛載檔案系統）
wsl --mount '\\.\PHYSICALDRIVE1' --bare

# 在 WSL 裡執行
wsl -d Ubuntu -u root -- bash ./convert-to-legacy.sh --auto

# 卸載並復原
wsl --unmount '\\.\PHYSICALDRIVE1'
Set-Disk -Number 1 -IsOffline $false
```

### 改造後驗證

```bash
sudo ./verify.sh /dev/sdX
```

本機一顆 128 GB 磁碟的實測結果：

| 檢查項目 | 結果 |
|---|---|
| 分割區數量 | 7，第 7 個為 `BIOS boot`（`21686148-6449-6E6F-744E-656564454649`），LBA 2048–4095 |
| 分割區 1–6 | 起始 LBA / 大小 / PARTLABEL / 類型與原始狀態完全一致 |
| `sgdisk -v` | No problems found |
| MBR 首位元組 | `eb 63 90`（GRUB2 `boot.img` 跳轉指令） |
| 保護性 MBR | 類型 `ee` + 起始 LBA 1 + 長度 250069679，結尾 `55 aa` |
| ef02 內的 core.img | 353,264 位元組（1 MiB 分割區裝得下） |
| ESP `grub/i386-pc/` | 297 個模組 |
| `bzImage` / `ramdisk.img` / `bootx64.efi` | 大小未變 |

### 回滾

**最簡單**：在 BIOS 裡把開機模式改回 UEFI。UEFI 鏈路一個位元組都沒動。

**完整還原**：

```bash
sudo ./rollback-to-uefi.sh /dev/sdX /root/kaihong-backup-<時間戳記>
```

### 已知問題

**`default_boot_device=sdc` 是寫死的**：核心命令列裡面有 `default_boot_device=sdc`，指的是原機器上的第 3 顆 SCSI 磁碟。換到別的機器上，單碟通常是 `sda`。掛載本身走 `PARTLABEL`，與裝置名稱無關，理論上不受影響；但 OpenHarmony 的 init 可能會用它建立 `/dev/block/by-name` 對應。

> 如果 GRUB 選單之後出現黑畫面：在選單上按 `e`，把 `default_boot_device=sdc` 改成 `sda`，再按 `Ctrl-X` 開機。

**舊 CPU 指令集**：`bzImage` 是 x86_64 核心，但編譯基準未知。若以 `x86-64-v2` / `v3` 編譯，在早期的 Core 2 或舊 Athlon64 上會 **在 GRUB 之後瞬間重新開機，完全沒有日誌**。這種情況無解。

**極舊 BIOS 不接受 GPT 磁碟**：2010 年後的 BIOS 大多能從 GPT 磁碟以 Legacy 模式開機（分割區解析是 GRUB 做的）。少數 2006–2008 年的機型會拒絕 `0xEE` 保護性 MBR。真的遇到只能換機器 —— 因為轉成 MBR 會破壞 PARTLABEL，這條路本身就是死的。

### 免責聲明

本專案僅包含**工具指令稿與文件**，不包含、也不散佈任何廠商系統映像檔、核心、開機載入程式二進位檔或其他受著作權保護的內容。

與 `KaihongOS` / 開鴻相關的一切智慧財產權均屬其權利人所有。使用本指令稿改造自己的裝置，風險自負。**改造會寫入磁碟開機磁區，操作不當可能導致資料遺失，請務必先備份。** 指令稿本身可自由使用與修改。
