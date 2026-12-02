// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MagicKVM",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MagicKVMCore",
            targets: ["MagicKVMCore"]
        ),
        .executable(
            name: "MagicKVM",
            targets: ["MagicKVM"]
        )
    ],
    targets: [
        .target(
            name: "MagicKVMCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "MagicKVM",
            dependencies: ["MagicKVMCore"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "MagicKVMInteropHelper",
            dependencies: ["MagicKVMCore"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "MagicKVMCoreTests",
            dependencies: ["MagicKVMCore"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
