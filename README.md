# KaiHongOS_LegacyOpen

把 **KaiHongOS x86**（开鸿，基于 OpenHarmony 的 PC 发行版）从 **UEFI 引导**改造为
**Legacy BIOS (CSM) 引导**，让它在没有 UEFI 的老机器上启动。

> 本仓库只包含**改造方法与脚本**，不包含任何厂商系统镜像或二进制。

---

## 为什么不能直接「GPT 转 MBR」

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

---

## 那 Legacy BIOS 怎么引导 GPT 盘

可以。BIOS 只读 LBA0 的 512 字节然后跳转，**后面的分区表解析是 GRUB 自己干的**，
与 BIOS 无关。GRUB 的 `i386-pc` 目标完全支持 GPT。

唯一硬性要求：磁盘上要有一个 **BIOS Boot Partition（GPT 类型 `ef02`，1 MiB，无文件系统）**，
用来存放 GRUB 的 `core.img`。

---

## 方案

```
LBA 2048 ─────────────────────── 空闲 1 MiB（GPT FirstUsable 到第 1 分区之间）
        ↓ 新建 1 MiB ef02
MBR(LBA 0) 写入 GRUB i386-pc
  └─ core.img (在 ef02 里) → prefix=(hd0,gpt1)/grub
      └─ ESP:/grub/grub.cfg   ← 换成 UEFI/BIOS 双平台通用版
          └─ /bzImage + /ramdisk.img   ← 完全不动
```

### 为什么不用动任何现有分区

GPT 表头里写着 `First usable sector = 2048`，而第 1 分区（ESP）起始于 LBA 4096。
**LBA 2048–4095 这 1 MiB 是天然空闲的**，正好够放一个标准的 1 MiB ef02 分区，
起点 2048 天然 1 MiB 对齐。不移动、不缩放、不格式化任何已有分区。

> 注意：不要想当然用 LBA 34 —— 虽然物理上 34–2047 也是空的，但它落在 GPT 表头声明的
> 可用范围之外，`sgdisk` 会直接拒绝在那里建分区。

### 改动清单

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

### grub.cfg 只改了一处

原配置无条件 `insmod efi_gop` / `efi_uga`，这两个模块在 BIOS 下不存在：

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

菜单项、超时、内核命令行**逐字节未变**（`grub-universal.cfg` 与原厂配置的 diff 只有这几行）。

---

## 脚本

| 文件 | 用途 |
|---|---|
| `convert-to-legacy.sh` | 主脚本：安全检查 → 备份 → 建 ef02 → `grub-install` → 校验 |
| `rollback-to-uefi.sh` | 还原 GPT、清空 MBR 引导代码、恢复原厂 grub.cfg |
| `verify.sh` | 改造后逐项校验（分区表、MBR、core.img、模块数、文件大小） |
| `grub-universal.cfg` | UEFI/BIOS 双平台通用 grub.cfg |
| `tools/make-image.sh` | 把系统部分导出为分卷压缩镜像（自用备份） |
| `tools/restore.sh` | 把镜像还原到磁盘（自用） |
| `docs/DESIGN.md` | 完整方案、实测数据与风险清单 |

### 环境要求

需要 **Linux**（推荐 SystemRescue 或任意带 `grub-pc-bin` 的发行版）：

- `grub-pc-bin`（提供 `/usr/lib/grub/i386-pc` 和 `grub-install`）
- `gdisk`（提供 `sgdisk`）、`parted`（提供 `partprobe`）
- `util-linux`（`lsblk` / `blkid` / `mount` / `findmnt`）

Debian/Ubuntu：`apt install grub-pc-bin gdisk parted`

### 用法

```bash
# 先体检，不写盘
sudo ./convert-to-legacy.sh --auto --dry-run

# 体检通过后执行
sudo ./convert-to-legacy.sh --auto
```

**务必用 `--auto`，不要手写 `/dev/sdX`。**

原因见下一节 —— 设备名不可靠，写错一块盘就是灾难。

脚本会依次：

1. 安全检查（不是根盘 / 是 GPT / 6 个 PARTLABEL 齐全 / ESP 里有 bzImage）
2. 计算前置空隙，确认 ≥ 1 MiB
3. 备份 GPT 和 grub.cfg（同时往 ESP 里放一份）
4. `sgdisk` 新建 ef02
5. `grub-install --target=i386-pc`
6. 替换 grub.cfg
7. 校验 MBR 的 `55AA`、GRUB 标识、ef02 里的 core.img

### 关于 `--auto`

`--auto` 不认设备名，而是扫描所有磁盘，找出**同时具备**
`EFI` / `system` / `vendor` / `sys_prod` / `chip_prod` / `data` 六个 PARTLABEL 的那一块，
并显式排除当前根盘。

> **真实踩坑记录**：在 WSL2 里把物理盘裸挂进来时，设备名会在会话之间变化 ——
> 第一次是 `/dev/sde`，第二次变成 `/dev/sdd`，而 WSL 自己的根盘正好从 `sdd` 变成了 `sde`。
> 第一次执行时脚本的「目标盘不能是根盘」检查直接拦下了，否则写的就是 WSL 的根盘。

### 在 WSL2 里操作物理盘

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

---

## 改造后校验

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

---

## 回滚

**最简单**：BIOS 里把启动模式改回 UEFI。UEFI 链路一个字节都没动。

**彻底还原**：

```bash
sudo ./rollback-to-uefi.sh /dev/sdX /root/kaihong-backup-<时间戳>
```

---

## 已知问题

### `default_boot_device=sdc` 是写死的

内核命令行里有 `default_boot_device=sdc`，指的是原机器上的第 3 块 SCSI 盘。
换到别的机器上单盘一般是 `sda`。

- 挂载本身走 `PARTLABEL`，与设备名无关，理论上不受影响
- 但 OpenHarmony 的 init 可能用它建 `/dev/block/by-name` 映射

**如果 GRUB 菜单之后黑屏**：在菜单上按 `e`，把 `default_boot_device=sdc` 改成 `sda`，
`Ctrl-X` 启动。

### 老 CPU 指令集

`bzImage` 是 x86_64 内核，但编译基线未知。若按 `x86-64-v2` / `v3` 编译，
在早期 Core 2 / 老 Athlon64 上会 **GRUB 之后瞬间重启，无任何日志**。这种情况无解。

### 极老 BIOS 不接受 GPT 盘

2010 年后的 BIOS 基本都能从 GPT 盘做 Legacy 启动（分区解析是 GRUB 做的）。
个别 2006–2008 年的型号会拒绝 `0xEE` 保护性 MBR。真遇到只能换机器 ——
因为转 MBR 会破坏 PARTLABEL，这条路本身是死的。

---

## 免责声明

本项目只包含**工具脚本与文档**，不包含、也不分发任何厂商的系统镜像、内核、
引导程序二进制或其它受版权保护的内容。

`KaihongOS` / 开鸿 相关的一切知识产权归其权利人所有。使用本脚本改造你自己的设备，
风险自负。**改造会写入磁盘引导扇区，操作不当可能导致数据丢失，请务必先备份。**

脚本本身可自由使用与修改。
