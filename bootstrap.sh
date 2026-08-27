#!/usr/bin/env bash
#
# Standalone Arch installer for lothlorien. Needs nothing but itself.
#
#   curl -fsSL https://saippua.github.io/arch-bootstrap/bootstrap.sh | bash -s -- /dev/nvme0n1
#
# Partitions the disk, pacstraps a base system, and configures it through a
# chroot script it generates on the fly. DESTRUCTIVE.
#
# Everything it needs is inlined below. The values in the CONFIG block are
# duplicated in config.sh over in the private saippua/arch-config repo, which
# setup.sh and verify.sh read after first boot; change both together. Any of
# them can be overridden from the environment:
#
#   curl -fsSL https://saippua.github.io/arch-bootstrap/bootstrap.sh | TARGET_HOSTNAME=rivendell bash -s -- /dev/sda

set -Eeuo pipefail

# ============================== CONFIG =====================================

TARGET_HOSTNAME="${TARGET_HOSTNAME:-lothlorien}"
TARGET_USER="${TARGET_USER:-localadmin}"

TIMEZONE="${TIMEZONE:-Europe/Helsinki}"
LOCALES=("en_US.UTF-8 UTF-8" "fi_FI.UTF-8 UTF-8")
LANG_DEFAULT="${LANG_DEFAULT:-en_US.UTF-8}"
LC_OVERRIDES=("LC_ADDRESS=fi_FI.UTF-8" "LC_IDENTIFICATION=fi_FI.UTF-8" "LC_MEASUREMENT=fi_FI.UTF-8" "LC_MONETARY=fi_FI.UTF-8" "LC_NAME=fi_FI.UTF-8" "LC_NUMERIC=fi_FI.UTF-8" "LC_PAPER=fi_FI.UTF-8" "LC_TELEPHONE=fi_FI.UTF-8" "LC_TIME=fi_FI.UTF-8")
# No altgr-intl console keymap exists; the TTY stays plain us.
CONSOLE_KEYMAP="${CONSOLE_KEYMAP:-us}"

UCODE="${UCODE:-intel-ucode}"           # or amd-ucode
ESP_SIZE="${ESP_SIZE:-1G}"
ROOT_FSTYPE="${ROOT_FSTYPE:-xfs}"
SWAPFILE_PATH="${SWAPFILE_PATH:-/swapfile}"
SWAPFILE_SIZE_MB="${SWAPFILE_SIZE_MB:-16384}"

# $TARGET_USER runs sudo with no password prompt.
SUDO_NOPASSWD="${SUDO_NOPASSWD:-true}"

BASE_PACKAGES=(
  base base-devel linux linux-firmware
  xfsprogs          # xfs_repair / xfs_growfs must exist on the installed system
  vim networkmanager sudo git
)

# ============================ end CONFIG ===================================

usage() {
  cat <<'USAGE'
Usage: bootstrap.sh /dev/DISK [flags]

  --skip-partition          /mnt and /mnt/boot are already mounted by hand
  --i-know-there-is-ntfs    allow a target disk that carries NTFS
  -h, --help                this text

Piped form:
  curl -fsSL https://saippua.github.io/arch-bootstrap/bootstrap.sh | bash -s -- /dev/nvme0n1
USAGE
}

_c()   { printf '\033[%sm' "$1"; }
log()  { printf '%s==>%s %s\n' "$(_c '1;34')" "$(_c 0)" "$*"; }
ok()   { printf '%s  ok%s %s\n' "$(_c '1;32')" "$(_c 0)" "$*"; }
warn() { printf '%swarn%s %s\n' "$(_c '1;33')" "$(_c 0)" "$*" >&2; }
die()  { printf '%serr %s %s\n' "$(_c '1;31')" "$(_c 0)" "$*" >&2; exit 1; }

# /dev/nvme0n1 -> /dev/nvme0n1p1 ; /dev/sda -> /dev/sda1
part_dev() {
  if [[ "$1" =~ (nvme|mmcblk|loop)[0-9]+ ]]; then printf '%sp%s' "$1" "$2"
  else printf '%s%s' "$1" "$2"; fi
}

# Under `curl | bash` stdin is the pipe, so reads and passwd would hit EOF.
# Probe first: a failed exec redirection kills a non-interactive shell outright.
if [[ ! -t 0 ]] && { : < /dev/tty; } 2>/dev/null; then exec < /dev/tty; fi

# --------------------------------- args ------------------------------------
ALLOW_NTFS=0 SKIP_PARTITION=0 DISK=""
for arg in "$@"; do
  case "$arg" in
    --skip-partition)       SKIP_PARTITION=1 ;;
    --i-know-there-is-ntfs) ALLOW_NTFS=1 ;;
    -h|--help)              usage; exit 0 ;;
    -*)                     die "unknown flag: $arg" ;;
    *) [[ -z "$DISK" ]] || die "give exactly one disk"; DISK="$arg" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "must run as root"
if [[ $SKIP_PARTITION -eq 0 ]]; then
  [[ -n "$DISK" ]] || { usage; die "no disk given"; }
else
  [[ -z "$DISK" ]] || die "--skip-partition takes no disk argument"
