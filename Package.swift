// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Radio",
    platforms: [.macOS(.v14)],
    targets: [
        // desperado's receivers (Rust, UniFFI), built by scripts/build-ffi.sh.
        .binaryTarget(name: "RadioFFI", path: "Vendor/RadioFFI/RadioFFI.xcframework"),
        .target(
            name: "Desperado",
            dependencies: ["RadioFFI"],
            path: "Vendor/Desperado",
            sources: ["Desperado.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // SDR drivers (USB).
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .executableTarget(
            name: "Radio",
            dependencies: ["Desperado"],
            path: "Sources/Radio",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
