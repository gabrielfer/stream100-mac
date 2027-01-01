// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Stream100",
    platforms: [.macOS("14.4")],
    targets: [
        .target(name: "CStream100", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .target(name: "Stream100Kit", dependencies: ["CStream100"]),
        .executableTarget(name: "s100test", dependencies: ["Stream100Kit"]),
        .executableTarget(name: "Stream100App", dependencies: ["Stream100Kit"]),
        .target(name: "FakeUSB", path: "Tests/FakeUSB"),   // a device for the tests
        .testTarget(name: "Stream100Tests", dependencies: ["Stream100App", "Stream100Kit", "FakeUSB"]),
    ],
    swiftLanguageModes: [.v5]
)
