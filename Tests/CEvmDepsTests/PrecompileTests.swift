import CEvmDeps
import Foundation
import XCTest

final class EcrecoverTests: XCTestCase {
    func testGethVectors() throws {
        try checkVectors("ecRecover", id: 0x01, fork: Fork.frontier, minCount: 5)
        try checkVectors("ecRecover", id: 0x01, fork: Fork.osaka, minCount: 5)
    }

    func testDirectRecovery() {
        let hash = bytes("18c547e4f7b0f325ad1e56f57e26c745b09a3e503d86e00e5255ff7f715d3d1c")
        let r = bytes("73b1693892219d736caba55bdb67216e485557ea6b6af75f37096c9aa6a5a75f")
        let s = bytes("eeb940b1d03b21e36b0e47e79769f095fe2ab855bd91e3a38756b7d75a9c4549")
        var addr = [UInt8](repeating: 0, count: 20)
        XCTAssertEqual(cevm_ecrecover(hash, r, s, 1, &addr), 1)
        XCTAssertEqual(hex(addr), "a94f5374fce5edbc8e2a8697c15331677e6ebf0b")
        // Wrong parity recovers a different key.
        XCTAssertEqual(cevm_ecrecover(hash, r, s, 0, &addr), 1)
        XCTAssertNotEqual(hex(addr), "a94f5374fce5edbc8e2a8697c15331677e6ebf0b")
        XCTAssertEqual(cevm_ecrecover(hash, r, s, 2, &addr), 0)
        let zero = [UInt8](repeating: 0, count: 32)
        XCTAssertEqual(cevm_ecrecover(hash, zero, s, 1, &addr), 0)
        XCTAssertEqual(cevm_ecrecover(hash, r, zero, 1, &addr), 0)
        let n = bytes("fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141")
        XCTAssertEqual(cevm_ecrecover(hash, n, s, 1, &addr), 0)
        XCTAssertEqual(cevm_ecrecover(hash, r, n, 1, &addr), 0)
        // High-s signatures are accepted (no EIP-2 rule here).
        var highS = n
        var borrow = 0
        for i in stride(from: 31, through: 0, by: -1) {
            let d = Int(n[i]) - Int(s[i]) - borrow
            highS[i] = UInt8((d + 256) % 256)
            borrow = d < 0 ? 1 : 0
        }
        XCTAssertEqual(cevm_ecrecover(hash, r, highS, 0, &addr), 1)
        XCTAssertEqual(hex(addr), "a94f5374fce5edbc8e2a8697c15331677e6ebf0b")
    }

    func testShortInputAndInvalidV() {
        // Empty input: v = 0 is invalid -> success with empty output.
        XCTAssertEqual(call(0x01, Fork.osaka, []), RunResult(ok: true, gasUsed: 3000, output: []))
        XCTAssertFalse(call(0x01, Fork.osaka, [], gas: 2999).ok)
        let valid = bytes(
            "18c547e4f7b0f325ad1e56f57e26c745b09a3e503d86e00e5255ff7f715d3d1c000000000000000000000000000000000000000000000000000000000000001c73b1693892219d736caba55bdb67216e485557ea6b6af75f37096c9aa6a5a75feeb940b1d03b21e36b0e47e79769f095fe2ab855bd91e3a38756b7d75a9c4549"
        )
        var v29 = valid
        v29[63] = 29
        XCTAssertEqual(call(0x01, Fork.osaka, v29), RunResult(ok: true, gasUsed: 3000, output: []))
        // Truncated s is right-padded with zeros (different s -> different/invalid result, still success).
        let truncated = Array(valid.prefix(100))
        let r = call(0x01, Fork.osaka, truncated)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.gasUsed, 3000)
    }
}

final class HashTests: XCTestCase {
    func testSha256() {
        XCTAssertEqual(
            call(0x02, Fork.frontier, []),
            RunResult(
                ok: true, gasUsed: 60,
                output: bytes("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")))
        let abc = Array("abc".utf8)
        XCTAssertEqual(
            call(0x02, Fork.osaka, abc).output,
            bytes("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"))
        XCTAssertEqual(call(0x02, Fork.osaka, abc).gasUsed, 72)
        XCTAssertEqual(call(0x02, Fork.osaka, [UInt8](repeating: 1, count: 33)).gasUsed, 84)
        XCTAssertFalse(call(0x02, Fork.osaka, abc, gas: 71).ok)
    }

