// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

guard let core = Context.environment["AXOLOTY_SOURCE_DIR"] else {
    fatalError("Run Tests/sensor-watch/run.sh with a strict preparation report")
}

let package = Package(
    name: "sensor-watch-controls",
    platforms: [.macOS("26.0")],
    dependencies: [.package(name: "Axoloty", path: core)],
    targets: [
        .target(name: "AllocationCounter"),
        .executableTarget(name: "WatchControls", dependencies: [
            "AllocationCounter",
            .product(name: "Axoloty", package: "Axoloty"),
            .product(name: "AxolotyWire", package: "Axoloty"),
        ]),
    ]
)
