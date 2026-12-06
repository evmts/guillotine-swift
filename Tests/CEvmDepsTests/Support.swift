import CEvmDeps
import Foundation
import XCTest

/// One go-ethereum precompile test vector (core/vm/testdata/precompiles/*.json).
struct GethVector: Decodable, Sendable {
    let Input: String
    let Expected: String?
    let ExpectedError: String?
    let Name: String
    let Gas: UInt64?
}

struct RunResult: Equatable, Sendable {
    let ok: Bool
    let gasUsed: UInt64
    let output: [UInt8]
}

enum Fork {
    static let frontier = Int32(CEVM_FRONTIER)
    static let byzantium = Int32(CEVM_BYZANTIUM)
    static let istanbul = Int32(CEVM_ISTANBUL)
    static let berlin = Int32(CEVM_BERLIN)
    static let cancun = Int32(CEVM_CANCUN)
    static let prague = Int32(CEVM_PRAGUE)
    static let osaka = Int32(CEVM_OSAKA)
}

func bytes(_ hex: String) -> [UInt8] {
    var s = Substring(hex)
    if s.hasPrefix("0x") { s = s.dropFirst(2) }
    precondition(s.count % 2 == 0, "odd hex length")
    var out = [UInt8]()
    out.reserveCapacity(s.count / 2)
    var idx = s.startIndex
    while idx < s.endIndex {
        let next = s.index(idx, offsetBy: 2)
        out.append(UInt8(s[idx..<next], radix: 16)!)
        idx = next
    }
    return out
}

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

func call(_ id: UInt32, _ fork: Int32, _ input: [UInt8], gas: UInt64 = 1 << 62) -> RunResult {
    var used: UInt64 = 0
    var out: UnsafeMutablePointer<UInt8>? = nil
    var outLen = 0
    let ok = input.withUnsafeBufferPointer { buf in
        cevm_precompile_run(id, fork, buf.baseAddress, buf.count, gas, &used, &out, &outLen)
    }
    defer { free(out) }
    let output = out.map { Array(UnsafeBufferPointer(start: $0, count: outLen)) } ?? []
    if ok == 0 {
        precondition(out == nil && outLen == 0, "failed precompile returned output")
    }
    return RunResult(ok: ok != 0, gasUsed: used, output: output)
}

func loadVectors(_ name: String) throws -> [GethVector] {
    let url = try XCTUnwrap(
        Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"),
        "missing vector file \(name).json")
    return try JSONDecoder().decode([GethVector].self, from: Data(contentsOf: url))
}

/// Checks every success vector in `file` (output and gas) and that `gas - 1` runs out of gas.
func checkVectors(
    _ file: String, id: UInt32, fork: Int32, minCount: Int = 1, checkOutOfGas: Bool = true,
    line: UInt = #line
) throws {
    let vectors = try loadVectors(file)
    XCTAssertGreaterThanOrEqual(vectors.count, minCount, file, line: line)
    for v in vectors {
        let input = bytes(v.Input)
        let r = call(id, fork, input)
        XCTAssertTrue(r.ok, "\(file)/\(v.Name) failed", line: line)
        XCTAssertEqual(hex(r.output), v.Expected ?? "", "\(file)/\(v.Name) output", line: line)
        if let gas = v.Gas {
            XCTAssertEqual(r.gasUsed, gas, "\(file)/\(v.Name) gas", line: line)
            if checkOutOfGas && gas > 0 {
                XCTAssertFalse(call(id, fork, input, gas: gas - 1).ok, "\(file)/\(v.Name) out of gas", line: line)
                let exact = call(id, fork, input, gas: gas)
                XCTAssertTrue(exact.ok, "\(file)/\(v.Name) exact gas", line: line)
            }
        }
    }
}

/// Checks that every vector in a geth `fail-*.json` file fails.
func checkFailVectors(_ file: String, id: UInt32, fork: Int32, line: UInt = #line) throws {
    let vectors = try loadVectors(file)
    XCTAssertFalse(vectors.isEmpty, file, line: line)
    for v in vectors {
        let r = call(id, fork, bytes(v.Input))
        XCTAssertFalse(r.ok, "\(file)/\(v.Name) (\(v.ExpectedError ?? "")) should fail", line: line)
        XCTAssertEqual(r.gasUsed, 0, line: line)
        XCTAssertTrue(r.output.isEmpty, line: line)
    }
}

func word(_ v: UInt64) -> [UInt8] {
    var w = [UInt8](repeating: 0, count: 32)
    for i in 0..<8 { w[31 - i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
    return w
}
