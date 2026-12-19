#!/usr/bin/env bash
# =============================================================================
# win11-theme.sh — Windows 11 look for KDE Plasma 6 on Arch
#
#   * Win11OS-dark global theme + Win11 icons + Kvantum (with Kvantum Manager)
#   * Optional Start menu: Menu 11 Next Level, in place of the stock launcher
#
# Run as your NORMAL USER, on any Arch install with Plasma (update first:
# sudo pacman -Syu). 02-post-install.sh offers it as step 19b. Safe to re-run.
#
#   bash win11-theme.sh             # asks about the Start menu
#   bash win11-theme.sh --menu      # theme + Start menu, no questions
#   bash win11-theme.sh --no-menu   # theme only, no questions
#
# In a Plasma session it's applied right away; from a TTY it's applied once at
# the next Plasma login.
#
# Undo: plasma-apply-lookandfeel -a org.kde.breezedark.desktop, then log out/in.
# Start menu: right-click it -> Show Alternatives.
# =============================================================================
set -Eeuo pipefail
trap 'printf "\e[1;31mERROR:\e[0m line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

# Pinned to the commits these fixes were tested against.
# To update: change the hashes (git ls-remote <url> HEAD).
THEME_REPO=https://github.com/yeyushengfan258/Win11OS-kde
THEME_COMMIT=9f021c3e71da7baf59a0614ab858d53b1e455fd5
ICONS_REPO=https://github.com/yeyushengfan258/Win11-icon-theme
ICONS_COMMIT=a5b460a407da143b32f19a503d7fcebb3edf2371
MENU_REPO=https://github.com/dane-berryman/menu-11-next-level
MENU_COMMIT=9f68d00301b159c06ff3513336e1ed9b218b41a4

LNF_ID=com.github.yeyushengfan258.Win11OS-dark
PLASMA_DIR="$HOME/.local/share/plasma"
MENU_DIR="$PLASMA_DIR/plasmoids/menu.11.next.level"
STATE_DIR="$HOME/.local/share/win11os-theme"
KVCONF="$HOME/.config/Kvantum/kvantum.kvconfig"
AUTOSTART="$HOME/.config/autostart/win11os-theme.desktop"

info() { printf '\e[1;36m==>\e[0m %s\n' "$*"; }
ok()   { printf '\e[1;32m  ✓\e[0m %s\n' "$*"; }
die()  { printf '\e[1;31mERROR:\e[0m %s\n' "$*" >&2; exit 1; }

fetch_commit() {   # fetch_commit URL COMMIT DIR
  git init -q "$3"
  git -C "$3" fetch -q --depth 1 "$1" "$2"
  git -C "$3" checkout -q FETCH_HEAD
}

[[ $EUID -ne 0 ]] || die "Run as your normal user, not root (the theme goes in your home folder)."
command -v plasma-apply-lookandfeel >/dev/null || die "KDE Plasma isn't installed."

case ${1:-} in
  --menu)    MENU=y ;;
  --no-menu) MENU=n ;;
  '')        read -rp "Also use the Windows 11-style Start menu (Menu 11 Next Level)? [Y/n]: " MENU; MENU=${MENU:-y} ;;
  *)         die "Unknown option: $1 (use --menu or --no-menu)" ;;
esac
[[ ${MENU,,} == y* ]] && MENU=y || MENU=n

# ---------- packages ---------------------------------------------------------
# kvantum includes Kvantum Manager; aurorae draws the theme's title bars
info "Installing packages"
PKGS=(git python kvantum aurorae gtk-update-icon-cache)
[[ $MENU == y ]] && PKGS+=(plasma5support kitemmodels kdeclarative kiconthemes)   # QML modules the menu imports
sudo pacman -S --needed --noconfirm "${PKGS[@]}"

# ---------- theme + icons ----------------------------------------------------
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
info "Installing the Win11OS-dark theme and Win11 icons"
fetch_commit "$THEME_REPO" "$THEME_COMMIT" "$TMP/theme"
fetch_commit "$ICONS_REPO" "$ICONS_COMMIT" "$TMP/icons"
bash "$TMP/theme/install.sh"
bash "$TMP/icons/install.sh"

# Fix 1: the tooltips carry a leftover light stylesheet that overrides the dark
#        one (light text on a light bubble). Drop it.
# Fix 2: dark icons, a cursor theme that exists, and window buttons left where
#        Plasma has them (the theme would move them to the left side).
python3 - "$PLASMA_DIR" "$LNF_ID" <<'EOF'
import gzip, re, sys
from pathlib import Path
share, lnf = Path(sys.argv[1]), sys.argv[2]
for name in ("widgets/tooltip.svgz", "solid/widgets/tooltip.svgz"):
    f = share / "desktoptheme/Win11OS-dark" / name
    svg = gzip.decompress(f.read_bytes()).decode()
    svg = re.sub(r'<style\b(?![^>]*current-color-scheme)[^>]*>.*?</style>', '', svg, flags=re.S)
    f.write_bytes(gzip.compress(svg.encode()))
