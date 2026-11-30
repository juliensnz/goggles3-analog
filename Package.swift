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
        .target(name: "BridgeKit"),
        // kp_live frames → scaled → low-latency H.264 → the bridge; latency stats and the loop test
        .target(name: "AnalogLink", dependencies: ["BridgeKit"]),
        .executableTarget(name: "goggles3-analog", dependencies: ["BridgeKit", "AnalogLink"]),
        .testTarget(name: "Goggles3AnalogTests", dependencies: ["BridgeKit", "AnalogLink"]),
    ],
    swiftLanguageModes: [.v5]
)
