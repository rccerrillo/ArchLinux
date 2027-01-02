#!/usr/bin/env bash
# =============================================================================
# arch-sb-install.sh
# Arch Linux install: LUKS2 (argon2id) + Btrfs subvolumes + systemd-boot,
# signed UKIs, Secure Boot (sbctl) and TPM2 auto-unlock (no passphrase at boot)
#
# Part 1 of 2, the Secure Boot counterpart of 01-arch-install.sh.
# Run from the Arch ISO as root, AFTER connecting to the network (iwctl).
# Covers: partition -> LUKS -> Btrfs -> pacstrap -> system config -> snapper
# -> signed UKIs + systemd-boot -> Secure Boot keys. Then run
# 02-post-install.sh as your user after first boot (KDE, NVIDIA driver,
# apps, virtualization, UFW, theme, bash setup).
#
#    * GPT: 1 GiB ESP (/efi) + LUKS2 root (argon2id)
#    * Btrfs subvolumes: @ @home @snapshots @log @pkg @swap @libvirt
#    * systemd-boot + signed Unified Kernel Images (linux + optional linux-lts)
#    * Secure Boot via sbctl (your own keys + Microsoft keys)
#    * TPM2 auto-unlock bound to PCR 7 (enrolled after first boot; see below)
#    * snapper + snap-pac (pre/post pacman snapshots + timeline), no GRUB needed
#    * zram for everyday swap + btrfs swapfile for hibernation
#    * IOMMU on (ready for 02's virtualization step)
#    * Intel or AMD: microcode and IOMMU options follow the CPU
#    * Graphics prompt: intel, amd, or nvidia (Intel/AMD + NVIDIA hybrid).
#      nvidia: the driver is left to 02 (step 14b); until then nouveau.runpm=0
#      keeps a laptop's shutdown from hanging, and 02 removes it with the driver
#
# Prompts are pre-filled; press Enter to accept. Defaults can also come from
# the environment, e.g.:  DISK=/dev/nvme0n1 HOST_NAME=xps bash arch-sb-install.sh
#
# BEFORE RUNNING: in the firmware setup, put Secure Boot into "Setup Mode"
# (often "Clear/Delete all Secure Boot keys"; leave Secure Boot itself OFF).
# If you skip this, the script still works and tells you how to enroll later.
#
# AFTER INSTALL:
#   1. Reboot, enable Secure Boot in firmware.
#   2. Boot, type the LUKS passphrase one last time, log in.
#   3. Run:  sudo tpm-enroll      (creates recovery key + TPM2/PCR7 slot)
#   4. Run:  ~/02-post-install.sh
#   5. Reboot. The disk unlocks automatically from now on.
#
# THIS WIPES THE TARGET DISK.
# =============================================================================
set -Eeuo pipefail

LOG=/tmp/arch-sb-install.log
exec > >(tee -a "$LOG") 2>&1

