#!/usr/bin/env bash
# Measurement and verification harness for the Dell XPS 13 9340 OV02C10 camera stack.
#
# Usage:
#   tools/camera-bench.sh [--cam PATH] [--ipa-path DIR] <subcommand> [args...]
#
# Subcommands:
#   enum                 Enumerate camera + log helper/tuning/exposure/gain/EGL lines
#   agc [opts]           Time-to-exposure & RMS ripple test
#                        opts: --frames N (default 300) --runs N (default 1) --cold-start
#   metadata             Print AnalogueGain, ExposureTime, SensorBlackLevels metadata
#   awb [IMAGE]          Measure centre-ROI R/G, B/G, neutral deviation (captures if no IMAGE)
#   crop                 Capture 640x480 and 1920x1080 and register crop window origin/size
#   raw [opts]           Capture raw SGRBG10 1928x1092 frames (.dng) & compute Bayer channel stats
#                        opts: --frames N (default 10) --out DIR
#   relay [opts]         Inspect relay health, fds, CPU, and capture wallclock-timed frames
#                        opts: --seconds N (default 10) --cold-start
#   regression           End-to-end health check against the live Omarchy camera relay

set -euo pipefail

CAM_BIN="cam"
IPA_PATH="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/camera/ipa"

find_ov02c10_subdev() {
  for d in /dev/v4l-subdev*; do
    [ -e "$d" ] || continue
    local name
    name=$(cat "/sys/class/video4linux/$(basename "$d")/name" 2>/dev/null || true)
    if [[ "$name" == ov02c10* ]]; then
      echo "$d"
      return 0
    fi
  done
  return 1
}

find_relay_dev() {
  local dev=""
  if command -v omarchy-capture-webcam-list >/dev/null 2>&1; then
    dev=$(omarchy-capture-webcam-list 2>/dev/null | awk '/Front Camera/ {print $1; exit}')
  fi
  if [ -n "$dev" ] && [ -e "$dev" ]; then
    echo "$dev"
    return 0
  fi
  for v in /dev/video*; do
    [ -e "$v" ] || continue
    local name
    name=$(cat "/sys/class/video4linux/$(basename "$v")/name" 2>/dev/null || true)
    if [[ "$name" == "Front Camera" ]]; then
      echo "$v"
      return 0
    fi
  done
  return 1
}

reset_sensor_cold_start() {
  local sd
  sd=$(find_ov02c10_subdev) || { echo "ERROR: ov02c10 subdev not found" >&2; exit 1; }
  v4l2-ctl -d "$sd" -c analogue_gain=16,exposure=2320
}

# Global options
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cam)
      CAM_BIN="$2"; shift 2 ;;
    --ipa-path)
      IPA_PATH="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      break ;;
  esac
done

SUBCMD="${1:-}"
shift || true