    func testRipemd160() {
        let cases: [(String, String)] = [
            ("", "9c1185a5c5e9fc54612808977ee8f548b2258d31"),
            ("a", "0bdc9d2d256b3ee9daae347be6f4dc835a467ffe"),
            ("abc", "8eb208f7e05d987a9b044a8e98c6b087f15a0bfc"),
            ("message digest", "5d0689ef49d2fae572b881b123a85ffa21595f36"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "12a053384a9c0c88e405a06c27dcf49ada62eb2b"),
            (
                "12345678901234567890123456789012345678901234567890123456789012345678901234567890",
                "9b752e45573d4b39f4dbd3323cab82bf63326bfb"
            ),
        ]
        for (msg, digest) in cases {
            let input = Array(msg.utf8)
            let r = call(0x03, Fork.osaka, input)
            XCTAssertTrue(r.ok)
            XCTAssertEqual(hex(r.output), String(repeating: "00", count: 12) + digest, msg)
            XCTAssertEqual(r.gasUsed, 600 + 120 * UInt64((input.count + 31) / 32))
        }
        let million = [UInt8](repeating: UInt8(ascii: "a"), count: 1_000_000)
        XCTAssertEqual(hex(call(0x03, Fork.osaka, million).output), String(repeating: "00", count: 12) + "52783243c1697bdbe16d37f97f68f08325dc1528")
        XCTAssertFalse(call(0x03, Fork.osaka, [], gas: 599).ok)
    }

    func testIdentity() {
        XCTAssertEqual(call(0x04, Fork.frontier, []), RunResult(ok: true, gasUsed: 15, output: []))
        let data = (0..<65).map { UInt8($0) }
        XCTAssertEqual(call(0x04, Fork.osaka, data), RunResult(ok: true, gasUsed: 15 + 3 * 3, output: data))
        XCTAssertFalse(call(0x04, Fork.osaka, data, gas: 23).ok)
    }
}

final class ModexpTests: XCTestCase {
    func testGethVectorsPerFork() throws {
        try checkVectors("modexp", id: 0x05, fork: Fork.byzantium, minCount: 10)
        try checkVectors("modexp_eip2565", id: 0x05, fork: Fork.berlin, minCount: 40)
        try checkVectors("modexp_eip2565", id: 0x05, fork: Fork.prague, minCount: 40)
        try checkVectors("modexp_eip7883", id: 0x05, fork: Fork.osaka, minCount: 40)
    }

    func testEmptyInputMinimumGas() {
        XCTAssertEqual(call(0x05, Fork.byzantium, []), RunResult(ok: true, gasUsed: 0, output: []))
        XCTAssertEqual(call(0x05, Fork.berlin, []), RunResult(ok: true, gasUsed: 200, output: []))
        XCTAssertEqual(call(0x05, Fork.osaka, []), RunResult(ok: true, gasUsed: 500, output: []))
        XCTAssertFalse(call(0x05, Fork.osaka, [], gas: 499).ok)
    }

    func testOsakaLengthLimits() {
        for slot in 0..<3 {
            var input = [UInt8](repeating: 0, count: 96)
            input.replaceSubrange((slot * 32)..<(slot * 32 + 32), with: word(1025))
            XCTAssertFalse(call(0x05, Fork.osaka, input).ok, "slot \(slot) over limit")
            XCTAssertTrue(call(0x05, Fork.prague, input).ok, "slot \(slot) legal before Osaka")
            input.replaceSubrange((slot * 32)..<(slot * 32 + 32), with: word(1024))
            let r = call(0x05, Fork.osaka, input)
            XCTAssertTrue(r.ok, "slot \(slot) at limit")
            XCTAssertEqual(r.output.count, slot == 2 ? 1024 : 0)
        }
        // Prague: base_len 1025, rest 0 -> words 129, 129^2 / 3 = 5547.
        var input = [UInt8](repeating: 0, count: 96)
        input.replaceSubrange(0..<32, with: word(1025))
        XCTAssertEqual(call(0x05, Fork.prague, input).gasUsed, 5547)
    }

