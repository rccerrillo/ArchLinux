#!/usr/bin/env bash
# =============================================================================
# wifi-sleep-fix.sh
# Workaround for Wi-Fi that's dead (or blocks sleep) after suspend or hibernate.
# It unloads the Wi-Fi driver just before the machine sleeps and loads it again
# on wake, so the card always starts fresh.
#
# Works with any Wi-Fi card on any systemd distro: the driver is detected, not
# hardcoded (Qualcomm ath11k_pci, MediaTek mt7921e/mt7925e, Intel iwlwifi, ...).
# Only use it if you need it: without the bug it just makes Wi-Fi reconnect a
# little later after wake, and it turns off wake-on-WLAN.
#
#     bash wifi-sleep-fix.sh           # show the card, then ask
#     bash wifi-sleep-fix.sh on        # turn the workaround on
#     bash wifi-sleep-fix.sh off       # remove it again
#     bash wifi-sleep-fix.sh status
#
# Safe to re-run. Changed the Wi-Fi card? Run it again with 'on'.
# Force a driver:  WIFI_MODULE=ath11k_pci bash wifi-sleep-fix.sh on
# The same file is used in all of the install repos; keep the copies identical.
# =============================================================================
set -euo pipefail

UNIT=wifi-sleep-fix.service
UNIT_FILE=/etc/systemd/system/$UNIT

info() { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  ->\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m  ✗ %s\033[0m\n' "$*" >&2; exit 1; }

yesno() {
  local prompt=$1 default=${2:-n} reply hint
  [[ $default == y ]] && hint="[Y/n]" || hint="[y/N]"
  read -r -p "$prompt $hint " reply || true
  reply=${reply:-$default}
  [[ ${reply,,} == y* ]]
}

CMD=${1:-ask}
case $CMD in
  ask|on|off|status) ;;
  *) echo "Usage: $0 [on|off|status]" >&2; exit 2 ;;
esac

if [[ $EUID -ne 0 && $CMD != status ]]; then
  exec sudo env WIFI_MODULE="${WIFI_MODULE:-}" bash "$(readlink -f "$0")" "$CMD"
fi

# Kernel module behind each Wi-Fi card, one per line. Network interfaces first;
# if there are none (driver not up), PCI devices of class 0x0280 (Wi-Fi).
wifi_modules() {
  local d m found=()
  for d in /sys/class/net/*; do
    [[ -e $d/phy80211 ]] || continue
    m=$(readlink -f "$d/device/driver/module" 2>/dev/null) || continue
    if [[ -d $m ]]; then found+=("${m##*/}"); fi
  done
  if ((${#found[@]} == 0)); then
    for d in /sys/bus/pci/devices/*; do
      [[ $(cat "$d/class" 2>/dev/null) == 0x0280* ]] || continue
      m=$(readlink -f "$d/driver/module" 2>/dev/null) || continue
      if [[ -d $m ]]; then found+=("${m##*/}"); fi
    done
  fi
  if ((${#found[@]})); then printf '%s\n' "${found[@]}" | sort -u; fi
}

# A module can't be unloaded while others sit on top of it (iwlmvm on iwlwifi),
# so list those first.
with_holders() {
  local h
  for h in /sys/module/"$1"/holders/*; do
    if [[ -e $h ]]; then with_holders "${h##*/}"; fi
  done
  echo "$1"
}

# Machines with reports of this exact problem: the question defaults to yes.
known_affected() {
  local product
  product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
  case "$product:$1" in
    21ME*:ath11k_pci|21MF*:ath11k_pci) return 0 ;;   # ThinkPad P14s Gen 5 AMD
  esac
  return 1
}

turn_on() {
  local m unload=()
  for m in "${MODS[@]}"; do
    while read -r h; do
      [[ " ${unload[*]-} " == *" $h "* ]] || unload+=("$h")
    done < <(with_holders "$m")
  done
  cat > "$UNIT_FILE" <<EOF
# Written by wifi-sleep-fix.sh. Remove with: bash wifi-sleep-fix.sh off
[Unit]
Description=Reload the Wi-Fi driver around sleep (${MODS[*]})
Before=sleep.target
StopWhenUnneeded=yes

[Service]
Type=oneshot
RemainAfterExit=yes
# going to sleep ('-': a failure here must not block sleep)
ExecStart=-/sbin/modprobe -r ${unload[*]}
# waking up
ExecStop=-/sbin/modprobe -a ${MODS[*]}
TimeoutSec=20

[Install]
WantedBy=sleep.target
EOF
  chmod 644 "$UNIT_FILE"
  systemctl daemon-reload
  systemctl enable --quiet "$UNIT"
  ok "On: ${MODS[*]} is unloaded before sleep and loaded again on wake (no reboot needed)"
  ok "Test it: close the lid for a minute. Undo: bash wifi-sleep-fix.sh off"
}

turn_off() {
  if [[ ! -e $UNIT_FILE ]]; then ok "Already off"; return 0; fi
  systemctl disable --quiet "$UNIT" || true
  rm -f "$UNIT_FILE"
  systemctl daemon-reload
  ok "Off: the Wi-Fi driver stays loaded during sleep"
}

if [[ $CMD == off ]]; then turn_off; exit 0; fi

info "Wi-Fi and sleep"
if [[ -n ${WIFI_MODULE:-} ]]; then
  [[ $WIFI_MODULE =~ ^[A-Za-z0-9_-]+$ ]] || die "WIFI_MODULE must be a single module name."
  MODS=("${WIFI_MODULE//-/_}")
else
  mapfile -t MODS < <(wifi_modules)
fi
IS_ON=0
if [[ -e $UNIT_FILE ]]; then IS_ON=1; fi
ok "Wi-Fi driver: ${MODS[*]:-none found}"
if ((IS_ON)); then ok "Workaround: on"; else ok "Workaround: off"; fi
if [[ $CMD == status ]]; then exit 0; fi

if ((${#MODS[@]} == 0)); then
  if [[ $CMD == on ]]; then die "No Wi-Fi card with a loadable driver found (or set WIFI_MODULE=...)."; fi
  ok "Nothing to do"
  exit 0
fi

if [[ $CMD == on ]]; then turn_on; exit 0; fi

DEFAULT=n
if ((IS_ON)); then DEFAULT=y; fi
for m in "${MODS[@]}"; do
  if known_affected "$m"; then
    DEFAULT=y
    warn "This model has reports of Wi-Fi failing after sleep with $m (newer kernels may have a fix)."
  fi
done
echo "  Reloads the Wi-Fi driver around sleep. Only needed if Wi-Fi is dead after wake."
if yesno "  Use the Wi-Fi sleep workaround?" "$DEFAULT"; then
  turn_on
elif ((IS_ON)); then
  turn_off
else
  ok "Left off. If Wi-Fi dies after sleep: bash wifi-sleep-fix.sh on"
fi
