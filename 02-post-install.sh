#!/usr/bin/env bash
# =============================================================================
# 02-post-install.sh
# Post-install for the LUKS2 + Btrfs Arch builds (01-arch-install.sh or arch-sb-install.sh).
#
# Run as your NORMAL USER (with sudo) after first boot and network connect.
# Covers guide steps 13-18:
#   13. KDE Plasma desktop + services
#   14. Snapper, snap-pac, btrfs-assistant, bootable snapshots
#  14b. NVIDIA driver (nvidia-open, PRIME offload, dGPU powers off when idle);
#       on a laptop where it's declined, nouveau.runpm=0 avoids a shutdown hang
#  14c. AMD graphics: Vulkan, VA-API check tool, microcode (only on AMD)
#   15. paru (AUR helper)
#   16. Apps, tools, printing, VPNs + their services
#   17. Virtualization (QEMU/KVM/libvirt, TPM, SMB)
#   18. Flatpak apps
#   19. Vendor / AUR apps (Brave Origin, Cine, Betterbird, Claude Desktop + Claude Code)
#  19b. Windows 11 look: Win11OS-dark theme, icons, Kvantum, optional Start menu
#       (runs win11-theme.sh from this repo)
#  19c. Bash setup: Oh My Bash, ble.sh, Atuin, fzf, zoxide, eza, bat
#       (runs bash-setup.sh from this repo)
#  19d. Hibernation: RAM-sized swapfile next to zram + resume setup
#       (runs hibernate-setup.sh from this repo; arch-sb-install.sh already
#       made the swapfile, so there it only checks the size and resume offset)
#  19e. Wi-Fi sleep workaround, any card (laptops; wifi-sleep-fix.sh)
#   20. Firewall (UFW: deny incoming, allow outgoing + KDE Connect, KRdp, libvirt)
# Mirrors are ranked with reflector before the first system update.
# Each step can be skipped, and steps already done are detected and skipped.
#
# Works after EITHER installer; the boot setup is detected at start:
#   grub   = 01-arch-install.sh (GRUB, keyfile in initramfs, grub-btrfs menu)
#   sdboot = arch-sb-install.sh (systemd-boot, signed UKIs, TPM2 unlock)
# On sdboot, the GRUB/keyfile parts are skipped, kernel options go in
# /etc/kernel/cmdline, and UKIs are rebuilt (and signed by sbctl's hook).
# =============================================================================
set -Eeuo pipefail

# ---------- settings ---------------------------------------------------------
REFLECTOR_COUNTRY="US"   # comma-separated list is fine, e.g. "US,CA"

# ---------- helpers ----------------------------------------------------------
c_info=$'\e[1;36m'; c_ok=$'\e[1;32m'; c_warn=$'\e[1;33m'; c_err=$'\e[1;31m'; c_off=$'\e[0m'
info() { printf '%s==>%s %s\n' "$c_info" "$c_off" "$*"; }
ok()   { printf '%s  ✓%s %s\n' "$c_ok" "$c_off" "$*"; }
warn() { printf '%s  !%s %s\n' "$c_warn" "$c_off" "$*"; }
die()  { printf '%sERROR:%s %s\n' "$c_err" "$c_off" "$*" >&2; exit 1; }
trap 'printf "%sERROR:%s line %s: %s\n" "$c_err" "$c_off" "$LINENO" "$BASH_COMMAND" >&2' ERR

