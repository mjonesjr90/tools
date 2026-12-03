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
        .library(name: "RDInput", targets: ["RDInput"]),
        .library(name: "RDSession", targets: ["RDSession"]),
    ],
    dependencies: [
        // Exact pins: these make the device certificates (docs/M3-DESIGN.md §2.1).
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.2"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.6"),
    ],
    targets: [
        .target(name: "RDProtocol"),
        .target(
            name: "RDSecurity",
            dependencies: [
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]),
        .target(name: "RDTransport", dependencies: ["RDProtocol", "RDSecurity"]),
        .target(name: "RDMedia"),
        .target(name: "RDInput", dependencies: ["RDProtocol"]),
        .target(name: "RDSession", dependencies: ["RDProtocol", "RDTransport", "RDSecurity", "RDMedia", "RDInput"]),

        .testTarget(name: "RDProtocolTests", dependencies: ["RDProtocol"]),
        .testTarget(
            name: "RDTransportTests",
            dependencies: ["RDTransport", "RDSecurity"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "RDSecurityTests",
            dependencies: ["RDSecurity", .product(name: "X509", package: "swift-certificates")],
            resources: [.copy("Fixtures")]),
        .testTarget(name: "RDMediaTests", dependencies: ["RDMedia"]),
        .testTarget(name: "RDInputTests", dependencies: ["RDInput", "RDProtocol"]),
        .testTarget(
            name: "RDSessionTests",
            dependencies: ["RDSession", "RDTransport", "RDSecurity", "RDProtocol", "RDInput"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
