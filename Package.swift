// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Messagio",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "MsgmcpCDP", targets: ["MsgmcpCDP"]),
        // App push: registration, receipts, consent, the NSE helper and consent UI.
        .library(name: "MsgmcpPush", targets: ["MsgmcpPush"]),
    ],
    targets: [
        .target(name: "MsgmcpCDP"),
        .target(name: "MsgmcpPush", dependencies: ["MsgmcpCDP"]),
        .testTarget(
            name: "MsgmcpCDPTests",
            dependencies: ["MsgmcpCDP"],
            resources: [.copy("Vectors")]
        ),
        .testTarget(
            name: "MsgmcpPushTests",
            dependencies: ["MsgmcpPush", "MsgmcpCDP"],
            resources: [.copy("Vectors")]
        ),
    ]
)
