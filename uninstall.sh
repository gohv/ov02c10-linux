#!/usr/bin/env bash
# Uninstaller / rollback helper for ov02c10-linux on Arch Linux / Omarchy.
#
# Usage:
#   ./uninstall.sh [--driver] [--hibernate] [--libcamera] [--config] [--all]

set -euo pipefail

DO_DRIVER=0
DO_HIBERNATE=0
DO_LIBCAMERA=0
DO_CONFIG=0

usage() {
  cat <<'EOF'
Usage: ./uninstall.sh [options]

Specify at least one component to remove/revert:
  --driver     Remove ov02c10-dkms (reverts to stock in-tree kernel ov02c10 after reboot)
  --hibernate  Remove ipu-bridge-dkms and systemd S4 hibernation recovery hook
  --libcamera  Restore stock Arch extra/libcamera packages
  --config     Disable Omarchy relay units and remove installed config files
  --all        Revert all of the above
  -h, --help   Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --driver)    DO_DRIVER=1; shift ;;
    --hibernate) DO_HIBERNATE=1; shift ;;
    --libcamera) DO_LIBCAMERA=1; shift ;;
    --config)    DO_CONFIG=1; shift ;;
    --all)       DO_DRIVER=1; DO_HIBERNATE=1; DO_LIBCAMERA=1; DO_CONFIG=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if (( DO_DRIVER == 0 && DO_HIBERNATE == 0 && DO_LIBCAMERA == 0 && DO_CONFIG == 0 )); then
  usage >&2
  exit 2
fi

if (( EUID == 0 )); then
  echo "ERROR: Do not run as root; sudo is called only where needed." >&2
  exit 1
fi

if (( DO_DRIVER == 1 )); then
  echo "=== Removing ov02c10-dkms ==="
  if pacman -Qi ov02c10-dkms >/dev/null 2>&1; then
    sudo pacman -Rns ov02c10-dkms
  elif dkms status ov02c10/0.1 2>/dev/null | grep -q ov02c10; then
    sudo dkms remove ov02c10/0.1 --all
    sudo rm -rf /usr/src/ov02c10-0.1
  else
    echo "  ov02c10-dkms is not installed."
  fi
fi

if (( DO_HIBERNATE == 1 )); then
  echo "=== Removing ipu-bridge-dkms and S4 hibernation hook ==="
  if pacman -Qi ipu-bridge-dkms >/dev/null 2>&1; then
    sudo pacman -Rns ipu-bridge-dkms
  else
    if dkms status ipu-bridge/0.1 2>/dev/null | grep -q ipu-bridge; then
      sudo dkms remove ipu-bridge/0.1 --all
      sudo rm -rf /usr/src/ipu-bridge-0.1
    fi
    if [[ -e /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate ]]; then
      sudo rm -f /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate
      echo "  Removed /usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate"
    else
      echo "  ipu-bridge-dkms is not installed."
    fi
  fi
fi

if (( DO_LIBCAMERA == 1 )); then
  echo "=== Restoring stock Arch extra libcamera packages ==="
  sudo pacman -S extra/libcamera extra/libcamera-ipa extra/libcamera-tools extra/gst-plugin-libcamera
  if systemctl --user is-active --quiet omarchy-camera-relay.service 2>/dev/null; then
    systemctl --user restart omarchy-camera-relay.service || true
  fi
fi

if (( DO_CONFIG == 1 )); then
  echo "=== Removing installed camera configs ==="
  xdg_cfg="${XDG_CONFIG_HOME:-$HOME/.config}"
  systemctl --user disable --now omarchy-camera-guard.service omarchy-camera-relay.service 2>/dev/null || true

  rm -f \
    "$xdg_cfg/systemd/user/omarchy-camera-relay.service" \
    "$xdg_cfg/systemd/user/omarchy-camera-guard.service" \
    "$xdg_cfg/omarchy/camera-relay.env" \
    "$xdg_cfg/omarchy/camera/ipa/simple/ov02c10.yaml" \
    "$xdg_cfg/wireplumber/wireplumber.conf.d/51-ipu6-camera-hide.conf"

  sudo rm -f \
    /etc/modprobe.d/90-omarchy-camera.conf \
    /etc/modules-load.d/omarchy-camera.conf \
    /etc/udev/rules.d/60-omarchy-camera.rules

  sudo udevadm control --reload-rules
  systemctl --user daemon-reload
  systemctl --user restart wireplumber.service 2>/dev/null || true
fi

echo ""
echo "=== Rollback complete ==="
if (( DO_DRIVER == 1 || DO_HIBERNATE == 1 )); then
  echo "Reboot to reload the stock in-tree kernel module(s)."
fi
