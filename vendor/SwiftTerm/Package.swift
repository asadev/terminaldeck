// swift-tools-version:6.0
// SwiftTerm 1.20.0 with Terminal Deck's changes (TERMINAL-DECK.md). One copy for the Mac and the iPhone app.
import PackageDescription

let package = Package(
    name: "SwiftTerm",
    platforms: [.iOS(.v14), .macOS(.v11), .tvOS(.v13), .visionOS(.v1)],
    products: [.library(name: "SwiftTerm", targets: ["SwiftTerm"])],
    targets: [
        .target(
            name: "SwiftTerm",
            path: "Sources/SwiftTerm",
            exclude: ["Mac/README.md"],
            resources: [.process("Apple/Metal/Shaders.metal")]
        ),
        .testTarget(name: "SwiftTermTests", dependencies: ["SwiftTerm"], path: "Tests/SwiftTermTests"),
    ],
    swiftLanguageModes: [.v5]
)