# ---------- helpers ----------------------------------------------------------
c_info=$'\e[1;36m'; c_ok=$'\e[1;32m'; c_warn=$'\e[1;33m'; c_err=$'\e[1;31m'; c_off=$'\e[0m'
info() { printf '%s==>%s %s\n' "$c_info" "$c_off" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$c_ok" "$c_off" "$*"; }
warn() { printf '%s  !%s %s\n' "$c_warn" "$c_off" "$*"; }
die()  { printf '%sERROR:%s %s\n' "$c_err" "$c_off" "$*" >&2; exit 1; }
trap 'printf "%sERROR:%s line %s: %s\n" "$c_err" "$c_off" "$LINENO" "$BASH_COMMAND" >&2' ERR

# ask "Prompt" "default" -> echoes answer
ask() {
  local prompt=$1 default=${2-} reply
  if [[ -n $default ]]; then
    read -rp "$prompt [$default]: " reply
    printf '%s' "${reply:-$default}"
  else
    while [[ -z ${reply-} ]]; do read -rp "$prompt: " reply; done
    printf '%s' "$reply"
  fi
}

# yesno "Prompt" y|n -> returns 0 for yes
yesno() {
  local prompt=$1 default=$2 reply hint
  [[ $default == y ]] && hint="Y/n" || hint="y/N"
  read -rp "$prompt [$hint]: " reply
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

# yn_default VALUE -> y|n  (turns an env value like yes/no into a yesno default)
yn_default() { [[ ${1,,} == y* ]] && echo y || echo n; }

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")

# ---------- fixed layout -----------------------------------------------------
ESP_SIZE="${ESP_SIZE:-1G}"
MAPPER="root"                 # /dev/mapper/root (used by cmdline + snap-rollback)
BTRFS_LABEL="arch"
BTRFS_OPTS="noatime,compress=zstd:1"
KEYMAP="${KEYMAP:-us}"
MNT=/mnt

# =============================================================================
# 0. Pre-flight checks
# =============================================================================
info "Pre-flight checks"
[[ $EUID -eq 0 ]] || die "Run as root from the Arch ISO."
[[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode."
[[ $(cat /sys/firmware/efi/fw_platform_size 2>/dev/null) == 64 ]] \
  || die "64-bit UEFI required for systemd-boot/UKI."
ok "UEFI mode (64-bit)"
findmnt "$MNT" >/dev/null 2>&1 && die "$MNT is already mounted. Run: umount -R $MNT"
[[ -e /dev/mapper/$MAPPER ]] && die "/dev/mapper/$MAPPER already open. Run: cryptsetup close $MAPPER"
ping -c 1 -W 3 archlinux.org >/dev/null 2>&1 \
  || die "No network. Connect first: iwctl -> station wlan0 connect \"SSID\""
ok "Network up"
if [[ -e /dev/tpmrm0 ]]; then
  ok "TPM2 device found"
else
  warn "No TPM2 device found (/dev/tpmrm0). Install continues, but auto-unlock won't be possible."
fi
setfont ter-128b 2>/dev/null || true
timedatectl set-ntp true
ok "Clock sync enabled"

# =============================================================================
# 1. Gather settings
# =============================================================================
info "Available disks:"
lsblk -dpno NAME,SIZE,MODEL | grep -Ev 'loop|sr[0-9]|zram' || true
echo
DISK=$(ask "Target disk (full path)" "${DISK:-/dev/nvme0n1}")
[[ -b $DISK ]] || die "$DISK is not a block device."
[[ $DISK =~ (nvme|mmcblk|loop) ]] && PART_PREFIX="${DISK}p" || PART_PREFIX="$DISK"
ESP_PART="${PART_PREFIX}1"
LUKS_PART="${PART_PREFIX}2"

HOST_NAME=$(ask "Hostname" "${HOST_NAME:-vvg-nb-arch}")
USERNAME=$(ask "Username" "${USERNAME:-robert}")
[[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ ]] || die "Invalid username: $USERNAME"
TIMEZONE=$(ask "Timezone" "${TIMEZONE:-America/Phoenix}")
[[ -f /usr/share/zoneinfo/$TIMEZONE ]] || die "Unknown timezone: $TIMEZONE"
LOCALE=$(ask "Locale" "${LOCALE:-en_US.UTF-8}")
grep -q "^#\?${LOCALE} " /etc/locale.gen || die "Locale $LOCALE not found in /etc/locale.gen"

if grep -q GenuineIntel /proc/cpuinfo; then UCODE_DEFAULT=intel-ucode
elif grep -q AuthenticAMD /proc/cpuinfo; then UCODE_DEFAULT=amd-ucode
else UCODE_DEFAULT=intel-ucode; fi
UCODE=$(ask "CPU microcode package" "${UCODE:-$UCODE_DEFAULT}")
[[ $UCODE == intel-ucode || $UCODE == amd-ucode ]] || die "Use intel-ucode or amd-ucode."

RAM_GB=$(awk '/MemTotal/ {printf "%d", ($2/1048576)+0.999}' /proc/meminfo)
SWAP_GB=$(ask "Hibernation swapfile size in GiB (RAM is ${RAM_GB})" "${SWAP_GB:-$RAM_GB}")
[[ $SWAP_GB =~ ^[0-9]+$ && $SWAP_GB -gt 0 ]] || die "Swap size must be a whole number of GiB."

INSTALL_LTS=n
yesno "Install linux-lts as a fallback kernel (second UKI)?" "$(yn_default "${INSTALL_LTS_DEFAULT:-yes}")" && INSTALL_LTS=y

TPM_PIN=n
yesno "Require a PIN with the TPM unlock (no = fully automatic unlock)?" "$(yn_default "${TPM_PIN_DEFAULT:-no}")" && TPM_PIN=y

echo
SOF_FIX=n
if [[ $UCODE == intel-ucode ]]; then   # Intel-only fix, so AMD isn't asked
  warn "SOF audio fix (dsp_driver=3) is for Intel Core Ultra / SoundWire laptops"
  warn "where only HDMI audio appears. Do NOT enable it on older Intel machines."
  yesno "Apply SOF audio fix?" n && SOF_FIX=y
fi

# ---------- hardware facts (no questions) ------------------------------------
NV_GPU=$(lspci -d 10de::03xx 2>/dev/null || true)
IS_LAPTOP=n
case $(cat /sys/class/dmi/id/chassis_type 2>/dev/null) in 8|9|10|11|14|30|31|32) IS_LAPTOP=y ;; esac
compgen -G '/sys/class/power_supply/BAT*' >/dev/null && IS_LAPTOP=y
PRODUCT=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)

# ---------- graphics ---------------------------------------------------------
if [[ $UCODE == amd-ucode ]]; then IGPU=amd; CPU_NAME=AMD; else IGPU=intel; CPU_NAME=Intel; fi
echo
if [[ -n $NV_GPU ]]; then
  info "NVIDIA GPU detected:"; echo "$NV_GPU"
  GPU_DEFAULT=nvidia
  [[ $IS_LAPTOP == n ]] && warn "Desktop: pick '$IGPU' if this card will be passed through to a VM."
else
  info "No NVIDIA GPU detected."
  GPU_DEFAULT=$IGPU
fi
echo "  intel  = Intel graphics only"
echo "  amd    = AMD Radeon graphics only (Vulkan + VA-API from 02 step 14c)"
echo "  nvidia = $CPU_NAME + NVIDIA hybrid (boot-safe kernel entries now,"
echo "           driver from 02-post-install.sh step 14b)"
GPU=$(ask "Graphics (intel/amd/nvidia)" "${GPU:-$GPU_DEFAULT}")
GPU=${GPU,,}
[[ $GPU == intel || $GPU == amd || $GPU == nvidia ]] || die "Use intel, amd or nvidia."
if [[ $GPU == nvidia && -z $NV_GPU ]]; then
  warn "No NVIDIA card is visible; the NVIDIA entries will be skipped."
  GPU=$IGPU
fi
if [[ $GPU != nvidia && -n $NV_GPU && $IS_LAPTOP == y ]]; then
  warn "'$GPU' on an NVIDIA laptop: nouveau may hang shutdown until the dGPU is handled."
fi

case $GPU in
  nvidia)
    NV_SUMMARY="$CPU_NAME + NVIDIA (driver via 02 step 14b)"
    [[ $IS_LAPTOP == y ]] && NV_SUMMARY+=", nouveau.runpm=0 until then" ;;
  amd) NV_SUMMARY="AMD only" ;;
  *)   NV_SUMMARY="Intel only" ;;
