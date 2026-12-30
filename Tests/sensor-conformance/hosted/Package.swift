// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

guard let core = Context.environment["AXOLOTY_SOURCE_DIR"] else {
    fatalError("Run Tests/sensor-conformance/run-hosted.sh with a strict preparation report")
}

var swiftSettings: [SwiftSetting] = []
if Context.environment["AXOLOTY_HOSTED_PUBLICATION_LIMITS"] == "1" {
    swiftSettings.append(.define("AXOLOTY_HOSTED_PUBLICATION_LIMITS"))
}

let package = Package(
    name: "hosted-conformance",
    platforms: [.macOS("26.0")],
    dependencies: [.package(name: "Axoloty", path: core)],
    targets: [
        .executableTarget(
            name: "HostedConformance",
            dependencies: [
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
                .product(name: "AxolotyProtocol", package: "Axoloty"),
            ],
            swiftSettings: swiftSettings
        ),
    ]
)
