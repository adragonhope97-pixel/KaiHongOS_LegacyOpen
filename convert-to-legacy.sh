#!/usr/bin/env bash
# =============================================================================
# KaihongOS x86  UEFI -> Legacy BIOS(CSM) 引导改造脚本
# 适用：SystemRescue / 任意带 grub i386-pc 模块的 Live Linux
#
# 设计原则：
#   * 分区表保持 GPT 不变  -> PARTLABEL=system/vendor/sys_prod/chip_prod/data 全部保留
#     （内核命令行用 PARTLABEL 挂载，转 MBR 会直接开不了机）
#   * 不移动、不缩放任何现有分区；只在 LBA 34..4095 这段本就空闲的 2MiB 里
#     新建一个 1MiB 的 BIOS Boot Partition (ef02) 给 GRUB 放 core.img
#   * UEFI 启动链原封不动保留 -> 随时可以切回 UEFI
#
# 用法：
#   sudo ./convert-to-legacy.sh /dev/sdX            # 交互确认后执行
#   sudo ./convert-to-legacy.sh /dev/sdX --dry-run  # 只体检，不动盘
#   sudo ./convert-to-legacy.sh /dev/sdX --yes      # 跳过确认
# =============================================================================
set -euo pipefail

DISK="${1:-}"
MODE="${2:-}"
CFG_SRC="$(cd "$(dirname "$0")" && pwd)/grub-universal.cfg"
TS="$(date +%Y%m%d-%H%M%S)"
ESP="/mnt/kh-esp"
LOG="/root/kaihong-legacy-$TS.log"

c_ok()   { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
c_info() { printf '\033[36m[INFO]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
c_err()  { printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; }
die()    { c_err "$*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo）"
[ -n "$DISK" ] || die "用法: $0 /dev/sdX|--auto [--dry-run|--yes]"

# 支持 --auto：按 PARTLABEL 指纹自动定位目标盘
# （WSL / 多盘环境下设备名 sdX 会在重启后变化，硬编码极危险）
if [ "$DISK" = "--auto" ] || [ "$DISK" = "auto" ]; then
  DISK=""
  ROOT_DEV="$(findmnt -no SOURCE / 2>/dev/null || true)"
  for d in /dev/sd? /dev/nvme?n? /dev/vd?; do
    [ -b "$d" ] || continue
    lab="$(lsblk -lno PARTLABEL "$d" 2>/dev/null | tr -d ' ' | sort -u)"
    ok=1
    for need in EFI system vendor sys_prod chip_prod data; do
      echo "$lab" | grep -qx "$need" || { ok=0; break; }
    done
    [ "$ok" = 1 ] || continue
    case "$ROOT_DEV" in "$d"*) continue ;; esac
    DISK="$d"
    break
  done
  [ -n "$DISK" ] || die "自动识别失败：没有找到同时具备 EFI/system/vendor/sys_prod/chip_prod/data 六个 PARTLABEL 的磁盘"
  c_ok "自动识别到目标盘: $DISK（根盘 $ROOT_DEV 已排除）"
fi

[ -b "$DISK" ] || die "$DISK 不是块设备"
[ -f "$CFG_SRC" ] || die "找不到 grub-universal.cfg（应与脚本同目录）"

DRY=0; [ "$MODE" = "--dry-run" ] && DRY=1

echo "=================================================================="
echo " KaihongOS  UEFI -> Legacy BIOS  改造   目标盘: $DISK"
[ $DRY -eq 1 ] && echo " *** DRY-RUN 模式：只体检，不写盘 ***"
echo "=================================================================="

# ---------------------------------------------------------------------------
# 0. 安全前置检查
# ---------------------------------------------------------------------------
c_info "0/7 安全检查"

# 0.1 不能是当前系统的根盘 / 不能有分区挂载为 /
ROOT_SRC="$(findmnt -no SOURCE / || true)"
case "$ROOT_SRC" in
  "$DISK"*) die "目标盘上有分区挂载为根目录（$ROOT_SRC），拒绝操作" ;;
esac
c_ok "不是当前运行系统的根盘"

# 0.2 必须是 GPT
PTTYPE="$(blkid -p -o value -s PTTYPE "$DISK" 2>/dev/null || true)"
[ "$PTTYPE" = "gpt" ] || die "分区表类型为 '$PTTYPE'，本脚本只处理 GPT"
c_ok "分区表 = GPT"

# 0.3 关键 PARTLABEL 必须齐全
LABELS="$(lsblk -lno PARTLABEL "$DISK" 2>/dev/null | tr -d ' ')"
for need in EFI system vendor sys_prod chip_prod data; do
  echo "$LABELS" | grep -qx "$need" || die "缺少 PARTLABEL=$need —— 不是预期的 KaihongOS 磁盘布局"
done
c_ok "PARTLABEL 齐全: $(echo $LABELS | tr '\n' ' ')"

# 0.4 定位 ESP
ESP_PART="$(lsblk -lno NAME,PARTLABEL "$DISK" | awk '$2=="EFI"{print $1}' | head -1)"
[ -n "$ESP_PART" ] || die "找不到 PARTLABEL=EFI 的 ESP"
ESP_DEV="/dev/$ESP_PART"
mkdir -p "$ESP"
MOUNTED_HERE=0
if ! mountpoint -q "$ESP"; then
  mount "$ESP_DEV" "$ESP"
  MOUNTED_HERE=1
fi
cleanup() { [ "$MOUNTED_HERE" = 1 ] && umount "$ESP" 2>/dev/null || true; }
trap cleanup EXIT

[ -f "$ESP/bzImage" ]    || die "ESP 里没有 bzImage —— 不是 KaihongOS 引导分区"
[ -f "$ESP/ramdisk.img" ]|| die "ESP 里没有 ramdisk.img"
[ -f "$ESP/grub/grub.cfg" ] || die "ESP 里没有 grub/grub.cfg"
c_ok "ESP = $ESP_DEV，含 bzImage / ramdisk.img / grub/"

# 0.5 计算 ESP 之前的空闲空隙（GRUB ef02 要放这儿）
#     GPT 表头声明的 FirstUsable 到最小分区起始扇区之间，就是可安全使用的空隙。
FIRST_USABLE="$(sgdisk -p "$DISK" | sed -n 's/^First usable sector is \([0-9]*\).*/\1/p')"
[ -n "$FIRST_USABLE" ] || die "无法读取 GPT 的 First usable sector"
MIN_START="$(for i in $(sgdisk -p "$DISK" | awk '/^Number/{f=1;next} f&&NF{print $1}'); do
               sgdisk -i "$i" "$DISK" | sed -n 's/^First sector: \([0-9]*\).*/\1/p'
             done | sort -n | head -1)"
