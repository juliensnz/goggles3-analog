# goggles3-analog

**An analog FPV feed, full screen in DJI Goggles 3.** A €15 Wi-Fi dongle receives the analog video on a Mac, and the
Mac streams it to the goggles over USB.

```
analog quad ──5.8 GHz──► TP-Link Archer T3U Plus ──USB 3──► Mac ──USB──► DJI Goggles 3
                          (kepyur: the Wi-Fi chip as        (scale, x264,    (tinkerglass PC Display
                           an analog receiver)               60 fps)          bridge, full screen)
```

Proof of concept, built in an evening and flown the same night. It works: 60 fps, no dropped frames, **~6 ms from
the decoded analog frame on the Mac to the picture in the goggles**, ~10 ms less than the first version, which the
glass-to-glass loop test confirms (median 54 → 47 ms; see below for what those absolute numbers include). The goggles
stay tethered to a Mac by USB.

From the author of [OverLap](https://overlapfpv.com), an FPV lap timer.

## Results (Goggles 3 on fw 01.00.1600, MacBook Pro M-series, quad on R8)

Defaults (`--encoder x264 --size 1440x1080 --bitrate 15`, direct USB), medians on the real goggles:

| Stage | Now (defaults) | First version (`--encoder vt --size full --bitrate 20 --transport tcp`) |
|---|---:|---:|
| kp_live decoded frame → read on the Mac | 0.5 ms | 0.5 ms |
| convert + scale 720×480 → 1440×1080 | 0.6 ms (I420, bilinear, all cores) | 2.6 ms (BGRA, Lanczos) |
| H.264 encode | 1.3–1.4 ms (x264) | 7.1 ms (VideoToolbox) |
| to the goggles | 1.3 ms (USB bulk) | 3.1 ms (adb port forward) |
| goggles decode + show | 2.3 ms | 3.1 ms |
| **decoded on the Mac → shown on the goggles** | **~6 ms** | **16.5 ms** |
| loop test, black → white, dithered (median / trimmed mean) | **46.6 / ~50 ms** | 54.1 / ~60 ms |

For scale: analog goggles are ~15–25 ms, DJI O3/O4 ~25–40 ms (manufacturer and reviewer figures, measured differently).

**Glass to glass, measured with the goggles themselves:** point the quad's camera into a goggles eyepiece and run the
loop test. The Mac flips the goggles' screen black/white and times each flip until it comes back through the camera,
the VTX, the dongle and kepyur: the whole chain once.

- **Dithering (on by default):** the camera's fields and kp_live's frames share one clock, so flips sent on a frame
  arrival would always meet the camera at the same point of its cycle and readings would move in whole 16.7 ms
  steps (an undithered run read 47.3 vs 47.9 ms for the two versions: no difference). Each flip now waits a random
  0–16.7 ms first, so the average over many flips is the average a pilot gets. `--no-dither` for the old behaviour.
- **What the absolute number includes:** a flip counts as seen once the camera shows the screen 60 % of the way to
  the new brightness; a flip that lands mid-exposure is only partly visible in that field and is counted in the next.
  The camera's auto-exposure also stretches a few readings to 150–250 ms (hence the trimmed mean). So the loop test
  overstates what the eye perceives by up to a field; compare runs with each other, not with other people's figures.
- Last runs (29 black → white flips each): first version median 54.1 ms, mean 63.1 ± 4.5; now median 46.6, mean
  52.0 ± 2.8. The ~8–11 ms gap matches the ~10 ms the Mac's side lost, measured independently.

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
| `--encoder x264 --size 1440x1080 --bitrate 15 --transport tcp` | 7.3 ms | full height, good | before direct USB |
| **`--encoder x264 --size 1440x1080 --bitrate 15`** (USB) | **~6 ms** | **full height, good** | **the default** |

- **Size:** the goggles show the stream 1:1, centred, with no scaling. `1440x1080` is the 4:3 analog picture at full
  height; `full` (1920×1080) is the same picture with black bars around it; anything smaller shows up smaller.
  `--size WxH` takes any even size.
- **Bit rate:** analog noise is expensive to encode. Too low and the picture smears in flight; each extra 5 Mbit/s
  costs roughly 0.5 ms of USB time. If "encoder dropped" goes above 0, raise it.
- **Encoder:** x264 (`ultrafast`, `zerolatency`, 8 sliced threads, one-frame VBV) is the fast path. `--encoder vt`
  uses VideoToolbox's low-latency mode instead (~6 ms slower). `--threads N` (default 6, leaving cores for kp_live; 4 adds ~0.5 ms).
- **Scaler:** bilinear on all cores (0.6 ms with the conversion); `--scaler lanczos` uses vImage (1.3 ms, sharper).
- **Transport:** direct USB bulk to tinkerglass's video interface by default with `--goggles` (1.3 ms at 15 Mbit/s);
  `--transport tcp` goes through adb's port forward (2.5 ms).

**Stream restarts:** kp_live's 20 MS/s USB stream sometimes misses the chip's deadline and restarts (a short dip in
fps). It happens with no frames being processed at all, so it's the dongle on macOS, not this tool's load; keep the
dongle and the goggles on different USB controllers (opposite sides of a MacBook Pro), no hub. Moving them to
opposite sides took one run from 8 restarts in 80 s to 1 in 55 s. The relay runs below
kp_live's priority to stay out of its way.

What's left is mostly outside software: the camera's field scan and the goggles' 100 Hz refresh. kepyur already hands
over every field at 60 Hz with little buffering (0.4 ms USB banks; a field is emitted ~0.3 ms after its last line), so
the next real step would be sending each field in bands as it's demodulated, a research project.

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
  protobuf envelopes over USB bulk (libusb, tinkerglass's `ff/54/03` video interface) or TCP, Configure with no pane = full-screen video on the goggles' video plane, Frame reports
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
- **[libusb](https://libusb.info)**: USB access on the Mac (LGPL-2.1), linked from Homebrew.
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
