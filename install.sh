#!/usr/bin/env bash
#
# Dotfiles installer for Arch Linux + Hyprland.
#
# What it does:
#   1. installs the required packages (pacman, plus an AUR helper if needed)
#   2. backs up any existing config it is about to replace
#   3. copies the configs into ~/.config and the wallpapers into ~/wallpapers
#   4. sets the weather city, installs the fish plugins (fisher + tide)
#
# Usage: ./install.sh [options]   (see --help)

set -Eeuo pipefail
trap 'echo "error: command failed at line $LINENO" >&2' ERR

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}"
BACKUP_DIR="$CONFIG_DIR/dotfiles-backup-$(date +%Y%m%d-%H%M%S)"

# Folders from .config/ that get installed.
CONFIGS=(hypr waybar swaync rofi kitty fish fastfetch cava btop nvim clipse)

# Packages. Each one is installed from the official repos if it is there,
# otherwise from the AUR (needs yay or paru).
PACKAGES=(
  # compositor and desktop
  hyprland hyprpaper hyprlock hyprshot
  waybar swaync rofi
  xdg-desktop-portal-hyprland
  # terminal, shell and eye candy
  kitty fish fastfetch cava cmatrix btop neovim
  # clipboard, audio, media, files
  clipse wl-clipboard
  pipewire pipewire-pulse wireplumber pamixer pavucontrol playerctl
  thunar
  # needed by the weather script
  python
  # fonts, icons, cursor
  ttf-jetbrains-mono-nerd
  tela-circle-icon-theme-all
  bibata-cursor-theme
)

ASSUME_YES=0
INSTALL_PACKAGES=1
CITY=""

# ---------------------------------------------------------------- helpers ----
log()  { printf '\033[1;34m::\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: ./install.sh [options]

Options:
  -y, --yes          do not ask for confirmation
      --no-packages  skip package installation
      --city NAME    city for the weather module (e.g. "Lisbon", "New York")
                     default: asked interactively; empty = detect from your IP
  -h, --help         show this help

Existing configs are never deleted: they are moved to
  $CONFIG_DIR/dotfiles-backup-<date>/
EOF
}

confirm() {
  [[ $ASSUME_YES -eq 1 ]] && return 0
  local answer
  read -r -p "$1 [y/N] " answer
  [[ $answer =~ ^[Yy]$ ]]
}

# Escape a string for use in the replacement part of "sed s|...|...|".
sed_escape() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }

