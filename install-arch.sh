#!/usr/bin/env bash
# Arch Linux one-shot install script (based on SHORiN-KiWATA/Shorin-ArchLinux-Guide manual flow)
# Tailored for this machine:
#   - CPU: Intel i5-13600K  -> intel-ucode, modprobe.blacklist=iTCO_wdt
#   - GPU: AMD Radeon RX 6800/6800XT/6900XT (Navi 21) -> linux-firmware only at base stage
#     (install mesa/vulkan-radeon later per guide when setting up desktop)
#   - WiFi: Intel CNVi / LAN: Intel I225-V -> covered by linux-firmware
#   - RAM: 32GB -> ZRAM by default (no swapfile). Enable SWAPFILE if you need hibernation.
#   - Platform: x86_64 UEFI
#   - Timezone: Asia/Taipei (set as requested)
#
# WARNING: This script WILL WIPE the target disk. Data loss is permanent.
# Run in archiso Live environment (UEFI boot) only.
#
# Usage:
#   1. Boot Arch ISO (UEFI mode)
#   2. Edit the CONFIG section below (TARGET_DISK / USERNAME / HOSTNAME)
#   3. bash install-arch.sh
#   4. Enter root/user passwords when prompted (input hidden)

set -euo pipefail
export LANG=C.UTF-8

############################
# CONFIG (edit before running)
############################
# Target disk (WILL BE WIPED). Uses /dev/disk/by-id for stable naming (no nvme0/nvme1 swap).
# Default: this machine's Omarchy disk: Predator SSD GM7000 2TB (PSBG53390401760)
TARGET_DISK="/dev/disk/by-id/nvme-Predator_SSD_GM7000_2TB_PSBG53390401760_1"
HOSTNAME="archlinux"
USERNAME="jinsasa1213"
# Passwords are prompted at runtime (not stored here).

# Timezone (Taipei as requested)
TIMEZONE="Asia/Taipei"

# Locales
LOCALE_GEN_1="en_US.UTF-8 UTF-8"
LOCALE_GEN_2="zh_TW.UTF-8 UTF-8"
LANG_DEFAULT="en_US.UTF-8"   # keep system LANG English to avoid TTY mojibake

# Mirror (Taiwan NCHC). Change if needed.
MIRROR='https://free.nchc.org.tw/arch/$repo/os/$arch'
# Set to true to use reflector instead
USE_REFLECTOR=false
REFLECTOR_COUNTRIES="tw,us,jp"

# Swap (32GB RAM: ZRAM preferred; enable swapfile only if you need hibernation)
ENABLE_SWAPFILE=false
SWAPFILE_SIZE="20G"

# Btrfs mount options
BTRFS_MOUNT_OPTS="compress=zstd"

# Kernel / microcode (Intel i5-13600K)
UCODE_PKG="intel-ucode"
KERNEL_PKG="linux"

# EFI/GRUB
EFI_SIZE="1GiB"
BOOTLOADER_ID="ARCH"

