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
    ],
    targets: [
        .target(name: "RDProtocol"),
        .target(name: "RDTransport", dependencies: ["RDProtocol"]),
        .target(name: "RDSecurity"),
        .target(name: "RDMedia"),

        .testTarget(name: "RDProtocolTests", dependencies: ["RDProtocol"]),
        .testTarget(name: "RDTransportTests", dependencies: ["RDTransport"]),
        .testTarget(name: "RDSecurityTests", dependencies: ["RDSecurity"]),
        .testTarget(name: "RDMediaTests", dependencies: ["RDMedia"]),
    ],
    swiftLanguageModes: [.v6]
)
