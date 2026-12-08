// swift-tools-version: 6.0
import Foundation
import PackageDescription

let vendor = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Vendor/Sparkle").path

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
            path: "AssetManager/Sources",
            swiftSettings: [
                .unsafeFlags(["-F", vendor])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-F", vendor,
                    "-framework", "Sparkle",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"
                ])
            ]
        )
    ]
)