yesno() {
  local prompt=$1 default=$2 reply hint
  [[ $default == y ]] && hint="Y/n" || hint="y/N"
  read -rp "$prompt [$hint]: " reply
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

# set_cfg FILE KEY VALUE  -> sets KEY="VALUE" in a shell-style config file
set_cfg() {
  local file=$1 key=$2 value=$3
  if sudo grep -q "^${key}=" "$file"; then
    sudo sed -i "s|^${key}=.*|${key}=\"${value}\"|" "$file"
  else
    echo "${key}=\"${value}\"" | sudo tee -a "$file" >/dev/null
  fi
}

# ---------- boot setup detection ---------------------------------------------
# grub: 01-arch-install.sh   sdboot: arch-sb-install.sh (systemd-boot + UKIs)
if [[ -f /etc/arch-sb.conf ]] || { [[ ! -f /boot/grub/grub.cfg ]] && bootctl is-installed &>/dev/null; }; then
  BOOT_MODE=sdboot
elif [[ -f /boot/grub/grub.cfg ]]; then
  BOOT_MODE=grub
else
  BOOT_MODE=unknown
fi

# File whose HOOKS= line mkinitcpio actually uses (a conf.d drop-in wins)
HOOKS_FILE=/etc/mkinitcpio.conf
for f in /etc/mkinitcpio.conf.d/*.conf; do
  [[ -f $f ]] && grep -q '^HOOKS=' "$f" && HOOKS_FILE=$f
done

# rebuild_initramfs: rebuild images/UKIs; on grub, verify the keyfile survived
rebuild_initramfs() {
  sudo mkinitcpio -P
  if [[ $BOOT_MODE == grub ]] && grep -q '^FILES=.*crypto_keyfile' /etc/mkinitcpio.conf; then
    sudo lsinitcpio /boot/initramfs-linux.img | grep 'crypto_keyfile.bin' >/dev/null \
      || die "Keyfile missing from initramfs after rebuild. Check FILES= in mkinitcpio.conf."
    ok "initramfs rebuilt; keyfile still embedded"
  elif [[ $BOOT_MODE == sdboot ]]; then
    sudo sbctl verify >/dev/null 2>&1 || warn "sbctl verify reports unsigned files; run: sudo sbctl sign-all"
    ok "UKIs rebuilt"
  else
    ok "initramfs rebuilt"
  fi
}

# kernel_opt add|remove OPTION: edit the kernel command line for this boot setup
kernel_opt() {
  local action=$1 opt=$2
  case $BOOT_MODE in
    grub)
      if [[ $action == add ]]; then
        grep -q "$opt" /etc/default/grub && return 0
        sudo sed -i -E "s/^(GRUB_CMDLINE_LINUX_DEFAULT=\")/\1$opt /" /etc/default/grub
      else
        grep -q "$opt" /etc/default/grub || return 0
        sudo sed -i -E "s/ ?${opt//./\\.}//; s/^(GRUB_CMDLINE_LINUX_DEFAULT=\") /\1/" /etc/default/grub
      fi
      sudo grub-mkconfig -o /boot/grub/grub.cfg ;;
    sdboot)
      if [[ $action == add ]]; then
        grep -q "$opt" /etc/kernel/cmdline && return 0
        sudo sed -i "s/\$/ $opt/" /etc/kernel/cmdline
      else
        grep -q "$opt" /etc/kernel/cmdline || return 0
        sudo sed -i -E "s/ ?${opt//./\\.}//" /etc/kernel/cmdline
      fi
      rebuild_initramfs ;;   # the cmdline is embedded in each UKI
    *) warn "Unknown boot setup; add/remove '$opt' on the kernel command line by hand." ;;
  esac
}

# =============================================================================
# Pre-flight
# =============================================================================
info "Pre-flight checks"
[[ $EUID -ne 0 ]] || die "Run as your normal user, not root (makepkg refuses root)."
sudo -v || die "sudo is not working for $USER."
# keep sudo alive for the duration of the script
while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done 2>/dev/null &
ping -c 1 -W 3 archlinux.org >/dev/null 2>&1 \
  || die "No network. Connect first: nmcli device wifi connect \"SSID\" --ask"
ok "Network up, sudo OK"
case $BOOT_MODE in
  grub)   ok "Boot setup: GRUB (01-arch-install.sh)" ;;
  sdboot) ok "Boot setup: systemd-boot + UKIs (arch-sb-install.sh); GRUB steps will be skipped" ;;
  *)      warn "Boot setup not recognized; GRUB-specific steps will be skipped" ;;
esac

# =============================================================================
# pacman.conf: color output + 10 parallel downloads
# =============================================================================
info "Configuring pacman (Color, ParallelDownloads = 10)"
PACCONF=/etc/pacman.conf
sudo cp -n "$PACCONF" "$PACCONF.bak"
sudo sed -i 's/^#\s*Color\s*$/Color/' "$PACCONF"
if grep -Eq '^#?\s*ParallelDownloads' "$PACCONF"; then
  sudo sed -i -E 's/^#?\s*ParallelDownloads\s*=.*/ParallelDownloads = 10/' "$PACCONF"
else
  sudo sed -i '/^\[options\]/a ParallelDownloads = 10' "$PACCONF"
fi
grep -q '^Color' "$PACCONF" || sudo sed -i '/^\[options\]/a Color' "$PACCONF"
grep -q '^Color' "$PACCONF" || die "Failed to enable Color in $PACCONF."
grep -q '^ParallelDownloads = 10' "$PACCONF" || die "Failed to set ParallelDownloads in $PACCONF."
ok "pacman.conf updated (backup at $PACCONF.bak)"

# =============================================================================
# Reflector: rank mirrors before the first big download
# =============================================================================
info "Installing and configuring reflector"
sudo pacman -S --needed --noconfirm reflector

sudo tee /etc/xdg/reflector/reflector.conf >/dev/null <<EOF
# Managed by 02-post-install.sh
--country ${REFLECTOR_COUNTRY}
--protocol https
--latest 20
--fastest 5
--age 8
--sort rate
--save /etc/pacman.d/mirrorlist
EOF

sudo cp -n /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.bak
if sudo systemctl start reflector.service; then
  ok "Mirrors ranked (backup at /etc/pacman.d/mirrorlist.bak)"
else
  warn "reflector run failed; keeping existing mirrorlist"
fi
sudo systemctl enable reflector.service reflector.timer
ok "reflector.service (boot) and reflector.timer (weekly) enabled"

info "Updating system"
sudo pacman -Syu --noconfirm

# =============================================================================
# 13. KDE Plasma
# =============================================================================
if yesno "Step 13: install KDE Plasma?" y; then
  info "Installing KDE Plasma"
  PLASMA_PKGS=(
    plasma-desktop
    plasma-login-manager
    plasma-nm networkmanager
    bluedevil bluez bluez-utils
    powerdevil power-profiles-daemon upower
    kinfocenter         # Info Center (the battery applet's Energy Information page)
    plasma-pa pipewire pipewire-pulse wireplumber
    kscreen
    xdg-desktop-portal-kde
    konsole dolphin dolphin-plugins kate
    breeze-gtk kde-gtk-config
    noto-fonts
    kwallet kwalletmanager kwallet-pam ksshaskpass
    kdeplasma-addons
    discover
    spectacle
    kdeconnect          # phone integration (UFW ports opened in step 20)
    gwenview            # image viewer
    partitionmanager    # KDE Partition Manager
    isoimagewriter      # KDE ISO Image Writer (bootable USB sticks)
    nextcloud-client    # Nextcloud desktop sync client
    krdp                # RDP server: System Settings -> Remote Desktop (UFW 3389 opened in step 20)
    openssl             # krdp generates its TLS certificate with it
  )
  sudo pacman -S --needed --noconfirm "${PLASMA_PKGS[@]}"

  # -f replaces any other enabled display manager (e.g. sddm)
  sudo systemctl enable -f plasmalogin.service
  sudo systemctl enable bluetooth.service power-profiles-daemon.service
  ok "Plasma installed; plasmalogin, bluetooth, power-profiles-daemon enabled"
  warn "KWallet auto-unlock: when asked to create a wallet, use Blowfish and your login password."
fi

# =============================================================================
# 14. Snapper + bootable snapshots
# =============================================================================
if yesno "Step 14: set up Snapper and bootable snapshots?" y; then
  info "Installing Snapper"
  SNAP_PKGS=(snapper snap-pac btrfs-assistant)
  # grub-btrfs builds the "Arch Linux snapshots" GRUB submenu;
  # inotify-tools lets grub-btrfsd watch /.snapshots for new snapshots.
  [[ $BOOT_MODE == grub ]] && SNAP_PKGS+=(grub-btrfs inotify-tools)
  sudo pacman -S --needed --noconfirm "${SNAP_PKGS[@]}"

  SNAP_PRECONFIGURED=0
  if [[ -f /etc/snapper/configs/root ]]; then
    SNAP_PRECONFIGURED=1
    ok "Snapper root config already exists; skipping create-config"
  else
    info "Creating root config on the existing @snapshots subvolume"
    findmnt -n -o OPTIONS /.snapshots | grep 'subvol=/@snapshots' >/dev/null \
      || die "/.snapshots is not mounted from @snapshots. Check /etc/fstab."
    sudo umount /.snapshots
    sudo rmdir /.snapshots
    sudo snapper -c root create-config /
    sudo btrfs subvolume delete /.snapshots
    sudo mkdir /.snapshots
    sudo mount -a
    sudo chmod 750 /.snapshots
    findmnt -n -o OPTIONS /.snapshots | grep 'subvol=/@snapshots' >/dev/null \
      || die "/.snapshots did not remount from @snapshots."
    ok "/.snapshots is mounted from @snapshots"
  fi

  # Keep the retention arch-sb-install.sh already chose (root + home configs)
  if [[ $BOOT_MODE == sdboot && $SNAP_PRECONFIGURED == 1 ]]; then
    ok "Keeping the installer's snapper retention settings"
  else
    info "Setting retention limits"
    CFG=/etc/snapper/configs/root
    set_cfg "$CFG" ALLOW_GROUPS          "wheel"
    set_cfg "$CFG" TIMELINE_LIMIT_HOURLY  "5"
    set_cfg "$CFG" TIMELINE_LIMIT_DAILY   "7"
    set_cfg "$CFG" TIMELINE_LIMIT_WEEKLY  "0"
    set_cfg "$CFG" TIMELINE_LIMIT_MONTHLY "0"
    set_cfg "$CFG" TIMELINE_LIMIT_YEARLY  "0"
    set_cfg "$CFG" NUMBER_LIMIT           "10"
    sudo chown :wheel /.snapshots
  fi

  if [[ $BOOT_MODE == grub ]]; then
    info "Adding grub-btrfs-overlayfs hook (read-write snapshot boot)"
    if grep -q '^HOOKS=.*grub-btrfs-overlayfs' "$HOOKS_FILE"; then
      ok "Hook already present"
    else
      sudo sed -i 's/^\(HOOKS=(.*\))$/\1 grub-btrfs-overlayfs)/' "$HOOKS_FILE"
      grep -q '^HOOKS=.*grub-btrfs-overlayfs' "$HOOKS_FILE" || die "Failed to add hook."
    fi
    rebuild_initramfs
    sudo systemctl enable --now snapper-timeline.timer snapper-cleanup.timer grub-btrfsd.service
  else
    sudo systemctl enable --now snapper-timeline.timer snapper-cleanup.timer
  fi

  info "Taking baseline snapshot"
  sudo snapper -c root create -d "baseline after post-install"
  sudo snapper -c root list

  if [[ $BOOT_MODE == grub ]]; then
    sudo grub-mkconfig -o /boot/grub/grub.cfg
    # Confirm the snapshot submenu was generated and is wired into grub.cfg
    if sudo test -s /boot/grub/grub-btrfs.cfg && sudo grep -q 'grub-btrfs.cfg' /boot/grub/grub.cfg; then
      ok "Snapper configured; snapshot submenu is in the GRUB menu"
    else
      warn "GRUB snapshot submenu was NOT generated. Check the 'Detecting snapshots'"
      warn "lines from: sudo grub-mkconfig -o /boot/grub/grub.cfg"
    fi
    systemctl is-active --quiet grub-btrfsd.service \
      || warn "grub-btrfsd is not running; new snapshots won't be added to GRUB automatically."
  else
    ok "Snapper configured (no boot-menu snapshots on systemd-boot)"
    command -v snap-rollback >/dev/null \
      && ok "Roll back with: snapper -c root list  then  sudo snap-rollback <N>"
  fi
fi

# =============================================================================
# Dell Precision 5540: stop the SD card reader from blocking sleep
# =============================================================================
# With the lid shut, this laptop's Realtek SD reader (mmc0) keeps raising wake
# events, so every suspend aborts ("PM: active wakeup source: mmc0") and the
# desktop retries every ~13 s, running hot. Keep the reader's driver off.
# The SD slot stops working; to use it until the next reboot:
#   sudo modprobe rtsx_pci_sdmmc
if grep -qi 'Precision 5540' /sys/class/dmi/id/product_name 2>/dev/null \
   && [[ ! -f /etc/modprobe.d/no-sdcard-reader.conf ]]; then
  info "Precision 5540: disabling the SD card reader (it blocks sleep with the lid closed)"
  echo 'blacklist rtsx_pci_sdmmc' | sudo tee /etc/modprobe.d/no-sdcard-reader.conf >/dev/null
  rebuild_initramfs
  ok "SD reader off after reboot (undo: delete /etc/modprobe.d/no-sdcard-reader.conf, rebuild the initramfs)"
fi

# =============================================================================
# 14b. NVIDIA driver (laptops and desktops with an NVIDIA GPU)
# =============================================================================
# Without it, nouveau drives the card. On laptops nouveau can't reliably wake a
# powered-off Turing dGPU, so shutdown hangs for minutes (kwin_wayland/user@
# stop jobs). nvidia-open powers the card down (RTD3) and wakes it cleanly.
NV_GPU=$(lspci -d 10de::03xx 2>/dev/null || true)
IS_LAPTOP=0
case $(cat /sys/class/dmi/id/chassis_type 2>/dev/null) in 8|9|10|11|14|30|31|32) IS_LAPTOP=1 ;; esac
compgen -G '/sys/class/power_supply/BAT*' >/dev/null && IS_LAPTOP=1
if [[ -n $NV_GPU ]]; then
  echo; info "NVIDIA GPU detected:"; echo "$NV_GPU"
  echo "  (nvidia-open supports Turing and newer: GTX 16xx, RTX 20xx+, T-series, MX450+."
  echo "   Pascal/Maxwell need nvidia-580xx-dkms from the AUR instead.)"
  ((IS_LAPTOP)) || echo "  (Desktop: skip this if the card will be passed through to a VM.)"
  if yesno "Step 14b: install the NVIDIA driver (PRIME offload, dGPU powers off when idle)?" \
           "$( ((IS_LAPTOP)) && echo y || echo n)"; then
    # Prebuilt modules for the stock kernels, DKMS for anything else
    NV_PKGS=(nvidia-utils nvidia-settings nvidia-prime switcheroo-control egl-wayland)
    NEED_DKMS=0
    for k in $(cat /usr/lib/modules/*/pkgbase 2>/dev/null | sort -u); do   # installed kernel packages
      case $k in
        linux)     NV_PKGS+=(nvidia-open) ;;
        linux-lts) NV_PKGS+=(nvidia-open-lts) ;;
        *)         NEED_DKMS=1; NV_PKGS+=("$k-headers") ;;
      esac
    done
    ((NEED_DKMS)) && NV_PKGS+=(nvidia-open-dkms)
    sudo pacman -S --needed --noconfirm "${NV_PKGS[@]}"

    sudo tee /etc/modprobe.d/nvidia.conf >/dev/null <<'EOF'
# Written by 02-post-install.sh (step 14b)
# Keep VRAM contents across suspend/hibernate (needed for nvidia-suspend/hibernate services)
options nvidia NVreg_PreserveVideoMemoryAllocations=1 NVreg_TemporaryFilePath=/var/tmp
# Runtime D3 power management: dGPU powers off when idle (Turing needs 0x02)
options nvidia NVreg_DynamicPowerManagement=0x02
options nvidia_drm modeset=1 fbdev=1
EOF
    printf 'blacklist nouveau\noptions nouveau modeset=0\n' \
      | sudo tee /etc/modprobe.d/blacklist-nouveau.conf >/dev/null

    # Dell Precision 5540 / XPS 15 7590 (same board): the dGPU doesn't come back
    # from D3cold ("not ready 65535ms after resume; giving up"), hanging shutdown
    # and resume under any driver. Keep it out of D3cold; it still idles in D3hot.
    if grep -qiE 'Precision 5540|XPS 15 7590' /sys/class/dmi/id/product_name 2>/dev/null; then
      echo 'ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030[02]00", ATTR{d3cold_allowed}="0"' \
        | sudo tee /etc/udev/rules.d/81-nvidia-no-d3cold.rules >/dev/null
      ok "$(cat /sys/class/dmi/id/product_name): dGPU kept out of D3cold (avoids shutdown/resume hang)"
    fi

    # Drop the 'kms' hook so nouveau can't load in early boot
    if grep -qE '^HOOKS=.*\bkms\b' "$HOOKS_FILE"; then
      sudo sed -i -E '/^HOOKS=/ s/ kms( |\))/\1/' "$HOOKS_FILE"
      ok "Removed the kms hook from $HOOKS_FILE"
    fi
    # Undo the no-driver fallback if the installer or an earlier run set it
    # (on sdboot this also rebuilds the UKIs)
    kernel_opt remove nouveau.runpm=0
    rebuild_initramfs

    sudo systemctl enable nvidia-suspend.service nvidia-hibernate.service \
                          nvidia-resume.service switcheroo-control.service
    ok "NVIDIA driver installed (active after reboot)"
  elif ((IS_LAPTOP)); then
    # Declined on a laptop: keep nouveau but stop it powering the dGPU off
    kernel_opt add nouveau.runpm=0
    warn "NVIDIA driver skipped: set nouveau.runpm=0 so shutdown can't hang."
    warn "The dGPU stays powered (more battery use); rerun step 14b to install the driver."
  fi
fi

# =============================================================================
# 14c. AMD graphics + microcode
# =============================================================================
# amdgpu is in the kernel, its firmware is in linux-firmware, and Mesa already
# includes OpenGL and VA-API video decoding. That leaves the Vulkan driver.
AMD_GPU=$(lspci -d 1002::03xx 2>/dev/null || true)
AMD_CPU=0
grep -q AuthenticAMD /proc/cpuinfo && AMD_CPU=1
if [[ -n $AMD_GPU ]]; then
  echo; info "AMD GPU detected:"; echo "$AMD_GPU"
fi
if { [[ -n $AMD_GPU ]] || ((AMD_CPU)); } \
   && yesno "Step 14c: set up AMD graphics (Vulkan, VA-API tools, microcode)?" y; then
  AMD_PKGS=(mesa vulkan-radeon libva-utils vulkan-tools)
  NEW_UCODE=0
  if ((AMD_CPU)) && ! pacman -Q amd-ucode &>/dev/null; then   # e.g. disk moved from an Intel PC
    AMD_PKGS+=(amd-ucode); NEW_UCODE=1
  fi
  sudo pacman -S --needed --noconfirm "${AMD_PKGS[@]}"
  if ((NEW_UCODE)); then
    rebuild_initramfs
    if [[ $BOOT_MODE == grub ]]; then sudo grub-mkconfig -o /boot/grub/grub.cfg; fi
  fi
  ok "AMD graphics ready (check after reboot: vainfo ; vulkaninfo --summary)"
fi

# =============================================================================
# 15. paru (AUR helper)
# =============================================================================
if yesno "Step 15: install paru (AUR helper)?" y; then
  if command -v paru >/dev/null; then
    ok "paru already installed"
  else
    sudo pacman -S --needed --noconfirm base-devel git
    PARU_PKG=paru
    yesno "Use prebuilt paru-bin (skips compiling Rust)?" n && PARU_PKG=paru-bin
    BUILD_DIR=$(mktemp -d)
    git clone "https://aur.archlinux.org/${PARU_PKG}.git" "$BUILD_DIR/$PARU_PKG"
    (cd "$BUILD_DIR/$PARU_PKG" && makepkg -si --noconfirm)
    rm -rf "$BUILD_DIR"
    command -v paru >/dev/null || die "paru did not install."
    ok "paru installed"
  fi
fi

# =============================================================================
# 16. Apps, tools, printing, VPNs
# =============================================================================
if yesno "Step 16: install apps, network tools, printing and VPNs?" y; then
  info "Installing packages"
  APP_PKGS=(
    # Docs / search
    man-db man-pages plocate

    # CLI tools
    wget git rsync rclone unzip fastfetch btop htop

    # Sync / VPN
    syncthing tailscale mullvad-vpn

    # Desktop apps
    firefox ark flatpak mission-center

    # Printing
    cups cups-filters cups-pdf ghostscript gsfonts
    foomatic-db-engine foomatic-db gutenprint
    print-manager system-config-printer

    # Network printer discovery
    avahi nss-mdns

    # Network tools
    bind                # dig, nslookup, host
    iputils             # ping, tracepath, arping
    inetutils           # hostname, telnet, ftp
    net-tools           # ifconfig, netstat, route (legacy)
    traceroute mtr      # path tracing
    nmap                # port scanning / host discovery
    tcpdump             # packet capture
    iperf3              # bandwidth testing
    ethtool             # NIC settings and stats
    whois
    openbsd-netcat      # nc (also used by virt-manager for remote hosts)

    # Remote support client (Remmina + its RDP/VNC plugins; libsecret saves
    # passwords in KDE Wallet through its Secret Service)
    remmina freerdp libvncserver libsecret

    # SMB / CIFS client side
    smbclient           # browse/test SMB shares from the CLI
    cifs-utils          # mount SMB shares (mount -t cifs)
    kio-extras          # smb:// browsing in Dolphin
  )
  sudo pacman -S --needed --noconfirm "${APP_PKGS[@]}"

  info "Configuring mDNS hostname resolution for network printers"
  if grep -q 'mdns_minimal' /etc/nsswitch.conf; then
    ok "mdns_minimal already in nsswitch.conf"
  else
    sudo sed -i \
      's/^\(hosts:.*\)\bresolve\b/\1mdns_minimal [NOTFOUND=return] resolve/' \
      /etc/nsswitch.conf
    grep -q 'mdns_minimal' /etc/nsswitch.conf \
      || warn "Couldn't add mdns_minimal; edit the hosts: line in /etc/nsswitch.conf by hand."
  fi
  # systemd-resolved's own mDNS fights with avahi; turn it off if resolved is in use
  if systemctl is-enabled systemd-resolved &>/dev/null; then
    sudo mkdir -p /etc/systemd/resolved.conf.d
    printf '[Resolve]\nMulticastDNS=no\n' \
      | sudo tee /etc/systemd/resolved.conf.d/no-mdns.conf >/dev/null
    sudo systemctl restart systemd-resolved
  fi

  # Keep Snapper snapshots out of the locate database (otherwise every
  # snapshot's copy of the filesystem gets indexed)
  if ! grep -q '\.snapshots' /etc/updatedb.conf; then
    sudo sed -i 's/^PRUNENAMES = "\(.*\)"/PRUNENAMES = "\1 .snapshots"/' /etc/updatedb.conf
  fi

  info "Enabling services"
  sudo systemctl enable --now \
    plocate-updatedb.timer \
    man-db.timer \
    cups.socket \
    avahi-daemon.service \
    tailscaled.service \
    mullvad-daemon.service
  systemctl --user enable --now syncthing.service

  info "Building initial locate and man indexes"
  sudo updatedb
  sudo mandb -q
  ok "Apps installed; printing, VPN, Syncthing and index services enabled"
fi

# =============================================================================
# 17. Virtualization (QEMU / KVM / libvirt, TPM, SMB)
# =============================================================================
if yesno "Step 17: install the virtualization stack (QEMU/KVM/libvirt)?" y; then
  info "Installing virtualization packages"
  VIRT_PKGS=(
    qemu-full           # all QEMU system emulators and tools
    libvirt             # virtualization daemon and API
    virt-manager        # GUI for managing VMs
    virt-viewer         # SPICE/VNC console viewer
    virt-install        # create VMs from the CLI
    edk2-ovmf           # UEFI firmware incl. Secure Boot (Windows 11)
    swtpm               # software TPM 2.0 emulator (Windows 11)
    dnsmasq             # DHCP/DNS for libvirt's default NAT network
    nftables            # firewall backend libvirt uses for NAT
    dmidecode           # host hardware info for libvirt
    virtiofsd           # virtiofs shared folders between host and VM
    openbsd-netcat      # remote libvirt connections over SSH
    samba               # SMB server; also enables QEMU's built-in SMB share
  )
  sudo pacman -S --needed --noconfirm "${VIRT_PKGS[@]}"

  if [[ -e /dev/kvm ]]; then
    ok "KVM is available"
  else
    warn "/dev/kvm not found. Enable Intel VT-x / AMD-V (SVM) in your BIOS/UEFI,"
    warn "otherwise VMs will run in slow software emulation."
  fi

  # On Btrfs, keep VM disk images out of root snapshots and turn off
  # copy-on-write for them. A nested subvolume is skipped by snapper, and
  # NOCOW avoids heavy fragmentation of large, constantly rewritten files.
  IMG_DIR=/var/lib/libvirt/images
  if [[ $(stat -f -c %T /var/lib/libvirt) == btrfs ]]; then
    if sudo btrfs subvolume show "$IMG_DIR" &>/dev/null; then
      ok "$IMG_DIR is already a subvolume"
    elif [[ -z $(sudo ls -A "$IMG_DIR" 2>/dev/null) ]]; then
      sudo rmdir "$IMG_DIR" 2>/dev/null || true
      sudo btrfs subvolume create "$IMG_DIR"
      sudo chmod 711 "$IMG_DIR"
      sudo chattr +C "$IMG_DIR"
      ok "$IMG_DIR is now a NOCOW subvolume, excluded from root snapshots"
    else
      warn "$IMG_DIR already contains files; leaving it as-is."
    fi
  fi

  info "Enabling libvirt"
  sudo systemctl enable --now libvirtd.service

  # Let your user manage system VMs without a password prompt
  sudo usermod -aG libvirt "$USER"

  # Have virsh talk to the system instance (the same one virt-manager uses)
  mkdir -p "$HOME/.config/libvirt"
  if ! grep -qs '^uri_default' "$HOME/.config/libvirt/libvirt.conf"; then
    echo 'uri_default = "qemu:///system"' >> "$HOME/.config/libvirt/libvirt.conf"
  fi

  # Start the default NAT network now and on every boot
  if sudo virsh net-info default &>/dev/null; then
    sudo virsh net-autostart default >/dev/null
    sudo virsh net-start default 2>/dev/null || true
    ok "libvirt 'default' NAT network active and set to autostart"
  else
    warn "libvirt 'default' network not found; create it in virt-manager"
  fi
  ok "Virtualization ready (log out/in or reboot for libvirt group access)"
fi

# =============================================================================
# 18. Flatpak apps
# =============================================================================
if yesno "Step 18: install Flatpak apps?" y; then
  sudo pacman -S --needed --noconfirm flatpak
  sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo

  # Apps only. Runtimes (Freedesktop, GNOME, KDE platforms), Mesa, VAAPI and
  # codec extensions are pulled in automatically as dependencies.
  FLATPAKS=(
    com.github.tchx84.Flatseal              # Flatpak permissions editor
    io.github.flattool.Warehouse            # Flatpak manager
    io.github.giantpinkrobots.flatsweep     # Flatpak leftover cleaner
    com.microsoft.Edge
    com.ticktick.TickTick
    com.notesnook.Notesnook                 # notes (replaces Joplin)
    org.fkoehler.KTailctl                   # Tailscale GUI for KDE
    org.gnome.Calculator
    org.kde.kamoso                          # webcam app
    org.libreoffice.LibreOffice
    us.zoom.Zoom
    org.gtk.Gtk3theme.Breeze                # Breeze theme for GTK Flatpaks
  )
  info "Installing Flatpak apps"
  sudo flatpak install -y --noninteractive --system flathub "${FLATPAKS[@]}"
  ok "Flatpak apps installed"
fi

# =============================================================================
# 19. Vendor / AUR apps (Brave Origin, Cine, Betterbird, Claude Desktop + Claude Code)
# =============================================================================
if yesno "Step 19: install Brave Origin, Cine, Betterbird, Claude Desktop and Claude Code?" y; then
  HAVE_PARU=false
  command -v paru >/dev/null && HAVE_PARU=true

  # Brave Origin via Brave's official installer. It installs from the Arch
  # repos when available, otherwise from the AUR via paru.
  info "Installing Brave Origin (official Brave installer)"
  if command -v brave-origin >/dev/null || pacman -Qq brave-origin brave-origin-bin &>/dev/null; then
    ok "Brave Origin already installed"
  elif curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh; then
    ok "Brave Origin installed"
  else
    warn "Brave Origin install failed. If it says no AUR helper was found, run step 15 (paru) and retry:"
    warn "  curl -fsS https://dl.brave.com/install.sh | FLAVOR=origin sh"
  fi

  # Cine video player from the AUR. Lives here rather than in step 13
  # because paru doesn't exist until step 15.
  info "Installing Cine (AUR: cine)"
  if pacman -Qq cine &>/dev/null; then
    ok "Cine already installed"
  elif [[ $HAVE_PARU == true ]]; then
    if paru -S --needed --noconfirm --skipreview cine; then
      ok "Cine installed"
    else
      warn "Cine build failed; retry later with: paru -S cine"
    fi
  else
    warn "paru not installed (step 15 skipped); skipping Cine."
  fi

  # Betterbird (enhanced Thunderbird build), prebuilt binary from the AUR
  info "Installing Betterbird (AUR: betterbird-bin)"
  if pacman -Qq betterbird-bin &>/dev/null; then
    ok "Betterbird already installed"
  elif [[ $HAVE_PARU == true ]]; then
    if paru -S --needed --noconfirm --skipreview betterbird-bin; then
      ok "Betterbird installed"
    else
      warn "Betterbird install failed; retry later with: paru -S betterbird-bin"
    fi
  else
    warn "paru not installed (step 15 skipped); skipping Betterbird."
  fi

  # Claude Desktop from the AUR. Anthropic only ships it for Debian-based
  # distros; the AUR 'claude-desktop' package repackages the official build
  # and links the Debian paths Cowork expects (virtiofsd, OVMF) to Arch's.
  info "Installing Claude Desktop (AUR: claude-desktop)"
  if pacman -Qq claude-desktop &>/dev/null; then
    ok "Claude Desktop already installed"
  elif [[ $HAVE_PARU == true ]]; then
    if paru -S --needed --noconfirm --skipreview claude-desktop; then
      ok "Claude Desktop installed (updates come through paru)"
    else
      warn "Claude Desktop install failed; retry later with: paru -S claude-desktop"
    fi
  else
    warn "paru not installed (step 15 skipped); skipping Claude Desktop."
  fi
  if pacman -Qq claude-desktop &>/dev/null; then
    # Cowork runs its VM with QEMU/KVM and needs /dev/vhost-vsock (kvm group)
    sudo pacman -S --needed --noconfirm qemu-desktop edk2-ovmf virtiofsd
    echo vhost_vsock | sudo tee /etc/modules-load.d/vhost_vsock.conf >/dev/null
    sudo modprobe vhost_vsock 2>/dev/null || true
    sudo usermod -aG kvm "$USER"
    # Two keyrings fight over the sign-in; KDE Wallet should be the only one
    pacman -Qq gnome-keyring &>/dev/null \
      && warn "gnome-keyring is installed alongside KDE Wallet; remove it (sudo pacman -Rns gnome-keyring) or Claude may not keep you signed in."
  fi

  # Claude Code (CLI) via Anthropic's native installer: per-user, lands in
  # ~/.local/bin and keeps itself updated in the background.
  info "Installing Claude Code (CLI, official installer)"
  if command -v claude >/dev/null || [[ -x $HOME/.local/bin/claude ]]; then
    ok "Claude Code already installed"
  elif curl -fsSL https://claude.ai/install.sh | bash; then
    ok "Claude Code installed to ~/.local/bin/claude"
  else
    warn "Claude Code install failed; retry later with: curl -fsSL https://claude.ai/install.sh | bash"
  fi
  # Arch's default bash profile doesn't put ~/.local/bin on PATH
  if [[ -x $HOME/.local/bin/claude ]] && ! grep -qs '\.local/bin' "$HOME/.bashrc"; then
    # shellcheck disable=SC2016
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
    ok "Added ~/.local/bin to PATH in ~/.bashrc"
  fi
fi

# =============================================================================
# Clone ArchLinux repo
# =============================================================================
REPO_URL="https://github.com/rccerrillo/ArchLinux.git"
REPO_DIR="$HOME/ArchLinux"
info "Cloning $REPO_URL"
sudo pacman -S --needed --noconfirm git
if [[ -d $REPO_DIR/.git ]]; then
  git -C "$REPO_DIR" pull --ff-only
  ok "Repo already present; updated $REPO_DIR"
else
  git clone "$REPO_URL" "$REPO_DIR"
  ok "Cloned to $REPO_DIR"
fi

# =============================================================================
# 19b. Windows 11 look (after the clone above: it uses win11-theme.sh)
# =============================================================================
if command -v plasma-apply-lookandfeel >/dev/null \
   && yesno "Step 19b: install the Windows 11 look (Win11OS-dark theme, icons, Kvantum Manager)?" y; then
  if bash "$REPO_DIR/win11-theme.sh"; then
    ok "Windows 11 look installed"
  else
    warn "Theme install didn't finish; Plasma keeps its current look."
    warn "Retry later with: bash $REPO_DIR/win11-theme.sh"
  fi
fi

# =============================================================================
# 19c. Bash setup (also from the clone above)
# =============================================================================
if yesno "Step 19c: set up bash (Oh My Bash, ble.sh, Atuin, fzf, zoxide, eza, bat)?" y; then
  if bash "$REPO_DIR/bash-setup.sh"; then
    ok "Bash set up"
  else
    warn "Bash setup didn't finish. Retry later with: bash $REPO_DIR/bash-setup.sh"
  fi
fi

# =============================================================================
# 19d. Hibernation (also from the clone above)
# =============================================================================
# zram can't hold a hibernation image, so Plasma won't offer Hibernate until a
# disk swapfile exists. hibernate-setup.sh adds one sized to RAM (which also
# covers a running VM's memory) plus resume= and the initramfs resume hook.
if yesno "Step 19d: set up hibernation (RAM-sized swapfile + resume)?" "$( ((IS_LAPTOP)) && echo y || echo n)"; then
  if bash "$REPO_DIR/hibernate-setup.sh"; then
    ok "Hibernation step done"
  else
    warn "Hibernation setup didn't finish. Retry later with: bash $REPO_DIR/hibernate-setup.sh"
  fi
fi

# =============================================================================
# 19e. Wi-Fi sleep workaround (optional, laptops only)
# =============================================================================
# Some cards come back dead after suspend or hibernate. wifi-sleep-fix.sh finds
# the Wi-Fi driver, then asks; the default is No unless this model is known to
# be affected. Turn it on or off any time: bash wifi-sleep-fix.sh on|off
if compgen -G '/sys/class/power_supply/BAT*' >/dev/null; then
  WIFI_FIX="$(dirname "$(readlink -f "$0")")/wifi-sleep-fix.sh"
  if [[ ! -f $WIFI_FIX ]]; then
    WIFI_FIX="$HOME/wifi-sleep-fix.sh"
    curl -fsSL --retry 3 -o "$WIFI_FIX" \
      https://raw.githubusercontent.com/rccerrillo/ArchLinux/main/wifi-sleep-fix.sh || rm -f "$WIFI_FIX"
  fi
  if [[ ! -f $WIFI_FIX ]] || ! bash "$WIFI_FIX"; then
    warn "Wi-Fi sleep step didn't finish. Retry later with wifi-sleep-fix.sh from the ArchLinux repo."
  fi
fi

# =============================================================================
# 20. Firewall (UFW)
# =============================================================================
if yesno "Step 20: enable UFW firewall (deny incoming, allow outgoing)?" y; then
  info "Installing and configuring UFW"
  sudo pacman -S --needed --noconfirm ufw

  sudo ufw default deny incoming
  sudo ufw default allow outgoing

  # libvirt VMs on the default NAT network get DHCP/DNS from the host over
  # virbr0 and route out through it. Default-deny would block both, so
  # VMs would get no IP address and no internet.
  if pacman -Qq libvirt &>/dev/null; then
    sudo ufw allow in on virbr0 comment 'libvirt VM DHCP/DNS'
    sudo ufw route allow in on virbr0 comment 'libvirt VM NAT out'
    sudo ufw route allow out on virbr0 comment 'libvirt VM NAT return'
    ok "Allowed libvirt VM traffic on virbr0"
  fi

  # KDE Connect discovers and talks to paired devices on 1714-1764 TCP+UDP
  if pacman -Qq kdeconnect &>/dev/null; then
    sudo ufw allow 1714:1764/udp comment 'KDE Connect'
    sudo ufw allow 1714:1764/tcp comment 'KDE Connect'
    ok "Allowed KDE Connect (1714-1764 TCP/UDP)"
  fi

  # KRdp (Plasma's built-in RDP server)
  if pacman -Qq krdp &>/dev/null; then
    sudo ufw allow 3389/tcp comment 'KRdp (Remote Desktop)'
    ok "Allowed KRdp (3389/tcp)"
  fi

  sudo ufw --force enable
  sudo systemctl enable --now ufw.service
  sudo ufw status verbose
  ok "UFW active: incoming denied, outgoing allowed"
fi

# =============================================================================
# Final GRUB refresh so every snapshot taken during this run is listed
# =============================================================================
if [[ $BOOT_MODE == grub && -f /etc/snapper/configs/root ]]; then
  info "Regenerating GRUB menu with all snapshots"
  sudo grub-mkconfig -o /boot/grub/grub.cfg
  if sudo test -s /boot/grub/grub-btrfs.cfg && sudo grep -q 'grub-btrfs.cfg' /boot/grub/grub.cfg; then
    ok "Snapshot submenu present in GRUB"
  else
    warn "Snapshot submenu still missing from GRUB; see the grub-mkconfig output above."
  fi
fi

# =============================================================================
# Done
# =============================================================================
echo
ok "Post-install complete."
cat <<'EOF'

Next steps (after reboot):
  * Tailscale:   sudo tailscale up
                 sudo tailscale set --operator=$USER   (lets KTailctl work without root)
  * Mullvad:     mullvad account login <account-number>   (or use the GUI)
  * Syncthing:   http://127.0.0.1:8384
  * Nextcloud:   open "Nextcloud" once to add your server (it autostarts after that)
  * Remote:      System Settings -> Remote Desktop: add a user + password, turn
                 on "Enable RDP server" and "Autostart". Connect from any RDP
                 client (Remmina is installed) to <host>:3389. KRdp shares the
                 logged-in Plasma session, so someone has to be logged in.
  * KDE Connect: pair your phone from System Settings -> KDE Connect
                 (UFW already allows 1714-1764 TCP/UDP).
  * NVIDIA:      (step 14b) apps run on the integrated GPU by default; use
                 prime-run <app> or right-click -> "Run using Dedicated Graphics
                 Card". Check: nvidia-smi ; cat /sys/bus/pci/devices/0000:01:00.0/power/runtime_status
  * Claude:      launch "Claude" from the menu and sign in (kept in KDE Wallet).
                 Cowork needs the kvm group, so log out/in (or reboot) first.
  * Claude Code: open a new terminal and run 'claude' to sign in.
  * Theme:       (step 19b) applied at your first Plasma login; the panel may
                 restart once. Log out/in again so every app picks it up.
                 Undo: plasma-apply-lookandfeel -a org.kde.breezedark.desktop
  * Bash:        (step 19c) open a new Konsole window. Ctrl-R history search, Ctrl-T
                 find files, Alt-C jump to a folder, Alt-S toggle sudo, z <dir>.
                 Put your own aliases in ~/.bashrc.local.
  * Hibernate:   (step 19d) after the reboot, test with: systemctl hibernate
                 (Plasma's power menu shows Hibernate once it's available)
  * Printers:    System Settings -> Printers
  * VMs:         open Virtual Machine Manager. For Windows 11, choose
                 "Customize before install", set firmware to a *secboot*
                 OVMF image, and add a TPM (emulated, CRB, v2.0).
                 On an AMD host, don't reuse a VM's XML from an Intel PC as is:
                 drop any evmcs line and use CPU mode host-passthrough.
  * Samba:       no SMB server is configured. Create /etc/samba/smb.conf
                 before enabling smb.service if you want to share folders.

Note: Mullvad and Tailscale can conflict over routing/DNS when both are
connected. Only run one at a time unless you've configured split routing.

EOF
if yesno "Reboot now?" y; then
  sudo reboot
fi
