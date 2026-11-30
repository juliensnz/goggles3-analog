# kepyur on macOS

[kepyur](https://github.com/gilankpam/kepyur) (by gilankpam) turns a Realtek RTL8812BU/RTL8822B Wi-Fi chip into an
analog FPV receiver: [wifi-sdr](https://github.com/gilankpam/wifi-sdr) streams raw samples from the
chip (brought up by [devourer](https://github.com/snokvist/devourer)) and kepyur demodulates the FM video and decodes
NTSC/PAL. All three are **GPL-2.0-only**.

`build.sh` clones kepyur at a pinned commit, applies `kepyur-macos.patch` and builds `kp_live` and `wsdr_usbmode`.
Nothing from kepyur is copied into this repository; `goggles3-analog` runs `kp_live` as a separate program and reads its
output through a pipe.

## The patch

`kepyur-macos.patch` is a derivative of kepyur and is distributed under **GPL-2.0-only**, like kepyur. It:
- builds on macOS (`gettid()` doesn't exist there: a pthread QoS class instead);
- adds `--rate` so `--watch` runs at 20 MS/s (40 MS/s misses the chip's deadlines through libusb on macOS);
- writes frames from a latest-frame writer thread, so a slow reader never stalls the decoder;
- adds `--framed` (each frame prefixed with a 24-byte header: `KPF1`, width, height, sequence number, decode time in
  µs on CLOCK_MONOTONIC_RAW) and `--control` (`watch MHZ` on stdin retunes without reopening the chip).

## USB 3

After every plug-in the T3U Plus comes up in USB 2 (480 Mbit/s, ~5 MS/s at most) and the 20 MS/s stream dies. Switch it:
```bash
kepyur/.work/wsdr/wsdr_usbmode --bus 0 --port 1 --to 3 --pid 0xb812
ioreg -p IOUSB -l -w0 | grep -A40 '802.11ac NIC' | grep '"Device Speed"'   # 3 = USB 3
```
Bus and port are the "USB adapter B-P" that kp_live logs. The tool re-enumerates the chip in 1–3 s and then hangs:
stop it with Ctrl+C after a few seconds. Only one program can hold the dongle at a time.