# --------------------------------------------------------------- arguments ---
while [[ $# -gt 0 ]]; do
  case $1 in
    -y|--yes)       ASSUME_YES=1 ;;
    --no-packages)  INSTALL_PACKAGES=0 ;;
    --city)         [[ $# -ge 2 ]] || die "--city needs a value"; CITY=$2; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              usage; die "unknown option: $1" ;;
  esac
  shift
done

# ------------------------------------------------------------------ checks ---
[[ $EUID -ne 0 ]] || die "do not run this as root (it uses sudo when needed)"
[[ -d $REPO_DIR/.config ]] || die "run this script from the repository folder"

if [[ $INSTALL_PACKAGES -eq 1 ]]; then
  command -v pacman >/dev/null 2>&1 \
    || die "pacman not found. This installer targets Arch Linux; use --no-packages to only copy the configs"
fi

# ---------------------------------------------------------------- packages ---
install_packages() {
  local repo=() aur=() pkg helper=""

  for pkg in "${PACKAGES[@]}"; do
    pacman -Qq "$pkg" >/dev/null 2>&1 && continue
    if pacman -Si "$pkg" >/dev/null 2>&1; then repo+=("$pkg"); else aur+=("$pkg"); fi
  done

  local flags=(--needed)
  [[ $ASSUME_YES -eq 1 ]] && flags+=(--noconfirm)

  if [[ ${#repo[@]} -gt 0 ]]; then
    log "Installing from the official repositories: ${repo[*]}"
    sudo pacman -S "${flags[@]}" "${repo[@]}"
  fi

  if [[ ${#aur[@]} -gt 0 ]]; then
    for h in yay paru; do
      command -v "$h" >/dev/null 2>&1 && { helper=$h; break; }
    done
    if [[ -n $helper ]]; then
      log "Installing with $helper: ${aur[*]}"
      "$helper" -S "${flags[@]}" "${aur[@]}" \
        || warn "some AUR packages failed to install; install them manually: ${aur[*]}"
    else
      warn "no AUR helper (yay/paru) found. Install these manually: ${aur[*]}"
    fi
  fi

  ok "packages done"
}

# ----------------------------------------------------------------- configs ---
backup_and_copy() {
  local name=$1
  local src="$REPO_DIR/.config/$name" dst="$CONFIG_DIR/$name"

  [[ -d $src ]] || { warn "missing in repo, skipping: $name"; return 0; }

  if [[ -e $dst || -L $dst ]]; then
    mkdir -p "$BACKUP_DIR"
    mv "$dst" "$BACKUP_DIR/$name"
    log "backed up $name -> $BACKUP_DIR/$name"
  fi

  mkdir -p "$CONFIG_DIR"
  cp -a "$src" "$dst"
  ok "installed $name"
}

install_wallpapers() {
  [[ -d $REPO_DIR/wallpapers ]] || return 0
  mkdir -p "$HOME/wallpapers"
  cp -a --update=none "$REPO_DIR/wallpapers/." "$HOME/wallpapers/"   # never overwrite your files
  ok "wallpapers copied to ~/wallpapers"
}

# hyprpaper/hyprlock need absolute paths, so the repo stores a placeholder.
fix_home_paths() {
  local f home_escaped
  home_escaped=$(sed_escape "$HOME")
  for f in "$CONFIG_DIR/hypr/hyprpaper.conf" "$CONFIG_DIR/hypr/hyprlock.conf"; do
    if [[ -f $f ]]; then sed -i "s|@HOME@|$home_escaped|g" "$f"; fi
  done
}

make_scripts_executable() {
  if [[ -d $CONFIG_DIR/rofi ]]; then
    find "$CONFIG_DIR/rofi" -name '*.sh' -exec chmod +x {} +
  fi
  if [[ -d $CONFIG_DIR/waybar/scripts ]]; then
    chmod +x "$CONFIG_DIR"/waybar/scripts/*
  fi
}

# ----------------------------------------------------------------- weather ---
set_weather_city() {
  local file="$CONFIG_DIR/waybar/modules/weather.jsonc"
  [[ -f $file ]] || return 0

  if [[ -z $CITY ]]; then
    ok "weather: no city set, the location will be detected from your IP"
    return 0
  fi

  python3 - "$file" "$CITY" <<'PY'
import json, shlex, sys

path, city = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)

data["custom/weather"]["exec"] = "~/.config/waybar/scripts/weather.py " + shlex.quote(city)

with open(path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2, ensure_ascii=False)
    fh.write("\n")
PY
  ok "weather city set to: $CITY"
}

# -------------------------------------------------------------------- fish ---
# Merge the saved tide prompt settings into fish's universal variables file,
# replacing existing values for the same keys and keeping everything else.
merge_fish_variables() {
  local src="$REPO_DIR/.config/fish/fish_variables"
  local dst="$CONFIG_DIR/fish/fish_variables"
  [[ -f $src && -f $dst ]] || return 0

  local tmp
  tmp=$(mktemp)
  awk -F: '
    NR == FNR { if ($0 ~ /^SETUVAR /) { split($1, a, " "); keys[a[2]] = 1 } next }
    { if ($0 ~ /^SETUVAR /) { split($1, a, " "); if (a[2] in keys) next } print }
  ' "$src" "$dst" > "$tmp"
  grep '^SETUVAR ' "$src" >> "$tmp"
  mv "$tmp" "$dst"
}

setup_fish_plugins() {
  if ! command -v fish >/dev/null 2>&1; then
    warn "fish is not installed, skipping the fish plugins"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is not installed, skipping the fish plugins"
    return 0
  fi

  log "Installing fish plugins (fisher + tide)"
  fish -c 'curl -fsSL https://raw.githubusercontent.com/jorgebucaran/fisher/main/functions/fisher.fish | source; and fisher update' \
    || { warn "fisher failed; run 'fisher update' inside fish later"; return 0; }

  # Installing tide resets its settings, so put ours back afterwards.
  merge_fish_variables
  ok "fish plugins installed"
}

# -------------------------------------------------------------------- main ---
main() {
  log "Dotfiles will be installed to: $CONFIG_DIR"
  log "Configs: ${CONFIGS[*]}"
  confirm "Existing configs with the same names will be backed up and replaced. Continue?" \
    || die "aborted"

  if [[ $INSTALL_PACKAGES -eq 1 ]]; then
    install_packages
  else
    warn "skipping package installation (--no-packages); make sure the dependencies are installed"
  fi

  local name
  for name in "${CONFIGS[@]}"; do
    backup_and_copy "$name"
  done

  install_wallpapers
  fix_home_paths
  make_scripts_executable

  if [[ -z $CITY && $ASSUME_YES -eq 0 && -t 0 ]]; then
    read -r -p "Weather city (leave empty to detect from your IP): " CITY
  fi
  set_weather_city

  if confirm "Install the fish plugins (fisher + tide prompt)?"; then
    setup_fish_plugins
  fi

  echo
  ok "done"
  [[ -d $BACKUP_DIR ]] && log "your previous configs are in: $BACKUP_DIR"
  cat <<EOF

Next steps:
  1. Edit the monitor line in ~/.config/hypr/hyprland.lua
     (run 'hyprctl monitors' to find your output name).
  2. Check the keyboard layout in the same file (kb_layout is "br" by default).
  3. Log out and start Hyprland again, or run 'hyprctl reload'.
  4. Open a new terminal so the fish prompt loads.
EOF
}

main
