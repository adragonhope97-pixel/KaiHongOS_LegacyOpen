#!/usr/bin/env bash
# 导出 KaihongOS 系统部分为分卷压缩磁盘镜像
# 范围：LBA 0 .. chip_prod 末尾（含 GPT + ESP + system + vendor + sys_prod + chip_prod）
# 不含 data 分区
set -uo pipefail

OUT=/mnt/d/kaihong-image
mkdir -p "$OUT"

# --- 自动定位目标盘（不依赖 sdX 名字）---
DEV=""
ROOT_DEV=$(findmnt -no SOURCE / 2>/dev/null || true)
for d in /dev/sd? /dev/nvme?n? /dev/vd?; do
  [ -b "$d" ] || continue
  lab=$(lsblk -lno PARTLABEL "$d" 2>/dev/null | tr -d ' ' | sort -u)
  ok=1
  for n in EFI system vendor sys_prod chip_prod data; do
    echo "$lab" | grep -qx "$n" || { ok=0; break; }
  done
  [ "$ok" = 1 ] || continue
  case "$ROOT_DEV" in "$d"*) continue ;; esac
  DEV="$d"
  break
done
[ -n "$DEV" ] || { echo "FAIL: 找不到带 KaihongOS 指纹的磁盘"; exit 1; }
echo "目标盘: $DEV  (根盘 $ROOT_DEV 已排除)"

# --- 计算镜像长度 ---
END=$(sgdisk -i 5 "$DEV" | sed -n 's/^Last sector: \([0-9]*\).*/\1/p')
[ -n "$END" ] || { echo "FAIL: 读不到 chip_prod 末尾扇区"; exit 1; }
BYTES=$(( (END + 1) * 512 ))
echo "镜像范围: LBA 0..$END  共 $BYTES 字节 ($(( BYTES / 1024 / 1024 / 1024 )) GiB)"
echo "输出目录: $OUT"
echo

# --- 分区表备份 ---
sgdisk --backup="$OUT/gpt-backup.bin" "$DEV"
sgdisk -p "$DEV" > "$OUT/gpt-layout.txt"
echo "分区表已备份"
echo

# --- 导出 ---
echo "=== 开始导出 $(date '+%H:%M:%S') ==="
dd if="$DEV" bs=4M iflag=count_bytes count="$BYTES" status=progress \
  | zstd -3 -T0 -c \
  | split -b 1900M -d -a 2 - "$OUT/kaihong-legacy-system.img.zst.part"

rc=${PIPESTATUS[0]}
echo
echo "=== 导出结束 $(date '+%H:%M:%S')  dd退出码=$rc ==="
ls -l "$OUT" | awk '{print $5, $9}'
