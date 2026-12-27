// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Recovery",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "RangeRelay", path: "../..")],
    targets: [
        .executableTarget(
            name: "Recovery",
            dependencies: [.product(name: "RangeRelay", package: "RangeRelay")]
        )
    ]
)
