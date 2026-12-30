// swift-tools-version:6.0
// Compiles every target with SwiftPM. The apps ship from the Xcode project (project.yml); this is
// for checking them without Xcode, also from Linux with xtool's Darwin SDK (scripts/check.sh),
// and for the end-to-end tests over a real wired network.
import Foundation
import PackageDescription

let host = ProcessInfo.processInfo.environment["SKYBERT_WIRED_HOST"] == "1"

let kit = Target.Dependency.product(name: "SkybertKit", package: "SkybertKit")
let media = Target.Dependency.product(name: "SkybertMedia", package: "SkybertMedia")
let viewer = Target.Dependency.target(name: "SkybertViewer")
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
        .target(name: "SkybertViewer", dependencies: [kit, media, wired, "WiredBridge"], path: "Viewer"),
        .executableTarget(name: "SkybertHost", dependencies: [kit, viewer], path: "Host/SkybertHost"),
        .executableTarget(name: "Skybert", dependencies: [kit, viewer], path: "Skybert"),
    ]
}

#if os(Linux)
// The Linux host links wired's host library, so it is only there along with that.
if host {
    let backend = Target.Dependency.target(name: "SkybertLinux")
    targets += [
        .target(
            name: "CSkybert", path: "Host/Linux/CSkybert",
            cSettings: [.define("_GNU_SOURCE"), .headerSearchPath("."), .headerSearchPath("protocols")],
            linkerSettings: ["wayland-client", "xkbcommon", "avcodec", "avutil", "swscale", "systemd"].map { .linkedLibrary($0) }),
        .target(name: "SkybertLinux", dependencies: [kit, "CSkybert"], path: "Host/Linux/Backend"),
        .executableTarget(
            name: "skybert", dependencies: [kit, "SkybertDaemon", backend], path: "Host/Linux/skybert"),
        .testTarget(name: "SkybertLinuxTests", dependencies: [kit, "CSkybert", backend], path: "Host/Linux/Tests"),
    ]
}
#endif

let package = Package(
    name: "SkybertApps",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [.package(path: "SkybertKit"), .package(path: "Wired")]
        + (host ? [] : [.package(path: "SkybertMedia")]),
    targets: targets
)
