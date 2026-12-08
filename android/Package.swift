// swift-tools-version: 6.1
// This is a Skip (https://skip.dev) package.
import PackageDescription

let package = Package(
    name: "DayDayHealth-1-0-2-Android",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "WhaleBrainProbe", type: .dynamic, targets: ["WhaleBrainProbe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/skiptools/skip.git", exact: "1.9.20"),  // pinned: plain from: re-resolves to 1.9.23 (incompatible), see P0 2026-11-29
        .package(url: "https://github.com/skiptools/skip-ui.git", from: "1.0.0")
    ],
    targets: [
        .target(name: "WhaleBrainProbe", dependencies: [
            .product(name: "SkipUI", package: "skip-ui")
        ], resources: [.process("Resources")], plugins: [.plugin(name: "skipstone", package: "skip")]),
        .testTarget(name: "WhaleBrainProbeTests", dependencies: [
            "WhaleBrainProbe",
            .product(name: "SkipTest", package: "skip")
        ], resources: [.process("Resources")], plugins: [.plugin(name: "skipstone", package: "skip")]),
    ]
)