[ -n "$MIN_START" ] || die "无法读取分区起始扇区"
GAP_START="$FIRST_USABLE"
GAP_END=$(( MIN_START - 1 ))
GAP_SECTORS=$(( GAP_END - GAP_START + 1 ))
if [ "$GAP_SECTORS" -lt 2048 ]; then
  die "分区前空隙只有 $GAP_SECTORS 扇区（$((GAP_SECTORS/2)) KiB），不足 1 MiB，无法安全创建 ef02。
       本方案不允许移动现有分区，遇到这种情况需要人工介入。"
fi
c_ok "分区前空闲空隙: LBA $GAP_START..$GAP_END  共 $GAP_SECTORS 扇区（$((GAP_SECTORS/2)) KiB）"

# 0.6 分区号上限
MAXPART="$(sgdisk -p "$DISK" | awk '/^Number/{f=1;next} f&&NF{print $1}' | sort -n | tail -1)"
NEWPART=$(( MAXPART + 1 ))
[ "$NEWPART" -le 128 ] || die "GPT 分区项已满"
c_ok "新分区将使用编号 $NEWPART"

# 0.7 grub i386-pc 模块是否就绪
if [ ! -d /usr/lib/grub/i386-pc ]; then
  die "缺少 /usr/lib/grub/i386-pc —— 本 Live 环境没有 GRUB BIOS 模块。
       请换用 SystemRescue，或在 Debian/Ubuntu Live 里 apt install grub-pc-bin"