    func testHugeDeclaredLengthsDoNotAllocate() {
        var input = [UInt8](repeating: 0, count: 96)
        input[0] = 0x80  // base_len = 2^255
        input[95] = 1
        XCTAssertFalse(call(0x05, Fork.byzantium, input, gas: .max - 1).ok)
        XCTAssertFalse(call(0x05, Fork.berlin, input, gas: .max - 1).ok)
        XCTAssertFalse(call(0x05, Fork.osaka, input, gas: .max - 1).ok)
        // Huge exponent with zero base and modulus lengths costs nothing extra before Osaka.
        var expOnly = [UInt8](repeating: 0, count: 96)
        expOnly[32] = 0xff
        XCTAssertEqual(call(0x05, Fork.byzantium, expOnly), RunResult(ok: true, gasUsed: 0, output: []))
        XCTAssertEqual(call(0x05, Fork.berlin, expOnly), RunResult(ok: true, gasUsed: 200, output: []))
        XCTAssertFalse(call(0x05, Fork.osaka, expOnly).ok)
        // Huge modulus length is out of gas.
        var bigMod = [UInt8](repeating: 0, count: 96)
        bigMod.replaceSubrange(64..<96, with: word(1 << 40))
        XCTAssertFalse(call(0x05, Fork.berlin, bigMod, gas: 30_000_000).ok)
    }

    func testZeroModulusAndPadding() {
        // 2^3 mod 0 -> one zero byte.
        let zeroMod = word(1) + word(1) + word(1) + [2, 3, 0]
        XCTAssertEqual(call(0x05, Fork.cancun, zeroMod).output, [0])
        // 2^3 mod 5 = 3.
        XCTAssertEqual(call(0x05, Fork.cancun, word(1) + word(1) + word(1) + [2, 3, 5]).output, [3])
        // 5^0 mod 1 = 0.
        XCTAssertEqual(call(0x05, Fork.cancun, word(1) + word(1) + word(1) + [5, 0, 1]).output, [0])
        // Modulus 0x80 << 248 (right-padded) with 0^0 -> 1.
        let r = call(0x05, Fork.berlin, word(1) + word(1) + word(32) + [0, 0, 0x80])
        XCTAssertEqual(r.output, [UInt8](repeating: 0, count: 31) + [1])
        // Short length header is right-padded: exp_len = 0x04000000... is huge but base/mod are 0.
        var short = [UInt8](repeating: 0, count: 64)
        short[60] = 4
        XCTAssertEqual(call(0x05, Fork.berlin, short), RunResult(ok: true, gasUsed: 200, output: []))
        // Missing modulus byte -> zero modulus -> zero output.
        XCTAssertEqual(call(0x05, Fork.cancun, word(1) + word(1) + word(1) + [2, 2]).output, [0])
    }

    func testGasSchedules() {
        // From Guillotine's ModExp.calculateGas boundary tests (32-byte operands, 0xff.. exponent).
        let ff = [UInt8](repeating: 0xff, count: 32)
        let pad31 = [UInt8](repeating: 0, count: 31)
        var input = word(32)
        input += word(32)
        input += word(32)
        input += pad31
        input.append(3)
        input += ff
        input += pad31
        input.append(7)
        XCTAssertEqual(call(0x05, Fork.byzantium, input).gasUsed, 13056)
        XCTAssertEqual(call(0x05, Fork.prague, input).gasUsed, 1360)
        XCTAssertEqual(call(0x05, Fork.osaka, input).gasUsed, 4080)
        // Osaka, 64-byte operands, 33-byte exponent with zero head: 2 * 8^2 * 16 = 2048.
        let zeroHead = word(64) + word(33) + word(64)
        XCTAssertEqual(call(0x05, Fork.osaka, zeroHead).gasUsed, 2048)
        var ffHead = zeroHead
        ffHead += [UInt8](repeating: 0, count: 64)
        ffHead += ff
        ffHead.append(0xff)
        XCTAssertEqual(call(0x05, Fork.osaka, ffHead).gasUsed, 34688)
    }
}

