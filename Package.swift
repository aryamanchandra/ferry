// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ferry",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "MTPKit", linkerSettings: [.linkedFramework("IOUSBHost"), .linkedFramework("IOKit")]),
        .executableTarget(name: "Ferry", dependencies: ["MTPKit"]),
        .testTarget(name: "MTPKitTests", dependencies: ["MTPKit"]),
        .testTarget(name: "FerryTests", dependencies: ["Ferry", "MTPKit"]),
    ]
)
