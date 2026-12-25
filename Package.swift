// swift-tools-version: 5.9
import PackageDescription

// The nightly workflow (.github/workflows/core-update.yml) keeps the two
// lines below in lockstep with the latest XTLS/libXray release: the URL of
// upstream's libxray-apple-cgo.zip asset and the SHA-256 of its bytes.
// SwiftPM downloads that zip, verifies the checksum, unpacks LibXray.xcframework
// from it, and caches the result per checksum, so both lines must always
// describe the same release.
let package = Package(
    name: "CoreXray-Swift",
    platforms: [
        .iOS(.v15),
        .macOS(.v13),
        .tvOS(.v17)
    ],
    products: [
        .library(name: "CoreXray", targets: ["CoreXray"])
    ],
    targets: [
        .binaryTarget(
            name: "LibXray",
            url: "https://github.com/XTLS/libXray/releases/download/v26.12.22/libxray-apple-cgo.zip",
            checksum: "ad08b4efd2f47db48256fb65e0efa2d5b70ebfe6072cfc0f5273320d760c5de2"
        ),
        .target(
            name: "CoreXray",
            dependencies: ["LibXray"],
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedLibrary("resolv")
            ]
        ),
        .testTarget(
            name: "CoreXrayTests",
            dependencies: ["CoreXray"]
        )
    ]
)