final class Bn254Tests: XCTestCase {
    static let g1 = word(1) + word(2)
    static let p = bytes("30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47")
    // On the twist, outside the order-r subgroup (x = 2 + i); see scripts/gen/g2gen.cpp.
    static let g2NotInSubgroup = bytes(
        "000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000022b76c179599bb92a963dac85546a005a777f7c13f6a7b75d5918b6b5808f5fde101f7278419308b95099eca02dcee0c5381f4d26d1d62313f057167f064101ce"
    )

    func testGethVectorsIstanbul() throws {
        try checkVectors("bn256Add", id: 0x06, fork: Fork.istanbul, minCount: 10)
        try checkVectors("bn256ScalarMul", id: 0x07, fork: Fork.istanbul, minCount: 10)
        try checkVectors("bn256Pairing", id: 0x08, fork: Fork.istanbul, minCount: 10)
    }

    func testByzantiumGas() throws {
        let add = try loadVectors("bn256Add")[0]
        XCTAssertEqual(call(0x06, Fork.byzantium, bytes(add.Input)).gasUsed, 500)
        XCTAssertFalse(call(0x06, Fork.byzantium, bytes(add.Input), gas: 499).ok)
        let mul = try loadVectors("bn256ScalarMul")[0]
        XCTAssertEqual(call(0x07, Fork.byzantium, bytes(mul.Input)).gasUsed, 40000)
        for v in try loadVectors("bn256Pairing") {
            let input = bytes(v.Input)
            let k = UInt64(input.count / 192)
            let r = call(0x08, Fork.byzantium, input)
            XCTAssertEqual(r.gasUsed, 100_000 + 80_000 * k, v.Name)
            XCTAssertEqual(hex(r.output), v.Expected, v.Name)
        }
    }

    func testPaddingAndIdentity() {
        // P + O with the second point omitted (right-padded).
        XCTAssertEqual(call(0x06, Fork.istanbul, Self.g1).output, Self.g1)
        XCTAssertEqual(call(0x06, Fork.istanbul, []).output, [UInt8](repeating: 0, count: 64))
        // G1 + G1 == 2 * G1.
        let twoG = call(0x06, Fork.istanbul, Self.g1 + Self.g1).output
        XCTAssertEqual(call(0x07, Fork.istanbul, Self.g1 + word(2)).output, twoG)
        // Scalar r maps to infinity; scalar >= r is reduced.
        let r = bytes("30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001")
        XCTAssertEqual(call(0x07, Fork.istanbul, Self.g1 + r).output, [UInt8](repeating: 0, count: 64))
        XCTAssertEqual(call(0x07, Fork.istanbul, Self.g1 + [UInt8](repeating: 0xff, count: 32)).ok, true)
        // Empty pairing input -> 1.
        XCTAssertEqual(call(0x08, Fork.istanbul, []), RunResult(ok: true, gasUsed: 45000, output: word(1)))
    }

    func testInvalidInputs() {
        // Coordinate equal to the field modulus.
        XCTAssertFalse(call(0x06, Fork.istanbul, Self.p + word(2)).ok)
        XCTAssertFalse(call(0x07, Fork.istanbul, word(1) + Self.p + word(1)).ok)
        // (1, 3) is not on y^2 = x^3 + 3.
        XCTAssertFalse(call(0x06, Fork.istanbul, word(1) + word(3)).ok)
        XCTAssertFalse(call(0x07, Fork.istanbul, word(1) + word(3) + word(1)).ok)
        // Pairing input must be a multiple of 192 bytes.
        XCTAssertFalse(call(0x08, Fork.istanbul, [UInt8](repeating: 0, count: 191)).ok)
        XCTAssertFalse(call(0x08, Fork.istanbul, [UInt8](repeating: 0, count: 193)).ok)
        // G2 point on the twist but outside the subgroup, also when paired with G1 infinity.
        XCTAssertFalse(call(0x08, Fork.istanbul, Self.g1 + Self.g2NotInSubgroup).ok)
        XCTAssertFalse(call(0x08, Fork.istanbul, word(0) + word(0) + Self.g2NotInSubgroup).ok)
        // Invalid G1 paired with G2 infinity.
        XCTAssertFalse(call(0x08, Fork.istanbul, word(1) + word(3) + [UInt8](repeating: 0, count: 128)).ok)
        // G2 coordinate >= p.
        XCTAssertFalse(call(0x08, Fork.istanbul, Self.g1 + Self.p + [UInt8](repeating: 0, count: 96)).ok)
        // Infinity pairs only -> 1.
        XCTAssertEqual(call(0x08, Fork.istanbul, [UInt8](repeating: 0, count: 384)).output, word(1))
    }

