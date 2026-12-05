#!/usr/bin/env bash
# =============================================================================
# KaihongOS x86 Legacy-BIOS 系统镜像还原脚本
#
# 用法:  sudo ./restore.sh /dev/sdX
#
# 会把 kaihong-legacy-system.img.zst.part* 解压并写入目标盘前 20 GiB。
# 目标盘必须 >= 20 GiB，且会被完全覆盖 —— 确认上面没有你要的数据。
# =============================================================================
set -euo pipefail

DEV="${1:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
IMG_BYTES=21476933632          # LBA 0 .. 41947135（含 GPT + 5 个系统分区）

die() { printf '\033[31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
ok()  { printf '\033[32m[ OK ]\033[0m %s\n' "$*"; }
info(){ printf '\033[36m[INFO]\033[0m %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行"
[ -n "$DEV" ] || die "用法: $0 /dev/sdX"
[ -b "$DEV" ] || die "$DEV 不是块设备"

# 不能是当前系统盘
case "$(findmnt -no SOURCE / 2>/dev/null || true)" in
  "$DEV"*) die "拒绝：$DEV 是当前系统的根盘" ;;
esac

# 容量检查
SZ=$(blockdev --getsize64 "$DEV")
[ "$SZ" -ge "$IMG_BYTES" ] || die "目标盘太小: $SZ < $IMG_BYTES"
ok "目标盘 $DEV  容量 $((SZ/1024/1024/1024)) GiB"

# 分片检查
shopt -s nullglob
PARTS=("$HERE"/kaihong-legacy-system.img.zst.part*)
shopt -u nullglob
[ "${#PARTS[@]}" -gt 0 ] || die "当前目录下找不到 .img.zst.part* 分片"

info "共 ${#PARTS[@]} 个分片，合计 $(du -cb "${PARTS[@]}" | tail -1 | cut -f1 | awk '{printf "%.2f GiB", $1/1073741824}')"
echo
printf '\033[33m[WARN]\033[0m 即将覆盖 %s 的前 %s GiB，该盘现有内容全部丢失。\n' \
       "$DEV" "$((IMG_BYTES/1024/1024/1024))"
printf '确认请输入大写 YES: '
read -r ans
[ "$ans" = "YES" ] || die "已取消"

info "1/4 解压写入（约需数分钟）"
cat "${PARTS[@]}" | zstd -d -c | dd of="$DEV" bs=4M status=progress conv=fsync
sync
ok "写入完成"

info "2/4 把备份 GPT 移到磁盘末尾"
sgdisk -e "$DEV" >/dev/null
ok "备份 GPT 已重定位"

info "3/4 重新读取分区表"
partprobe "$DEV" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sgdisk -v "$DEV" | tail -3

info "4/4 重建 data 分区文件系统"
echo "    镜像只包含系统部分，data 分区（99 GiB）需要重新格式化。"
printf '    现在格式化 /dev/%s6 吗？会清空该分区，输入 YES 继续，其它跳过: ' "$(basename "$DEV")"
read -r ans2
if [ "$ans2" = "YES" ]; then
  mkfs.ext4 -L data -F "${DEV}6"
  ok "data 分区已格式化为 ext4"
else
  info "已跳过。稍后可手动执行: mkfs.ext4 -L data -F ${DEV}6"
fi

echo
ok "还原完成。分区表如下："
sgdisk -p "$DEV" | sed -n '/^Number/,$p'
echo
echo "下一步：BIOS 里设 CSM/Legacy 开启、Secure Boot 关闭、SATA 设 AHCI，从这块盘启动。"
