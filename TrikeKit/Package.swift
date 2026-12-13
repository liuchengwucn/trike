// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TrikeKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "TrikeProtocol", targets: ["TrikeProtocol"]),
        .library(name: "TrikeClient", targets: ["TrikeClient"]),
        .library(name: "TrikeSession", targets: ["TrikeSession"]),
        .executable(name: "trike-cli", targets: ["trike-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "TrikeProtocol"),
        .target(name: "TrikeClient", dependencies: ["TrikeProtocol"]),
        .target(name: "TrikeSession", dependencies: ["TrikeClient", "TrikeProtocol"]),
        .executableTarget(
            name: "trike-cli",
            dependencies: [
                "TrikeClient",
                "TrikeProtocol",
                "TrikeSession",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "TrikeProtocolTests", dependencies: ["TrikeProtocol"]),
        .testTarget(name: "TrikeClientTests", dependencies: ["TrikeClient"]),
        .testTarget(name: "TrikeSessionTests", dependencies: ["TrikeSession", "TrikeClient", "TrikeProtocol"]),
    ]
)
