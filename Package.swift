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
    targets: [
        .executableTarget(
            name: "AssetManager",
            path: "AssetManager/Sources"
        )
    ]
)