d = share / "look-and-feel" / lnf / "contents/defaults"
s = d.read_text()
s = re.sub(r'(?m)^Theme=Win11$', 'Theme=Win11-dark', s)
s = re.sub(r'(?m)^cursorTheme=.*$', 'cursorTheme=breeze_cursors', s)
s = re.sub(r'(?m)^ButtonsOn(Left|Right)=.*\n?', '', s)
d.write_text(s)
EOF

# Same as picking Win11OS-dark in Kvantum Manager
mkdir -p "$(dirname "$KVCONF")"
if grep -qs '^theme=' "$KVCONF"; then
  sed -i 's/^theme=.*/theme=Win11OS-dark/' "$KVCONF"
else
  printf '[General]\ntheme=Win11OS-dark\n' > "$KVCONF"
fi
ok "Theme, icons and fixes installed"

# ---------- Start menu -------------------------------------------------------
mkdir -p "$STATE_DIR"
if [[ $MENU == y ]]; then
  info "Installing Menu 11 Next Level"
  fetch_commit "$MENU_REPO" "$MENU_COMMIT" "$TMP/menu"
  # It runs nvidia-smi every 5s while open, even with "Show GPU usage" off,
  # which would wake a powered-down NVIDIA GPU. Turn that off.
  sed -i "s/if shutil.which('nvidia-smi'):/if False:  # nvidia-smi would wake the dGPU/" \
    "$TMP/menu/contents/ui/code/system_info.py"
  grep -q 'if False:  # nvidia-smi' "$TMP/menu/contents/ui/code/system_info.py"
  sed -i '/name="showGpuUsage"/s/true/false/' "$TMP/menu/contents/config/main.xml"
  # A plain QML widget: installing it is just copying it into place
  rm -rf "$MENU_DIR"; mkdir -p "$MENU_DIR"
  cp -r "$TMP/menu/metadata.json" "$TMP/menu/contents" "$MENU_DIR/"
  touch "$STATE_DIR/swap-launcher"
  ok "Start menu installed"
fi

# ---------- apply (needs a running Plasma session) ---------------------------
cat > "$STATE_DIR/apply-once.sh" <<'EOF'
#!/bin/sh
rm -f "$HOME"/.cache/plasma_theme_*.kcache "$HOME"/.cache/plasma-svgelements* "$HOME"/.cache/ksvg-elements*
plasma-apply-lookandfeel -a com.github.yeyushengfan258.Win11OS-dark || exit 1
rm -f "$HOME/.config/autostart/win11os-theme.desktop"

# Start menu: swap the stock launcher for Menu 11 in place, so it keeps its
# spot on the panel. Plasma must be stopped while its panel config is edited.
rc="$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
flag="$HOME/.local/share/win11os-theme/swap-launcher"
[ -e "$flag" ] || exit 0
rm -f "$flag"
n=0   # on a first login the panel config takes a moment to appear
until grep -qsE '^plugin=(org\.kde\.plasma\.kickoff|menu\.11\.next\.level)$' "$rc" || [ "$n" -ge 60 ]; do
  sleep 1; n=$((n+1))
done
if grep -qs '^plugin=org\.kde\.plasma\.kickoff$' "$rc" \
   && systemctl --user is-active --quiet plasma-plasmashell.service; then
  systemctl --user stop plasma-plasmashell.service
  cp "$rc" "$rc.before-menu11"
  sed -i 's/^plugin=org\.kde\.plasma\.kickoff$/plugin=menu.11.next.level/' "$rc"
  systemctl --user start plasma-plasmashell.service
elif ! grep -qs '^plugin=menu\.11\.next\.level$' "$rc"; then
  echo "Couldn't swap the launcher: right-click it -> Show Alternatives -> Menu 11 Next Level"
fi
EOF
mkdir -p "$(dirname "$AUTOSTART")"
cat > "$AUTOSTART" <<EOF
[Desktop Entry]
Type=Application
Name=Apply the Win11OS-dark theme (once)
Exec=sh "$STATE_DIR/apply-once.sh"
OnlyShowIn=KDE;
X-KDE-autostart-phase=2
EOF

if [[ ${XDG_CURRENT_DESKTOP:-} == *KDE* && -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]]; then
  info "Applying it now (the panel restarts if the Start menu is being swapped in)"
  if sh "$STATE_DIR/apply-once.sh"; then
    ok "Applied. Log out and back in so every app picks it up."
  else
    ok "Couldn't apply it here; it will be applied at your next Plasma login."
  fi
else
  ok "Done. It's applied at your next Plasma login; log out and in once more after that."
fi
