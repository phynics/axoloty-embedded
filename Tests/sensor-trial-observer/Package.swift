// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

// The observer of the recovery trial (docs/sensor-trial.md). One process is the
// persistent observer A or one late observer B. It is separate from the root
// manifest because AxolotyZenoh links the native zenoh-c archive, which Core
// builds only with the trait Zenoh. build.sh reads the Core directory from the
// preparation report and refuses a report that is not clean and at the locked
// revision.
guard let core = Context.environment["AXOLOTY_SOURCE_DIR"] else {
    fatalError("Run Tests/sensor-trial-observer/build.sh with a strict preparation report")
}

let package = Package(
    name: "sensor-trial-observer",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Observer", targets: ["Observer"]),
    ],
    dependencies: [
        .package(name: "Axoloty", path: core, traits: ["Zenoh"]),
    ],
    targets: [
        .executableTarget(
            name: "Observer",
            dependencies: [
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
                .product(name: "AxolotyProtocol", package: "Axoloty"),
                .product(name: "AxolotyZenoh", package: "Axoloty"),
            ]
        ),
    ]
)
