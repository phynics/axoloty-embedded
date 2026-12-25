// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

// Runs Core's shared Zenoh facade contract suite against this repository's
// zenoh-pico backend. Tests/embedded/run-zenoh-contract-suite.sh stages this
// package outside the repository and adds Core's part from the locked commit:
// ContractSuite/, Sources/AxolotyZenohContract/ and the facade header. It does
// not build in place. See docs/zenoh-embedded.md.
guard let backend = Context.environment["AXOLOTY_ZENOH_CONTRACT_BACKEND"] else {
    fatalError("run this package through Tests/embedded/run-zenoh-contract-suite.sh")
}

let package = Package(
    name: "axoloty-embedded-zenoh-contract",
    targets: [
        // The suite imports these two module names. They are Core's harness seam.
        .target(
            name: "CAxolotyZenoh",
            linkerSettings: [
                .unsafeFlags(["-L\(backend)", "-laxoloty_zenoh_pico", "-Xlinker", "-rpath", "-Xlinker", backend]),
            ]
        ),
        .target(name: "CAxolotyZenohTestSupport", dependencies: ["CZenohC"]),
        .systemLibrary(name: "CZenohC", pkgConfig: "zenohc"),
        .target(
            name: "AxolotyZenohContract",
            resources: [.copy("Resources/axoloty-zenoh-facade-v2.json")]
        ),
        .testTarget(
            name: "CAxolotyZenohTests",
            dependencies: ["CAxolotyZenoh", "CAxolotyZenohTestSupport", "AxolotyZenohContract"],
            path: "ContractSuite",
            // CI has a clang that picks the system ld, which refuses the protected
            // symbols of a Swift test bundle. With lld the bundle links but crashes.
            linkerSettings: [.unsafeFlags(["-use-ld=gold"])]
        ),
    ]
)
