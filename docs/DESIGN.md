# KaihongOS x86：UEFI → Legacy BIOS 引导改造方案

> 目标盘：`faspeed K5-128G`（119.24 GiB，SATA，Windows 中为磁盘 1）
> 系统：KaihongOS（开鸿，基于 OpenHarmony 的 x86 发行版）

---

## 〇、执行状态：已完成（2026-12-06 00:14）

**没有用 U 盘。** 这台机器上 WSL2 + Ubuntu 26.04 本来就装好了，只是被 WorkBuddy 的
程序黑名单挡着 `wsl.exe`。解禁后直接把物理盘裸挂进 WSL，在 WSL 里跑 `grub-install`，
全程不到 1 分钟。

### 实际执行路径

```powershell
# 1. WSL 里装 GRUB BIOS 模块
wsl -d Ubuntu -u root -- apt-get install -y grub-pc-bin parted

# 2. 磁盘从 Windows 释放
Get-Disk -Number 1 | Set-Disk -IsOffline $true

# 3. 裸挂进 WSL（只给块设备，不挂文件系统）
wsl --mount '\\.\PHYSICALDRIVE1' --bare

# 4. 在 WSL 里执行
bash ./convert-to-legacy.sh --auto --yes

# 5. 卸下、恢复在线
wsl --unmount '\\.\PHYSICALDRIVE1'
Set-Disk -Number 1 -IsOffline $false
```

### 校验结果（逐项实测）

| 检查项 | 结果 |
|---|---|
| 分区数 | 7 个，第 7 个是 `BIOS boot`（GUID `21686148-6449-6E6F-744E-656564454649`），LBA 2048–4095 |
| 分区 1–6 | 起始 LBA / 大小 / PARTLABEL / 类型 **与改造前完全一致** |
| GPT 完整性 | `sgdisk -v` → No problems found |
| MBR 首字节 | `eb 63 90` = GRUB2 `boot.img` 跳转指令 |
| MBR 内 GRUB 标识 | 存在 |
| 保护性 MBR 分区项 | `ee` 类型 + 起始 LBA 1 + 长度 250069679，结尾 `55 aa` |
| ef02 内 core.img | 353,264 字节（1 MiB 分区装得下） |
| ESP `grub/i386-pc/` | 297 个模块 |
| ESP `grub.cfg` | 与 `grub-universal.cfg` 逐字节一致 |
| `bzImage` / `ramdisk.img` / `EFI\boot\bootx64.efi` / `x86_64-efi\normal.mod` | 大小全部未变 |

### 踩到的坑（很重要）

**WSL 里物理盘的设备名会在会话之间变化。** 第一次挂上是 `/dev/sde`，
第二次变成 `/dev/sdd`，而 WSL 自己的根盘正好从 `/dev/sdd` 变成了 `/dev/sde`。

第一次执行时脚本的「目标盘不能是当前根盘」检查直接把它拦下来了 ——
**如果没有那道检查，写下去的就是 WSL 自己的根盘。**

因此脚本增加了 `--auto` 模式：不再依赖 `sdX` 名字，而是扫描所有磁盘，
找出同时具备 `EFI/system/vendor/sys_prod/chip_prod/data` 六个 PARTLABEL 指纹的那一块，
并显式排除根盘。**在任何多盘 / WSL 环境里都应该用 `--auto`，不要手写 `/dev/sdX`。**

### 另外修正的一处误报

脚本原先检查 MBR 偏移 `0x03` 处是否有 `GRUB` 字样 —— 那是 GRUB Legacy 的魔数，
GRUB2 的 `boot.img` 结构不同（开头是 `eb 63 90` 跳转指令）。已改为在前 440 字节内
全文搜索 `GRUB` 字符串，不再误报。

### 回滚

```bash
# 在 WSL 或任意 Linux 里
bash ./rollback-to-uefi.sh /dev/sdX /root/kaihong-backup-20261206-001448
```

