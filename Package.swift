// swift-tools-version:6.0
import PackageDescription

// x86-64-v3 (AVX2, BMI2, ADX-class cores) gives the 256-bit arithmetic MULX and friends.
#if arch(x86_64)
let cpuFlags = ["-march=x86-64-v3"]
let swiftCpuFlags = ["-Xcc", "-march=x86-64-v3"]
#else
let cpuFlags: [String] = []
let swiftCpuFlags: [String] = []
#endif

let swiftFlags: [SwiftSetting] = [
    .unsafeFlags(
        [
            "-cross-module-optimization", "-enforce-exclusivity=unchecked",
            // Let LLVM tail-duplicate the interpreter's dispatch block into every handler
            // (threaded dispatch); the default limits stop at 16 predecessors and 20 instructions.
            "-Xllvm", "-tail-dup-pred-size=4096", "-Xllvm", "-tail-dup-succ-size=4096",
            "-Xllvm", "-tail-dup-indirect-size=64",
            // Keep 256-bit words as four scalar limbs in memory. Vector loads of a word whose
            // limbs were just stored one by one cannot be store-forwarded and stall the loop.
            "-Xllvm", "-vectorize-slp=false", "-Xllvm", "-combiner-store-merging=false",
        ] + swiftCpuFlags, .when(configuration: .release)),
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
            cSettings: [.unsafeFlags(["-I/opt/evm-deps/include", "-O3"] + cpuFlags)],
            cxxSettings: [.unsafeFlags(["-I/opt/evm-deps/include", "-O3"] + cpuFlags)],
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
