# OmniVision OV02C10 Camera Stack for Linux (`DKMS` + `libcamera` + SoftISP)

A self-contained, reproducible driver and `libcamera` patch stack for laptops equipped with the **OmniVision OV02C10** (`1928x1092`, `SGRBG10`) MIPI CSI-2 camera sensor on Linux — commonly paired with **Intel IPU6** (Alder Lake, Raptor Lake, Meteor Lake) across Dell XPS / Latitude, ThinkPad, HP, ASUS, and similar laptops.

Packaged for **Arch Linux** and **[Omarchy](https://omarchy.org/)** via `PKGBUILD` + DKMS, with upstream-style patches for any Linux distribution and `libcamera` master.

## Reference Hardware & Verification Environment

The kernel driver (`ov02c10-dkms`), `libcamera` patches, and `ov02c10.yaml` tuning file apply to **any Linux system using the OV02C10 sensor**. All measurements below were verified on:

| Component | Tested Reference System |
|---|---|
| Sensor | OmniVision `OV02C10` (`OVTI02C1:00`, `1928x1092` `SGRBG10`) |
| Reference Laptop | Dell XPS 13 9340 (board `0CH5X9`, BIOS `1.24.0`) |
| ISP / Bridge | Intel Meteor Lake IPU6-v4 (`8086:7d19`, rev 6), USB-LJCA + Intel IVSC |
| OS / Kernel | Omarchy 4.6.0 (Arch Linux), kernel `7.3.6-15-omarchy` |
| libcamera | Arch `0.7.2-4.1` (patched) and `0.8.0-dev` (`5a71819`) |

## What This Fixes

Out of the box on Linux `7.3.x` + `libcamera 0.7.2`, the OV02C10 with `libcamera`'s Software ISP suffers from missing V4L2 selection ioctls, missing `CameraSensorHelper` / `CameraSensorProperties` entries, biased SoftISP auto white balance under backlit or coloured scenes, noisy AGC gain steps, and a top-left-pinned GPU debayer crop on 4:3 streams.

| Area | Before (Stock `7.3.6` + `libcamera 0.7.2-4`) | After (This Repo) |
|---|---|---|
| Kernel `ov02c10` selection ioctl | `VIDIOC_SUBDEV_G_SELECTION` fails (`ENOTTY`) | Reports `(0,0)/1928x1092` on `native_size`, `crop_bounds`, `crop_default`, `crop` |
| Sensor helper & static properties | Warnings: no helper / no properties; guessed gain & black level | `CameraSensorHelperOv02c10` (`1/16` linear gain `1.0x–15.5x`, black level `4096`) + `CameraSensorProperties` (`1116 nm` pixel pitch, test patterns); zero warnings |
| Hardware black level | Unverified default | Measured dark-frame raw Bayer pedestal: `Gr=64.32, R=64.28, B=64.24, Gb=64.59` (10-bit = `0x40 ± 1` → `4096` in 16-bit) |
| Backlit AWB (`7.86%` clipped window) | `R/G = 0.772`, `B/G = 0.819` (`22.8%` off neutral) | `R/G = 0.998`, `B/G = 0.970` (`3.0%` max dev) |
| Coloured-object AWB (`13.6%` coloured) | `R/G = 0.912`, `B/G = 0.993` (`8.8%` off neutral) | `R/G = 1.000`, `B/G = 1.000` (`0.0%` dev) |
| GPU debayer `640x480` crop in `1920x1080` | Top-left `(33, 18)` (`-207 px` off-centre) | Centred `(243, 0)` (`+3 px`, `NCC = 0.9882`, Intel Arc MTL EGL) |
| AGC ripple / step size | `8.13 DN` static ripple | Minimum gain step derived from sensor helper (`0.0625x`); on `0.8.0-dev` `libipa::agc::Agc`: `0.076 DN RMS`, `0.30–0.47 s` cold-start convergence |
| S4 hibernation (IPU6 + IVSC + USB-LJCA) | `usb3` power loss drops `usb_ljca` / IVSC SRAM FW; `intel-ipu6` fails CSE FW auth (`-110`); `ipu-bridge` leaks swnode refs and never reattaches `OVTI02C1-4` / `INTC10CF-4` (`mei-csi` `-ENXIO`) until reboot | Clean pre-hibernate teardown & async post-wake reload (`ipu6-ivsc-hibernate`) + patched `ipu-bridge` DKMS; recovers in ~14–15 s across real S4 hibernate/wake and repeated reload cycles with zero kernel warnings |

## Repository Layout

```text
ov02c10-linux/
├── ov02c10-dkms/
│   ├── PKGBUILD                                         # Arch pacman-tracked DKMS package
│   ├── dkms.conf                                        # DKMS build config (auto-rebuilds on kernel updates)
│   ├── Makefile                                         # Out-of-tree Kbuild Makefile
│   ├── ov02c10.c                                        # Linux 7.3.6 ov02c10.c with get_selection implemented
│   └── 0001-media-i2c-ov02c10-Implement-get_selection.patch  # Clean upstream patch (checkpatch --strict: 0/0/0)
├── ipu-bridge-dkms/
│   ├── PKGBUILD                                         # Arch pacman-tracked DKMS + systemd sleep hook package
│   ├── dkms.conf                                        # DKMS build config (auto-rebuilds on kernel updates)
│   ├── Makefile                                         # Out-of-tree Kbuild Makefile
│   ├── ipu-bridge.c                                     # Linux 7.3.6 ipu-bridge.c with IVSC/sensor fwnode reattachment & refcount fix
│   ├── ipu6-ivsc-hibernate                              # /usr/lib/systemd/system-sleep/ hook for S4 hibernation & hybrid-sleep
│   └── 0001-media-pci-intel-ipu-bridge-Reattach-IVSC-fwnode-on-r.patch  # Clean upstream patch (checkpatch --strict: 0/0/0)
├── libcamera/
│   ├── 0.7.2-arch/                                      # Arch libcamera 0.7.2-4.1 PKGBUILD + 7 backport patches
│   └── master-rebased/                                  # 5 patches rebased onto libcamera master (0.8.0-dev)
├── config/
│   ├── etc/
│   │   ├── modprobe.d/90-omarchy-camera.conf            # v4l2loopback "Front Camera" options
│   │   ├── modules-load.d/omarchy-camera.conf           # Auto-load v4l2loopback at boot
│   │   └── udev/rules.d/60-omarchy-camera.rules         # DMA heap uaccess grant for SoftISP
│   └── user/
│       ├── omarchy/camera-relay.env                     # Relay config (install.sh auto-detects CAMERA_NAME via cam -l)
│       ├── omarchy/camera/ipa/simple/ov02c10.yaml       # SoftISP tuning (BLC 4096 + best-effort CCM)
│       ├── systemd/user/omarchy-camera-relay.service    # Omarchy webcam relay unit
│       ├── systemd/user/omarchy-camera-guard.service    # Relay watchdog (stands down on libcamera 0.8+)
│       └── wireplumber/wireplumber.conf.d/51-ipu6-camera-hide.conf  # Hide 48 internal IPU6 ISYS V4L2 nodes
├── tools/
│   └── camera-bench.sh                                  # Verification & benchmarking harness
├── install.sh                                           # Modular Arch / Omarchy installer
├── uninstall.sh                                         # Clean rollback to stock kernel & Arch packages
└── LICENSE                                              # GPL-2.0-only (see Credits & Licensing for per-file SPDX)
```

## Quick Install (Arch Linux / Omarchy)

Prerequisites:
- Kernel headers for your running kernel (e.g., `linux-headers`, or your custom kernel's `-headers` package)
- `base-devel`, `git`, `dkms`, and (if using the Omarchy `v4l2loopback` webcam relay) `v4l2loopback-dkms`

```bash
git clone https://github.com/gohv/ov02c10-linux.git
cd ov02c10-linux
./install.sh
```

Or install individual components:

```bash
./install.sh --driver      # Build & install ov02c10-dkms only
./install.sh --hibernate   # Build & install ipu-bridge-dkms + S4 systemd sleep hook (Intel IPU6 + IVSC)
./install.sh --libcamera   # Build & install patched libcamera 0.7.2-4.1 only
./install.sh --config      # Install tuning, udev, WirePlumber, and Omarchy relay configs
```

When run with no flags (`--all`), `install.sh` automatically includes `--hibernate` when Intel IVSC is detected on the system (skipping it on non-IVSC systems unless `--hibernate` is passed explicitly).

When running `--config` on Omarchy, `install.sh` automatically detects your machine's `libcamera` camera ID via `cam -l` and writes `CAMERA_NAME` into `~/.config/omarchy/camera-relay.env` (doubling backslashes as required by GStreamer). On non-Omarchy Arch desktops, `--config` installs the DMA-heap udev rule, WirePlumber IPU6 hide rule, and `ov02c10.yaml` tuning file while skipping Omarchy-only systemd units.

After `--driver` or `--hibernate`, **reboot** so the updated kernel module(s) load cleanly into the CSI-2 / IPU6 pipeline.

> **Secure Boot note:** DKMS compiles out-of-tree unsigned kernel modules. If you have Secure Boot enabled with kernel module signature enforcement, you must enroll a MOK / sign the DKMS modules.

### Manual Arch Installation

```bash
# 1. Sensor kernel driver (DKMS)
cd ov02c10-dkms && makepkg -si

# 2. Optional (Intel IPU6 + IVSC + USB-LJCA): S4 hibernation recovery (DKMS + sleep hook)
cd ../ipu-bridge-dkms && makepkg -si

# 3. Patched libcamera 0.7.2-4.1 (builds & signs libcamera, libcamera-ipa, libcamera-tools, gst-plugin-libcamera)
cd ../libcamera/0.7.2-arch && makepkg -si
```

## Non-Arch Distributions & Other Kernel Versions

- **Other Linux kernels (not `7.3.x`):** `ov02c10-dkms/ov02c10.c` and `ipu-bridge-dkms/ipu-bridge.c` are based on Linux `7.3.6`. If your kernel's V4L2/CCI/fwnode APIs differ, fetch `drivers/media/i2c/ov02c10.c` and `drivers/media/pci/intel/ipu-bridge.c` for your exact kernel version and apply the clean upstream patches (`ov02c10-dkms/0001-media-i2c-ov02c10-Implement-get_selection.patch` and `ipu-bridge-dkms/0001-media-pci-intel-ipu-bridge-Reattach-IVSC-fwnode-on-r.patch`). Note that `ipu-bridge-dkms/ipu-bridge.c` also omits the driverless `HIMX1092` sensor table entry so laptops with an ACPI `HIMX1092:00` IR presence sensor (such as the Dell XPS 13 9340) do not stall `isys_notifier_complete()`.
- **S4 hibernation hook on non-Arch systemd distros:** Install `ipu-bridge-dkms/ipu6-ivsc-hibernate` to `/usr/lib/systemd/system-sleep/ipu6-ivsc-hibernate` (mode `755`) alongside the patched `ipu-bridge` module. It acts only on `hibernate` and `hybrid-sleep` (including phase 2 of `suspend-then-hibernate`), using `rmmod` so `ipu_bridge` stays loaded.
- **Non-Omarchy desktops using PipeWire + `libcamera`:** Copy `config/user/omarchy/camera/ipa/simple/ov02c10.yaml` to `/usr/share/libcamera/ipa/simple/ov02c10.yaml` (or point `LIBCAMERA_IPA_CONFIG_PATH` to its parent `ipa/` directory) and install `config/etc/udev/rules.d/60-omarchy-camera.rules` so the active user can allocate DMA-heap buffers for SoftISP.
- **`libcamera` master / upcoming `0.8.0`:** Apply the 5 patches in `libcamera/master-rebased/` (Patch 2/5 saturated-pixel exclusion and Patch 4/5 `libipa::agc::Agc` are already upstream in master). Note that `libcamera` master renamed the SoftISP tuning directory from `ipa/simple/` to `ipa/softisp/`.
- **System upgrades on Arch:** `pacman -Syu` keeps `0.7.2-4.1` over `0.7.2-4`, and will offer to upgrade once Arch ships `libcamera >= 0.7.2-5` or `0.8.0`. Either upgrade to `0.8.0` (once upstream merges these patches) or rebuild with `libcamera/master-rebased/`.

## Verification

After rebooting, verify the kernel selection ioctl and full stack:

```bash
# 1. Confirm DKMS modules are active
dkms status ov02c10
modinfo -F filename ov02c10     # expect .../updates/dkms/ov02c10.ko.zst
dkms status ipu-bridge          # if --hibernate was installed
modinfo -F filename ipu_bridge  # expect .../updates/dkms/ipu-bridge.ko.zst

# 2. Confirm V4L2 get_selection works on the sensor subdev
SUBDEV=$(grep -l '^ov02c10' /sys/class/video4linux/v4l-subdev*/name | sed 's|.*/\(v4l-subdev[0-9]*\)/name|/dev/\1|')
v4l2-ctl -d "$SUBDEV" --get-subdev-selection target=native_size
v4l2-ctl -d "$SUBDEV" --get-subdev-selection target=crop_bounds

# 3. Verify libcamera enumeration (zero sensor helper / property / selection warnings)
./tools/camera-bench.sh enum

# 4. End-to-end Omarchy relay health & live capture check
./tools/camera-bench.sh regression

# 5. Optional (if --hibernate was installed): hibernate, wake, wait ~15 s, and inspect hook + live capture
journalctl -b -0 -t ipu6-ivsc-hibernate --no-pager
./tools/camera-bench.sh regression

# 6. Optional: stop the relay temporarily and verify GPU crop centring
systemctl --user stop omarchy-camera-guard.service omarchy-camera-relay.service
./tools/camera-bench.sh crop
systemctl --user start omarchy-camera-relay.service omarchy-camera-guard.service
```

## Known Platform Quirks & Limitations (Intel IPU6 / IVSC)

1. **IVSC-managed sensor power (no `INT3472` GPIO/clock on some laptops):** On the reference Dell XPS 13 9340 (`0CH5X9`, BIOS `1.24.0`), ACPI DSDT `_DEP` for `OVTI02C1:00` lists only Intel IVSC and USB-LJCA (`INT3472` is wired to a separate sensor). Sensor power/clock sequencing on such laptops is owned by IVSC firmware rather than `int3472`.
2. **IVSC rapid-reopen cooldown:** On Intel IVSC systems, closing the camera and immediately re-opening it with zero delay (for example switching from processed video to raw DNG capture) can cause `mei_csi` to return `-EINVAL` (`-22`) followed by `-ETIMEDOUT` (`-110`) until reboot. Leaving ~2 seconds between consecutive camera opens avoids this.
3. **S4 hibernation vs `s2idle` suspend:** Plain `s2idle` suspend/resume preserves USB3 power and IVSC SRAM firmware. S4 hibernation (including phase 2 of `suspend-then-hibernate`) cuts USB3 power, causing stock `7.3.6` `usb_ljca` (no `.reset_resume`), `mei_vsc` (no-op `.resume`), `intel_ipu6` (CSE FW authentication failure `-110` on restore), and `ipu-bridge` (unbalanced sensor/IVSC `software_node` refcounts and no fwnode reattachment on re-probe) to lose the camera until reboot. Installing `ipu-bridge-dkms` (`./install.sh --hibernate`, enabled automatically on Intel IVSC systems) fixes all of these and restores the camera cleanly ~14–15 s after waking from hibernation (verified across repeated live teardown/reload cycles and real S4 hibernation on the Dell XPS 13 9340).
4. **Cold-start AGC speed (`0.7.2` vs `0.8.0-dev`):** `libcamera 0.7.2`'s legacy MSV AGC takes ~10 s to climb from a true cold sensor reset (`gain=1.0x` → `15.5x`, while warm re-opens start bright immediately). `libcamera 0.8.0-dev` replaces it with `libipa::agc::Agc` (`0.30–0.47 s` cold-start convergence), **however** `0.8.0-dev`'s `simple` pipeline currently prefers packed `SGRBG10_CSI2P`, which triggers `intel_ipu6_isys csi2-4 Transfer FIFO overflow` on Meteor Lake IPU6-v4 + kernel `7.3.6`. `0.7.2` selects unpacked `SGRBG10` with zero FIFO overflows, which is why `0.7.2-4.1` is packaged here as the stable daily driver.
5. **CCM calibration:** `ov02c10.yaml`'s black level (`4096`) is measured from covered-lens raw DNG captures; the colour correction matrix (`Ccm`) is a hand-tuned best-effort starting point rather than a ColorChecker-calibrated profile.

## Rollback / Uninstall

```bash
./uninstall.sh --all
```

Or revert individual pieces (`--driver`, `--hibernate`, `--libcamera`, `--config`). Reboot after `--driver` or `--hibernate` to reload the stock in-tree kernel module(s).

## Credits & Licensing

Each component retains its original upstream authorship and SPDX license:

- **Kernel `ov02c10` driver (`GPL-2.0-only`):** Based on Linux `7.3.6` `drivers/media/i2c/ov02c10.c` (Intel Corporation, Hans de Goede, Heimir Thor Sverrisson) with `get_selection` support added.
- **Kernel `ipu-bridge` driver (`GPL-2.0`):** Based on Linux `7.3.6` `drivers/media/pci/intel/ipu-bridge.c` (Dan Scally) with balanced sensor/IVSC software-node refcounting and re-probe fwnode reattachment added for S4 hibernation recovery.
- **`libcamera` OV02C10 & SoftISP patches (`LGPL-2.1-or-later` / `GPL-2.0-or-later`):**
  - `CameraSensorHelperOv02c10`, saturated-pixel AWB exclusion, neutral-pixel AWB estimation, AGC minimum gain step, and GPU debayer crop centring by **Martin Neiva de Carvalho** (posted to `libcamera-devel`).
  - OV02C10 sensor gain conversion unit test by **Birk Skyum** (posted to `libcamera-devel`).
  - Arch Linux `libcamera` `PKGBUILD` and Python 3.14 macro fix by **David Runge** and **Carl Smedstad**.
- **`ov02c10.yaml` tuning file (`CC0-1.0`):** Black level verified on hardware; starting CCM inspired by **hfb0**'s `galaxy-book-ipu6` (`CC0-1.0`).
- **Omarchy relay & WirePlumber configuration templates:** Adapted from Omarchy's userland webcam relay schema (`RELAY_SCHEMA=2`).