[ -n "$SUBCMD" ] || { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

run_cam() {
  if [ -d "$IPA_PATH" ]; then
    LIBCAMERA_IPA_CONFIG_PATH="$IPA_PATH" "$CAM_BIN" "$@"
  else
    "$CAM_BIN" "$@"
  fi
}

cmd_enum() {
  echo "=== cam binary: $CAM_BIN ==="
  echo "=== LIBCAMERA_IPA_CONFIG_PATH: $IPA_PATH ==="
  LIBCAMERA_LOG_LEVELS='CameraSensor*:DEBUG,IPASoft*:DEBUG,IPAProxy:INFO,SimplePipeline:INFO,eGL:INFO' \
    run_cam -l 2>&1
}

cmd_metadata() {
  LIBCAMERA_LOG_LEVELS='IPASoft*:DEBUG,IPAProxy:INFO,eGL:INFO' \
    run_cam -c 1 --capture=5 --metadata 2>&1 \
    | grep -E 'libcamera|Using tuning|IPASoft|EGL:|AnalogueGain|ExposureTime|SensorBlackLevels' || true
}

cmd_agc() {
  local frames=300 runs=1 cold=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --frames) frames="$2"; shift 2 ;;
      --runs) runs="$2"; shift 2 ;;
      --cold-start) cold=1; shift ;;
      *) echo "Unknown agc option: $1" >&2; exit 2 ;;
    esac
  done

  for run in $(seq 1 "$runs"); do
    [ "$run" -gt 1 ] && sleep 2
    local outdir="/tmp/camera-bench-agc-r${run}"
    rm -rf "$outdir" && mkdir -p "$outdir"
    if [ "$cold" -eq 1 ]; then
      reset_sensor_cold_start
    fi
    echo "=== AGC run ${run}/${runs} (frames=${frames}, cold_start=${cold}, cam=${CAM_BIN}) ==="
    LIBCAMERA_LOG_LEVELS='IPASoft*:DEBUG,IPAProxy:INFO,eGL:INFO' \
      run_cam -c 1 --capture="$frames" --metadata --file="$outdir/f_#.ppm" \
      > "$outdir/meta.log" 2> "$outdir/agc.log"

    grep -E 'Using tuning|IPASoft|EGL: GL_RENDERER|BlackLevel|black level' "$outdir/agc.log" | grep -v 'exposureMSV' | head -n 12 || true

    python3 - "$outdir" <<'PY'
import glob, sys
import numpy as np
from PIL import Image

outdir = sys.argv[1]
files = sorted(glob.glob(f"{outdir}/f_*.ppm"))
if not files:
    print("ERROR: no frames captured")
    sys.exit(1)

lumas = []
for f in files:
    im = Image.open(f).convert("RGB").resize((64, 64))
    arr = np.asarray(im, dtype=np.float64)
    luma = float((0.2126 * arr[:, :, 0] + 0.7152 * arr[:, :, 1] + 0.0722 * arr[:, :, 2]).mean())
    lumas.append(luma)

n = len(lumas)
steady_slice = lumas[max(0, n - 60):]
steady = float(np.mean(steady_slice))
target90 = 0.90 * steady
t90_frame = next((i for i, v in enumerate(lumas) if v >= target90 and i > 0), None)

