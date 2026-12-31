// swift-tools-version: 6.2
// Terminal Deck Native — proof shell.
// A SwiftUI window with the system (Liquid Glass) toolbar whose content is
// Terminal Deck's React screens in a WKWebView, served by Terminal Deck's own
// Electron main process running windowless underneath as the "engine".
import PackageDescription
import Foundation

// Isolated packaging can supply matching scratch metadata; production always uses the checked-in plist.
let hostInfoPlist = ProcessInfo.processInfo.environment["TD_SESSION_HOST_INFO_PLIST"]
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Support/SessionHost-Info.plist").path

// The bundled host and app must agree on the real production seams in release.
// The ShippedHost trait turns the same seams on in debug, so `swift test --traits ShippedHost`
// runs the path the shipped app runs (17 Oct; see macos/testing/README.md).
let hostFlags = ["TD_HOST_INTEGRATED", "TD_HOST_PTY_GATE_INTEGRATED", "TD_HOST_ACCOUNT_BRIDGE"]
let hostReleaseSettings: [SwiftSetting] =
    hostFlags.map { .define($0, .when(configuration: .release)) } +
    hostFlags.map { .define($0, .when(traits: ["ShippedHost"])) }

let package = Package(
    name: "TerminalDeckNative",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "TerminalDeckNative", targets: ["TerminalDeckNative"]),
        .executable(name: "TerminalDeckNativeHelper", targets: ["TerminalDeckNativeHelper"]),
        .executable(name: "TerminalDeckJSCorePluginHelper", targets: ["TerminalDeckJSCorePluginHelper"]),
        .executable(name: "TerminalDeckSessionHostHelper", targets: ["TerminalDeckSessionHostHelper"]),
    ],
    traits: [
        .trait(name: "ShippedHost", description: "Host seams on in every configuration, as in the shipped release build."),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.9.0"),
        // The native session terminal (lane T). MIT.
        // The caret-in-place optimization relies on SwiftTerm 1.20.0's caret view. 24 Dec: our own copy of 1.20.0
        // with the clean-resize changes (vendor/SwiftTerm/TERMINAL-DECK.md), the same one the iPhone app builds.
        .package(path: "../../vendor/SwiftTerm"),
        // stream-anywhere (2 Nov): Google's WebRTC as LiveKit's prebuilt XCFramework (Chromium M150), BSD-3-Clause + the
        // WebRTC patent grant (THIRD-PARTY-LICENSES.md). Pinned to the tag; its binaryTarget checksum
        // 3b0aa4bee8d5596d6592b8d75bddc84391769849fd64c04b8e13c9e77ce6a82b makes the build refuse a changed binary.
        .package(url: "https://github.com/livekit/webrtc-xcframework", exact: "150.7871.04"),
    ],
    targets: [
        // Pure Foundation logic (engine protocol, origin policy, commands, paths).
        // No UI, so the test target can exercise it directly.
        .target(name: "TerminalDeckNativeCore", dependencies: [.product(name: "Markdown", package: "swift-markdown")], swiftSettings: hostReleaseSettings, linkerSettings: [.linkedLibrary("sqlite3")]),
        // Finding 3 (22 Oct): a device screen handed from a helper to the app as a Mach port. Public calls only.
        .target(name: "TerminalDeckDirectMach"),
        // The iOS Simulator's screen and input from CoreSimulator/SimulatorKit (private). Linked ONLY into
        // TerminalDeckNativeHelper (`--sim-direct`), so a fault there ends the helper, never the app.
        .target(name: "TerminalDeckSimDirect", dependencies: ["TerminalDeckDirectMach"],
                linkerSettings: [.linkedFramework("IOSurface")]),
        .target(name: "TerminalDeckBackend", dependencies: [
            "TerminalDeckNativeCore",
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ], swiftSettings: hostReleaseSettings, linkerSettings: [.linkedFramework("JavaScriptCore")]),
        .executableTarget(
            name: "TerminalDeckNativeHelper",
            dependencies: ["TerminalDeckNativeCore", "TerminalDeckBackend", "TerminalDeckSimDirect"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("Security"), .linkedFramework("IOKit"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "TerminalDeckSessionHostHelper",
            dependencies: ["TerminalDeckNativeCore", "TerminalDeckBackend", "TerminalDeckPeer"],
            swiftSettings: hostReleaseSettings,
            // WebRTC is WEAK here (6 Nov, 0.21.3 stop): the app runs this keeper from a copy in its data folder
            // (<data>/host/<version>/TerminalDeckNativeHelper, a stable path for privacy grants and app updates) with no
            // framework beside it, so a strong link killed it in dyld. Only the Mac sign-in helper (--mac-reach-daemon)
            // uses WebRTC, and launchd runs that from inside the app bundle; it checks TerminalDeckPeerLibrary.isLoaded.
            // KeeperCopyOutLaunchTests fails if the keeper names any non-system library it cannot do without.
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("Security"), .linkedFramework("IOKit"), .linkedFramework("SystemConfiguration"),
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", hostInfoPlist,
                              "-Xlinker", "-weak_framework", "-Xlinker", "LiveKitWebRTC"])]
        ),
        // stream-anywhere: the screen's direct connection (WebRTC data channels). Linked into the app; the session host
        // links it weakly (above); the other helpers never link WebRTC. Swift 5 mode: the library's Objective-C types carry no Sendable notes.
        .target(name: "TerminalDeckPeer", dependencies: [
            "TerminalDeckBackend",
            .product(name: "LiveKitWebRTC", package: "webrtc-xcframework"),
        ], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "TerminalDeckJSCorePluginHelper",
            dependencies: ["TerminalDeckBackend"],
            linkerSettings: [.linkedFramework("JavaScriptCore")]
        ),
        // Fixture-only entry point: refuses unless a stand-in security program is supplied.
        .executableTarget(name: "F4AccountShimHelper", dependencies: ["TerminalDeckBackend"]),
        .executableTarget(
            name: "TerminalDeckNative",
            dependencies: [
                "TerminalDeckNativeCore",
                "TerminalDeckBackend",
                "TerminalDeckDirectMach",
                "TerminalDeckPeer",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            resources: [.copy("Resources/ChatLibraries"), .copy("Resources/whatsapp-add-agent.gif")],
            swiftSettings: hostReleaseSettings,
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("IOSurface"),
            ]
        ),
        // Tests see the same host seams as the code they test, or their `#if TD_HOST_*` blocks never compile.
        .testTarget(
            name: "TerminalDeckNativeUITests",
            dependencies: ["TerminalDeckNative", "TerminalDeckBackend", "TerminalDeckNativeCore"],
            swiftSettings: hostReleaseSettings
        ),
        .testTarget(
            name: "TerminalDeckNativeCoreTests",
            dependencies: ["TerminalDeckNativeCore", "TerminalDeckBackend"],
            swiftSettings: hostReleaseSettings
        ),
        .testTarget(
            name: "ProjectFilesArrivalTests",
            dependencies: ["TerminalDeckBackend", "TerminalDeckNativeCore"],
            swiftSettings: hostReleaseSettings
        ),
        .testTarget(
            name: "TerminalDeckBackendTests",
            dependencies: ["TerminalDeckBackend", "TerminalDeckNativeCore", "TerminalDeckPeer", "F4AccountShimHelper"],
            swiftSettings: hostReleaseSettings
        ),
        .testTarget(
            name: "TerminalDeckAccountSessionTests",
            dependencies: ["TerminalDeckNative", "TerminalDeckBackend", "TerminalDeckNativeCore"],
            swiftSettings: hostReleaseSettings
        ),
    ]
)
