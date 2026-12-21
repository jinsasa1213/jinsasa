#!/usr/bin/env bash
# Arch Linux 一鍵安裝腳本（依 SHORiN-KiWATA/Shorin-ArchLinux-Guide 手動安裝流程）
# 針對本機配置預先調整：
#   - CPU: Intel i5-13600K  -> intel-ucode、modprobe.blacklist=iTCO_wdt
#   - GPU: AMD Radeon RX 6800/6800XT/6900XT (Navi 21) -> 基礎階段安裝 linux-firmware
#     （桌面驅動請依指南後續安裝 mesa/vulkan-radeon 等）
#   - WiFi: Intel CNVi / LAN: Intel I225-V -> linux-firmware 已涵蓋
#   - 記憶體: 32GB -> 預設使用 ZRAM（不建 swapfile）；如需休眠再啟用 SWAPFILE
#   - 平台: x86_64 UEFI
#   - 時區: Asia/Taipei（已依使用者要求設定）
#
# ⚠️  警告：此腳本會分割/格式化目標磁碟，資料會永久遺失。
# 請務必在 archiso Live 環境執行，並確認 TARGET_DISK 正確。
#
# 用法：
#   1. 用 Arch ISO 開機（UEFI 模式）
#   2. 編輯下方「設定區」(TARGET_DISK / USERNAME / HOSTNAME)
#   3. bash install-arch.sh
#   4. 依提示在終端機輸入 root / 使用者密碼（不會回顯）

set -euo pipefail

############################
# 設定區（請務必修改）
############################
# 目標磁碟（會整顆清空）。使用 /dev/disk/by-id 穩定路徑，避免 nvme0n1/nvme1n1 開機順序互換。
# 目前預設為此機 Omarchy 所在碟：Predator SSD GM7000 2TB (PSBG53390401760)
TARGET_DISK="/dev/disk/by-id/nvme-Predator_SSD_GM7000_2TB_PSBG53390401760_1"
HOSTNAME="archlinux"           # 主機名稱
USERNAME="jinsasa1213"         # 一般使用者名稱
# 密碼將在執行時於終端機互動輸入（不在此處寫死）

# 時區（依要求：台北）
TIMEZONE="Asia/Taipei"

# 語系
LOCALE_GEN_1="en_US.UTF-8 UTF-8"
LOCALE_GEN_2="zh_TW.UTF-8 UTF-8"   # 台灣使用者加上 zh_TW
LANG_DEFAULT="en_US.UTF-8"          # 依指南建議系統語言用英文，避免 TTY 中文方塊字

# 鏡像（台灣建議 NCHC；也可改交大/淡江等）
MIRROR='https://free.nchc.org.tw/arch/$repo/os/$arch'
# 若想用 reflector 自動選鏡像，設為 true
USE_REFLECTOR=false
REFLECTOR_COUNTRIES="tw,us,jp"

# Swap（32G 記憶體：預設不做硬碟 swap，改用 zram；如需休眠再改為 true）
ENABLE_SWAPFILE=false
SWAPFILE_SIZE="20G"            # 需要休眠時可參考指南表格調整

# Btrfs 掛載選項
BTRFS_MOUNT_OPTS="compress=zstd"

# 核心與微碼（本機為 Intel i5-13600K）
UCODE_PKG="intel-ucode"
KERNEL_PKG="linux"

# EFI/GRUB
EFI_SIZE="1GiB"                # 指南示例 512MB；這裡給 1GiB 較保險
BOOTLOADER_ID="ARCH"

