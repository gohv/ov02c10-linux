#!/usr/bin/env bash
# Installer for the OmniVision OV02C10 Linux camera stack on Arch Linux / Omarchy.
#
# Usage:
#   ./install.sh [--all] [--driver] [--hibernate] [--libcamera] [--config] [--force-omarchy] [--noconfirm]
#
# Defaults to --all if no component flag is passed.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DO_DRIVER=0
DO_HIBERNATE=0
DO_HIBERNATE_AUTO=0
DO_LIBCAMERA=0
DO_CONFIG=0
FORCE_OMARCHY=0
NOCONFIRM=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Components (defaults to all if none specified):
  --all            Install ov02c10-dkms, patched libcamera 0.7.2, configs, and (on Intel IVSC) ipu-bridge-dkms
  --driver         Build and install ov02c10-dkms kernel driver package
  --hibernate      Build and install ipu-bridge-dkms + systemd S4 hibernation recovery hook (Intel IPU6 + IVSC)
  --libcamera      Build and install patched libcamera 0.7.2-4.1 packages
  --config         Install tuning, udev/modprobe/WirePlumber, and Omarchy relay configs

Options:
  --force-omarchy  Install Omarchy relay env & systemd units even if /usr/share/omarchy is absent
  --noconfirm      Pass --noconfirm to makepkg/pacman
  -h, --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all)           DO_DRIVER=1; DO_HIBERNATE_AUTO=1; DO_LIBCAMERA=1; DO_CONFIG=1; shift ;;
    --driver)        DO_DRIVER=1; shift ;;
    --hibernate)     DO_HIBERNATE=1; shift ;;
    --libcamera)     DO_LIBCAMERA=1; shift ;;
    --config)        DO_CONFIG=1; shift ;;
    --force-omarchy) FORCE_OMARCHY=1; shift ;;
    --noconfirm)     NOCONFIRM=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if (( DO_DRIVER == 0 && DO_HIBERNATE == 0 && DO_HIBERNATE_AUTO == 0 && DO_LIBCAMERA == 0 && DO_CONFIG == 0 )); then
  DO_DRIVER=1
  DO_HIBERNATE_AUTO=1
  DO_LIBCAMERA=1
  DO_CONFIG=1
fi

if (( EUID == 0 )); then
  echo "ERROR: Do not run as root. makepkg must run as a regular user and uses sudo when needed." >&2
  exit 1
fi

if ! command -v makepkg >/dev/null 2>&1 || ! command -v pacman >/dev/null 2>&1; then
  echo "ERROR: This installer targets Arch Linux (pacman/makepkg). See README.md for manual installation on other distributions." >&2
  exit 1
fi

if ! grep -ql '^ov02c10' /sys/class/video4linux/v4l-subdev*/name 2>/dev/null; then
  echo "NOTE: No active ov02c10 V4L2 subdev was detected right now."
  echo "      Continuing anyway (the sensor may be suspended, powered down, or awaiting reboot)."
fi

MAKEPKG_FLAGS=(-si --needed)
if (( NOCONFIRM == 1 )); then
  MAKEPKG_FLAGS+=(--noconfirm)
fi

backup_and_install_user() {
  local src="$1" dst="$2"
  mkdir -p "$(dirname "$dst")"
  if [[ -f "$dst" ]] && ! cmp -s "$src" "$dst"; then
    local bak="${dst}.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$dst" "$bak"
    echo "  Backed up existing $dst -> $bak"
  fi
  install -m644 "$src" "$dst"
  echo "  Installed $dst"
}

backup_and_install_root() {
  local src="$1" dst="$2"
  sudo mkdir -p "$(dirname "$dst")"
  if [[ -f "$dst" ]] && ! cmp -s "$src" "$dst"; then
    local bak="${dst}.bak.$(date +%Y%m%d%H%M%S)"
    sudo cp -a "$dst" "$bak"
    echo "  Backed up existing $dst -> $bak"
  fi
  sudo install -m644 "$src" "$dst"
  echo "  Installed $dst"
}

detect_camera_name() {
  command -v cam >/dev/null 2>&1 || return 1
  local ids
  ids=$(cam -l 2>/dev/null | sed -n 's/^[[:space:]]*[0-9]\+:[[:space:]]*.*(\([^()]*\))[[:space:]]*$/\1/p')
  local count
  count=$(printf '%s\n' "$ids" | sed '/^$/d' | wc -l)
  if (( count == 1 )); then
    printf '%s\n' "$ids"
    return 0
  fi
  return 1
}

