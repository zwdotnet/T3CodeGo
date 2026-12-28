// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "T3ClientCore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "T3ClientCore", targets: ["T3ClientCore"])
    ],
    targets: [
        .target(name: "T3ClientCore"),
        .testTarget(
            name: "T3ClientCoreTests",
            dependencies: ["T3ClientCore"],
            resources: [.process("Fixtures")]
        )
    ]
)
