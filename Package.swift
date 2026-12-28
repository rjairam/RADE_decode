// swift-tools-version: 6.2
import PackageDescription

// Host-side radio protocol and loopback tests. The iPhone target uses the
// same sources via the synchronized FreeDV group in FreeDV.xcodeproj.
let package = Package(
    name: "FlexCore",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FlexCore", path: "FreeDV/Radio", exclude: [
            "CIVController.swift", "IcomPacketBuilder.swift", "IcomProtocol.swift",
            "IcomRadioController.swift", "IcomStreams.swift", "IcomUDPStream.swift",
            "RadioCredentialsStore.swift", "RadioController.swift", "FlexRadioController.swift",
            "SmartLink.swift", "SmartLinkAuth.swift", "SmartLinkNetwork.swift"
        ]),
        .testTarget(name: "FlexCoreTests", dependencies: ["FlexCore"], path: "Tests")
    ],
    swiftLanguageModes: [.v5]
)