has_intel_ivsc() {
  [[ -d /sys/bus/platform/devices/intel_vsc || -d /sys/module/mei_vsc ]] \
    || grep -ql '^INTC10CF' /sys/bus/acpi/devices/*/hid 2>/dev/null
}

install_driver() {
  echo ""
  echo "=== Building and installing ov02c10-dkms ==="
  local krel
  krel="$(uname -r)"
  if [[ ! -d "/lib/modules/${krel}/build" ]]; then
    echo "ERROR: Kernel headers not found at /lib/modules/${krel}/build." >&2
    echo "       Install the headers package for your running kernel (e.g. linux-headers) and re-run." >&2
    exit 1
  fi

  # If an older manual (non-pacman) ov02c10/0.1 DKMS tree exists, unregister it first.
  if [[ -d /usr/src/ov02c10-0.1 ]] && ! pacman -Qo /usr/src/ov02c10-0.1 >/dev/null 2>&1; then
    echo "  Found untracked manual /usr/src/ov02c10-0.1; removing before pacman-managed install..."
    sudo dkms remove ov02c10/0.1 --all || true
    sudo rm -rf /usr/src/ov02c10-0.1
  fi

  (
    cd "$REPO_DIR/ov02c10-dkms"
    makepkg "${MAKEPKG_FLAGS[@]}"
  )

  echo "  ov02c10-dkms installed. Current DKMS status:"
  dkms status ov02c10 || true
}

install_hibernate() {
  echo ""
  echo "=== Building and installing ipu-bridge-dkms (S4 hibernation recovery) ==="
  local krel
  krel="$(uname -r)"
  if [[ ! -d "/lib/modules/${krel}/build" ]]; then
    echo "ERROR: Kernel headers not found at /lib/modules/${krel}/build." >&2
    echo "       Install the headers package for your running kernel (e.g. linux-headers) and re-run." >&2
    exit 1
  fi

  # Clean up any prior manual (non-pacman) ipu-bridge/0.1 DKMS tree or sleep hook.
  if [[ -d /usr/src/ipu-bridge-0.1 ]] && ! pacman -Qo /usr/src/ipu-bridge-0.1 >/dev/null 2>&1; then
    echo "  Found untracked manual /usr/src/ipu-bridge-0.1; removing before pacman-managed install..."
    sudo dkms remove ipu-bridge/0.1 --all || true
    sudo rm -rf /usr/src/ipu-bridge-0.1
  fi
  if [[ -e /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate ]] \
     && ! pacman -Qo /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate >/dev/null 2>&1; then
    echo "  Found untracked /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate; removing before pacman-managed install..."
    sudo rm -f /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate
  fi

  (
    cd "$REPO_DIR/ipu-bridge-dkms"
    makepkg "${MAKEPKG_FLAGS[@]}"
  )

  echo "  ipu-bridge-dkms installed. Current DKMS status:"
  dkms status ipu-bridge || true
}

install_libcamera() {
  echo ""
  echo "=== Building and installing patched libcamera 0.7.2-4.1 ==="
  local cur_ver
  cur_ver="$(pacman -Q libcamera 2>/dev/null | awk '{print $2}' || true)"
  if [[ -n "$cur_ver" && "$cur_ver" != 0.7.2* ]]; then
    echo "WARNING: Installed libcamera is '$cur_ver', but this PKGBUILD targets 0.7.2-4.1."
    echo "         If you are on libcamera 0.8+, see libcamera/master-rebased/ instead."
  fi

  (
    cd "$REPO_DIR/libcamera/0.7.2-arch"
    makepkg "${MAKEPKG_FLAGS[@]}"
  )
}

install_config() {
  echo ""
  echo "=== Installing camera configs ==="
  local xdg_cfg="${XDG_CONFIG_HOME:-$HOME/.config}"
  local has_omarchy=0
  if [[ -x /usr/share/omarchy/bin/omarchy-camera-relay ]] || (( FORCE_OMARCHY == 1 )); then
    has_omarchy=1
  fi

  # System DMA-heap uaccess rule (useful on any systemd desktop running libcamera SoftISP)
  backup_and_install_root \
    "$REPO_DIR/config/etc/udev/rules.d/60-omarchy-camera.rules" \
    /etc/udev/rules.d/60-omarchy-camera.rules

  # WirePlumber rule hiding raw Intel IPU6 ISYS nodes
  backup_and_install_user \
    "$REPO_DIR/config/user/wireplumber/wireplumber.conf.d/51-ipu6-camera-hide.conf" \
    "$xdg_cfg/wireplumber/wireplumber.conf.d/51-ipu6-camera-hide.conf"

  # OV02C10 SoftISP tuning file (black level 4096 + best-effort CCM)
  backup_and_install_user \
    "$REPO_DIR/config/user/omarchy/camera/ipa/simple/ov02c10.yaml" \
    "$xdg_cfg/omarchy/camera/ipa/simple/ov02c10.yaml"

  if (( has_omarchy == 1 )); then
    backup_and_install_root \
      "$REPO_DIR/config/etc/modprobe.d/90-omarchy-camera.conf" \
      /etc/modprobe.d/90-omarchy-camera.conf
    backup_and_install_root \
      "$REPO_DIR/config/etc/modules-load.d/omarchy-camera.conf" \
      /etc/modules-load.d/omarchy-camera.conf

    local env_tmp
    env_tmp="$(mktemp)"
    cp "$REPO_DIR/config/user/omarchy/camera-relay.env" "$env_tmp"
    local detected_cam=""
    if detected_cam="$(detect_camera_name)"; then
      local escaped_cam
      escaped_cam="${detected_cam//\\/\\\\}"
      python3 - "$env_tmp" "$escaped_cam" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
val = sys.argv[2]
lines = p.read_text().splitlines(keepends=True)
out = [f"CAMERA_NAME='{val}'\n" if l.startswith("CAMERA_NAME=") else l for l in lines]
p.write_text("".join(out))
PY
      echo "  Auto-detected libcamera ID: $detected_cam (written as CAMERA_NAME='$escaped_cam')"
    else
      echo "  NOTE: Could not auto-detect a single camera ID via 'cam -l'; using template CAMERA_NAME."
      echo "        Verify with 'cam -l' and update $xdg_cfg/omarchy/camera-relay.env if needed."
    fi

    backup_and_install_user "$env_tmp" "$xdg_cfg/omarchy/camera-relay.env"
    rm -f "$env_tmp"

    backup_and_install_user \
      "$REPO_DIR/config/user/systemd/user/omarchy-camera-relay.service" \
      "$xdg_cfg/systemd/user/omarchy-camera-relay.service"
    backup_and_install_user \
      "$REPO_DIR/config/user/systemd/user/omarchy-camera-guard.service" \
      "$xdg_cfg/systemd/user/omarchy-camera-guard.service"

    sudo udevadm control --reload-rules
    sudo udevadm trigger --subsystem-match=dma_heap || true
    systemctl --user daemon-reload
    systemctl --user enable --now omarchy-camera-relay.service omarchy-camera-guard.service || true
    systemctl --user restart wireplumber.service || true
  else
    sudo udevadm control --reload-rules
    sudo udevadm trigger --subsystem-match=dma_heap || true
    systemctl --user restart wireplumber.service || true
    echo ""
    echo "NOTE: /usr/share/omarchy/bin/omarchy-camera-relay not found, so Omarchy relay"
    echo "      units and v4l2loopback configs were skipped. Pass --force-omarchy to install them."
    echo "      To use the OV02C10 tuning file directly with libcamera, either set:"
    echo "        LIBCAMERA_IPA_CONFIG_PATH=$xdg_cfg/omarchy/camera/ipa"
    echo "      or copy ov02c10.yaml to /usr/share/libcamera/ipa/simple/ov02c10.yaml."
  fi
}

if (( DO_HIBERNATE == 0 && DO_HIBERNATE_AUTO == 1 )); then
  if has_intel_ivsc; then
    DO_HIBERNATE=1
  else
    echo "NOTE: Intel IVSC not detected; skipping ipu-bridge-dkms S4 hibernation fix."
    echo "      Pass --hibernate explicitly if this machine uses Intel IPU6 + IVSC + USB-LJCA."
  fi
fi

(( DO_DRIVER == 1 )) && install_driver
(( DO_HIBERNATE == 1 )) && install_hibernate
(( DO_LIBCAMERA == 1 )) && install_libcamera
(( DO_CONFIG == 1 )) && install_config

echo ""
echo "=== Done ==="
if (( DO_DRIVER == 1 || DO_HIBERNATE == 1 )); then
  echo "Reboot to load the updated kernel module(s) cleanly."
  echo "After reboot, verify with:"
  if (( DO_DRIVER == 1 )); then
    echo "  v4l2-ctl -d \$(grep -l '^ov02c10' /sys/class/video4linux/v4l-subdev*/name | sed 's|.*/\\(v4l-subdev[0-9]*\\)/name|/dev/\\1|') --get-subdev-selection target=crop_bounds"
  fi
  if (( DO_HIBERNATE == 1 )); then
    echo "  dkms status ipu-bridge"
    echo "  ls -la /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate"
  fi
  echo "  $REPO_DIR/tools/camera-bench.sh regression"
elif (( DO_LIBCAMERA == 1 )); then
  if systemctl --user is-active --quiet omarchy-camera-relay.service 2>/dev/null; then
    systemctl --user restart omarchy-camera-relay.service
    echo "Restarted omarchy-camera-relay.service with the updated libcamera libraries."
  fi
fi
