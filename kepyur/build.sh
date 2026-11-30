#!/usr/bin/env bash
# Builds kepyur's desktop receiver (kp_live) natively on macOS with kepyur-macos.patch, and wifi-sdr's USB 2 -> 3
# switch (wsdr_usbmode), into kepyur/.work/{build/kp_live,wsdr/wsdr_usbmode}.
# Needs: brew install cmake ninja pkg-config libusb mipsel-linux-gnu-binutils
# kepyur, wifi-sdr and devourer are GPL-2.0-only; so is the patch (see README.md in this folder).
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$HERE/.work
SRC=$WORK/kepyur
PIN=eb0169fdcf73aea1a1363a5a7cc9d9e962942c8c  # kepyur main, 2026-11-18 (the patch applies to this commit)
STAMP="$PIN $(shasum -a 256 "$HERE/kepyur-macos.patch" | cut -d' ' -f1)"

mkdir -p "$WORK"
if [ -d "$SRC" ] && [ "$(cat "$WORK/stamp" 2>/dev/null)" != "$STAMP" ]; then
  rm -rf "$SRC" "$WORK/build" "$WORK/wsdr" "$WORK/stamp"      # another pin or patch: start over
fi
if [ ! -d "$SRC" ]; then
  git clone -q https://github.com/gilankpam/kepyur.git "$SRC"
  git -C "$SRC" checkout -q "$PIN"
  git -C "$SRC" submodule update --init -q third_party/libusb third_party/wifi-sdr
  git -C "$SRC" -C third_party/wifi-sdr submodule update --init -q external/devourer
  git -C "$SRC" apply "$HERE/kepyur-macos.patch"
fi
cmake -S "$SRC/native" -B "$WORK/build" -G Ninja -DKEPYUR_RADIO=ON >/dev/null
ninja -C "$WORK/build" kp_live
cmake -S "$SRC/third_party/wifi-sdr" -B "$WORK/wsdr" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null
ninja -C "$WORK/wsdr" wsdr_usbmode
echo "$STAMP" > "$WORK/stamp"
echo "built $WORK/build/kp_live and $WORK/wsdr/wsdr_usbmode"