    func testPairingOutOfGas() throws {
        let v = try loadVectors("bn256Pairing")[0]
        XCTAssertFalse(call(0x08, Fork.istanbul, bytes(v.Input), gas: 112_999).ok)
        XCTAssertFalse(call(0x08, Fork.byzantium, bytes(v.Input), gas: 259_999).ok)
    }
}

final class Blake2fTests: XCTestCase {
    func testVectors() throws {
        try checkVectors("blake2F", id: 0x09, fork: Fork.istanbul, minCount: 5)
        try checkFailVectors("fail-blake2f", id: 0x09, fork: Fork.istanbul)
    }
}

final class PointEvaluationTests: XCTestCase {
    func testVectorAndFailures() throws {
        try checkVectors("pointEvaluation", id: 0x0a, fork: Fork.cancun)
        let input = bytes(try loadVectors("pointEvaluation")[0].Input)
        XCTAssertFalse(call(0x0a, Fork.cancun, Array(input.prefix(191))).ok)
        XCTAssertFalse(call(0x0a, Fork.cancun, input + [0]).ok)
        XCTAssertFalse(call(0x0a, Fork.cancun, []).ok)
        var badVersion = input
        badVersion[0] = 0x02
        XCTAssertFalse(call(0x0a, Fork.cancun, badVersion).ok)
        var badY = input
        badY[95] ^= 1
        XCTAssertFalse(call(0x0a, Fork.cancun, badY).ok)
        var zModulus = input
        zModulus.replaceSubrange(32..<64, with: bytes("73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001"))
        XCTAssertFalse(call(0x0a, Fork.cancun, zModulus).ok)
        var badProof = input
        badProof[191] ^= 1
        XCTAssertFalse(call(0x0a, Fork.cancun, badProof).ok)
    }

    func testInfinityCommitmentAndProof() {
        // Commitment = proof = infinity, y = 0: the zero polynomial evaluates to 0 everywhere.
        var commitment = [UInt8](repeating: 0, count: 48)
        commitment[0] = 0xc0
        var hash = sha256(commitment)
        hash[0] = 0x01
        let input = hash + word(5) + word(0) + commitment + commitment
        XCTAssertEqual(
            call(0x0a, Fork.cancun, input),
            RunResult(
                ok: true, gasUsed: 50000,
                output: bytes(
                    "000000000000000000000000000000000000000000000000000000000000100073eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001"
                )))
        // Same, but claiming y = 1 is wrong.
        XCTAssertFalse(call(0x0a, Fork.cancun, hash + word(5) + word(1) + commitment + commitment).ok)
    }

    private func sha256(_ data: [UInt8]) -> [UInt8] { call(0x02, Fork.cancun, data).output }
}

final class Bls12381Tests: XCTestCase {
    func testG1Add() throws {
        try checkVectors("blsG1Add", id: 0x0b, fork: Fork.prague, minCount: 100)
        try checkFailVectors("fail-blsG1Add", id: 0x0b, fork: Fork.prague)
    }

    func testG1MSM() throws {
        try checkVectors("blsG1MultiExp", id: 0x0c, fork: Fork.prague, minCount: 50)
        try checkFailVectors("fail-blsG1MultiExp", id: 0x0c, fork: Fork.prague)
    }

    func testG2Add() throws {
        try checkVectors("blsG2Add", id: 0x0d, fork: Fork.prague, minCount: 100)
        try checkFailVectors("fail-blsG2Add", id: 0x0d, fork: Fork.prague)
    }

    func testG2MSM() throws {
        try checkVectors("blsG2MultiExp", id: 0x0e, fork: Fork.prague, minCount: 50)
        try checkFailVectors("fail-blsG2MultiExp", id: 0x0e, fork: Fork.prague)
    }

    func testPairing() throws {
        try checkVectors("blsPairing", id: 0x0f, fork: Fork.prague, minCount: 100)
        try checkFailVectors("fail-blsPairing", id: 0x0f, fork: Fork.prague)
    }

