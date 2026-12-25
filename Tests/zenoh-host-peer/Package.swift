// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

// The host peer for the embedded↔host check on the Zenoh profile. It is separate
// from the root manifest because AxolotyZenoh links the native zenoh-c archive,
// which Core builds only with the trait Zenoh. The runner reads the Core directory
// from the preparation report and refuses a report that is not clean and at the
// locked revision.
let environment = Context.environment
guard let core = environment["AXOLOTY_SOURCE_DIR"] else {
    fatalError("AXOLOTY_SOURCE_DIR is required")
}

let package = Package(
    name: "axoloty-embedded-zenoh-host",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "ZenohHostPeer", targets: ["ZenohHostPeer"]),
    ],
    dependencies: [
        .package(name: "Axoloty", path: core, traits: ["Zenoh"]),
    ],
    targets: [
        .executableTarget(
            name: "ZenohHostPeer",
            dependencies: [
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
                .product(name: "AxolotyZenoh", package: "Axoloty"),
            ]
        ),
    ]
)
