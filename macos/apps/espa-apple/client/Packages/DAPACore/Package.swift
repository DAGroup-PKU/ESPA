// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "DAPACore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "DAPACore", targets: ["DAPACore"])],
    targets: [
        .target(name: "DAPACore"),
        .testTarget(name: "DAPACoreTests", dependencies: ["DAPACore"]),
    ]
)