或者最简单：**BIOS 里把启动模式改回 UEFI** —— UEFI 那条链（`EFI\boot\bootx64.efi`
+ `grub\x86_64-efi\`）一个字节都没动，随时可用。

---

## 一、现状摸底（实测结果）

### 分区表：GPT，6 个分区

| # | PARTLABEL | 大小 | 起始 LBA | 作用 |
|---|-----------|------|----------|------|
| 1 | `EFI` | 1024 MB | 4096 | ESP，FAT32，装引导器与内核 |
| 2 | `system` | 10240 MB | 2101248 | 挂 `/usr`（ro） |
| 3 | `vendor` | 2048 MB | 23072768 | 挂 `/vendor`（ro） |
| 4 | `sys_prod` | 5120 MB | 27267072 | 挂 `/sys_prod`（ro） |
| 5 | `chip_prod` | 2048 MB | 37752832 | 挂 `/chip_prod`（ro） |
| 6 | `data` | 101621 MB | 41947136 | 用户数据 |

### 启动链

```
UEFI 固件
  └─ \EFI\boot\bootx64.efi        (= grubx64.efi, 140 KB)
      └─ \grub\grub.cfg           菜单：Intel / AMD / NVIDIA / VMware / QEMU
          ├─ linux  /bzImage      (28 MB, x86_64 内核)
          └─ initrd /ramdisk.img  (2.8 MB, OpenHarmony init + 基础 rootfs)
```

ESP 里还有一个 `updater.img`（86 MB），是 OTA 升级镜像，与启动无关。

### 内核命令行（关键）

```
kaihong.gpu=intel init=/bin/init console=tty1 default_boot_device=sdc
hardware=x86_64 rw rootwait enforcing=0 i915.modeset=1 ...
ohos.required_mount.system=PARTLABEL=system@/usr@ext4@ro,barrier=1@wait,required
ohos.required_mount.vendor=PARTLABEL=vendor@/vendor@ext4@ro,barrier=1@wait,required
ohos.required_mount.sys_prod=PARTLABEL=sys_prod@/sys_prod@ext4@ro,barrier=1@wait
ohos.required_mount.chip_prod=PARTLABEL=chip_prod@/chip_prod@ext4@ro,barrier=1@wait
```

---

## 二、最关键的一条结论：**不能把 GPT 转成 MBR**

这是 OpenHarmony 系的固有设计：根文件系统在 `ramdisk.img` 里，`/usr`、`/vendor`、
`/sys_prod`、`/chip_prod` 全靠 **`PARTLABEL=`** 去查找并挂载。

**PARTLABEL 是 GPT 独有的字段，MBR 分区表根本没有"分区名"这个概念。**

所以一旦把分区表转成 MBR：

- `PARTLABEL=system` 解析不到 → `/usr` 挂不上 → init 直接失败；
- 而且 6 个分区在 MBR 下只能塞 4 个主分区，剩下必须做成扩展/逻辑分区，
  得整体重排分区表，数据搬迁风险极高。

**结论：分区表必须原样保留 GPT。**

那 Legacy BIOS 能不能引导 GPT 磁盘？—— **能**。BIOS 只读 LBA0 的 512 字节然后跳转，
后面的分区表解析是 GRUB 自己干的，跟 BIOS 无关。GRUB 的 i386-pc 目标完全支持 GPT，
唯一硬性要求是：**磁盘上要有一个 BIOS Boot Partition（GPT 类型 `ef02`，1 MiB，无文件系统）**，
用来放 GRUB 的 `core.img`。

---

## 三、改造方案（最小改动、可完整回滚）

```
LBA 2048 ──────────────────────── 空闲 1 MiB（GPT 表头声明的可用起点到第 1 分区之间）
        ↓ 新建 1 MiB ef02
MBR(LBA0) 写入 GRUB i386-pc 引导代码
  └─ core.img (在 ef02 里) → prefix=(hd0,gpt1)/grub
      └─ ESP:/grub/grub.cfg   ← 换成 UEFI/BIOS 双平台通用版
          └─ /bzImage + /ramdisk.img   ← 完全不动
