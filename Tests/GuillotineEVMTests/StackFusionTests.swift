import XCTest
@testable import GuillotineEVM

final class StackFusionTests: XCTestCase {
    func testEveryBinaryFormPreservesTheWholeStack() {
        // 17 distinct words make a misplaced SWAP16 visible even when the
        // calculation at the top of the stack happens to give the right answer.
        let ops: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 0x10, 0x11, 0x12, 0x13, 0x14,
                            0x16, 0x17, 0x18, 0x1A, 0x1B, 0x1C, 0x1D]
        var seed: UInt64 = 0x16_5A
        func byte() -> UInt8 {
            seed = seed &* 6364136223846793005 &+ 1
            return UInt8(truncatingIfNeeded: seed >> 32)
        }
        for width in 1...32 {
            let depth = (width - 1) % 16 + 1
            let words = (0..<17).map { _ in (0..<32).map { _ in byte() } }
            let start = words.flatMap { [UInt8(0x7F)] + $0 }
            var immediate = (0..<width).map { _ in byte() }
            if width == 20 { immediate = [UInt8](repeating: 0xFF, count: 20) }
            if width <= 4 {
                immediate = [UInt8](repeating: 0, count: width)
                immediate[width - 1] = [0, 31, 127, 255][width - 1]
            }
            let push = [UInt8(0x5F + width)] + immediate
            for op in ops {
                for (form, prefix) in [push, [UInt8(0x7F + depth)], [UInt8(0x8F + depth)], push + [0x90]].enumerated() {
                    var code = start + prefix + [op]
                    var lower = words
                    if form == 2 {
                        lower.swapAt(16, 16 - depth)
                        lower.removeLast()
                    }
                    lower.removeLast()
                    // Serialize every live word top first, then return MSIZE.
                    // Each PUSH2/MSTORE costs 6 and expands by one word.
                    let count = lower.count + 1
                    for i in 0..<count {
                        code += [0x61, UInt8(i / 8), UInt8((i % 8) * 32), 0x52]
                    }
                    code += [0x59, 0x5F, 0xF3]
                    let price = (op == 2 || (4...7).contains(op)) ? 5 : 3
                    let gas = UInt64(21_000 + 17 * 3 + (form == 3 ? 6 : 3) + price + 9 * count + 4)
                    let label = "op=\(op) form=\(form) width=\(width)"
                    let program = bytesToHex(code)
                    let raw = execute(program, tier: .baseline, gas: gas)
                    XCTAssertTrue(raw.result.success, label)
                    XCTAssertEqual(raw.result.gasUsed, gas, label)
                    XCTAssertEqual(raw.output.count, count * 32, label)
                    XCTAssertEqual(Array(raw.output.dropFirst(32)), lower.reversed().flatMap { $0 }, label)
                    let fused = execute(program, tier: .fused, gas: gas)
                    XCTAssertTrue(fused.result.success, label)
                    XCTAssertEqual(fused.result.gasUsed, gas, label)
                    XCTAssertEqual(fused.output, raw.output, label)
                    let short = execute(program, tier: .fused, gas: gas - 1)
                    XCTAssertFalse(short.result.success, label)
                    XCTAssertTrue(short.output.isEmpty, label)
                }
            }
        }
    }
}