    func testMapToCurve() throws {
        try checkVectors("blsMapG1", id: 0x10, fork: Fork.prague, minCount: 100)
        try checkFailVectors("fail-blsMapG1", id: 0x10, fork: Fork.prague)
        try checkVectors("blsMapG2", id: 0x11, fork: Fork.prague, minCount: 100)
        try checkFailVectors("fail-blsMapG2", id: 0x11, fork: Fork.prague)
    }

    func testMsmGasTable() throws {
        // k = 1: 12000; k = 2: 2 * 12000 * 949 / 1000 = 22776; k >= 128 uses the 519 cap.
        for v in try loadVectors("blsG1MultiExp") {
            let k = UInt64(bytes(v.Input).count / 160)
            let table: [UInt64: UInt64] = [1: 12000, 2: 22776, 128: 128 * 12000 * 519 / 1000, 256: 256 * 12000 * 519 / 1000]
            if let expected = table[k] { XCTAssertEqual(v.Gas, expected, v.Name) }
        }
        for v in try loadVectors("blsG2MultiExp") {
            let k = UInt64(bytes(v.Input).count / 288)
            let table: [UInt64: UInt64] = [1: 22500, 2: 45000, 256: 256 * 22500 * 524 / 1000]
            if let expected = table[k] { XCTAssertEqual(v.Gas, expected, v.Name) }
        }
    }

    func testInfinityAndZeroScalars() {
        let inf = [UInt8](repeating: 0, count: 128)
        XCTAssertEqual(call(0x0b, Fork.prague, inf + inf), RunResult(ok: true, gasUsed: 375, output: inf))
        XCTAssertEqual(call(0x0c, Fork.prague, inf + word(7)).output, inf)
        let inf2 = [UInt8](repeating: 0, count: 256)
        XCTAssertEqual(call(0x0d, Fork.prague, inf2 + inf2).output, inf2)
        XCTAssertEqual(call(0x0e, Fork.prague, inf2 + word(7)).output, inf2)
        // Pairing of infinities only -> 1.
        XCTAssertEqual(call(0x0f, Fork.prague, inf + inf2), RunResult(ok: true, gasUsed: 70300, output: word(1)))
    }
}

final class P256VerifyTests: XCTestCase {
    func testWycheproofVectors() throws {
        try checkVectors("p256Verify", id: 0x100, fork: Fork.osaka, minCount: 700)
    }

    func testMalformedInputs() throws {
        let valid = try loadVectors("p256Verify").first { $0.Expected?.isEmpty == false }!
        let input = bytes(valid.Input)
        XCTAssertEqual(call(0x100, Fork.osaka, input).output, word(1))
        let empty = RunResult(ok: true, gasUsed: 6900, output: [])
        XCTAssertEqual(call(0x100, Fork.osaka, Array(input.prefix(159))), empty)
        XCTAssertEqual(call(0x100, Fork.osaka, input + [0]), empty)
        XCTAssertEqual(call(0x100, Fork.osaka, []), empty)
        XCTAssertFalse(call(0x100, Fork.osaka, input, gas: 6899).ok)
        let n = bytes("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
        let p = bytes("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff")
        var mutated = input
        mutated.replaceSubrange(32..<64, with: n)  // r = n
        XCTAssertEqual(call(0x100, Fork.osaka, mutated), empty)
        mutated = input
        mutated.replaceSubrange(64..<96, with: word(0))  // s = 0
        XCTAssertEqual(call(0x100, Fork.osaka, mutated), empty)
        mutated = input
        mutated.replaceSubrange(96..<128, with: p)  // qx = p
        XCTAssertEqual(call(0x100, Fork.osaka, mutated), empty)
        mutated = input
        mutated.replaceSubrange(96..<160, with: [UInt8](repeating: 0, count: 64))  // infinity
        XCTAssertEqual(call(0x100, Fork.osaka, mutated), empty)
        mutated = input
        mutated[159] ^= 1  // off curve
        XCTAssertEqual(call(0x100, Fork.osaka, mutated), empty)
        // The error queue must not leak state into the next valid call.
        XCTAssertEqual(call(0x100, Fork.osaka, input).output, word(1))
    }
}

final class DispatchTests: XCTestCase {
    func testUnknownIdFails() {
        XCTAssertFalse(call(0x00, Fork.osaka, []).ok)
        XCTAssertFalse(call(0x12, Fork.osaka, []).ok)
        XCTAssertFalse(call(0x101, Fork.osaka, []).ok)
    }