fi
for t in pacstrap genfstab arch-chroot sgdisk curl; do
  command -v "$t" >/dev/null || die "$t not found - are you on the Arch live ISO?"
done

# ------------------------------ 1. partition -------------------------------
if [[ $SKIP_PARTITION -eq 1 ]]; then
  warn "skipping partitioning"
else
  [[ -b "$DISK" ]] || die "$DISK is not a block device"
  [[ "$(lsblk -dno TYPE "$DISK")" == "disk" ]] || die "$DISK is not a whole disk"
  lsblk -no MOUNTPOINTS "$DISK" | grep -q '[^[:space:]]' \
    && die "$DISK has mounted partitions; unmount them first"
  grep -q "^${DISK}" /proc/swaps 2>/dev/null \
    && die "$DISK has active swap; run swapoff first"

  if lsblk -no FSTYPE "$DISK" | grep -qi ntfs; then
    [[ $ALLOW_NTFS -eq 1 ]] || {
      lsblk -o NAME,SIZE,FSTYPE,PARTTYPENAME "$DISK"
      die "$DISK contains NTFS. Refusing. Pass --i-know-there-is-ntfs if it really is the right disk."
    }
    warn "$DISK contains NTFS and you passed --i-know-there-is-ntfs"
  fi

  echo; lsblk -o NAME,SIZE,TYPE,FSTYPE,PARTTYPENAME,MOUNTPOINTS; echo
  warn "EVERYTHING ON $DISK WILL BE DESTROYED."
  read -r -p "Type exactly '$DISK' to continue: " answer
  [[ "$answer" == "$DISK" ]] || die "aborted (got '$answer')"

  ESP="$(part_dev "$DISK" 1)"; ROOT="$(part_dev "$DISK" 2)"

  log "Wiping $DISK"
  sgdisk --zap-all "$DISK"; wipefs -a "$DISK"

  log "Creating GPT partitions"
  sgdisk -n "1:0:+${ESP_SIZE}" -t 1:ef00 -c 1:"EFI System"       "$DISK"
  sgdisk -n "2:0:0"            -t 2:8300 -c 2:"Linux filesystem" "$DISK"
  partprobe "$DISK"; udevadm settle

  log "Formatting"
  mkfs.fat -F32 -n ESP "$ESP"
  case "$ROOT_FSTYPE" in
    xfs)  mkfs.xfs  -f -L root "$ROOT" ;;
    ext4) mkfs.ext4 -F -L root "$ROOT" ;;
    *)    die "unsupported ROOT_FSTYPE: $ROOT_FSTYPE" ;;
  esac

  log "Mounting"
  mount "$ROOT" /mnt
  mount --mkdir "$ESP" /mnt/boot
fi

mountpoint -q /mnt      || die "/mnt is not mounted"
mountpoint -q /mnt/boot || die "/mnt/boot is not mounted"

# ------------------------------ 2. base system -----------------------------
# A skewed clock makes pacstrap fail on package signature checks.
timedatectl set-ntp true 2>/dev/null || warn "could not enable NTP; check the clock if pacstrap fails"

log "pacstrap: ${BASE_PACKAGES[*]} $UCODE"
pacstrap -K /mnt "${BASE_PACKAGES[@]}" "$UCODE"

# dd, NOT fallocate: XFS hands fallocate unwritten extents and swapon then
# rejects the file for "having holes".
if [[ -e "/mnt${SWAPFILE_PATH}" ]]; then
  warn "/mnt${SWAPFILE_PATH} already exists, leaving it alone"
else
  log "Creating ${SWAPFILE_SIZE_MB}MiB swapfile with dd"
  dd if=/dev/zero of="/mnt${SWAPFILE_PATH}" bs=1M count="$SWAPFILE_SIZE_MB" status=progress
  chmod 0600 "/mnt${SWAPFILE_PATH}"
  mkswap "/mnt${SWAPFILE_PATH}"
fi
# Deliberately NOT swapon: active swap inside /mnt is what makes the closing
# `umount -R /mnt` fail with "target is busy".

log "Generating /etc/fstab"
genfstab -U /mnt >> /mnt/etc/fstab
# XFS has no boot-time fsck; force the root pass field to 0.
awk 'BEGIN{OFS="\t"} !/^[[:space:]]*#/ && NF==6 && $2=="/" {$6="0"} {print}' \
  /mnt/etc/fstab > /mnt/etc/fstab.new && mv /mnt/etc/fstab.new /mnt/etc/fstab
grep -qE "^${SWAPFILE_PATH}[[:space:]]" /mnt/etc/fstab \
  || printf '\n%s\tnone\tswap\tdefaults\t0 0\n' "$SWAPFILE_PATH" >> /mnt/etc/fstab
echo; cat /mnt/etc/fstab; echo

