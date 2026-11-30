// swift-tools-version:6.0
// goggles3-analog: an analog FPV feed (TP-Link Archer T3U Plus + kepyur's kp_live) shown full screen in rooted
// DJI Goggles 3, through tinkerglass's PC Display bridge (eyepiece bridge protocol v4). Proof of concept, macOS only.
import PackageDescription

let package = Package(
    name: "goggles3-analog",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "goggles3-analog", targets: ["goggles3-analog"]),
    ],
    targets: [
        // The bridge protocol, the goggles setup over ADB, the encoders and a fake bridge for tests
        // libusb for the USB bulk transport to the goggles (brew install libusb)
        .systemLibrary(name: "CLibUSB", pkgConfig: "libusb-1.0", providers: [.brew(["libusb"])]),
        .target(name: "BridgeKit", dependencies: ["CLibUSB"]),
        // kp_live frames → scaled → low-latency H.264 → the bridge; latency stats and the loop test
        // x264, the low-latency software encoder (brew install x264; GPL-2.0-or-later)
        .systemLibrary(name: "CX264", pkgConfig: "x264", providers: [.brew(["x264"])]),
        .target(name: "AnalogLink", dependencies: ["BridgeKit", "CX264"]),
        .executableTarget(name: "goggles3-analog", dependencies: ["BridgeKit", "AnalogLink"]),
        .testTarget(name: "Goggles3AnalogTests", dependencies: ["BridgeKit", "AnalogLink"]),
    ],
    swiftLanguageModes: [.v5]
)