    func testConcurrentCallsMatchSerialResults() throws {
        let cases: [(UInt32, Int32, [UInt8])] = [
            (0x01, Fork.osaka, bytes(try loadVectors("ecRecover")[1].Input)),
            (0x05, Fork.osaka, bytes(try loadVectors("modexp_eip7883")[5].Input)),
            (0x08, Fork.istanbul, bytes(try loadVectors("bn256Pairing")[0].Input)),
            (0x07, Fork.istanbul, bytes(try loadVectors("bn256ScalarMul")[0].Input)),
            (0x0a, Fork.cancun, bytes(try loadVectors("pointEvaluation")[0].Input)),
            (0x0c, Fork.prague, bytes(try loadVectors("blsG1MultiExp")[3].Input)),
            (0x0f, Fork.prague, bytes(try loadVectors("blsPairing")[0].Input)),
            (0x100, Fork.osaka, bytes(try loadVectors("p256Verify")[0].Input)),
        ]
        let expected = cases.map { call($0.0, $0.1, $0.2) }
        let mismatches = Counter()
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            let c = cases[i % cases.count]
            if call(c.0, c.1, c.2) != expected[i % cases.count] { mismatches.increment() }
        }
        XCTAssertEqual(mismatches.value, 0)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

extension PointEvaluationTests {
    func testCanonicalBoundariesAndMalformedPoints() {
        let infinity: [UInt8] = [0xc0] + Array(repeating: 0, count: 47)
        let modulus = bytes("73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001")
        var last = modulus
        last[31] -= 1
        func input(_ z: [UInt8], _ y: [UInt8], _ c: [UInt8], _ proof: [UInt8]) -> [UInt8] {
            var hash = sha256(c)
            hash[0] = 1
            return hash + z + y + c + proof
        }
        let valid = input(last, word(0), infinity, infinity)
        XCTAssertTrue(call(10, Fork.cancun, valid, gas: 50000).ok)
        XCTAssertFalse(call(10, Fork.cancun, valid, gas: 49999).ok)
        XCTAssertFalse(call(10, Fork.cancun, input(modulus, word(0), infinity, infinity)).ok)
        XCTAssertFalse(call(10, Fork.cancun, input(word(0), modulus, infinity, infinity)).ok)
        for prefix: UInt8 in [0, 0x80, 0xe0] {
            var invalid = infinity
            invalid[0] = prefix
            XCTAssertFalse(call(10, Fork.cancun, input(word(0), word(0), invalid, infinity)).ok)
            XCTAssertFalse(call(10, Fork.cancun, input(word(0), word(0), infinity, invalid)).ok)
        }
    }
}

extension P256VerifyTests {
    /// EIP-7951 range and curve checks around the cofactor-1 fast path: each invalid input
    /// returns empty output and still charges 6900 gas.
    func testInvalidRangesAndPoints() throws {
        let valid = try loadVectors("p256Verify").first { $0.Expected?.isEmpty == false }!
        let input = bytes(valid.Input)
        let empty = RunResult(ok: true, gasUsed: 6900, output: [])
        let n = bytes("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
        let p = bytes("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff")
        let all = [UInt8](repeating: 0xff, count: 32)
        func mutate(_ range: Range<Int>, _ value: [UInt8]) -> [UInt8] {
            var m = input
            m.replaceSubrange(range, with: value)
            return m
        }
        let cases: [(String, [UInt8])] = [
            ("r = 0", mutate(32..<64, word(0))),
            ("r = n", mutate(32..<64, n)),
            ("r > n", mutate(32..<64, all)),
            ("s = 0", mutate(64..<96, word(0))),
            ("s = n", mutate(64..<96, n)),
            ("s > n", mutate(64..<96, all)),
            ("qx = p", mutate(96..<128, p)),
            ("qx > p", mutate(96..<128, all)),
            ("qy = p", mutate(128..<160, p)),
            ("qy > p", mutate(128..<160, all)),
            ("infinity", mutate(96..<160, [UInt8](repeating: 0, count: 64))),
            ("(0, 1) off curve", mutate(96..<160, word(0) + word(1))),
            ("(1, 1) off curve", mutate(96..<160, word(1) + word(1))),
            ("wrong hash", mutate(0..<32, word(7))),
        ]
        for (name, bad) in cases {
            XCTAssertEqual(call(0x100, Fork.osaka, bad), empty, name)
            // A valid call right after must still verify with the reused key object.
            XCTAssertEqual(call(0x100, Fork.osaka, input).output, word(1), "valid after \(name)")
        }
    }
}

extension Bn254Tests {
    /// Several pairs share one Miller loop and one final exponentiation, also across the
    /// 16-pair batch boundary.
    func testMultiPairPairing() {
        // G2 generator (x_imag, x_real, y_imag, y_real).
        let g2 = bytes(
            "198e9393920d483a7260bfb731fb5d25f1aa493335a9e71297e485b7aef312c2"
                + "1800deef121f1e76426a00665e5c4479674322d4f75edadd46debd5cd992f6ed"
                + "090689d0585ff075ec9e99ad690c3395bc4b313370b38ef355acdadcd122975b"
                + "12c85ea5db8c6deb4aab71808dcb408fe3d1e7690c43d37b4ce6cc0166fa7daa")
        let negG1 = word(1) + bytes("30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd45")
        let twoG1 = call(0x06, Fork.istanbul, Self.g1 + Self.g1).output
        // e(G1, G2) * e(-G1, G2) = 1.
        XCTAssertEqual(call(0x08, Fork.istanbul, Self.g1 + g2 + negG1 + g2).output, word(1))
        // e(2 G1, G2) * e(-G1, G2) * e(-G1, G2) = 1.
        XCTAssertEqual(call(0x08, Fork.istanbul, twoG1 + g2 + negG1 + g2 + negG1 + g2).output, word(1))
        // e(G1, G2) * e(G1, G2) != 1.
        XCTAssertEqual(call(0x08, Fork.istanbul, Self.g1 + g2 + Self.g1 + g2).output, word(0))
        // 17 cancelling pairs (8 x (G1, -G1) plus one infinity pair) cross the batch of 16.
        var input = [UInt8]()
        for _ in 0..<8 { input += Self.g1 + g2 + negG1 + g2 }
        input += [UInt8](repeating: 0, count: 192)
        XCTAssertEqual(call(0x08, Fork.istanbul, input), RunResult(ok: true, gasUsed: 45000 + 34000 * 17, output: word(1)))
        // 17 pairs whose product is e(G1, G2) != 1: one unmatched G1 after the batch boundary.
        input = []
        for _ in 0..<8 { input += Self.g1 + g2 + negG1 + g2 }
        input += Self.g1 + g2
        XCTAssertEqual(call(0x08, Fork.istanbul, input).output, word(0))
        // 18 pairs: 9 cancelling pairs, the unmatched halves split across the boundary.
        input = []
        for _ in 0..<9 { input += Self.g1 + g2 }
        for _ in 0..<9 { input += negG1 + g2 }
        XCTAssertEqual(call(0x08, Fork.istanbul, input).output, word(1))
    }
}

extension PointEvaluationTests {
    /// The rearranged pairing equation must still bind z, y, the commitment and the proof.
    func testRearrangedEquationRejectsEachWrongInput() throws {
        let input = bytes(try loadVectors("pointEvaluation")[0].Input)
        XCTAssertTrue(call(0x0a, Fork.cancun, input).ok)
        var wrongZ = input
        wrongZ[63] ^= 1
        XCTAssertFalse(call(0x0a, Fork.cancun, wrongZ).ok)
        var wrongY = input
        wrongY[94] ^= 1
        XCTAssertFalse(call(0x0a, Fork.cancun, wrongY).ok)
        // A valid proof for the commitment with an infinity proof substituted fails.
        var infinityProof = input
        infinityProof.replaceSubrange(144..<192, with: [0xc0] + [UInt8](repeating: 0, count: 47))
        XCTAssertFalse(call(0x0a, Fork.cancun, infinityProof).ok)
    }
}