esac

# ---------- LUKS passphrase (read once) --------------------------------------
echo
warn "You type this passphrase only until 'sudo tpm-enroll' is run; keep it as the fallback."
while true; do
  read -rsp "LUKS passphrase: " LUKS_PASS; echo
  read -rsp "Confirm passphrase: " LUKS_PASS2; echo
  [[ -n $LUKS_PASS ]] || { warn "Passphrase cannot be empty."; continue; }
  [[ $LUKS_PASS == "$LUKS_PASS2" ]] && break
  warn "Passphrases do not match. Try again."
done
unset LUKS_PASS2

# ---------- confirm ----------------------------------------------------------
echo
info "Summary"
cat <<EOF
  Disk:        $DISK  (ESP $ESP_PART = $ESP_SIZE FAT32, LUKS $LUKS_PART = rest)
  Hostname:    $HOST_NAME
  User:        $USERNAME (wheel / sudo)
  Timezone:    $TIMEZONE
  Locale:      $LOCALE   Keymap: $KEYMAP
  Microcode:   $UCODE
  Kernels:     linux$( [[ $INSTALL_LTS == y ]] && echo " + linux-lts" )  (signed UKIs, systemd-boot)
  Swap:        ${SWAP_GB} GiB swapfile (hibernation) + zram
  TPM unlock:  PCR 7, PIN: $TPM_PIN
  SOF fix:     $SOF_FIX
  Graphics:    $NV_SUMMARY
  Mount opts:  $BTRFS_OPTS
EOF
lsblk "$DISK"
echo
warn "ALL DATA ON $DISK WILL BE DESTROYED."
CONFIRM=$(ask "Type the disk path again to confirm")
[[ $CONFIRM == "$DISK" ]] || die "Confirmation did not match. Nothing was changed."

