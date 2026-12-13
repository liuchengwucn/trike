// swift-tools-version: 6.0
import PackageDescription

// Tailnet.xcframework is built by build.sh (gomobile) and is not checked in.
let package = Package(
    name: "Tailnet",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "TailnetKit", targets: ["TailnetKit"]),
        .executable(name: "trike-tailnet", targets: ["trike-tailnet"]),
    ],
    dependencies: [
        .package(path: "../TrikeKit"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .binaryTarget(name: "Tailnet", path: "Tailnet.xcframework"),
        .target(name: "TailnetKit", dependencies: ["Tailnet", .product(name: "TrikeClient", package: "TrikeKit")]),
        .executableTarget(
            name: "trike-tailnet",
            dependencies: [
                "TailnetKit",
                .product(name: "TrikeClient", package: "TrikeKit"),
                .product(name: "TrikeSession", package: "TrikeKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
    ]
)
