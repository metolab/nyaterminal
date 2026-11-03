// swift-tools-version: 6.2
import PackageDescription

// Go/no-go spikes for phase M0. Not product code: excluded from scripts/check.sh and the
// maintainability rules, and Swift 5 mode keeps them small. `Vendor` is a symlink to ../Vendor
// because SwiftPM requires binary target paths inside the package root.
let package = Package(
    name: "NyaSpikes",
    platforms: [.macOS(.v14), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/Lakr233/libghostty-spm", exact: "2.2.2026103001"),
    ],
    targets: [
        .binaryTarget(name: "COpenSSL", path: "Vendor/artifacts/COpenSSL.xcframework"),
        .binaryTarget(name: "CLibSSH2", path: "Vendor/artifacts/CLibSSH2.xcframework"),
        .target(name: "SpikeSSH", dependencies: ["CLibSSH2", "COpenSSL"], linkerSettings: [.linkedLibrary("z")]),
        .executableTarget(name: "spike-ssh", dependencies: ["SpikeSSH"]),
        .executableTarget(name: "spike-rpc", dependencies: ["SpikeSSH"]),
        .executableTarget(
            name: "spike-control",
            dependencies: ["SpikeSSH"]
        ),
        .executableTarget(
            name: "spike-ghostty",
            dependencies: [.product(name: "GhosttyTerminal", package: "libghostty-spm")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