# =============================================================================
# 2. Partition
# =============================================================================
info "Partitioning $DISK"
wipefs -af "$DISK"
sgdisk --zap-all "$DISK"
sgdisk -n1:0:+"$ESP_SIZE" -t1:ef00 -c1:ESP \
       -n2:0:0            -t2:8304 -c2:cryptroot "$DISK"
partprobe "$DISK"; udevadm settle; sleep 1
mkfs.fat -F32 -n ESP "$ESP_PART"
ok "Partitions created"

# =============================================================================
# 3. LUKS2 (argon2id; systemd-boot doesn't unlock, the initramfs does)
# =============================================================================
info "Encrypting $LUKS_PART (LUKS2, argon2id)"
printf '%s' "$LUKS_PASS" | cryptsetup luksFormat --type luks2 --pbkdf argon2id \
  --label cryptroot --batch-mode --key-file=- "$LUKS_PART"
printf '%s' "$LUKS_PASS" | cryptsetup open --allow-discards --persistent \
  --key-file=- "$LUKS_PART" "$MAPPER"
unset LUKS_PASS
LUKS_UUID=$(cryptsetup luksUUID "$LUKS_PART")
ok "LUKS2 container open as /dev/mapper/$MAPPER"

# =============================================================================
# 4. Btrfs + subvolumes
# =============================================================================
info "Creating Btrfs and subvolumes"
mkfs.btrfs -f -L "$BTRFS_LABEL" "/dev/mapper/$MAPPER"
mount "/dev/mapper/$MAPPER" "$MNT"
SUBVOLS=(@ @home @snapshots @log @pkg @swap @libvirt)
for sv in "${SUBVOLS[@]}"; do btrfs subvolume create "$MNT/$sv"; done
umount "$MNT"
ok "Subvolumes created"

