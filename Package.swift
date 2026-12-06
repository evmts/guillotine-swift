// swift-tools-version:6.0
import Foundation
import PackageDescription

// Platform-specific architecture tuning and C crypto dependency roots.
// Benchmarks target macOS (Apple Silicon / Darwin ARM64) exclusively; Linux
// support is retained for CI and full 66,652-case EEST verification.
#if os(macOS)
let homeDir = ProcessInfo.processInfo.environment["HOME"] ?? "/tmp"
let evmDepsDir = ProcessInfo.processInfo.environment["EVM_DEPS"]
    ?? "\(homeDir)/.cache/guillotine-swift/evm-deps-macos"
let brewPrefix = FileManager.default.fileExists(atPath: "/opt/homebrew")
    ? "/opt/homebrew"
    : "/usr/local"
let cIncludeFlags = [
    "-I\(evmDepsDir)/include",
    "-I\(brewPrefix)/opt/gmp/include",
    "-I\(brewPrefix)/opt/openssl@3/include",
    "-O3",
]
let cLinkSearchFlags = [
    "-L\(evmDepsDir)/lib",
    "-L\(brewPrefix)/opt/gmp/lib",
    "-L\(brewPrefix)/opt/openssl@3/lib",
]
let cxxStdlib = "c++"
#if arch(arm64)
let cpuFlags = ["-mcpu=native"]
let swiftCpuFlags = ["-Xcc", "-mcpu=native"]
#else
let cpuFlags = ["-march=native"]
let swiftCpuFlags = ["-Xcc", "-march=native"]
#endif
#else
let evmDepsDir = ProcessInfo.processInfo.environment["EVM_DEPS"] ?? "/opt/evm-deps"
let cIncludeFlags = ["-I\(evmDepsDir)/include", "-O3"]
let cLinkSearchFlags = ["-L\(evmDepsDir)/lib"]
let cxxStdlib = "stdc++"
// x86-64-v3 (AVX2, BMI2, ADX-class cores) gives the 256-bit arithmetic MULX and friends.
#if arch(x86_64)
let cpuFlags = ["-march=x86-64-v3"]
let swiftCpuFlags = ["-Xcc", "-march=x86-64-v3"]
#else
let cpuFlags: [String] = []
let swiftCpuFlags: [String] = []
#endif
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
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "GuillotineEVM", targets: ["GuillotineEVM"]),
        .executable(name: "guillotine-swift-eest", targets: ["guillotine-swift-eest"]),
        .executable(name: "guillotine-swift-bench", targets: ["guillotine-swift-bench"]),
    ],
    targets: [
        .target(
            name: "CEvmDeps",
            path: "Sources/CEvmDeps",
            cSettings: [.unsafeFlags(cIncludeFlags + cpuFlags)],
            cxxSettings: [.unsafeFlags(cIncludeFlags + cpuFlags)],
            linkerSettings: [
                .unsafeFlags(cLinkSearchFlags),
                .linkedLibrary("blst"), .linkedLibrary("secp256k1"),
                .linkedLibrary("mcl"), .linkedLibrary("yyjson"),
                .linkedLibrary("gmp"), .linkedLibrary("crypto"), .linkedLibrary(cxxStdlib),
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
