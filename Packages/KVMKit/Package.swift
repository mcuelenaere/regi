// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KVMKit",
    platforms: [.macOS(.v14)],
    products: [
        // One umbrella library. The App links `KVMKit`, which re-exports
        // `KVMCore` and the backend modules (see Exports.swift).
        .library(name: "KVMKit", targets: ["KVMKit"]),
    ],
    dependencies: [
        // Pinned to a specific milestone: WebRTC ships breaking API
        // changes between them. M150 was the first upstream release with
        // the macOS-slice headers fixed (stasel/WebRTC#145), which got us
        // off the fork; M152 is current. Only the WebRTC-backed targets
        // pull it in.
        .package(url: "https://github.com/stasel/WebRTC.git", exact: "159.0.0"),
        // Terminal emulator for OS Services host shells: headless in
        // JetKVMKit (what scripts read), its view in the App's panel.
        // Its SwiftTermBuildInfoPlugin (1.19 and up) needs trusting: once
        // in Xcode, and in CI by .github/swiftpm-trusted-plugins.json, whose
        // fingerprint is the version tag's commit (`git ls-remote
        // https://github.com/migueldeicaza/SwiftTerm refs/tags/v<version>`),
        // so a version bump must update it too. 1.18 has
        // no plugin but compiles a Metal shader, which needs Xcode's
        // separately downloaded Metal toolchain.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
        // Pure-Swift RDP library; forked from steelbrain/RDPKit
        // (branch feat/custom-dynamic-channels, on top of steelbrain/add-avd-support)
        // to add AVD gateway brokering, WebSocket transport, onServerRedirection
        // hook, session-0 fix, and custom dynamic virtual channels (for rdpty::v1).
        .package(url: "https://github.com/mcuelenaere/RDPKit", revision: "525d424e0a09319c241ee4848e50ed09e1ca8b2a"),
    ],
    targets: [
        // Shared abstraction with zero external dependencies: the KVMBackend
        // protocol, device/state/capability/power vocabulary, input
        // primitives, TLS delegate, and the local video renderer.
        .target(name: "KVMCore"),

        // WebRTC-aware shared code used by the JetKVM and PiKVM backends: the
        // peer-connection façade, stats parsing, the RTC video renderer, and
        // the HID-RPC / ICE wire types the façade's API is built around.
        .target(
            name: "KVMWebRTC",
            dependencies: [
                "KVMCore",
                .product(name: "WebRTC", package: "WebRTC"),
            ]
        ),

        // JetKVM backend: WebRTC + HID-RPC + JSON-RPC control plane + OS Services.
        .target(
            name: "JetKVMKit",
            dependencies: [
                "KVMCore",
                "KVMWebRTC",
                .product(name: "WebRTC", package: "WebRTC"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),

        // PiKVM backend: Janus WebRTC video + /api/ws JSON input.
        .target(
            name: "PiKVMKit",
            dependencies: [
                "KVMCore",
                "KVMWebRTC",
                .product(name: "WebRTC", package: "WebRTC"),
            ]
        ),

        // VNC backend: RFB 3.8 over TCP, locally decoded. No WebRTC.
        .target(name: "VNCKit", dependencies: ["KVMCore"]),

        // RDP backend, including Azure Virtual Desktop with Microsoft Entra ID.
        // Not named RDPKit: that is the upstream library's module name.
        .target(
            name: "RDPBackendKit",
            dependencies: [
                "KVMCore",
                .product(name: "RDPKit", package: "RDPKit"),
                .product(name: "RDPKitAppKit", package: "RDPKit"),
                .product(name: "RDPKitAVD", package: "RDPKit"),
            ]
        ),

        // Umbrella: the device-agnostic Session façade + re-exports.
        .target(
            name: "KVMKit",
            dependencies: ["KVMCore", "KVMWebRTC", "JetKVMKit", "PiKVMKit", "VNCKit", "RDPBackendKit"]
        ),

        .testTarget(name: "KVMCoreTests", dependencies: ["KVMCore"]),
        .testTarget(name: "KVMWebRTCTests", dependencies: ["KVMWebRTC", "KVMCore"]),
        .testTarget(name: "JetKVMKitTests", dependencies: ["JetKVMKit", "KVMCore", "KVMWebRTC",
                                                           .product(name: "SwiftTerm", package: "SwiftTerm")]),
        // JetKVMKit dep: WebKeyMapTests cross-checks WebKeyMap against JetKVM's
        // KeyMap to assert both keymaps cover the same kVK keys.
        .testTarget(name: "PiKVMKitTests", dependencies: ["PiKVMKit", "KVMCore", "JetKVMKit"]),
        .testTarget(name: "VNCKitTests", dependencies: ["VNCKit", "KVMCore"]),
        .testTarget(
            name: "RDPBackendKitTests",
            dependencies: [
                "RDPBackendKit",
                "KVMCore",
                .product(name: "RDPKit", package: "RDPKit"),
                .product(name: "RDPKitAppKit", package: "RDPKit"),
                .product(name: "RDPKitAVD", package: "RDPKit"),
            ]
        ),
    ]
)
