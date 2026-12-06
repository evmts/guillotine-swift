// swift-tools-version:6.0
import PackageDescription

let swiftFlags: [SwiftSetting] = [
    .unsafeFlags(["-cross-module-optimization", "-enforce-exclusivity=unchecked"], .when(configuration: .release)),
]

let package = Package(
    name: "guillotine-swift",
    products: [
        .library(name: "GuillotineEVM", targets: ["GuillotineEVM"]),
        .executable(name: "guillotine-swift-eest", targets: ["guillotine-swift-eest"]),
        .executable(name: "guillotine-swift-bench", targets: ["guillotine-swift-bench"]),
    ],
    targets: [
        .target(
            name: "CEvmDeps",
            path: "Sources/CEvmDeps",
            cSettings: [.unsafeFlags(["-I/opt/evm-deps/include", "-O3"])],
            cxxSettings: [.unsafeFlags(["-I/opt/evm-deps/include", "-O3"])],
            linkerSettings: [
                .unsafeFlags(["-L/opt/evm-deps/lib"]),
                .linkedLibrary("ckzg"), .linkedLibrary("blst"), .linkedLibrary("secp256k1"),
                .linkedLibrary("mcl"), .linkedLibrary("yyjson"),
                .linkedLibrary("gmp"), .linkedLibrary("crypto"), .linkedLibrary("stdc++"),
                .linkedLibrary("pthread"), .linkedLibrary("m"),
            ]
        ),
        .target(name: "GuillotineEVM", dependencies: ["CEvmDeps"], path: "Sources/GuillotineEVM", swiftSettings: swiftFlags),
        .executableTarget(name: "guillotine-swift-eest", dependencies: ["GuillotineEVM", "CEvmDeps"], path: "Sources/guillotine-swift-eest", swiftSettings: swiftFlags),
        .executableTarget(name: "guillotine-swift-bench", dependencies: ["GuillotineEVM", "CEvmDeps"], path: "Sources/guillotine-swift-bench", swiftSettings: swiftFlags),
        .testTarget(
            name: "CEvmDepsTests", dependencies: ["CEvmDeps"], path: "Tests/CEvmDepsTests",
            resources: [.copy("Vectors")]
        ),
        .testTarget(name: "GuillotineEVMTests", dependencies: ["GuillotineEVM", "CEvmDeps"], path: "Tests/GuillotineEVMTests"),
    ],
    cxxLanguageStandard: .cxx17
)