# ------------------------------ 3. system ----------------------------------
# Generated rather than copied, so this script stays a single file.
CHROOT_SCRIPT=/mnt/root/chroot-setup.sh
{
  echo '#!/usr/bin/env bash'
  echo 'set -Eeuo pipefail'
  printf 'TARGET_HOSTNAME=%q\nTARGET_USER=%q\nTIMEZONE=%q\nLANG_DEFAULT=%q\n' \
    "$TARGET_HOSTNAME" "$TARGET_USER" "$TIMEZONE" "$LANG_DEFAULT"
  printf 'CONSOLE_KEYMAP=%q\nUCODE=%q\nSUDO_NOPASSWD=%q\n' \
    "$CONSOLE_KEYMAP" "$UCODE" "$SUDO_NOPASSWD"
  declare -p LOCALES LC_OVERRIDES
  declare -f _c log ok warn die
  cat <<'CHROOT'

[[ -d /sys/firmware/efi ]] || warn "no EFI vars visible; systemd-boot install may fail"

log "Timezone -> $TIMEZONE"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc

log "Generating locales"
for l in "${LOCALES[@]}"; do
  grep -qxF "$l" /etc/locale.gen || printf '%s\n' "$l" >> /etc/locale.gen
done
locale-gen
{ printf 'LANG=%s\n' "$LANG_DEFAULT"
  for o in "${LC_OVERRIDES[@]}"; do printf '%s\n' "$o"; done
} > /etc/locale.conf

# sd-vconsole reads this at initramfs build time, so it must exist first.
printf 'KEYMAP=%s\n' "$CONSOLE_KEYMAP" > /etc/vconsole.conf

log "Hostname -> $TARGET_HOSTNAME"
printf '%s\n' "$TARGET_HOSTNAME" > /etc/hostname
cat > /etc/hosts <<HOSTS
# Static table lookup for hostnames.
# See hosts(5) for details.
127.0.0.1        localhost
::1              localhost
HOSTS

# systemd hooks, not the busybox default: sd-vconsole applies the console
# keymap early, microcode pulls in the ucode image.
HOOKS_LINE='HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole block filesystems fsck)'
log "Setting mkinitcpio HOOKS"
if grep -qE '^HOOKS=' /etc/mkinitcpio.conf; then
  sed -i "s|^HOOKS=.*|${HOOKS_LINE}|" /etc/mkinitcpio.conf
else
  printf '%s\n' "$HOOKS_LINE" >> /etc/mkinitcpio.conf
fi
mkinitcpio -P

log "Set the root password"
passwd
if id -u "$TARGET_USER" >/dev/null 2>&1; then
  ok "user $TARGET_USER already exists"
else
  log "Creating user $TARGET_USER (wheel)"
  useradd -m -G wheel -s /bin/bash "$TARGET_USER"
fi
log "Set the password for $TARGET_USER"
passwd "$TARGET_USER"

# Drop-ins instead of editing /etc/sudoers: pacman updates never conflict.
log "Granting sudo to wheel"
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
chmod 0440 /etc/sudoers.d/10-wheel
visudo -c -f /etc/sudoers.d/10-wheel >/dev/null || die "sudoers drop-in failed validation"

# sudoers.d is read in lexical order, so 20- overrides the 10- rule. sudo
# silently ignores any file in that directory whose name contains a dot.
NOPASSWD_FILE="/etc/sudoers.d/20-${TARGET_USER}-nopasswd"
[[ "$NOPASSWD_FILE" != *.* ]] || die "TARGET_USER contains a dot; sudo would ignore $NOPASSWD_FILE"
if [[ "$SUDO_NOPASSWD" == true ]]; then
  log "Granting passwordless sudo to $TARGET_USER"
  printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$TARGET_USER" > "$NOPASSWD_FILE"
  chmod 0440 "$NOPASSWD_FILE"
  visudo -c -f "$NOPASSWD_FILE" >/dev/null || die "sudoers drop-in failed validation"
else
  rm -f "$NOPASSWD_FILE"
fi

log "Installing systemd-boot"
bootctl install
ROOT_UUID="$(blkid -s UUID -o value "$(findmnt -no SOURCE /)")"
[[ -n "$ROOT_UUID" ]] || die "could not determine root UUID"
printf 'default arch.conf\ntimeout 3\n' > /boot/loader/loader.conf
cat > /boot/loader/entries/arch.conf <<ENTRY
title   Arch Linux
linux   /vmlinuz-linux
initrd  /${UCODE}.img
initrd  /initramfs-linux.img
options root=UUID=${ROOT_UUID} rw
ENTRY
echo; cat /boot/loader/entries/arch.conf; echo

log "Enabling NetworkManager"
systemctl enable NetworkManager
ok "chroot phase complete"
CHROOT
} > "$CHROOT_SCRIPT"
chmod +x "$CHROOT_SCRIPT"

log "Entering chroot"
arch-chroot /mnt /root/chroot-setup.sh
rm -f "$CHROOT_SCRIPT"

# --------------------------------- done ------------------------------------
log "Unmounting"
swapoff -a || true
umount -R /mnt

ok "Done. Reboot, remove the USB, log in as $TARGET_USER, then for the desktop:"
echo "    ssh-keygen -t ed25519                     # add ~/.ssh/id_ed25519.pub to GitHub"
echo "    git clone git@github.com:saippua/arch-config.git"
echo "    cd arch-config && ./setup.sh"