# =============================================================================
# 5. Mount everything
# =============================================================================
info "Mounting subvolumes"
mount -o "$BTRFS_OPTS,subvol=@" "/dev/mapper/$MAPPER" "$MNT"
mkdir -p "$MNT"/{efi,home,.snapshots,var/log,var/cache/pacman/pkg,swap,var/lib/libvirt/images}
mount -o "$BTRFS_OPTS,subvol=@home"      "/dev/mapper/$MAPPER" "$MNT/home"
mount -o "$BTRFS_OPTS,subvol=@snapshots" "/dev/mapper/$MAPPER" "$MNT/.snapshots"
mount -o "$BTRFS_OPTS,subvol=@log"       "/dev/mapper/$MAPPER" "$MNT/var/log"
mount -o "$BTRFS_OPTS,subvol=@pkg"       "/dev/mapper/$MAPPER" "$MNT/var/cache/pacman/pkg"
mount -o "noatime,subvol=@swap"          "/dev/mapper/$MAPPER" "$MNT/swap"
# VM disk images: own subvolume (not in root snapshots), copy-on-write disabled
mount -o "noatime,subvol=@libvirt"       "/dev/mapper/$MAPPER" "$MNT/var/lib/libvirt/images"
chattr +C "$MNT/var/lib/libvirt/images"
mount -o umask=0077 "$ESP_PART" "$MNT/efi"
expected=$(( ${#SUBVOLS[@]} + 1 ))   # subvols (incl. @) + efi
actual=$(findmnt -R -n -o TARGET "$MNT" | wc -l)
[[ $actual -eq $expected ]] || { findmnt -R "$MNT"; die "Expected $expected mounts under $MNT, found $actual."; }
ok "All $actual mounts in place"

# Nested subvolume so snapper can snapshot /home separately
btrfs subvolume create "$MNT/home/.snapshots"

info "Creating ${SWAP_GB} GiB swapfile for hibernation"
btrfs filesystem mkswapfile --size "${SWAP_GB}g" --uuid clear "$MNT/swap/swapfile"
RESUME_OFFSET=$(btrfs inspect-internal map-swapfile -r "$MNT/swap/swapfile")
ok "Swapfile created (resume_offset=$RESUME_OFFSET)"

# =============================================================================
# 6. pacstrap + fstab
# =============================================================================
info "Refreshing ISO keyring"
pacman -Sy --noconfirm --needed archlinux-keyring

info "Installing base system (pacstrap)"
PACKAGES=(
  base base-devel linux linux-firmware btrfs-progs cryptsetup dosfstools "$UCODE"
  efibootmgr sbctl tpm2-tss tpm2-tools snapper snap-pac zram-generator
  networkmanager sudo vim nano git terminus-font fwupd pciutils usbutils
  sof-firmware alsa-firmware alsa-ucm-conf alsa-utils
  pipewire pipewire-alsa pipewire-pulse pipewire-jack wireplumber
)
[[ $INSTALL_LTS == y ]] && PACKAGES+=(linux-lts)
pacstrap -K "$MNT" "${PACKAGES[@]}"

genfstab -U "$MNT" >> "$MNT/etc/fstab"
# Drop subvolid= so a rolled-back @ (new subvolid) still mounts by name
sed -i 's/,subvolid=[0-9]*//; s/subvolid=[0-9]*,//' "$MNT/etc/fstab"
echo "/swap/swapfile  none  swap  defaults,pri=0  0 0" >> "$MNT/etc/fstab"
ok "fstab written (subvolid removed for snapper rollbacks)"

# =============================================================================
# 7. System configuration
# =============================================================================
info "Configuring system"
arch-chroot "$MNT" ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
arch-chroot "$MNT" hwclock --systohc
sed -i "/^#${LOCALE} /s/^#//" "$MNT/etc/locale.gen"
arch-chroot "$MNT" locale-gen
echo "LANG=$LOCALE" > "$MNT/etc/locale.conf"
printf 'KEYMAP=%s\nFONT=ter-128b\n' "$KEYMAP" > "$MNT/etc/vconsole.conf"
echo "$HOST_NAME" > "$MNT/etc/hostname"
cat > "$MNT/etc/hosts" <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST_NAME.localdomain $HOST_NAME
EOF

arch-chroot "$MNT" useradd -m -G wheel -s /bin/bash "$USERNAME"
echo '%wheel ALL=(ALL:ALL) ALL' > "$MNT/etc/sudoers.d/10-wheel"
chmod 440 "$MNT/etc/sudoers.d/10-wheel"
arch-chroot "$MNT" visudo -c >/dev/null || die "sudoers syntax check failed."

info "Set the ROOT password"
until arch-chroot "$MNT" passwd; do warn "Try again."; done
info "Set the password for $USERNAME"
until arch-chroot "$MNT" passwd "$USERNAME"; do warn "Try again."; done

# zram for normal swapping (higher priority than the hibernation swapfile)
cat > "$MNT/etc/systemd/zram-generator.conf" <<'EOF'
[zram0]
zram-size = min(ram / 2, 8192)
compression-algorithm = zstd
swap-priority = 100
EOF

if [[ $SOF_FIX == y ]]; then
  echo "options snd-intel-dspcfg dsp_driver=3" > "$MNT/etc/modprobe.d/sof.conf"
  ok "SOF audio driver forced"
fi

# ---------- Dell Precision 5540: SD card reader blocks sleep ----------
# With the lid shut, this laptop's Realtek SD reader (mmc0) keeps raising wake
# events, so every suspend aborts ("PM: active wakeup source: mmc0") and the
# desktop retries every ~13 s, running hot. Keep the reader's driver off.
# The SD slot stops working; to use it until the next reboot:
#   sudo modprobe rtsx_pci_sdmmc
if grep -qi 'Precision 5540' <<<"$PRODUCT"; then
  mkdir -p "$MNT/etc/modprobe.d"
  echo 'blacklist rtsx_pci_sdmmc' > "$MNT/etc/modprobe.d/no-sdcard-reader.conf"
  ok "$PRODUCT: SD card reader disabled (it blocks sleep with the lid closed)"
fi

# ---------- NVIDIA (driver itself comes from 02 step 14b) --------------------
NOUVEAU_NORUNPM=n
if [[ $GPU == nvidia ]]; then
  # Dell Precision 5540 / XPS 15 7590 (same board): the dGPU doesn't come back
  # from D3cold, hanging shutdown and resume under ANY driver (nouveau too).
  # Keep it out of D3cold from the first boot; it still idles in D3hot.
  if grep -qiE 'Precision 5540|XPS 15 7590' <<<"$PRODUCT"; then
    mkdir -p "$MNT/etc/udev/rules.d"
    echo 'ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030[02]00", ATTR{d3cold_allowed}="0"' \
      > "$MNT/etc/udev/rules.d/81-nvidia-no-d3cold.rules"
    ok "$PRODUCT: dGPU kept out of D3cold"
  fi
  # Laptop: nouveau can't wake a powered-off dGPU, so shutdown hangs for
  # minutes. Keep it powered until 02 installs nvidia-open (which removes this).
  [[ $IS_LAPTOP == y ]] && NOUVEAU_NORUNPM=y
fi
ok "System configured"

# =============================================================================
# 8. Kernel command line, mkinitcpio, UKI presets
# =============================================================================
info "Configuring kernel command line and mkinitcpio"
CMDLINE="rd.luks.name=$LUKS_UUID=$MAPPER rd.luks.options=tpm2-device=auto,discard root=/dev/mapper/$MAPPER rootfstype=btrfs rootflags=subvol=@ rw resume=/dev/mapper/$MAPPER resume_offset=$RESUME_OFFSET zswap.enabled=0"
# IOMMU on for 02's virtualization step (harmless if you never run VMs)
if [[ $UCODE == intel-ucode ]]; then CMDLINE+=" intel_iommu=on iommu=pt"; else CMDLINE+=" iommu=pt"; fi
[[ $NOUVEAU_NORUNPM == y ]] && CMDLINE+=" nouveau.runpm=0"
CMDLINE+=" quiet loglevel=3"
echo "$CMDLINE" > "$MNT/etc/kernel/cmdline"

# systemd-based initramfs with sd-encrypt (handles TPM2, passphrase, resume).
# 'kms' stays for now; 02 step 14b drops it when the NVIDIA driver goes in.
mkdir -p "$MNT/etc/mkinitcpio.conf.d"
echo "HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems)" \
  > "$MNT/etc/mkinitcpio.conf.d/10-encrypt-uki.conf"

write_preset() {   # write_preset <pkgbase> <uki-name>
  cat > "$MNT/etc/mkinitcpio.d/$1.preset" <<EOF
# mkinitcpio preset for '$1' — builds a UKI only (signed by sbctl's post hook)
ALL_kver="/boot/vmlinuz-$1"
PRESETS=('default')
default_uki="/efi/EFI/Linux/$2.efi"
EOF
}
mkdir -p "$MNT/efi/EFI/Linux"
write_preset linux arch-linux
[[ $INSTALL_LTS == y ]] && write_preset linux-lts arch-linux-lts
ok "cmdline, hooks and UKI presets written"

# =============================================================================
# 9. Snapper (root + home), no GRUB needed
# =============================================================================
info "Configuring snapper"
TEMPLATE="$MNT/usr/share/snapper/config-templates/default"
install -Dm640 "$TEMPLATE" "$MNT/etc/snapper/configs/root"
install -Dm640 "$TEMPLATE" "$MNT/etc/snapper/configs/home"
set_snap() {  # set_snap <config> KEY VALUE
  sed -i "s|^$2=.*|$2=\"$3\"|" "$MNT/etc/snapper/configs/$1"
}
for c in root home; do
  set_snap "$c" ALLOW_GROUPS wheel
  set_snap "$c" SYNC_ACL yes
  set_snap "$c" TIMELINE_CREATE yes
  set_snap "$c" TIMELINE_CLEANUP yes
  set_snap "$c" TIMELINE_LIMIT_HOURLY 5
  set_snap "$c" TIMELINE_LIMIT_DAILY 7
  set_snap "$c" TIMELINE_LIMIT_WEEKLY 2
  set_snap "$c" TIMELINE_LIMIT_MONTHLY 0
  set_snap "$c" TIMELINE_LIMIT_YEARLY 0
done
set_snap root SUBVOLUME /
set_snap root NUMBER_LIMIT 15          # snap-pac pre/post pairs
set_snap home SUBVOLUME /home
echo 'SNAPPER_CONFIGS="root home"' > "$MNT/etc/conf.d/snapper"
chmod 750 "$MNT/.snapshots" "$MNT/home/.snapshots"
ok "Snapper root + home configs written"

# =============================================================================
# 10. Helper scripts + signing hook
# =============================================================================
info "Installing helper scripts (tpm-enroll, snap-rollback)"
mkdir -p "$MNT/etc/pacman.d/hooks"
cat > "$MNT/etc/pacman.d/hooks/95-systemd-boot-sign.hook" <<'EOF'
[Trigger]
Type = Package
Operation = Install
Operation = Upgrade
Target = systemd

[Action]
Description = Signing systemd-boot and updating the ESP copy...
When = PostTransaction
Depends = sbctl
Exec = /bin/sh -c 'sbctl sign -s -o /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed /usr/lib/systemd/boot/efi/systemd-bootx64.efi && bootctl update --graceful; sbctl sign-all'
EOF

TPM_PIN_CONF=no; [[ $TPM_PIN == y ]] && TPM_PIN_CONF=yes
cat > "$MNT/etc/arch-sb.conf" <<EOF
LUKS_UUID=$LUKS_UUID
TPM_PIN=$TPM_PIN_CONF
EOF

cat > "$MNT/usr/local/bin/tpm-enroll" <<'EOF'
#!/usr/bin/env bash
# Enroll a recovery key and a TPM2 (PCR 7) key slot. Run after Secure Boot is ON.
# Re-run any time auto-unlock stops working (e.g. after a firmware dbx update).
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
source /etc/arch-sb.conf
DEV="/dev/disk/by-uuid/$LUKS_UUID"

if ! sbctl status --json | grep -Eq '"secure_boot": *true'; then
  echo "Secure Boot is NOT enabled. Enable it in firmware first, then re-run." >&2
  sbctl status; exit 1
fi
sbctl verify || true

if ! systemd-cryptenroll "$DEV" 2>/dev/null | grep -q recovery; then
  echo; echo ">>> Generating a RECOVERY KEY. Store it in your password manager NOW."
  systemd-cryptenroll --recovery-key "$DEV"
  read -rp "Press Enter once the recovery key is saved..."
fi

PIN_OPT=()
[[ ${TPM_PIN:-no} == yes ]] && PIN_OPT=(--tpm2-with-pin=yes)

echo; echo ">>> Enrolling TPM2 bound to PCR 7 (enter the LUKS passphrase when asked)"
systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 "${PIN_OPT[@]}" "$DEV"
echo; systemd-cryptenroll "$DEV"
echo; echo "Done. Reboot to test automatic unlock."
EOF

cat > "$MNT/usr/local/bin/snap-rollback" <<'EOF'
#!/usr/bin/env bash
# Roll the root subvolume back to a snapper snapshot, without GRUB.
#   snap-rollback <number>     (list with: snapper -c root list)
# Current root is kept as @old-<timestamp>. UKIs are rebuilt from the restored
# root so the kernel in the UKI matches the restored /usr/lib/modules.
set -euo pipefail
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"
N="${1:?usage: snap-rollback <snapshot number>  (see: snapper -c root list)}"
DEV=/dev/mapper/root
TOP=$(mktemp -d); NEW=$(mktemp -d)
cleanup() { umount -R "$NEW" 2>/dev/null || true; umount "$TOP" 2>/dev/null || true; rmdir "$TOP" "$NEW" 2>/dev/null || true; }
trap cleanup EXIT

mount -o subvolid=5 "$DEV" "$TOP"
SRC="$TOP/@snapshots/$N/snapshot"
[[ -d $SRC ]] || { echo "Snapshot $N not found." >&2; exit 1; }
grep -m1 -o '<description>.*</description>' "$TOP/@snapshots/$N/info.xml" || true
read -rp "Roll back root to snapshot $N? [y/N] " a; [[ $a == [yY] ]] || exit 1

STAMP=$(date +%Y%m%d-%H%M%S)
mv "$TOP/@" "$TOP/@old-$STAMP"
btrfs subvolume snapshot "$SRC" "$TOP/@"

echo ">>> Rebuilding and signing UKIs from the restored root"
mount -o subvol=@ "$DEV" "$NEW"
mount --bind /efi "$NEW/efi"
arch-chroot "$NEW" sh -c 'mkinitcpio -P && sbctl sign-all'

echo
echo "Rolled back. Reboot now."
echo "Old root kept as @old-$STAMP. To delete it later:"
echo "  sudo mount -o subvolid=5 $DEV /mnt && sudo btrfs subvolume list -o /mnt/@old-$STAMP"
echo "  (delete any nested subvolumes listed, then) sudo btrfs subvolume delete /mnt/@old-$STAMP"
EOF
chmod 755 "$MNT/usr/local/bin/tpm-enroll" "$MNT/usr/local/bin/snap-rollback"
ok "Helpers installed"

# =============================================================================
# 11. Secure Boot keys, systemd-boot, signed UKIs, services
# =============================================================================
info "Creating Secure Boot keys and installing systemd-boot"
arch-chroot "$MNT" bash -euo pipefail <<'CHROOT'
sbctl create-keys
sbctl sign -s -o /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed \
                 /usr/lib/systemd/boot/efi/systemd-bootx64.efi
bootctl install --esp-path=/efi

cat > /efi/loader/loader.conf <<'EOF'
default arch-linux.efi
timeout 3
console-mode max
editor no
EOF

# Build UKIs (sbctl's initcpio post hook signs them), drop old initramfs images
mkinitcpio -P
rm -f /boot/initramfs-*.img
for f in /efi/EFI/Linux/*.efi /efi/EFI/BOOT/BOOTX64.EFI /efi/EFI/systemd/systemd-bootx64.efi; do
  [[ -f $f ]] && sbctl sign -s "$f"
done
sbctl verify || true

systemctl enable NetworkManager systemd-timesyncd systemd-boot-update \
  snapper-timeline.timer snapper-cleanup.timer
CHROOT
[[ -f $MNT/efi/EFI/Linux/arch-linux.efi ]] || die "UKI was not built: $MNT/efi/EFI/Linux/arch-linux.efi"
ok "systemd-boot installed; UKIs built and signed"

SB_ENROLLED=n
if grep -Eq '"setup_mode": *true' <<<"$(arch-chroot "$MNT" sbctl status --json)"; then
  info "Firmware is in Setup Mode: enrolling keys (with Microsoft keys)"
  arch-chroot "$MNT" sbctl enroll-keys -m && SB_ENROLLED=y
  [[ $SB_ENROLLED == y ]] && ok "Secure Boot keys enrolled"
else
  warn "Firmware is NOT in Setup Mode; keys not enrolled yet (see next steps)."
fi

# Baseline snapshot of the fresh install
arch-chroot "$MNT" snapper --no-dbus -c root create -d "fresh install" || true

# =============================================================================
# Hand off post-install script
# =============================================================================
if [[ -f $SCRIPT_DIR/02-post-install.sh ]]; then
  install -Dm755 "$SCRIPT_DIR/02-post-install.sh" "$MNT/home/$USERNAME/02-post-install.sh"
  arch-chroot "$MNT" chown "$USERNAME:$USERNAME" "/home/$USERNAME/02-post-install.sh"
  ok "Copied 02-post-install.sh to /home/$USERNAME"
  if [[ -f $SCRIPT_DIR/wifi-sleep-fix.sh ]]; then   # optional step in the post-install
    install -m 0755 "$SCRIPT_DIR/wifi-sleep-fix.sh" "$MNT/home/$USERNAME/wifi-sleep-fix.sh"
    arch-chroot "$MNT" chown "$USERNAME:$USERNAME" "/home/$USERNAME/wifi-sleep-fix.sh"
  fi
else
  warn "02-post-install.sh not found next to this script; clone the repo after first boot."
fi

# =============================================================================
# 12. Finish
# =============================================================================
cp "$LOG" "$MNT/var/log/arch-sb-install.log" 2>/dev/null || true
sync
echo
ok "Installation complete."
if [[ $SB_ENROLLED == y ]]; then
  cat <<EOF

  1. Reboot, go into firmware setup, and ENABLE Secure Boot.
  2. Boot, enter the LUKS passphrase, log in as $USERNAME.
  3. Connect Wi-Fi:  nmcli device wifi connect "SSID" --ask
  4. Run:  sudo tpm-enroll      (saves a recovery key, adds the TPM2/PCR7 slot)
  5. Run:  ~/02-post-install.sh (KDE, NVIDIA driver, apps, VMs, UFW, theme, bash)
  6. Reboot. The disk unlocks on its own from now on.
EOF
else
  cat <<EOF

  1. Reboot into firmware setup: clear Secure Boot keys / enter Setup Mode
     (leave Secure Boot OFF), then boot Arch and enter the LUKS passphrase.
  2. Run:  sudo sbctl enroll-keys -m
  3. Reboot into firmware and ENABLE Secure Boot.
  4. Boot, enter the passphrase, log in as $USERNAME.
  5. Connect Wi-Fi:  nmcli device wifi connect "SSID" --ask
  6. Run:  sudo tpm-enroll      (saves a recovery key, adds the TPM2/PCR7 slot)
  7. Run:  ~/02-post-install.sh (KDE, NVIDIA driver, apps, VMs, UFW, theme, bash)
  8. Reboot. The disk unlocks on its own from now on.
EOF
fi
echo "  Rollback later with:  snapper -c root list  then  sudo snap-rollback <N>"
if [[ $GPU == nvidia ]]; then
  echo "  NVIDIA: answer yes at step 14b in 02-post-install.sh to install nvidia-open."
  [[ $NOUVEAU_NORUNPM == y ]] && \
  echo "          Until then nouveau.runpm=0 keeps shutdown from hanging; 14b removes it."
fi
echo
if yesno "Unmount and reboot now?" y; then
  umount -R "$MNT"
  cryptsetup close "$MAPPER"
  reboot
fi
