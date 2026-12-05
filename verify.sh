#!/usr/bin/env bash
# =============================================================================
# KaiHongOS Legacy BIOS 改造结果校验
#
# 用法: sudo ./verify.sh /dev/sdX
#       sudo ./verify.sh --auto     # 按 PARTLABEL 指纹自动定位
# =============================================================================
set -uo pipefail

DEV="${1:-}"
ESP="/mnt/kh-esp-verify"

ok()   { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行"

# --- 定位目标盘 ---
if [ -z "$DEV" ] || [ "$DEV" = "--auto" ]; then
  DEV=""
  ROOT_DEV=$(findmnt -no SOURCE / 2>/dev/null || true)
  for d in /dev/sd? /dev/nvme?n? /dev/vd?; do
    [ -b "$d" ] || continue
    lab=$(lsblk -lno PARTLABEL "$d" 2>/dev/null | tr -d ' ' | sort -u)
    hit=1
    for n in EFI system vendor sys_prod chip_prod data; do
      echo "$lab" | grep -qx "$n" || { hit=0; break; }
    done
    [ "$hit" = 1 ] || continue
    case "$ROOT_DEV" in "$d"*) continue ;; esac
    DEV="$d"; break
  done
  [ -n "$DEV" ] || die "找不到带 KaihongOS PARTLABEL 指纹的磁盘"
  ok "自动识别目标盘: $DEV（根盘 $ROOT_DEV 已排除）"
fi

[ -b "$DEV" ] || die "$DEV 不是块设备"
echo

echo "=== 1. 分区表（应为 7 个，第 7 个是 BIOS boot）==="
sgdisk -p "$DEV" | sed -n '/^Number/,$p'
echo

echo "=== 2. GPT 完整性 ==="
sgdisk -v "$DEV" | tail -4
echo

echo "=== 3. MBR 前 16 字节（GRUB2 应为 eb 63 90）==="
dd if="$DEV" bs=1 count=16 2>/dev/null | od -An -tx1
echo

echo "=== 4. MBR 内 GRUB 标识 ==="
if dd if="$DEV" bs=1 count=440 2>/dev/null | tr -d '\000' | grep -qa GRUB; then
  ok "找到 GRUB 字符串"
else
  warn "未找到 GRUB 字符串，请人工复核"
fi
echo

echo "=== 5. 保护性 MBR 分区项（446 起，应含 ee，结尾 55aa）==="
dd if="$DEV" bs=1 skip=446 count=66 2>/dev/null | od -An -tx1 | head -5
echo

echo "=== 6. ef02 分区里 core.img 的大小 ==="
EF02=$(sgdisk -p "$DEV" | awk '$5=="EF02"{print $1; exit}')
if [ -n "$EF02" ]; then
  START=$(sgdisk -i "$EF02" "$DEV" | sed -n 's/^First sector: \([0-9]*\).*/\1/p')
  SECT=$(sgdisk -i "$EF02" "$DEV" | sed -n 's/^Partition size: \([0-9]*\).*/\1/p')
  nz=$(dd if="$DEV" bs=512 skip="$START" count="$SECT" 2>/dev/null | tr -d '\000' | wc -c)
  echo "ef02 = 分区 $EF02, 起始 LBA $START, $SECT 扇区"
  echo "非零字节: $nz / $((SECT * 512))"
  [ "$nz" -gt 10000 ] && ok "core.img 已写入" || warn "ef02 内容异常偏少"
else
  warn "分区表里没有 EF02 类型的分区"
fi
echo

echo "=== 7. ESP 内容 ==="
ESP_PART=$(lsblk -lno NAME,PARTLABEL "$DEV" | awk '$2=="EFI"{print $1}' | head -1)
if [ -n "$ESP_PART" ]; then
  mkdir -p "$ESP"
  if mount "/dev/$ESP_PART" "$ESP" 2>/dev/null; then
    echo "grub 目录:"
    ls -1 "$ESP/grub/" | sed 's/^/  /'
    echo
    echo "i386-pc 模块数: $(ls "$ESP/grub/i386-pc"/*.mod 2>/dev/null | wc -l)"
    echo "load_video 段:"
    sed -n '/^function load_video/,/^}/p' "$ESP/grub/grub.cfg" | sed 's/^/  /'
    echo
    echo "关键文件:"
    for f in bzImage ramdisk.img EFI/boot/bootx64.efi grub/x86_64-efi/normal.mod; do
      if [ -f "$ESP/$f" ]; then
        echo "  OK   $f  ($(stat -c%s "$ESP/$f") 字节)"
      else
        echo "  MISS $f"
      fi
    done
    umount "$ESP"
  else
    warn "ESP 挂载失败"
  fi
else
  warn "找不到 PARTLABEL=EFI 的分区"
fi
