// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RemoteDesktopKit",
    platforms: [
        .iOS("27.0"),
        .macOS("26.0"),
    ],
    products: [
        .library(name: "RDProtocol", targets: ["RDProtocol"]),
        .library(name: "RDTransport", targets: ["RDTransport"]),
        .library(name: "RDSecurity", targets: ["RDSecurity"]),
        .library(name: "RDMedia", targets: ["RDMedia"]),
        .library(name: "RDSession", targets: ["RDSession"]),
    ],
    targets: [
        .target(name: "RDProtocol"),
        .target(name: "RDSecurity"),
        .target(name: "RDTransport", dependencies: ["RDProtocol", "RDSecurity"]),
        .target(name: "RDMedia"),
        .target(name: "RDSession", dependencies: ["RDProtocol", "RDTransport", "RDSecurity", "RDMedia"]),

        .testTarget(name: "RDProtocolTests", dependencies: ["RDProtocol"]),
        .testTarget(
            name: "RDTransportTests",
            dependencies: ["RDTransport", "RDSecurity"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "RDSecurityTests", dependencies: ["RDSecurity"], resources: [.copy("Fixtures")]),
        .testTarget(name: "RDMediaTests", dependencies: ["RDMedia"]),
        .testTarget(
            name: "RDSessionTests",
            dependencies: ["RDSession", "RDTransport", "RDSecurity", "RDProtocol"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
