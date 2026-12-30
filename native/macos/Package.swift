// swift-tools-version:5.9
import Foundation
import PackageDescription

let coreLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("CoreLib").path

let package = Package(
    name: "BledropMac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Bledrop", targets: ["BledropApp"]),
    ],
    dependencies: [
        .package(path: "../ios"),
    ],
    targets: [
        .executableTarget(
            name: "BledropApp",
            dependencies: [
                .product(name: "BledropBLE", package: "ios"),
                .product(name: "BledropProtocol", package: "ios"),
                .product(name: "BledropV3", package: "ios"),
            ],
            path: "Sources/BledropApp",
            // The Rust core, built into CoreLib by scripts/mac-core.sh.
            linkerSettings: [
                .unsafeFlags(["-L", coreLib]),
                .linkedLibrary("bledrop_core"),
            ]
        ),
        .testTarget(
            name: "BledropAppTests",
            dependencies: [
                "BledropApp",
                .product(name: "BledropProtocol", package: "ios"),
            ],
            path: "Tests/BledropAppTests"
        ),
    ]
)
