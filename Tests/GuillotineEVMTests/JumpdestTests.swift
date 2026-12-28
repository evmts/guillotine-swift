import XCTest
@testable import GuillotineEVM

final class JumpdestTests: XCTestCase {
    func testFallbackThresholdAndCachedVerdicts() {
        for count in [63, 64, 65, 66, 127, 128, 129] {
            // Every byte looks like PUSH1 to the backward walk. The forward
            // decoder consumes pairs, so odd lengths hide the first marker.
            let code = Code([UInt8](repeating: 0x60, count: count) + [0x5B, 0x5B])
            var proofs: UInt64 = 0
            let valid = count.isMultiple(of: 2)
            XCTAssertEqual(code.validateJumpdest(count, &proofs), valid)
            XCTAssertEqual(code.jumpdestsComplete, count > 64)
            XCTAssertEqual(proofs, 1)
            XCTAssertEqual(code.validateJumpdest(count, &proofs), valid)
            // Only a full scan caches negative answers.
            XCTAssertEqual(proofs, valid || count > 64 ? 1 : 2)
            XCTAssertTrue(code.validateJumpdest(count + 1, &proofs))
            let after = proofs
            XCTAssertTrue(code.validateJumpdest(count + 1, &proofs))
            XCTAssertFalse(code.validateJumpdest(code.count, &proofs))
            XCTAssertEqual(proofs, after)
        }
    }

    func testReverseAndForwardQueriesAgainstPushCountdown() {
        var seed: UInt64 = 0x5B60_7F00
        func next() -> UInt8 {
            seed = seed &* 6364136223846793005 &+ 1
            return UInt8(truncatingIfNeeded: seed >> 32)
        }
        for trial in 0..<256 {
            var bytes: [UInt8] = []
            var expected: [Bool] = []
            var remaining = 0
            for _ in 0..<(32 + Int(next())) {
                let sample = next()
                let byte: UInt8 = sample < 96 ? 0x5B : (sample < 192 ? 0x60 + next() % 32 : next())
                bytes.append(byte)
                expected.append(remaining == 0 && byte == 0x5B)
                if remaining > 0 {
                    remaining -= 1
                } else if (0x60...0x7F).contains(byte) {
                    remaining = Int(byte) - 95
                }
            }
            let code = Code(bytes)
            var proofs: UInt64 = 0
            for pc in bytes.indices.reversed() {
                XCTAssertEqual(code.validateJumpdest(pc, &proofs), expected[pc], "trial \(trial), reverse pc \(pc)")
            }
            for pc in bytes.indices {
                XCTAssertEqual(code.validateJumpdest(pc, &proofs), expected[pc], "trial \(trial), forward pc \(pc)")
            }
        }
    }

    func testConditionalJumpsAcrossAllPushWidths() {
        // Branch over a STOP and an unreachable PUSH filled with 0x5B.
        // Every tier must distinguish its last payload byte from the next opcode.
        for width in 1...32 {
            let dest = 8 + width
            let suffix = [UInt8(0x5F + width)] + [UInt8](repeating: 0x5B, count: width) + [0x5B, 0x00]
            func program(_ condition: UInt8, _ target: Int) -> String {
                let prefix: [UInt8] = [0x60, condition, 0x61, 0, UInt8(target), 0x57, 0]
                return bytesToHex(prefix + suffix)
            }
            for tier in tiers {
                let valid = execute(program(1, dest), tier: tier, gas: 21017)
                XCTAssertTrue(valid.result.success)
                XCTAssertEqual(valid.result.gasUsed, 21017)
                XCTAssertFalse(execute(program(1, dest), tier: tier, gas: 21016).result.success)
                let invalid = execute(program(1, dest - 1), tier: tier, gas: 22000)
                XCTAssertFalse(invalid.result.success)
                XCTAssertEqual(invalid.result.gasUsed, 22000)
                let untaken = execute(program(0, dest - 1), tier: tier, gas: 21016)
                XCTAssertTrue(untaken.result.success)
                XCTAssertEqual(untaken.result.gasUsed, 21016)
            }
        }
    }
}