settled = np.array(lumas[max(0, n // 2):], dtype=np.float64)
ripple_rms = float(np.sqrt(np.mean((settled - settled.mean()) ** 2))) if len(settled) > 1 else 0.0
diffs_rms = float(np.sqrt(np.mean(np.diff(settled) ** 2))) if len(settled) > 2 else 0.0

sample_idx = sorted(set([0, 15, 30, 45, 60, 90, 120, 180, 240, n - 1]))
for idx in sample_idx:
    if idx < n:
        print(f"  frame {idx:4d} ({idx/30.0:5.2f}s): luma={lumas[idx]:6.2f}")

t90_s = f"{t90_frame/30.0:.2f}s (frame {t90_frame})" if t90_frame is not None else "never"
luma_2s = lumas[min(60, n - 1)]
pct_2s = (100.0 * luma_2s / steady) if steady > 0 else 0.0
print(f"  steady_luma={steady:.2f}/255 | at_2s={luma_2s:.2f} ({pct_2s:.1f}% of steady) | time_to_90pct={t90_s}")
print(f"  settled_ripple_rms={ripple_rms:.3f} DN | frame_to_frame_rms={diffs_rms:.3f} DN")
PY
    echo "  first/last AGC log:"
    grep -E 'exp [0-9]+ again' "$outdir/agc.log" | head -n 3 | sed 's/^/    /' || true
    grep -E 'exp [0-9]+ again' "$outdir/agc.log" | tail -n 3 | sed 's/^/    /' || true
    echo "  first/last AnalogueGain metadata:"
    grep -E 'AnalogueGain|ExposureTime|SensorBlackLevels' "$outdir/meta.log" | head -n 3 | sed 's/^/    /' || true
    grep -E 'AnalogueGain|ExposureTime|SensorBlackLevels' "$outdir/meta.log" | tail -n 3 | sed 's/^/    /' || true
  done
}

cmd_awb() {
  local img="${1:-}"
  if [ -z "$img" ]; then
    rm -rf /tmp/camera-bench-awb && mkdir -p /tmp/camera-bench-awb
    LIBCAMERA_LOG_LEVELS='IPASoft*:INFO,IPAProxy:INFO' \
      run_cam -c 1 --capture=90 --file=/tmp/camera-bench-awb/f_#.ppm >/dev/null 2>&1
    img=$(ls -1 /tmp/camera-bench-awb/f_*.ppm | sort | tail -n 1)
  fi
  python3 - "$img" <<'PY'
import sys, numpy as np
from PIL import Image

im = Image.open(sys.argv[1]).convert("RGB")
arr = np.asarray(im, dtype=np.float64)
h, w, _ = arr.shape
roi = arr[h//3:2*h//3, w//3:2*w//3, :]
srgb_mean = roi.mean(axis=(0, 1))
lin = np.where(roi / 255.0 <= 0.04045, (roi / 255.0) / 12.92, ((roi / 255.0 + 0.055) / 1.055) ** 2.4)
lin_mean = lin.mean(axis=(0, 1))
sat_pct = float((arr.max(axis=2) >= 254).mean() * 100.0)

rg_srgb = srgb_mean[0] / srgb_mean[1] if srgb_mean[1] > 0 else 0
bg_srgb = srgb_mean[2] / srgb_mean[1] if srgb_mean[1] > 0 else 0
rg_lin = lin_mean[0] / lin_mean[1] if lin_mean[1] > 0 else 0
bg_lin = lin_mean[2] / lin_mean[1] if lin_mean[1] > 0 else 0
dev_lin = max(abs(rg_lin - 1.0), abs(bg_lin - 1.0))

print(f"Image: {sys.argv[1]} ({w}x{h}), saturated_px={sat_pct:.2f}%")
print(f"Centre ROI sRGB mean: R={srgb_mean[0]:.1f} G={srgb_mean[1]:.1f} B={srgb_mean[2]:.1f} | R/G={rg_srgb:.3f} B/G={bg_srgb:.3f}")
print(f"Centre ROI linear   : R/G={rg_lin:.3f} B/G={bg_lin:.3f} | max_dev_from_1.0={dev_lin:.3f}")
PY
}

cmd_crop() {
  local outdir="/tmp/camera-bench-crop"
  rm -rf "$outdir" && mkdir -p "$outdir"
  echo "=== Capturing 1920x1080 reference (60 frames) ==="
  LIBCAMERA_LOG_LEVELS='eGL:INFO,IPASoft:INFO' \
    run_cam -c 1 -s width=1920,height=1080 --capture=60 --file="$outdir/hd_#.ppm" 2>&1 \
    | grep -E 'Configuring|EGL: GL_RENDERER|Using tuning' || true
  # Cool down briefly so Intel IVSC finishes tearing down CSI-2 ownership.
  sleep 2
  echo "=== Capturing 640x480 test stream (60 frames) ==="
  LIBCAMERA_LOG_LEVELS='eGL:INFO,IPASoft:INFO' \
    run_cam -c 1 -s width=640,height=480 --capture=60 --file="$outdir/vga_#.ppm" 2>&1 \
    | grep -E 'Configuring|EGL: GL_RENDERER|Using tuning' || true

  local hd vga
  hd=$(ls -1 "$outdir"/hd_*.ppm | sort | tail -n 1)
  vga=$(ls -1 "$outdir"/vga_*.ppm | sort | tail -n 1)

  python3 - "$hd" "$vga" <<'PY'
import sys
import numpy as np
from PIL import Image

hd_im = Image.open(sys.argv[1]).convert("L")
vga_im = Image.open(sys.argv[2]).convert("L")
print(f"HD size: {hd_im.size}, VGA size: {vga_im.size}")

hd = np.asarray(hd_im, dtype=np.float64)
ds = 4
hd_s = np.asarray(hd_im.resize((hd_im.width // ds, hd_im.height // ds), Image.BILINEAR), dtype=np.float64)

best = (-1.0, 0, 0, 0, 0)
for h_full in range(960, 1084, 8):
    w_full = int(round(h_full * (vga_im.width / vga_im.height)))
    if w_full > hd_im.width or h_full > hd_im.height:
        continue
    tw, th = w_full // ds, h_full // ds
    tpl = np.asarray(vga_im.resize((tw, th), Image.BILINEAR), dtype=np.float64)
    tpl_z = tpl - tpl.mean()
    tpl_n = np.linalg.norm(tpl_z)
    if tpl_n == 0:
        continue
    for y0 in range(0, hd_s.shape[0] - th + 1, 2):
        for x0 in range(0, hd_s.shape[1] - tw + 1, 2):
            patch = hd_s[y0:y0+th, x0:x0+tw]
            pz = patch - patch.mean()
            pn = np.linalg.norm(pz)
            if pn == 0:
                continue
            corr = float(np.sum(tpl_z * pz) / (tpl_n * pn))
            if corr > best[0]:
                best = (corr, x0 * ds, y0 * ds, w_full, h_full)

_, cx, cy, cw, ch = best
fine = (-1.0, cx, cy, cw, ch)
for h_full in range(max(940, ch - 12), min(hd_im.height, ch + 12) + 1, 2):
    w_full = int(round(h_full * (vga_im.width / vga_im.height)))
    if w_full > hd_im.width:
        continue
    tpl = np.asarray(vga_im.resize((w_full // 2, h_full // 2), Image.BILINEAR), dtype=np.float64)
    tpl_z = tpl - tpl.mean()
    tpl_n = np.linalg.norm(tpl_z)
    hd2 = np.asarray(hd_im.resize((hd_im.width // 2, hd_im.height // 2), Image.BILINEAR), dtype=np.float64)
    th, tw = tpl.shape
    for y0 in range(max(0, (cy - 16) // 2), min(hd2.shape[0] - th, (cy + 16) // 2) + 1):
        for x0 in range(max(0, (cx - 16) // 2), min(hd2.shape[1] - tw, (cx + 16) // 2) + 1):
            patch = hd2[y0:y0+th, x0:x0+tw]
            pz = patch - patch.mean()
            pn = np.linalg.norm(pz)
            if pn == 0:
                continue
            corr = float(np.sum(tpl_z * pz) / (tpl_n * pn))
            if corr > fine[0]:
                fine = (corr, x0 * 2, y0 * 2, w_full, h_full)

corr, fx, fy, fw, fh = fine
tpl1 = np.asarray(vga_im.resize((fw, fh), Image.BILINEAR), dtype=np.float64)
tpl1_z = tpl1 - tpl1.mean()
tpl1_n = np.linalg.norm(tpl1_z)
best1 = (-1.0, fx, fy, fw, fh)
for y0 in range(max(0, fy - 4), min(hd.shape[0] - fh, fy + 4) + 1):
    for x0 in range(max(0, fx - 4), min(hd.shape[1] - fw, fx + 4) + 1):
        patch = hd[y0:y0+fh, x0:x0+fw]
        pz = patch - patch.mean()
        pn = np.linalg.norm(pz)
        if pn == 0:
            continue
        c = float(np.sum(tpl1_z * pz) / (tpl1_n * pn))
        if c > best1[0]:
            best1 = (c, x0, y0, fw, fh)

corr, fx, fy, fw, fh = best1
ideal_x = (hd_im.width - fw) / 2.0
ideal_y = (hd_im.height - fh) / 2.0
print(f"Registered VGA crop inside 1920x1080: {fw}x{fh} at origin ({fx}, {fy}) [NCC={corr:.4f}]")
print(f"Ideal centred origin for {fw}x{fh}: ({ideal_x:.1f}, {ideal_y:.1f}) | offset=({fx-ideal_x:+.1f}, {fy-ideal_y:+.1f}) px")
print(f"Ideal 1440x1080 origin (240, 0)     | offset=({fx-240:+d}, {fy:+d}) px")
PY
}

cmd_raw() {
  local frames=10 outdir="/tmp/camera-bench-raw"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --frames) frames="$2"; shift 2 ;;
      --out) outdir="$2"; shift 2 ;;
      *) echo "Unknown raw option: $1" >&2; exit 2 ;;
    esac
  done
  rm -rf "$outdir" && mkdir -p "$outdir"
  echo "=== Capturing $frames raw SGRBG10 1928x1092 frames to $outdir ==="
  LIBCAMERA_LOG_LEVELS='IPASoft*:INFO,SimplePipeline:INFO' \
    run_cam -c 1 --stream role=raw,pixelformat=SGRBG10,width=1928,height=1092 \
    --capture="$frames" --file="$outdir/raw_#.dng" 2>&1 || true

  ls -lh "$outdir" | head -n 15

  python3 - "$outdir" <<'PY'
import glob, sys, struct
import numpy as np

outdir = sys.argv[1]
dngs = sorted(glob.glob(f"{outdir}/*.dng"))
if not dngs:
    print("No .dng files produced.")
    sys.exit(1)

def read_dng_bayer(path):
    data = open(path, "rb").read()
    endian = "<" if data[:2] == b"II" else ">"
    ifd_off = struct.unpack(endian + "I", data[4:8])[0]
    def parse_ifd(off):
        n = struct.unpack(endian + "H", data[off:off+2])[0]
        tags = {}
        for i in range(n):
            e = off + 2 + i * 12
            tag, typ, cnt, val = struct.unpack(endian + "HHII", data[e:e+12])
            tags[tag] = (typ, cnt, val)
        return tags
    tags = parse_ifd(ifd_off)
    if 256 not in tags or tags[256][2] < 1000:
        if 330 in tags:
            tags = parse_ifd(tags[330][2])
    w = tags[256][2]
    h = tags[257][2]
    bpp = tags[258][2]
    strip_off = tags[273][2]
    strip_bytes = tags[279][2]
    if tags[273][1] > 1:
        offs = struct.unpack(endian + f"{tags[273][1]}I", data[strip_off:strip_off+4*tags[273][1]])
        cnts = struct.unpack(endian + f"{tags[279][1]}I", data[strip_bytes:strip_bytes+4*tags[279][1]])
        raw = b"".join(data[o:o+c] for o, c in zip(offs, cnts))
    else:
        raw = data[strip_off:strip_off+strip_bytes]
    if bpp == 10:
        buf = np.frombuffer(raw, dtype=np.uint8).reshape((h, w // 4, 5)).astype(np.uint16)
        p0 = (buf[:, :, 0] << 2) | (buf[:, :, 1] >> 6)
        p1 = ((buf[:, :, 1] & 0x3F) << 4) | (buf[:, :, 2] >> 4)
        p2 = ((buf[:, :, 2] & 0x0F) << 6) | (buf[:, :, 3] >> 2)
        p3 = ((buf[:, :, 3] & 0x03) << 8) | buf[:, :, 4]
        arr = np.stack([p0, p1, p2, p3], axis=-1).reshape((h, w))
    elif bpp == 16:
        arr = np.frombuffer(raw, dtype=endian + "u2").reshape((h, w))
    else:
        raise ValueError(f"Unsupported DNG bpp={bpp}")
    return arr, bpp

arr, bpp = read_dng_bayer(dngs[-1])
print(f"Latest DNG: {dngs[-1]} shape={arr.shape} bpp={bpp} min={arr.min()} max={arr.max()}")
gr = arr[0::2, 0::2].mean()
r  = arr[0::2, 1::2].mean()
b  = arr[1::2, 0::2].mean()
gb = arr[1::2, 1::2].mean()
scale = "10-bit" if arr.max() <= 1023 else "16-bit"
print(f"Bayer channel means ({scale}): Gr={gr:.2f} R={r:.2f} B={b:.2f} Gb={gb:.2f}")
if arr.max() <= 1023:
    print(f"  (as 16-bit <<6): Gr={gr*64:.1f} R={r*64:.1f} B={b*64:.1f} Gb={gb*64:.1f}")
PY
}

cmd_relay() {
  local secs=10 cold=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --seconds) secs="$2"; shift 2 ;;
      --cold-start) cold=1; shift ;;
      *) echo "Unknown relay option: $1" >&2; exit 2 ;;
    esac
  done

  local dev pid fd_before dri_before fd_after dri_after
  dev=$(find_relay_dev) || { echo "ERROR: Front Camera v4l2loopback device not found" >&2; exit 1; }
  pid=$(systemctl --user show -p MainPID --value omarchy-camera-relay.service)
  fd_before=$(ls "/proc/$pid/fd" 2>/dev/null | wc -l)
  dri_before=$(ls -l "/proc/$pid/fd" 2>/dev/null | grep -c dri || true)

  echo "=== Relay device: $dev | PID: $pid | fds_before=$fd_before (dri=$dri_before) ==="
  ps -o pid,pcpu,pmem,etime,cmd -p "$pid" || true

  if [ "$cold" -eq 1 ]; then
    reset_sensor_cold_start
  fi

  local outdir="/tmp/camera-bench-relay"
  rm -rf "$outdir" && mkdir -p "$outdir"
  ffmpeg -hide_banner -loglevel error -use_wallclock_as_timestamps 1 \
    -f v4l2 -i "$dev" -t "$secs" -vf fps=1 "$outdir/sec_%02d.png"

  python3 - "$outdir" <<'PY'
import glob, sys
import numpy as np
from PIL import Image
for f in sorted(glob.glob(f"{sys.argv[1]}/sec_*.png")):
    arr = np.asarray(Image.open(f).convert("RGB").resize((64, 64)), dtype=np.float64)
    r, g, b = arr[:, :, 0].mean(), arr[:, :, 1].mean(), arr[:, :, 2].mean()
    luma = 0.2126*r + 0.7152*g + 0.0722*b
    print(f"  {f.split('/')[-1]}: R={r:5.1f} G={g:5.1f} B={b:5.1f} luma={luma:5.1f}")
PY

  sleep 1
  local pid_after
  pid_after=$(systemctl --user show -p MainPID --value omarchy-camera-relay.service)
  fd_after=$(ls "/proc/$pid_after/fd" 2>/dev/null | wc -l || echo 0)
  dri_after=$(ls -l "/proc/$pid_after/fd" 2>/dev/null | grep -c dri || true)
  echo "=== Relay after: PID=$pid_after (changed=$([ "$pid" != "$pid_after" ] && echo yes || echo no)) | fds_after=$fd_after (dri=$dri_after) ==="
}

cmd_regression() {
  if command -v omarchy >/dev/null 2>&1; then
    echo "=== 1. omarchy camera status ==="
    omarchy camera status
  fi
  if command -v omarchy-capture-webcam-list >/dev/null 2>&1; then
    echo "=== 2. omarchy-capture-webcam-list ==="
    omarchy-capture-webcam-list
  fi
  echo "=== 3. systemd user units ==="
  systemctl --user is-active omarchy-camera-relay.service omarchy-camera-guard.service
  echo "=== 4. 10s ffmpeg capture from relay ==="
  cmd_relay --seconds 10
}

case "$SUBCMD" in
  enum) cmd_enum "$@" ;;
  metadata) cmd_metadata "$@" ;;
  agc) cmd_agc "$@" ;;
  awb) cmd_awb "$@" ;;
  crop) cmd_crop "$@" ;;
  raw) cmd_raw "$@" ;;
  relay) cmd_relay "$@" ;;
  regression) cmd_regression "$@" ;;
  *) echo "Unknown subcommand: $SUBCMD" >&2; exit 2 ;;
esac
