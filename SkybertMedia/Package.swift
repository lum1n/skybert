// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SkybertMedia",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SkybertMedia", targets: ["SkybertMedia"])],
    dependencies: [.package(path: "../SkybertKit")],
    targets: [
        .target(name: "SkybertMedia", dependencies: ["SkybertKit"]),
        .testTarget(name: "SkybertMediaTests", dependencies: ["SkybertMedia"]),
    ]
)
