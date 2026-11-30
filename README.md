# goggles3-analog

**An analog FPV feed, full screen in DJI Goggles 3.** A €15 Wi-Fi dongle receives the analog video on a Mac, and the
Mac streams it to the goggles over USB.

```
analog quad ──5.8 GHz──► TP-Link Archer T3U Plus ──USB 3──► Mac ──USB──► DJI Goggles 3
                          (kepyur: the Wi-Fi chip as        (scale, x264,    (tinkerglass PC Display
                           an analog receiver)               60 fps)          bridge, full screen)
```

Proof of concept, built in an evening and flown the same night. It works: 60 fps, no dropped frames, **~7.5 ms from
the decoded analog frame on the Mac to the picture in the goggles**, and roughly **30 ms glass to glass** on average
(the first version, ~10 ms slower on the Mac's side, measured ~40 ms; see the loop test for what it can and can't
show). The goggles stay tethered to a Mac by USB.

From the author of [OverLap](https://overlapfpv.com), an FPV lap timer.

## Results (Goggles 3 on fw 01.00.1600, MacBook Pro M-series, quad on R8)

Defaults (`--encoder x264 --size 1440x1080 --bitrate 15`), medians on the real goggles:

| Stage | x264 (default) | VideoToolbox (`--encoder vt --size full --bitrate 20`) |
|---|---:|---:|
| kp_live decoded frame → read on the Mac | 0.5 ms | 0.5 ms |
| scale 720×480 → 1440×1080 | 1.1 ms (per plane, I420) | 2.6 ms (BGRA) |
| H.264 encode | 1.2–1.6 ms | 7.1 ms |
| USB to the goggles | 2.2–2.6 ms (depends on bit rate) | 3.1 ms |
| goggles decode + show | 2.2 ms | 3.1 ms |
| **decoded on the Mac → shown on the goggles** | **~7.5 ms** | **16.5 ms** |
| **glass to glass**, average in flight | **~30 ms** (estimated: ~40 minus the 10 ms saved) | **~40 ms** |
| loop test reading (black → white) | 47.9 ms | 47.3 ms |

For scale: analog goggles are ~15–25 ms, DJI O3/O4 ~25–40 ms.

**Glass to glass, measured with the goggles themselves:** point the quad's camera into a goggles eyepiece and run the
loop test. The Mac flips the goggles' screen black/white and times each flip until it comes back through the camera,
the VTX, the dongle and kepyur: the whole chain once.

**Read it with care:** the camera captures a field every 16.7 ms, on the same clock kp_live hands over frames, and the
test sends each flip right as a frame arrives. The flip therefore always hits the camera at the same point of its
cycle, and the reading moves in whole 16.7 ms steps. Both encoders read the same step (47.9 and 47.3 ms black →
white, 38 flips, 0 missed): the 10 ms that x264 saves on the Mac (measured from the goggles' own frame reports) stays
inside one step. It says both are between ~31 and ~47 ms; it can't tell them apart. In flight nothing is in sync, the
wait for the camera's next field averages half a field either way, and the 10 ms comes off the average. A version of the
test that delays each flip by a random fraction of a field would measure that average directly (not built yet).
White → black reads one step later (~64 ms) because the detector waits for the camera's exposure to settle on dark.

## Tuning: encoder, size and bit rate

Every setting below was run on the goggles; the tool prints the same per-stage numbers every 2 s, so try your own.

| Settings | Mac → goggles | Picture | Notes |
|---|---:|---|---|
| `--encoder vt --size full --bitrate 20` | 16.5 ms | full height, black bars | the Mac's hardware encoder: ~7 ms a frame whatever the size, format or codec |
| `--encoder x264 --size full --bitrate 18` | 9.2 ms | full height, black bars | x264 encodes the bars too, but they're nearly free |
| `--encoder x264 --size full --bitrate 8` | 7.7 ms | full height, softer | lower bit rate = less USB time |
| `--encoder x264 --size full --bitrate 4` | 6.8 ms | too soft in flight | |
| `--encoder x264 --size native --bitrate 4` | 4.3 ms | **small, centred** (720×480 1:1) | the goggles don't scale this video plane |
| `--encoder x264 --size 1440x1080 --bitrate 10` | 7.3 ms | full height | a bit soft in flight |
| **`--encoder x264 --size 1440x1080 --bitrate 15`** | **~7.5 ms** | **full height, good** | **the default** |

- **Size:** the goggles show the stream 1:1, centred, with no scaling. `1440x1080` is the 4:3 analog picture at full
  height; `full` (1920×1080) is the same picture with black bars around it; anything smaller shows up smaller.
  `--size WxH` takes any even size.
- **Bit rate:** analog noise is expensive to encode. Too low and the picture smears in flight; each extra 5 Mbit/s
  costs roughly 0.5 ms of USB time. If "encoder dropped" goes above 0, raise it.
- **Encoder:** x264 (`ultrafast`, `zerolatency`, 8 sliced threads, one-frame VBV) is the fast path. `--encoder vt`
  uses VideoToolbox's low-latency mode instead (no x264 needed at run time, ~9 ms slower).

What's left: the USB hop (~2 ms, adb port forward; tinkerglass's own USB bulk interface might be quicker), and
kepyur's one-field wait before a frame is handed over (16.7 ms, upstream).

## What you need

- **DJI Goggles 3 on firmware 01.00.1600**, rooted with [toolya](https://github.com/grom-labs/toolya), with
  [tinkerglass](https://github.com/tinkerglass-org/tinkerglass) and its **PC Display** mod installed (tinkerglass's web
  app installs both).
- **A TP-Link Archer T3U Plus** (RTL8822B, USB id `2357:0138`), the receiver.
- **A Mac** with Apple silicon, macOS 15+, Xcode command line tools, and:
  `brew install cmake ninja pkg-config libusb mipsel-linux-gnu-binutils x264` and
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

Options: `--encoder x264|vt`, `--size 1440x1080|full|native|WxH`, `--bitrate MBPS` (see Tuning above),
`--gui-opacity 0-255` (show DJI's own UI over the feed), `--seconds N`.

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
- **AnalogLink** reads them on a dedicated thread, converts them to I420 and scales the 4:3 picture to 1440×1080
  (vImage, per plane), and encodes with x264 (`ultrafast`, `zerolatency`, sliced threads): no B-frames, no lookahead,
  each frame encoded the moment it's read, keyframes when the bridge asks. `--encoder vt` uses VideoToolbox instead.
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
- **[x264](https://www.videolan.org/developers/x264.html)**: the encoder (GPL-2.0-or-later), linked from Homebrew.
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