############################
# 基本檢查
############################
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info(){ echo -e "${GREEN}[INFO]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
err(){ echo -e "${RED}[ERR ]${NC} $*"; exit 1; }

[[ $EUID -eq 0 ]] || err "請以 root 執行（archiso 預設即 root）。"
[[ -d /sys/firmware/efi/efivars ]] || err "未偵測到 UEFI 啟動模式，請用 UEFI 模式開機。"
[[ -n "$TARGET_DISK" ]] || {
  echo "目前磁碟狀況："
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL
  err "請先編輯腳本頂部的 TARGET_DISK（例如 /dev/nvme0n1 或 /dev/sda）。"
}
[[ -b "$TARGET_DISK" ]] || err "找不到目標磁碟：$TARGET_DISK"

prompt_password() {
  local label="$1" p1 p2
  while true; do
    read -r -s -p "請輸入${label}密碼: " p1; echo >&2
    read -r -s -p "請再次輸入${label}密碼確認: " p2; echo >&2
    [[ -n "$p1" ]] || { echo "密碼不可為空，請重試。" >&2; continue; }
    [[ "$p1" == "$p2" ]] || { echo "兩次輸入不一致，請重試。" >&2; continue; }
    printf '%s' "$p1"
    return 0
  done
}

echo
info "請設定密碼（輸入時不會顯示）"
ROOT_PASSWORD="$(prompt_password " root ")"
USER_PASSWORD="$(prompt_password " 使用者 ${USERNAME} ")"

echo
echo "========== 安裝摘要 =========="
echo "  目標磁碟 : $TARGET_DISK"
echo "  主機名稱 : $HOSTNAME"
echo "  使用者   : $USERNAME"
echo "  時區     : $TIMEZONE"
echo "  語系     : $LOCALE_GEN_1, $LOCALE_GEN_2 (預設 $LANG_DEFAULT)"
echo "  核心/微碼: $KERNEL_PKG / $UCODE_PKG"
echo "  Swapfile : $ENABLE_SWAPFILE ($SWAPFILE_SIZE)"
echo "  檔案系統 : Btrfs (@, @home${ENABLE_SWAPFILE:+, @swap}) + ESP(/efi)"
echo "=============================="
echo
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL "$TARGET_DISK" || true
echo
read -r -p "確認要『清空並安裝』到 $TARGET_DISK ? 輸入 YES 繼續: " CONFIRM
[[ "$CONFIRM" == "YES" ]] || err "已取消。"

############################
# 1. Live 環境準備
############################
info "確認 NTP 時間同步"
timedatectl set-ntp true || true

info "設定鏡像源"
systemctl stop reflector.service 2>/dev/null || true
if $USE_REFLECTOR; then
  pacman -Sy --noconfirm reflector
  reflector -p https -a 12 -c "$REFLECTOR_COUNTRIES" --sort rate --save /etc/pacman.d/mirrorlist
else
  cat > /etc/pacman.d/mirrorlist <<EOF
Server = $MIRROR
EOF
fi
pacman -Syy

############################
# 2. 分割磁碟（GPT: EFI + ROOT）
############################
info "分割磁碟 $TARGET_DISK"
wipefs -af "$TARGET_DISK"
sgdisk -Zo "$TARGET_DISK"
sgdisk -n 1:0:+${EFI_SIZE} -t 1:ef00 -c 1:"EFI" "$TARGET_DISK"
sgdisk -n 2:0:0            -t 2:8300 -c 2:"ArchRoot" "$TARGET_DISK"
partprobe "$TARGET_DISK" || true
sleep 2

# 判斷分割名稱（by-id 路徑用 -partN；nvme/mmcblk/loop 用 pN；其餘用 N）
if [[ "$TARGET_DISK" == /dev/disk/by-id/* ]]; then
  PART_EFI="${TARGET_DISK}-part1"
  PART_ROOT="${TARGET_DISK}-part2"
elif [[ "$TARGET_DISK" =~ (nvme|mmcblk|loop) ]]; then
  PART_EFI="${TARGET_DISK}p1"
  PART_ROOT="${TARGET_DISK}p2"
else
  PART_EFI="${TARGET_DISK}1"
  PART_ROOT="${TARGET_DISK}2"
fi

# 等待 udev 建立分割節點（by-id symlink 可能稍晚出現）
for i in {1..10}; do
  [[ -b "$PART_EFI" && -b "$PART_ROOT" ]] && break
  sleep 1
  partprobe "$TARGET_DISK" 2>/dev/null || true
done
[[ -b "$PART_EFI" && -b "$PART_ROOT" ]] || err "分割建立失敗：$PART_EFI / $PART_ROOT 不存在"

############################
# 3. 格式化
############################
info "格式化 EFI 分割"
mkfs.fat -F 32 -n EFI "$PART_EFI"

info "格式化 Btrfs 根分割"
mkfs.btrfs -f -L ArchLinux "$PART_ROOT"

############################
# 4. 建立 Btrfs 子卷
############################
info "建立 Btrfs 子卷 (@, @home${ENABLE_SWAPFILE:+, @swap})"
mount -t btrfs "$PART_ROOT" /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
if $ENABLE_SWAPFILE; then
  btrfs subvolume create /mnt/@swap
fi
umount /mnt

############################
# 5. 掛載
############################
info "掛載子卷與 EFI"
mount -t btrfs -o "subvol=/@,${BTRFS_MOUNT_OPTS}" "$PART_ROOT" /mnt
mount --mkdir -t btrfs -o "subvol=/@home,${BTRFS_MOUNT_OPTS}" "$PART_ROOT" /mnt/home
if $ENABLE_SWAPFILE; then
  mount --mkdir -t btrfs -o "subvol=/@swap,${BTRFS_MOUNT_OPTS}" "$PART_ROOT" /mnt/swap
fi
mount --mkdir "$PART_EFI" /mnt/efi

############################
# 6. 安裝基礎系統
############################
info "安裝基礎套件（pacstrap）"
pacstrap -K /mnt base ${KERNEL_PKG} linux-firmware btrfs-progs \
  networkmanager vim sudo ${UCODE_PKG} base-devel git dosfstools

############################
# 7. 產生 fstab
############################
info "產生 fstab"
genfstab -U /mnt >> /mnt/etc/fstab

############################
# 8. Swapfile（可選）
############################
if $ENABLE_SWAPFILE; then
  info "建立 swapfile (${SWAPFILE_SIZE})"
  btrfs filesystem mkswapfile --size "$SWAPFILE_SIZE" --uuid clear /mnt/swap/swapfile
  swapon /mnt/swap/swapfile
  echo '/swap/swapfile none swap defaults 0 0' >> /mnt/etc/fstab
fi

############################
# 9. chroot 設定
############################
info "進入 chroot 進行系統設定"
arch-chroot /mnt env \
  TIMEZONE="$TIMEZONE" \
  LOCALE_GEN_1="$LOCALE_GEN_1" \
  LOCALE_GEN_2="$LOCALE_GEN_2" \
  LANG_DEFAULT="$LANG_DEFAULT" \
  HOSTNAME="$HOSTNAME" \
  ROOT_PASSWORD="$ROOT_PASSWORD" \
  USER_PASSWORD="$USER_PASSWORD" \
  USERNAME="$USERNAME" \
  BOOTLOADER_ID="$BOOTLOADER_ID" \
  /bin/bash <<'CHROOT'
set -euo pipefail
export LANG=C

echo "[CHROOT] 時區與硬體時鐘"
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
hwclock --systohc

echo "[CHROOT] 語系"
sed -i "s/^#\\(${LOCALE_GEN_1}\\)/\\1/" /etc/locale.gen
sed -i "s/^#\\(${LOCALE_GEN_2}\\)/\\1/" /etc/locale.gen
locale-gen
echo "LANG=${LANG_DEFAULT}" > /etc/locale.conf

echo "[CHROOT] 主機名稱與 hosts"
echo "${HOSTNAME}" > /etc/hostname
cat > /etc/hosts <<HOSTS
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
HOSTS

echo "[CHROOT] root 與一般使用者"
echo "root:${ROOT_PASSWORD}" | chpasswd
useradd -mG wheel "${USERNAME}"
echo "${USERNAME}:${USER_PASSWORD}" | chpasswd

echo "[CHROOT] sudo 權限（wheel）"
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

echo "[CHROOT] 設定預設編輯器"
echo 'EDITOR=vim' > /etc/environment

echo "[CHROOT] pacman 設定（multilib + color + parallel downloads）"
sed -i 's/^#Color/Color/' /etc/pacman.conf
sed -i 's/^#ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf
if grep -q "^#\\[multilib\\]" /etc/pacman.conf; then
  sed -i '/^#\[multilib\]/{N;s/^#\[multilib\]\n#Include/\[multilib\]\nInclude/}' /etc/pacman.conf
fi
pacman -Syy

echo "[CHROOT] 安裝 GRUB（UEFI, ESP 掛載於 /efi）"
pacman -S --noconfirm grub efibootmgr os-prober fuse3

# GRUB 設定（依指南：saved default、顯示 log、關閉 watchdog；Intel 用 iTCO_wdt）
sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
sed -i 's/^#GRUB_SAVEDEFAULT=.*/GRUB_SAVEDEFAULT=true/' /etc/default/grub
# 保留 loglevel，移除 quiet，加入 nowatchdog/blacklist/zswap.enabled=0
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=5 nowatchdog modprobe.blacklist=iTCO_wdt zswap.enabled=0"/' /etc/default/grub
# 允許 os-prober 偵測其他系統（雙系統可用）
sed -i 's/^#GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub

grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id="${BOOTLOADER_ID}"
# 回退啟動路徑（對可攜裝置/部分主機板較保險）
grub-install --target=x86_64-efi --efi-directory=/efi --removable --no-nvram || true

grub-mkconfig -o /boot/grub/grub.cfg
# 初始化 Btrfs 環境區塊（GRUB save-default 需要）
grub-set-default 0 || true
grub-editenv - list || true

echo "[CHROOT] ZRAM 設定"
pacman -S --noconfirm zram-generator
cat > /etc/systemd/zram-generator.conf <<'ZRAM'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
ZRAM

echo "[CHROOT] 啟用 NetworkManager"
systemctl enable NetworkManager

echo "[CHROOT] 完成 chroot 設定"
CHROOT

############################
# 10. 收尾
############################
info "同步並卸載"
sync
swapoff -a 2>/dev/null || true
umount -R /mnt

echo
info "安裝完成！"
echo "  - 時區: ${TIMEZONE}"
echo "  - 預設語系: ${LANG_DEFAULT}（已額外啟用 zh_TW.UTF-8）"
echo "  - 可執行 'reboot' 重新開機，並拔除安裝 USB"
echo "  - 開機後請先修改 root/${USERNAME} 密碼"
echo "  - 雙系統若未顯示 Windows，開機後執行: sudo os-prober && sudo grub-mkconfig -o /boot/grub/grub.cfg"
echo "  - 接著可依指南進行：桌面環境前準備 / 顯卡驅動 / 桌面環境安裝"
