// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TapeKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "TapeKit", targets: ["TapeKit"])],
    targets: [
        .target(name: "TapeKit"),
        .testTarget(name: "TapeKitTests", dependencies: ["TapeKit"])
    ]
)
