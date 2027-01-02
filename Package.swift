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
            url: "https://github.com/XTLS/libXray/releases/download/v26.12.31/libxray-apple-cgo.zip",
            checksum: "71b5f815a1382604f30dab010b4742535080e189b9cb9d45f27262dbe9a328ba"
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
