// swift-tools-version:6.0
// Compiles every target with SwiftPM. The apps ship from the Xcode project (project.yml); this is
// for checking them without Xcode, also from Linux with xtool's Darwin SDK (scripts/check.sh),
// and for the end-to-end tests over a real wired network.
import Foundation
import PackageDescription

let host = ProcessInfo.processInfo.environment["SKYBERT_WIRED_HOST"] == "1"

let kit = Target.Dependency.product(name: "SkybertKit", package: "SkybertKit")
let media = Target.Dependency.product(name: "SkybertMedia", package: "SkybertMedia")
let wired = Target.Dependency.product(name: "Wired", package: "Wired")

var targets: [Target] = [
    .target(name: "WiredBridge", dependencies: [kit, wired], path: "WiredBridge"),
    .target(name: "SkybertDaemon", dependencies: [kit, wired, "WiredBridge"], path: "Host/Daemon"),
    .testTarget(
        name: "EndToEndTests", dependencies: [kit, wired, "WiredBridge", "SkybertDaemon"], path: "EndToEndTests"),
]
if !host {
    targets += [
        .executableTarget(name: "skybertd", dependencies: [kit, "SkybertDaemon"], path: "Host/skybertd"),
        .target(name: "SkybertAgent", dependencies: [kit, media], path: "Host/Agent"),
        .executableTarget(
            name: "skybert-agent", dependencies: [kit, wired, "WiredBridge", "SkybertAgent"], path: "Host/skybert-agent"),
        .executableTarget(name: "SkybertHost", dependencies: [kit], path: "Host/SkybertHost"),
        .executableTarget(name: "Skybert", dependencies: [kit, media, wired, "WiredBridge"], path: "Skybert"),
    ]
}

let package = Package(
    name: "SkybertApps",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [.package(path: "SkybertKit"), .package(path: "Wired")]
        + (host ? [] : [.package(path: "SkybertMedia")]),
    targets: targets
)
