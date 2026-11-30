# goggles3-analog

**An analog FPV feed, full screen in DJI Goggles 3.** A €15 Wi-Fi dongle receives the analog video on a Mac, and the
Mac streams it to the goggles over USB.

```
analog quad ──5.8 GHz──► TP-Link Archer T3U Plus ──USB 3──► Mac ──USB──► DJI Goggles 3
                          (kepyur: the Wi-Fi chip as        (scale, H.264,   (tinkerglass PC Display
                           an analog receiver)               60 fps)          bridge, full screen)
```

Proof of concept, built in an evening. It works: 60 fps, no dropped frames, **~40 ms glass to glass** (measured, see
below). It's a desk setup (the goggles are tethered to a Mac), not something to fly a race with yet.

From the author of [OverLap](https://overlapfpv.com), an FPV lap timer.

## Results (Goggles 3 on fw 01.00.1600, MacBook Pro M-series, quad indoors on R8)

| Stage | Median (p95) |
|---|---:|
| kp_live decoded frame → read on the Mac | 0.5 ms (0.7) |
| scale 720×480 → 1440×1080 (4:3, black side bars) | 2.6 ms (2.8) |
| hardware H.264 encode (VideoToolbox, low-latency mode, 20 Mbit/s) | 7.1 ms (7.5) |
| USB to the goggles | 3.1 ms (3.6) |
| goggles decode + show | 3.1 ms (3.5) |
| **decoded on the Mac → shown on the goggles** | **16.5 ms (18)** |
| **glass to glass** (loop test below) | **≤ 47 ms, likely ~40 ms** |

For scale: analog goggles are ~15–25 ms, DJI O3/O4 ~25–40 ms. Good for watching (spectators, a race director, a second
view of a pilot's feed), roughly digital-link latency for flying, not native analog.

**Glass to glass, measured with the goggles themselves:** point the quad's camera into a goggles eyepiece and run the
loop test. The Mac flips the goggles' screen black/white and times each flip until it comes back through the camera,
the VTX, the dongle and kepyur: the whole chain once. Last run: 38 flips, 0 missed, black → white 47.3 ms on 18 of
19 flips. Detection happens on frame arrivals (every 16.7 ms), so the light actually changed 31–47 ms after the flip.

Where the time goes, and what's left:
- **The Mac's hardware encoder costs ~7.5 ms a frame** at 720p and up, whatever the pixel format, codec (H.264 or
  HEVC) or setting. That's a floor. Software x264 (`ultrafast`, `zerolatency`, sliced threads) measured ~5.5 ms.
- **kepyur hands over a frame once it's fully demodulated**: at least one field (16.7 ms) before the Mac's part starts.
  Handing over fields or slices would be the biggest win.
- **Untested:** whether the goggles' video plane scales a smaller picture by itself (`--size native`). If it does,
  scaling disappears and the encode drops to ~5 ms.

## What you need

- **DJI Goggles 3 on firmware 01.00.1600**, rooted with [toolya](https://github.com/grom-labs/toolya), with
  [tinkerglass](https://github.com/tinkerglass-org/tinkerglass) and its **PC Display** mod installed (tinkerglass's web
  app installs both).
- **A TP-Link Archer T3U Plus** (RTL8822B, USB id `2357:0138`), the receiver.
- **A Mac** with Apple silicon, macOS 15+, Xcode command line tools, and:
  `brew install cmake ninja pkg-config libusb mipsel-linux-gnu-binutils` and
  `brew install --cask android-platform-tools` (adb)
- The **toolya CLI** (`toolya adb`, turns ADB on after each goggles power-up; built from its repository with Cargo), or
  enable ADB with [toolya.dev](https://toolya.dev) in Chrome before each session.
- A USB-C **data** cable for the goggles, and a USB 3 port for the dongle.

**Risk:** rooting may void your warranty and breaks DJI's terms. Everything here runs from the goggles' data
partition, through tinkerglass's own folder: this tool reads system state, writes one launch request into
tinkerglass's run folder, forwards a port, and never writes to `/system` or any partition. Still, you're responsible
for your device. Don't write to `/system` on these goggles, ever (dm-verity can make that unrecoverable).

## Reproduce

```bash
# 1. kp_live and the USB 3 switch (clones kepyur at a pinned commit, applies kepyur/kepyur-macos.patch)
kepyur/build.sh

# 2. the dongle on USB 3 (it comes up on USB 2 after every plug-in; see kepyur/README.md)
kepyur/.work/wsdr/wsdr_usbmode --bus 0 --port 1 --to 3 --pid 0xb812     # Ctrl+C after a few seconds

# 3. this tool
swift build -c release

# 4. goggles on USB and powered on: checks adb, root, firmware, tinkerglass, PC Display (runs `toolya adb` if needed)
.build/release/goggles3-analog doctor

# 5. the quad on, its VTX on R8 (or --channel R1…R8 / a frequency in MHz)
.build/release/goggles3-analog analog --goggles --channel R8
```

`analog --goggles` runs the checks, starts the bridge on the goggles (`pcdisplay -1 -H -p 42420` through
tinkerglass's launch request), forwards the port over ADB, then streams until Ctrl+C, when it stops the bridge and
restores the goggles' home service. Every 2 s it prints the radio status and the per-stage timings above. The goggles'
own frame reports give the "shown" time, with no camera needed.

Options: `--size full|native|WxH` (default `full`, 1920×1080), `--bitrate MBPS` (default 20; raise it if "encoder
dropped" shows up, analog noise is expensive), `--gui-opacity 0-255` (show DJI's own UI over the feed), `--seconds N`.

**Loop test** (props off, tape over the goggles' proximity sensor or the screen turns off, the quad's camera a few cm
from one eyepiece, square to it):
```bash
.build/release/goggles3-analog analog --goggles --channel R8 --loop-test
```

**Without any hardware:** `goggles3-analog fake-bridge --port 43555` stands in for the goggles (it decodes the stream
and writes a PNG of it every second), and `analog --port 43555 --kp PATH --noise` connects to it instead of the
goggles. `swift test` runs the protocol, setup and relay tests against it.

## How it works

- **kp_live** (kepyur, patched for macOS) receives and decodes the analog video and writes raw frames to a pipe, each
  with its decode timestamp.
- **AnalogLink** reads them on a dedicated thread, scales the 4:3 picture into 1920×1080 (vImage), and encodes with
  VideoToolbox in low-latency mode: no B-frames, no frame delay, at most one frame in the encoder (newer frames are
  skipped, never queued), keyframes when the bridge asks.
- **BridgeKit** speaks the eyepiece bridge protocol (v4) to tinkerglass's `pcdisplay_bridge`: length-prefixed
  protobuf envelopes over TCP, Configure with no pane = full-screen video on the goggles' video plane, Frame reports
  back for every frame shown, Ping/Pong for the clock offset. It's a separate implementation written from the
  protocol's documentation, and it also handles the goggles setup over ADB.

The goggles decode with their own hardware decoder. Nothing new runs on the goggles beyond tinkerglass and its PC
Display mod.

## Credits

This stands entirely on other people's open-source work:
- **[toolya](https://github.com/grom-labs/toolya)**: ADB/root on the Goggles 3 (AGPL-3.0).
- **[tinkerglass](https://github.com/tinkerglass-org/tinkerglass)** and **[eyepiece](https://github.com/tinkerglass-org/eyepiece-pc)**:
  the mod framework, the PC Display bridge and its protocol, and the documentation of the goggles' display (AGPL-3.0).
- **[kepyur](https://github.com/gilankpam/kepyur)**, **[wifi-sdr](https://github.com/gilankpam/wifi-sdr)** and
  **[devourer](https://github.com/snokvist/devourer)**: the Realtek Wi-Fi chip as an analog FPV receiver (GPL-2.0).

## Licence

The Swift code in this repository: Copyright (C) 2026 Julien Sanchez, under the GNU Affero General Public License
v3.0 (`LICENSE`): you can use, change and share it, but anything you distribute or run as a service that is built on
it must be released under the AGPL too, with its source. `kepyur/kepyur-macos.patch` is a derivative of kepyur and is
GPL-2.0-only (see `kepyur/README.md`). This repository contains no code from toolya, tinkerglass, eyepiece, kepyur or
DJI: those projects are installed or built from their own sources and used as separate programs.

DJI and DJI Goggles are trademarks of SZ DJI Technology Co., Ltd. This project is not affiliated with or endorsed by
DJI.
