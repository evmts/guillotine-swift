import XCTest
@testable import GuillotineEVM

final class OpcodeDispatchTests: XCTestCase {
    func testEveryWireOpcodeOnEveryFork() {
        // Fork deltas are independent of makeOpTable and the dispatch handlers.
        var active = Set<Int>()
        for range in [0x00...0x0B, 0x10...0x1A, 0x30...0x3C, 0x40...0x45,
                      0x50...0x5B, 0x60...0xA4, 0xF0...0xF3] {
            active.formUnion(range)
        }
        active.formUnion([0x20, 0xFF])
        for fork in Fork.allCases {
            switch fork {
            case .homestead: active.insert(0xF4)
            case .byzantium: active.formUnion([0x3D, 0x3E, 0xFA, 0xFD])
            case .constantinople: active.formUnion([0x1B, 0x1C, 0x1D, 0x3F, 0xF5])
            case .istanbul: active.formUnion([0x46, 0x47])
            case .london: active.insert(0x48)
            case .shanghai: active.insert(0x5F)
            case .cancun: active.formUnion([0x49, 0x4A, 0x5C, 0x5D, 0x5E])
            case .osaka: active.insert(0x1E)
            default: break
            }
            let table = ForkTables.shared[Int(fork.rawValue)]
            for op in 0...255 {
                let defined = active.contains(op)
                XCTAssertEqual(Int(table.ops[op].minStack) <= Gas.stackLimit, defined)
                // PUSH1 works on every fork. Supply 17 operands for SWAP16.
                // JUMP goes to the next marker, JUMPI falls through. A trailing
                // PUSH can consume the marker and read zeros past end of code.
                var code = [UInt8](repeating: 0, count: 37)
                for i in 0..<17 { code[2 * i] = 0x60 }
                if op == 0x56 { code[33] = 35 }
                code[34] = UInt8(op)
                code[35] = 0x5B
                let hex = bytesToHex(code)
                var charges = Set<UInt64>()
                for tier in tiers {
                    let label = "\(fork) \(tier) opcode \(String(op, radix: 16))"
                    let run = execute(hex, fork: fork, tier: tier, gas: 100_000)
                    XCTAssertNil(run.result.error, label)
                    XCTAssertEqual(run.result.success, defined && op != 0xFD, label)
                    XCTAssertEqual(run.result.gasUsed == 100_000, !defined, label)
                    XCTAssertTrue(run.output.isEmpty, label)
                    charges.insert(run.result.gasUsed)
                }
                XCTAssertEqual(charges.count, 1, "\(fork) opcode \(String(op, radix: 16))")
            }
        }
    }
}
