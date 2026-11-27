// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FlexBarKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlexBarKit", targets: ["FlexBarKit"]),
    ],
    targets: [
        .target(name: "FlexBarKit"),
        .testTarget(name: "FlexBarKitTests", dependencies: ["FlexBarKit"]),
    ]
)