fi
MODN=$(ls /usr/lib/grub/i386-pc/*.mod 2>/dev/null | wc -l)
c_ok "GRUB i386-pc 模块就绪（$MODN 个）"

if [ $DRY -eq 1 ]; then
  echo
  c_info "DRY-RUN 体检全部通过，未做任何修改。去掉 --dry-run 即可执行。"
  exit 0
fi

# ---------------------------------------------------------------------------
# 1. 备份
# ---------------------------------------------------------------------------
c_info "1/7 备份分区表与 ESP 关键文件"
BK="/root/kaihong-backup-$TS"
mkdir -p "$BK"
sgdisk --backup="$BK/gpt-$TS.bin" "$DISK" >/dev/null
sgdisk -p "$DISK"                    > "$BK/gpt-layout-$TS.txt"
sgdisk --print-mbr "$DISK"           > "$BK/mbr-$TS.txt" 2>/dev/null || true
cp "$ESP/grub/grub.cfg"              "$BK/grub.cfg.uefi-orig"
cp "$ESP/grub/grubenv"               "$BK/grubenv.orig" 2>/dev/null || true
# 备份同时往 ESP 里放一份，方便日后在任意机器上取回
cp "$BK/gpt-$TS.bin"                 "$ESP/gpt-backup.bin" 2>/dev/null || true
cp "$BK/grub.cfg.uefi-orig"          "$ESP/grub/grub.cfg.uefi-orig" 2>/dev/null || true
c_ok "备份目录: $BK"
ls -l "$BK"

echo
c_warn "即将对 $DISK 执行以下不可自动撤销的写操作："
echo "  1) 在 LBA $GAP_START..$GAP_END 新建 1MiB 的 BIOS Boot Partition (ef02, 编号 $NEWPART)"
echo "  2) 往 $DISK 的 MBR(LBA0) 写入 GRUB BIOS 引导代码"
echo "  3) 在 ESP 的 grub/i386-pc/ 写入 GRUB BIOS 模块，并更新 grub.cfg 为双平台通用版"
echo "  现有 6 个分区的位置、大小、PARTLABEL、文件系统数据 均不改动。"
echo
if [ "$MODE" != "--yes" ]; then
  read -r -p "确认继续？输入大写 YES 回车：" ans
  [ "$ans" = "YES" ] || die "已取消"
fi

# ---------------------------------------------------------------------------
# 2. 创建 BIOS Boot Partition
# ---------------------------------------------------------------------------
c_info "2/7 创建 BIOS Boot Partition (ef02, LBA $GAP_START..$GAP_END)"
sgdisk --new="$NEWPART:$GAP_START:$GAP_END" \
       --typecode="$NEWPART:ef02" \
       --change-name="$NEWPART:BIOS boot" \
       "$DISK"
partprobe "$DISK" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sgdisk -i "$NEWPART" "$DISK" | sed 's/^/      /'
c_ok "ef02 已创建"

# 校验其它分区没被动过
sgdisk -v "$DISK" | sed 's/^/      /'

# ---------------------------------------------------------------------------
# 3. 安装 GRUB BIOS
# ---------------------------------------------------------------------------
c_info "3/7 grub-install --target=i386-pc"
set +e
grub-install \
  --target=i386-pc \
  --boot-directory="$ESP" \
  --no-floppy \
  --recheck \
  --modules="part_gpt part_msdos fat ext2 normal linux search search_label search_fs_file search_fs_uuid gzio all_video png bitmap configfile echo test sleep reboot halt smbios minicmd" \
  "$DISK" 2>&1 | tee -a "$LOG" | sed 's/^/      /'
RC=${PIPESTATUS[0]}
set -e
if [ "$RC" -ne 0 ]; then
  c_err "grub-install 失败（退出码 $RC）。分区表备份在 $BK，可用 rollback 脚本恢复。"
  exit 1
fi
c_ok "GRUB BIOS 已写入 MBR + ef02"

# ---------------------------------------------------------------------------
# 4. 换成双平台通用 grub.cfg
# ---------------------------------------------------------------------------
c_info "4/7 更新 grub.cfg 为 UEFI/BIOS 双平台通用版"
cp "$ESP/grub/grub.cfg" "$ESP/grub/grub.cfg.bak-$TS" 2>/dev/null || true
cp "$CFG_SRC" "$ESP/grub/grub.cfg"
sync
c_ok "grub.cfg 已更新（原文件备份为 grub.cfg.uefi-orig / grub.cfg.bak-$TS）"

# ---------------------------------------------------------------------------
# 5. 校验
# ---------------------------------------------------------------------------
c_info "5/7 校验引导扇区"
MBR_MAGIC="$(dd if="$DISK" bs=1 skip=510 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')"
[ "$MBR_MAGIC" = "55aa" ] || die "MBR 结束标志异常: $MBR_MAGIC"
c_ok "MBR 0x55AA 标志正常"
if dd if="$DISK" bs=1 count=440 2>/dev/null | tr -d '\000' | grep -qa GRUB; then
  c_ok "MBR 内已含 GRUB 引导代码"
else
  c_warn "未在 MBR 中检测到 GRUB 标识，请人工复核"
fi
ls -1 "$ESP/grub/" | sed 's/^/      /'

# ---------------------------------------------------------------------------
# 6. 收尾
# ---------------------------------------------------------------------------
c_info "6/7 卸载"
umount "$ESP" && MOUNTED_HERE=0
c_ok "已卸载"

c_info "7/7 完成"
cat <<EOF

==================================================================
 改造完成
==================================================================
 分区表：仍为 GPT，6 个原分区位置/标签/数据未变，新增 ef02 分区 $NEWPART
 引导   ：MBR -> GRUB i386-pc -> ESP:/grub/grub.cfg -> /bzImage + /ramdisk.img
 备份   ：$BK
 回滚   ：sudo ./rollback-to-uefi.sh $DISK
          （或把 BIOS 里启动模式改回 UEFI，UEFI 链路未受任何影响）

 下一步：把盘装到老机器上，进 BIOS 设置
   - Boot Mode / CSM      -> Legacy (CSM) Enabled
   - Secure Boot          -> Disabled
   - Boot Device Priority -> 选这块 SATA 硬盘
 若卡在 GRUB 菜单之后无输出，多半是 default_boot_device=sdc 与实际设备名不符，
 在 GRUB 菜单按 e 把 sdc 改成 sda 再 Ctrl-X 试一次。
==================================================================
EOF
