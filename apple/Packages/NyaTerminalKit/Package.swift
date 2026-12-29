// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NyaTerminalKit",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "NyaCore", targets: ["NyaCore"]),
        .library(name: "NyaTerminalUI", targets: ["NyaTerminalUI"]),
        .library(name: "NyaFilesUI", targets: ["NyaFilesUI"]),
        .library(name: "NyaAgentUI", targets: ["NyaAgentUI"]),
        .library(name: "NyaApp", targets: ["NyaApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Lakr233/libghostty-spm", exact: "2.2.2026103001"),
    ],
    targets: [
        .binaryTarget(
            name: "NyaTerminalCoreFFI",
            path: "Frameworks/NyaTerminalCoreFFI.xcframework"
        ),
        .target(
            name: "NyaCore",
            dependencies: ["NyaTerminalCoreFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "NyaTerminalUI",
            dependencies: [
                "NyaCore",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
            ],
            resources: [
                .process("Resources/Fonts"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "NyaFilesUI",
            dependencies: ["NyaCore"],
            resources: [
                .copy("Resources/PreviewWeb"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "NyaAgentUI",
            dependencies: ["NyaCore", "NyaFilesUI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "NyaApp",
            dependencies: ["NyaCore", "NyaTerminalUI", "NyaFilesUI", "NyaAgentUI"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "NyaTerminalKitTests",
            dependencies: [
                "NyaCore",
                "NyaFilesUI",
                "NyaAgentUI",
                "NyaTerminalUI",
                "NyaApp",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
