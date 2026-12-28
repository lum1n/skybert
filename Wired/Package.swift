// swift-tools-version:6.0
// Wired for the apps: scripts/build-wired.sh copies in the bindings and the native
// library. With SKYBERT_WIRED_HOST=1 it links the host library in lib/ instead of the
// xcframework, which is how the end-to-end tests run on Linux.
import Foundation
import PackageDescription

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let host = ProcessInfo.processInfo.environment["SKYBERT_WIRED_HOST"] == "1"

let ffi: Target = host
    ? .target(
        name: "WiredFFI",
        path: "Sources/WiredHostFFI",
        linkerSettings: [
            .unsafeFlags(["-L\(here)/lib"]),
            .linkedLibrary("wired_swift"),
            .linkedLibrary("m"),
            .linkedLibrary("dl"),
        ])
    : .binaryTarget(name: "WiredFFI", path: "WiredFFI.xcframework")

let package = Package(
    name: "Wired",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "Wired", targets: ["Wired"])],
    targets: [
        ffi,
        .target(
            name: "Wired",
            dependencies: ["WiredFFI"],
            path: "Sources/Wired",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("Security", .when(platforms: [.macOS, .iOS])),
                .linkedFramework("SystemConfiguration", .when(platforms: [.macOS, .iOS])),
                .linkedFramework("Network", .when(platforms: [.macOS, .iOS])),
                .linkedLibrary("resolv", .when(platforms: [.macOS, .iOS])),
            ]),
    ]
)
