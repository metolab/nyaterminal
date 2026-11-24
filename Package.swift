// swift-tools-version: 6.2
import PackageDescription

// Layer direction is documented in docs/ARCHITECTURE.md and enforced by
// scripts/check-boundaries.pl, which reads this manifest through `swift package dump-package`.

let ghosttyTerminal = Target.Dependency.product(name: "GhosttyTerminal", package: "libghostty-spm")

let package = Package(
    name: "NyaTerminal",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "AppComposition", targets: ["AppComposition"]),
        .library(name: "FeatureWorkspace", targets: ["FeatureWorkspace"]),
        .library(name: "FeatureTerminal", targets: ["FeatureTerminal"]),
        // The Mac shell posts what this decides through the system's notification center, which only it may import.
        .library(name: "FeatureNotifications", targets: ["FeatureNotifications"]),
    ],
    dependencies: [
        // 2.2.YYYYMMDDNN release tags are immutable. Bump deliberately and re-run spike-ghostty in Spikes.
        .package(url: "https://github.com/Lakr233/libghostty-spm", exact: "2.2.2026103001"),
    ],
    targets: [
        // Native artifacts, produced by scripts/build-native.sh.
        .binaryTarget(name: "COpenSSL", path: "Vendor/artifacts/COpenSSL.xcframework"),
        .binaryTarget(name: "CLibSSH2", path: "Vendor/artifacts/CLibSSH2.xcframework"),

        // Base
        .target(name: "Domain"),
        .target(name: "Vault", dependencies: ["COpenSSL"]),
        .target(name: "DesignSystem", resources: [.process("Resources")]),

        // Transport
        .target(name: "HostLink"),
        .target(name: "SSHKit", dependencies: ["CLibSSH2", "COpenSSL"], linkerSettings: [.linkedLibrary("z")]),
        .target(name: "SSHHostLink", dependencies: ["Domain", "Vault", "HostLink", "SSHKit"]),
        .target(name: "LocalHostLink", dependencies: ["HostLink"]),

        // Protocol. TerminalBackend is what a backend is, and all the runtime sees of one; HerdrClient is herdr's.
        .target(name: "TerminalBackend", dependencies: ["Domain", "HostLink"]),
        .target(name: "HerdrClient", dependencies: ["Domain", "HostLink", "TerminalBackend"]),

        // Runtime
        .target(name: "MachineRuntime", dependencies: ["Domain", "HostLink", "TerminalBackend"]),
        .target(name: "Fleet", dependencies: ["Domain", "HostLink", "MachineRuntime", "TerminalBackend"]),
        .target(name: "Transfers", dependencies: ["Domain", "HostLink"]),
        .target(name: "Navigation", dependencies: ["Domain"]),
        .target(name: "HostCatalog", dependencies: ["Domain"]),
        // Follows HostCatalog's changes and writes what iCloud brings into it: a same-layer edge, see docs/ARCHITECTURE.md.
        .target(name: "CloudSync", dependencies: ["Domain", "Vault", "HostCatalog"]),

        // Features
        .target(
            name: "FeatureHosts",
            dependencies: ["Domain", "DesignSystem", "Vault", "HostLink", "HostCatalog", "Navigation", "Fleet"],
            resources: [.process("Resources")]
        ),
        .target(
            name: "FeatureKeys",
            dependencies: ["Domain", "DesignSystem", "Vault", "HostLink", "HostCatalog", "Navigation"],
            resources: [.process("Resources")]
        ),
        .target(
            name: "FeatureWorkspace",
            dependencies: [
                "Domain", "DesignSystem", "Fleet", "MachineRuntime", "HostLink", "Navigation", "TerminalBackend",
            ],
            resources: [.process("Resources")]
        ),
        .target(
            name: "FeatureTerminal",
            dependencies: [
                "Domain", "DesignSystem", "HostLink", "MachineRuntime", "Fleet", "Navigation", "Transfers", "TerminalBackend",
                ghosttyTerminal,
            ],
            resources: [.process("Resources")]
        ),
        .target(
            name: "FeatureFiles",
            dependencies: ["Domain", "DesignSystem", "HostLink", "Transfers", "Navigation"],
            resources: [.process("Resources")]
        ),
        .target(
            name: "FeatureNotifications",
            dependencies: ["Domain", "DesignSystem", "MachineRuntime", "Fleet", "Navigation"],
            resources: [.process("Resources")]
        ),

        // Composition. LocalHostLink never builds for iOS, because this condition is its only edge.
        .target(
            name: "AppComposition",
            dependencies: [
                "Domain", "Vault", "DesignSystem", "HostLink", "SSHHostLink",
                .target(name: "LocalHostLink", condition: .when(platforms: [.macOS])),
                "HerdrClient", "TerminalBackend", "MachineRuntime", "Fleet", "Transfers", "Navigation", "HostCatalog", "CloudSync",
                "FeatureHosts", "FeatureKeys", "FeatureWorkspace", "FeatureTerminal", "FeatureFiles", "FeatureNotifications",
            ],
            resources: [.process("Resources")]
        ),

        // Tests
        .testTarget(name: "DomainTests", dependencies: ["Domain"]),
        .testTarget(name: "HostLinkTests", dependencies: ["HostLink"]),
        .testTarget(name: "LocalHostLinkTests", dependencies: ["LocalHostLink", "HostLink"]),
        .testTarget(name: "AppCompositionTests", dependencies: ["AppComposition", "Domain", "HostLink", "Navigation"]),
        // Everything that runs against a real sshd: SSHKit, SSHHostLink and the keys they use.
        .testTarget(
            name: "SSHKitTests",
            dependencies: [
                "SSHKit", "SSHHostLink", "HostLink", "Vault", "Domain", "COpenSSL", "HerdrClient", "MachineRuntime", "Fleet",
                "TerminalBackend",
                "FeatureTerminal", "Transfers", "FeatureFiles", "Navigation", "LocalHostLink",
            ],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .testTarget(name: "VaultTests", dependencies: ["Vault"]),
        .testTarget(name: "HostCatalogTests", dependencies: ["HostCatalog", "Domain"]),
        .testTarget(name: "CloudSyncTests", dependencies: ["CloudSync", "HostCatalog", "Vault", "Domain"]),
        .testTarget(name: "NavigationTests", dependencies: ["Navigation", "Domain"]),
        .testTarget(
            name: "FeatureHostsTests",
            dependencies: ["FeatureHosts", "HostCatalog", "HostLink", "Navigation", "Vault", "Domain"]
        ),
        .testTarget(
            name: "FeatureKeysTests",
            dependencies: ["FeatureKeys", "HostCatalog", "HostLink", "Navigation", "Vault", "Domain"]
        ),
        .testTarget(name: "LocalizationTests"),
        .testTarget(name: "TransfersTests", dependencies: ["Transfers", "HostLink", "Domain"]),
        .testTarget(
            name: "FeatureFilesTests", dependencies: ["FeatureFiles", "Transfers", "HostLink", "Domain", "Navigation"]
        ),
        .testTarget(
            name: "FeatureNotificationsTests",
            dependencies: ["FeatureNotifications", "Fleet", "MachineRuntime", "Domain", "Navigation"]
        ),
        .testTarget(
            // The herdr stack: client, runtime, fleet and the workspace feature's models. One target, because
            // they share the fake server and test targets cannot depend on each other.
            name: "HerdrClientTests",
            dependencies: [
                "HerdrClient", "MachineRuntime", "Fleet", "FeatureWorkspace", "FeatureTerminal", "HostLink", "Domain",
                "Navigation", "Transfers", "TerminalBackend",
            ],
            path: "Tests",
            exclude: [
                "DomainTests", "SSHKitTests", "VaultTests", "HostLinkTests", "HostCatalogTests", "NavigationTests",
                "FeatureHostsTests", "FeatureKeysTests", "LocalizationTests", "UITests", "TransfersTests", "FeatureFilesTests",
                "LocalHostLinkTests", "AppCompositionTests", "CloudSyncTests", "FeatureNotificationsTests",
            ],
            sources: ["HerdrClientTests"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