############################
# Helpers
############################
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info(){ echo -e "${GREEN}[INFO]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
err(){ echo -e "${RED}[ERR ]${NC} $*"; exit 1; }

[[ $EUID -eq 0 ]] || err "Run as root (archiso default is root)."
[[ -d /sys/firmware/efi/efivars ]] || err "UEFI mode not detected. Boot the Arch ISO in UEFI mode."
[[ -n "$TARGET_DISK" ]] || {
  echo "Current disks:"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL
  err "Set TARGET_DISK at the top of the script (e.g. /dev/nvme0n1 or /dev/sda)."
}
[[ -b "$TARGET_DISK" ]] || err "Target disk not found: $TARGET_DISK"

prompt_password() {
  local label="$1" p1 p2
  while true; do
    read -r -s -p "Enter ${label} password: " p1; echo >&2
    read -r -s -p "Confirm ${label} password: " p2; echo >&2
    [[ -n "$p1" ]] || { echo "Password cannot be empty. Try again." >&2; continue; }
    [[ "$p1" == "$p2" ]] || { echo "Passwords do not match. Try again." >&2; continue; }
    printf '%s' "$p1"
    return 0
  done
}

echo
info "Set passwords (input will be hidden)"
ROOT_PASSWORD="$(prompt_password "root")"
USER_PASSWORD="$(prompt_password "user ${USERNAME}")"

echo
echo "========== Install Summary =========="
echo "  Target disk : $TARGET_DISK"
echo "  Hostname    : $HOSTNAME"
echo "  User        : $USERNAME"
echo "  Timezone    : $TIMEZONE"
echo "  Locales     : $LOCALE_GEN_1, $LOCALE_GEN_2 (LANG=$LANG_DEFAULT)"
echo "  Kernel/ucode: $KERNEL_PKG / $UCODE_PKG"
echo "  Swapfile    : $ENABLE_SWAPFILE ($SWAPFILE_SIZE)"
echo "  Filesystem  : Btrfs (@, @home${ENABLE_SWAPFILE:+, @swap}) + ESP(/efi)"
echo "====================================="
echo
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL "$TARGET_DISK" || true
echo
read -r -p "Type YES to ERASE and install to $TARGET_DISK: " CONFIRM
[[ "$CONFIRM" == "YES" ]] || err "Cancelled."

############################
# 1. Live environment prep
############################
info "Enable NTP"
timedatectl set-ntp true || true

info "Configure mirror"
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
# 2. Partition (GPT: EFI + ROOT)
############################
info "Partitioning $TARGET_DISK"
wipefs -af "$TARGET_DISK"
sgdisk -Zo "$TARGET_DISK"
sgdisk -n 1:0:+${EFI_SIZE} -t 1:ef00 -c 1:"EFI" "$TARGET_DISK"
sgdisk -n 2:0:0            -t 2:8300 -c 2:"ArchRoot" "$TARGET_DISK"
partprobe "$TARGET_DISK" || true
sleep 2

# Resolve partition node names (by-id uses -partN; nvme/mmcblk/loop use pN; others use N)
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

# Wait for udev to create partition nodes (by-id symlinks may appear late)
for i in {1..10}; do
  [[ -b "$PART_EFI" && -b "$PART_ROOT" ]] && break
  sleep 1
  partprobe "$TARGET_DISK" 2>/dev/null || true
done
[[ -b "$PART_EFI" && -b "$PART_ROOT" ]] || err "Partition nodes not found: $PART_EFI / $PART_ROOT"

############################
# 3. Format
############################
info "Format EFI partition"
mkfs.fat -F 32 -n EFI "$PART_EFI"

info "Format Btrfs root partition"
mkfs.btrfs -f -L ArchLinux "$PART_ROOT"

############################
# 4. Btrfs subvolumes
############################
info "Create Btrfs subvolumes (@, @home${ENABLE_SWAPFILE:+, @swap})"
mount -t btrfs "$PART_ROOT" /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
if $ENABLE_SWAPFILE; then
  btrfs subvolume create /mnt/@swap
fi
umount /mnt

############################
# 5. Mount
############################
info "Mount subvolumes and EFI"
mount -t btrfs -o "subvol=/@,${BTRFS_MOUNT_OPTS}" "$PART_ROOT" /mnt
mount --mkdir -t btrfs -o "subvol=/@home,${BTRFS_MOUNT_OPTS}" "$PART_ROOT" /mnt/home
if $ENABLE_SWAPFILE; then
  mount --mkdir -t btrfs -o "subvol=/@swap,${BTRFS_MOUNT_OPTS}" "$PART_ROOT" /mnt/swap
fi
mount --mkdir "$PART_EFI" /mnt/efi

############################
# 6. Install base system
############################
info "Install base packages (pacstrap)"
pacstrap -K /mnt base ${KERNEL_PKG} linux-firmware btrfs-progs \
  networkmanager vim sudo ${UCODE_PKG} base-devel git dosfstools

############################
# 7. fstab
############################
info "Generate fstab"
genfstab -U /mnt >> /mnt/etc/fstab

############################
# 8. Swapfile (optional)
############################
if $ENABLE_SWAPFILE; then
  info "Create swapfile (${SWAPFILE_SIZE})"
  btrfs filesystem mkswapfile --size "$SWAPFILE_SIZE" --uuid clear /mnt/swap/swapfile
  swapon /mnt/swap/swapfile
  echo '/swap/swapfile none swap defaults 0 0' >> /mnt/etc/fstab
fi

############################
# 9. Configure system (chroot)
############################
info "Configure system in chroot"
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

echo "[CHROOT] Timezone and clock"
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
hwclock --systohc

echo "[CHROOT] Locales"
sed -i "s/^#\\(${LOCALE_GEN_1}\\)/\\1/" /etc/locale.gen
sed -i "s/^#\\(${LOCALE_GEN_2}\\)/\\1/" /etc/locale.gen
locale-gen
echo "LANG=${LANG_DEFAULT}" > /etc/locale.conf

echo "[CHROOT] Hostname and hosts"
echo "${HOSTNAME}" > /etc/hostname
cat > /etc/hosts <<HOSTS
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
HOSTS

echo "[CHROOT] Root and user accounts"
echo "root:${ROOT_PASSWORD}" | chpasswd
useradd -mG wheel "${USERNAME}"
echo "${USERNAME}:${USER_PASSWORD}" | chpasswd

echo "[CHROOT] Sudo (wheel)"
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

echo "[CHROOT] Default editor"
echo 'EDITOR=vim' > /etc/environment

echo "[CHROOT] Pacman config (multilib + color + parallel downloads)"
sed -i 's/^#Color/Color/' /etc/pacman.conf
sed -i 's/^#ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf
if grep -q "^#\\[multilib\\]" /etc/pacman.conf; then
  sed -i '/^#\[multilib\]/{N;s/^#\[multilib\]\n#Include/\[multilib\]\nInclude/}' /etc/pacman.conf
fi
pacman -Syy

echo "[CHROOT] Install GRUB (UEFI, ESP mounted at /efi)"
pacman -S --noconfirm grub efibootmgr os-prober fuse3

# GRUB config (per guide: saved default, show logs, disable watchdog; Intel uses iTCO_wdt)
sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
sed -i 's/^#GRUB_SAVEDEFAULT=.*/GRUB_SAVEDEFAULT=true/' /etc/default/grub
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=5 nowatchdog modprobe.blacklist=iTCO_wdt zswap.enabled=0"/' /etc/default/grub
# Allow os-prober to detect other OSes (dual-boot)
sed -i 's/^#GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub

grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id="${BOOTLOADER_ID}"
# Fallback boot path (useful for removable media / some boards)
grub-install --target=x86_64-efi --efi-directory=/efi --removable --no-nvram || true

grub-mkconfig -o /boot/grub/grub.cfg
# Initialize Btrfs env block for GRUB save-default
grub-set-default 0 || true
grub-editenv - list || true

echo "[CHROOT] ZRAM"
pacman -S --noconfirm zram-generator
cat > /etc/systemd/zram-generator.conf <<'ZRAM'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
ZRAM

echo "[CHROOT] Enable NetworkManager"
systemctl enable NetworkManager

echo "[CHROOT] Chroot configuration done"
CHROOT

############################
# 10. Finish
############################
info "Sync and unmount"
sync
swapoff -a 2>/dev/null || true
umount -R /mnt

echo
info "Install complete!"
echo "  - Timezone : ${TIMEZONE}"
echo "  - LANG     : ${LANG_DEFAULT} (zh_TW.UTF-8 also generated)"
echo "  - Reboot and remove the USB:  reboot"
echo "  - After boot, change root/${USERNAME} passwords if needed"
echo "  - Dual-boot: if Windows not shown, run: sudo os-prober && sudo grub-mkconfig -o /boot/grub/grub.cfg"
echo "  - Next: follow the guide for desktop prep / GPU drivers / desktop environment"
