// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Bledrop",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "BledropProtocol", targets: ["BledropProtocol"]),
        .library(name: "BledropBLE", targets: ["BledropBLE"]),
        .library(name: "BledropShare", targets: ["BledropShare"]),
        .library(name: "BledropV3", targets: ["BledropV3"]),
    ],
    targets: [
        // Optimized in debug builds too: device sends of large files are tested from debug
        // builds, and the files body is sealed and opened piece by piece here.
        .target(
            name: "BledropProtocol",
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
        .target(
            name: "BledropBLE",
            dependencies: ["BledropProtocol"],
            linkerSettings: [.linkedFramework("CoreBluetooth")]
        ),
        // The Rust core's C entry points (`native/core/src/ffi.rs`). Each app links the library
        // itself: scripts/mac-core.sh for the Mac, scripts/ios-core.sh for the phone.
        .target(name: "BledropCoreC", path: "Sources/BledropCoreC"),
        // v3 (`SPEC.md`) over CoreBluetooth, on the Rust core: pairing, the receiver,
        // and the sender, shared by the Mac and the phone.
        .target(
            name: "BledropV3",
            dependencies: ["BledropBLE", "BledropProtocol", "BledropCoreC"]
        ),
        // The share sheet's engine: what to send to which PC, with no Bluetooth and no UI in it.
        .target(name: "BledropShare", dependencies: ["BledropProtocol"]),
        .testTarget(
            name: "BledropShareTests",
            dependencies: ["BledropShare", "BledropProtocol"]
        ),
        .testTarget(
            name: "BledropProtocolTests",
            dependencies: ["BledropProtocol"]
        ),
        .testTarget(
            name: "BledropBLETests",
            dependencies: ["BledropBLE", "BledropProtocol"]
        ),
    ]
)