```

### 为什么不用动任何现有分区

GPT 表头里写着 `First usable sector = 2048`，而第 1 分区（ESP）起始于 LBA 4096。
**LBA 2048–4095 这 1 MiB 是天然空闲的**，正好够放一个标准的 1 MiB ef02 分区，
且起点 2048 天然 1 MiB 对齐。不移动、不缩放、不格式化任何已有分区 —— 数据零风险。

（注意：不要想当然用 LBA 34 —— 虽然物理上 34–2047 也是空的，但它落在 GPT 表头声明的
可用范围之外，`sgdisk` 会拒绝在那里建分区。）

### 改动清单

| 位置 | 改动 | 可回滚 |
|------|------|--------|
| LBA 0（MBR） | 写入 GRUB BIOS 引导代码 | 清零即可 |
| LBA 2048–4095 | 新建 ef02 分区（1 MiB） | 还原 GPT 备份即可 |
| ESP `\grub\i386-pc\` | 新增 BIOS 模块（约 15 MB） | 删除目录 |
| ESP `\grub\grub.cfg` | 换成双平台通用版 | 有 `.uefi-orig` 备份 |
| ESP `\EFI\boot\bootx64.efi` | **不动** | — |
| ESP `\bzImage` `\ramdisk.img` | **不动** | — |
| 2–6 分区 | **完全不动** | — |

### grub.cfg 只改了一处

原配置里 `load_video` 无条件 `insmod efi_gop` / `efi_uga`，这两个模块在 BIOS 下不存在。
改成按 `$grub_platform` 分支：

```sh
function load_video {
  if [ "$grub_platform" = "efi" ]; then
    insmod efi_gop
    insmod efi_uga
  fi
  insmod all_video        # EFI 下含 efi_gop，BIOS 下含 vbe/vga
}
```

菜单项、超时、内核命令行**一个字都没改**。这样同一条 ESP 上 UEFI 和 BIOS 两条路都能走，
想切回 UEFI 只需要在固件里改启动模式，不用改任何文件。

---

## 四、已准备好的东西

```
kaihong-legacy/
├── 操作卡.txt                   一步步照着做就行，先看这个
├── usb-payload/kaihong-legacy/  ★ 整个文件夹拷到 U 盘根目录
│   ├── systemrescue-13.03-amd64.iso   维护盘 1367.9 MiB，sha256 已校验
│   ├── convert-to-legacy.sh           改造脚本（体检/备份/执行/校验）
│   ├── rollback-to-uefi.sh            回滚脚本
│   ├── grub-universal.cfg             双平台通用 grub.cfg
│   ├── 方案说明.md                     本文件
│   └── backup/                        ESP 全量备份 127 MB，336 个文件
├── backup/                      ESP 备份原始副本
└── tools/
    ├── ventoy-1.1.19/           Ventoy2Disk.exe，写 U 盘用
    └── systemrescue-13.03-amd64.iso
```

选 SystemRescue 的原因：它是 Arch 系，`/usr/lib/grub/i386-pc` 里 BIOS 模块齐全；
Ubuntu/Debian 的 Live 默认只装 `grub-efi-*-bin`，缺 i386-pc，还得联网 `apt install grub-pc-bin`。
老机器不一定有网，所以用自带全套的 SystemRescue 最稳。

**已实测确认**（直接从 ISO 里把 `airootfs.sfs` 抽出来查的）：

| 项目 | 结果 |
|------|------|
| `usr/lib/grub/i386-pc/` | ✅ 326 个条目 |
| `grub-install` / `grub-mkimage` / `grub-bios-setup` | ✅ 全在 |
| `sgdisk` / `partprobe` | ✅ 全在 |
| 脚本需要的 24 个模块（part_gpt / fat / ext2 / linux / search / gzio / all_video / smbios …） | ✅ 全部存在 |
| ISO 同时支持 BIOS 与 UEFI 启动（isolinux + EFI/boot） | ✅ |

---

## 五、操作步骤

### 1. 做启动 U 盘

1. 解压 `tools/ventoy-1.1.19-windows.zip`
2. 插入一个 ≥2 GB 的 U 盘（**会被清空**），管理员运行 `Ventoy2Disk.exe`
3. 选中 U 盘 → `Install`（分区类型保持 MBR 即可，老机器兼容性最好）
4. 把 `systemrescue-13.03-amd64.iso` **整个拷到 U 盘根目录**（不用解压）
5. 顺便把整个 `kaihong-legacy` 文件夹也拷进 U 盘，脚本和备份跟着走

### 2. 在哪台机器上改

**推荐就在当前这台机器上改完，再把盘拆去老机器。**

原因：改造本身跟目标机无关，但当前机器是 UEFI + 现在就能跑，改坏了当场能测；
搬到老机器再改，一旦中途出错排查成本高得多。UEFI 模式下启动 SystemRescue
照样能操作这块 GPT 盘 —— 改造的是盘上的引导代码，不是固件。

⚠️ 用 U 盘启动前，先在 Windows 里把这块盘**离线/断开**，或者直接从主板拔掉，
避免 Windows 在 Live 环境下锁住分区。

如果坚持在老机器上改，就按下面的 BIOS 设置做，并且**只接这一块盘**，
避免 `default_boot_device` 和 GRUB 的 hd0 编号错位。

### 3. 进 BIOS

| 项 | 设置 |
|----|------|
| Boot Mode / UEFI/Legacy | 改盘时随意；**最终在老机器上必须是 Legacy (CSM) Enabled** |
| Secure Boot | **Disabled** |
| SATA Mode | AHCI（若老机器只有 IDE，见下方风险） |
| Boot Priority | U 盘优先 |

### 4. 从 U 盘启动 SystemRescue → 跑脚本

```bash
# 挂载 U 盘里的资料
mkdir -p /mnt/u && mount /dev/sdb1 /mnt/u     # 盘符按实际调整，用 lsblk 确认
cd /mnt/u/kaihong-legacy
chmod +x *.sh

