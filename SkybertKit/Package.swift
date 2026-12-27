// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SkybertKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "SkybertKit", targets: ["SkybertKit"])],
    targets: [
        .target(name: "SkybertKit"),
        .testTarget(name: "SkybertKitTests", dependencies: ["SkybertKit"]),
    ]
)
