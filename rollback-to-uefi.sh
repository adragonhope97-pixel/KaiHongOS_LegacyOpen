#!/usr/bin/env bash
# =============================================================================
# 回滚：把 KaihongOS 磁盘从 Legacy BIOS 引导改回 UEFI 引导
# 用法: sudo ./rollback-to-uefi.sh /dev/sdX [/root/kaihong-backup-YYYYmmdd-HHMMSS]
# =============================================================================
set -euo pipefail

DISK="${1:-}"
BK="${2:-}"

c_ok()   { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
c_info() { printf '\033[36m[INFO]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[33m[WARN]\033[0m %s\n' "$*"; }
die()    { printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行"
[ -b "$DISK" ] || die "用法: $0 /dev/sdX [备份目录]"

if [ -z "$BK" ]; then
  BK="$(ls -1d /root/kaihong-backup-* 2>/dev/null | sort | tail -1)"
fi
[ -n "$BK" ] && [ -d "$BK" ] || die "找不到备份目录，请显式传入"

GPT_BK="$(ls -1 "$BK"/gpt-*.bin 2>/dev/null | head -1)"
[ -f "$GPT_BK" ] || die "$BK 里没有 gpt-*.bin 备份"

c_warn "将执行："
echo "  1) 用 $GPT_BK 还原 GPT 分区表（会删掉 ef02 分区）"
echo "  2) 清空 MBR 前 440 字节的引导代码"
echo "  3) 恢复 grub.cfg 为原厂 UEFI 版本"
read -r -p "确认？输入 YES：" ans
[ "$ans" = "YES" ] || die "已取消"

c_info "1/3 还原 GPT 分区表"
sgdisk --load-backup="$GPT_BK" "$DISK"
partprobe "$DISK" 2>/dev/null || true
udevadm settle 2>/dev/null || true

c_info "2/3 清空 MBR 引导代码（保留分区表与 0x55AA）"
dd if=/dev/zero of="$DISK" bs=440 count=1 conv=notrunc status=none

c_info "3/3 恢复原厂 grub.cfg"
ESP_PART="$(lsblk -lno NAME,PARTLABEL "$DISK" | awk '$2=="EFI"{print $1}' | head -1)"
mkdir -p /mnt/kh-esp
mount "/dev/$ESP_PART" /mnt/kh-esp
cp "$BK/grub.cfg.uefi-orig" /mnt/kh-esp/grub/grub.cfg
sync
umount /mnt/kh-esp

c_ok "已回滚为 UEFI 引导。进 BIOS 把启动模式改回 UEFI 即可。"