# 先体检，不写盘
lsblk -o NAME,SIZE,PARTLABEL,MODEL          # 确认目标盘，比如 /dev/sda
./convert-to-legacy.sh /dev/sda --dry-run

# 体检通过再执行
./convert-to-legacy.sh /dev/sda
```

脚本会依次：安全检查 → 备份 GPT 和 grub.cfg → 建 ef02 → `grub-install --target=i386-pc`
→ 换 grub.cfg → 校验 MBR 的 `55AA` 和 `GRUB` 标识 → 打印回滚方式。

### 5. 重启验证

拔掉 U 盘，硬盘启动。看到 GRUB 菜单就成功了一半；能进桌面才算全通。

### 6. 出问题怎么回滚

```bash
./rollback-to-uefi.sh /dev/sda
```

或者更简单：BIOS 里改回 UEFI 模式即可 —— UEFI 那条链我们一根手指都没碰。

---

## 六、风险与未知项（必须先知道）

### 高：`default_boot_device=sdc` 是写死的

命令行里 `default_boot_device=sdc` 指的是"第 3 块 SCSI 盘"。原机装系统时这块盘排到了 `sdc`。
换到老机器上，单盘通常枚举成 `sda`，这个参数就对不上了。

- 好消息：`/usr`、`/vendor` 等挂载走的是 `PARTLABEL`，跟设备名无关，理论上不受影响；
- 坏消息：OpenHarmony 的 init 有可能拿 `default_boot_device` 建 `/dev/block/by-name` 映射，
  对不上就会卡在 init 阶段黑屏。

**对策**：先按原样试。如果 GRUB 菜单之后黑屏/卡住，在 GRUB 菜单上按 `e` 编辑，
把 `default_boot_device=sdc` 改成 `sda`，`Ctrl-X` 启动。能过就说明是这个原因，
之后把 grub.cfg 里的参数改掉即可。

### 高：老机器的 CPU 指令集

`bzImage` 是 x86_64 内核，但编译时的 `-march` 基线未知。
如果它按 `x86-64-v2`/`v3` 编译，而老机器是早期的 Core 2 / 奔腾 / 老 Athlon64，
会在内核解压后立刻 triple fault 重启（表现：GRUB 之后瞬间重启，连日志都没有）。

这种情况无解，只能换内核或放弃。**建议先确认老机器 CPU 支持 x86-64**（不是 32 位 UEFI）。

### 中：老 BIOS 对 GPT 的兼容性

绝大多数 2010 年后的 BIOS 都能从 GPT 盘做 legacy 启动（因为分区解析是 GRUB 干的）。
极老的（2006–2008）个别型号会拒绝 0xEE 保护性 MBR。真遇到就没办法了 ——
因为转 MBR 会破坏 PARTLABEL，这条路本身是死的。

### 中：显卡

菜单里 Intel / AMD / NVIDIA 三套 `initcall_blacklist` + `modeset` 参数。
老机器多半是 Intel 集显（GMA 950/965/HD Graphics），选 `(Intel)` 那项。
GMA 950 这类太老的 iGPU，i915 驱动可能起不来，只能走 `console=tty1` 文本界面。

### 低：SATA 模式

如果老机器只支持 IDE 模式而系统是在 AHCI 下装的，内核可能找不到盘。
BIOS 里优先找 AHCI 选项。

### 低：分区表写入本身

新增 ef02 不改动任何已有分区条目，`sgdisk` 会同时更新主备两份 GPT。
脚本执行前自动 `sgdisk --backup`，备份同时写进 `/root` 和 ESP 根目录两份。

---

## 七、一句话总结

> **不转 MBR，保留 GPT，只把引导器从 `grubx64.efi` 换成写进 MBR 的 `GRUB i386-pc`，
> 利用第 1 分区前面天然空闲的 2 MiB 放 ef02。**
> 数据分区一个字节不动，UEFI 链路完整保留，随时可回退。
