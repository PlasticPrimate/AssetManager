// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AssetManager",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "AssetManager", targets: ["AssetManager"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        .executableTarget(
            name: "AssetManager",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "AssetManager/Sources"
        )
    ]
)
