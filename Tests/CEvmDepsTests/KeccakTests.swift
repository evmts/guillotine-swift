import CEvmDeps
import XCTest

final class KeccakTests: XCTestCase {
    /// keccak256 of bytes `(7i + 3) mod 256` for i in 0..<length, from Foundry `cast keccak`.
    static let vectors: [(Int, String)] = [
        (0, "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"),
        (1, "69c322e3248a5dfc29d73c5b0553b0185a35cd5bb6386747517ef7e53b15e287"),
        (31, "8522dc30be01c01348c0591309ac2948c9ae4ce02facbb745f85a5297286d3dd"),
        (32, "04d1b47ed3b04c5ff6a0280293cb2ab55bd297c9c2e0c3449831b419285d7df2"),
        (33, "6aa134a68136f6d487895406a25cc734a9b20cb805cd09b7c1dcb29bcd490fe6"),
        (55, "152cc5298108a3ec3a26e0c5aead9c2770c184a6bdf87eb087716b185c8e2238"),
        (56, "515efa1a7d43f655443dff20ec3f7e75e2af9ec2415ca813d21d0918a0e70fa2"),
        (64, "0251cf13aa5b18f1cbda7cddbe85f3dc536fc93df590c2d20ca9b28af1ed2c39"),
        (65, "b3ee368701a0d7056be60b0a489e173d9dc8621640d734693858e846d30c3f65"),
        (135, "00ef96af9cf4b24c7f269d922294444a197d0a33638c2e56634c57e892103a8f"),
        (136, "742061bcad767ed4c4f5883b1dcb1aad11afdcc140dc469d953759b127b9f9ed"),
        (137, "e3371f61e770abf254c34239c3b0099ad90594507415bc81dd0a10b9692bbf2a"),
        (272, "ac141fd7b0a0ffcd2e967254d508da3ec616596493c36fa304425647d90e6de5"),
        (1000, "80cdc8dd52cbb3dbaea8f383209893fa2bb52efbd5aedbb4b26dcfe307fcdc9b"),
    ]

    static func message(_ length: Int) -> [UInt8] {
        (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }
    }

    func generic(_ input: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 32)
        input.withUnsafeBufferPointer { cevm_keccak256($0.baseAddress, $0.count, &out) }
        return out
    }

    /// The word entry point as 32 big-endian bytes.
    func word(_ input: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        var limbs = [UInt64](repeating: 0, count: 4)
        cevm_keccak256_word(input.baseAddress, input.count, &limbs)
        return limbs.reversed().flatMap { limb in (0..<8).reversed().map { UInt8(truncatingIfNeeded: limb >> (8 * UInt64($0))) } }
    }

    func testKnownAnswers() {
        for (length, expected) in Self.vectors {
            let input = Self.message(length)
            XCTAssertEqual(hex(generic(input)), expected, "generic length \(length)")
            XCTAssertEqual(hex(input.withUnsafeBufferPointer { word($0) }), expected, "word length \(length)")
        }
    }

    func testUnalignedInput() {
        // Memory offsets in the EVM are arbitrary, so lanes must load from any address.
        for (length, expected) in Self.vectors {
            let padded = [0xAA] + Self.message(length)
            let digest = padded.withUnsafeBufferPointer { word(UnsafeBufferPointer(rebasing: $0[1...])) }
            XCTAssertEqual(hex(digest), expected, "unaligned length \(length)")
        }
    }

    func testFixedWidthEntryPointsMatchGenericPath() {
        for seed in 0..<64 {
            let input = (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed &* 131 &+ 17) }
            var out32 = [UInt8](repeating: 0, count: 32)
            var out64 = [UInt8](repeating: 0, count: 32)
            cevm_keccak256_32(input, &out32)
            cevm_keccak256_64(input, &out64)
            XCTAssertEqual(out32, generic(Array(input.prefix(32))), "keccak32 seed \(seed)")
            XCTAssertEqual(out64, generic(input), "keccak64 seed \(seed)")
        }
        let v32 = Self.message(32)
        let v64 = Self.message(64)
        var out = [UInt8](repeating: 0, count: 32)
        cevm_keccak256_32(v32, &out)
        XCTAssertEqual(hex(out), Self.vectors.first { $0.0 == 32 }!.1)
        cevm_keccak256_64(v64, &out)
        XCTAssertEqual(hex(out), Self.vectors.first { $0.0 == 64 }!.1)
    }

    func testEmptyInputNeedsNoPointer() {
        var out = [UInt8](repeating: 0, count: 32)
        cevm_keccak256(nil, 0, &out)
        XCTAssertEqual(hex(out), Self.vectors[0].1)
        var limbs = [UInt64](repeating: 0, count: 4)
        cevm_keccak256_word(nil, 0, &limbs)
        XCTAssertEqual(limbs, [0x7bfa_d804_5d85_a470, 0xe500_b653_ca82_273b, 0x927e_7db2_dcc7_03c0, 0xc5d2_4601_86f7_233c])
    }
}
