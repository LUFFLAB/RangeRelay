// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RangeRelay",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "RangeRelay", targets: ["RangeRelay"])
    ],
    targets: [
        .target(name: "RangeRelay", resources: [.process("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "RangeRelayTests", dependencies: ["RangeRelay"])
    ]
)
