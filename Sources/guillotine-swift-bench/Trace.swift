import Foundation
import GuillotineEVM

// Canonical cross-EVM tracing (FLEET_BOARD.md section 3).
//
// `--trace` writes one EIP-3155 JSON line per opcode and a summary line.
// `--trace-profile` writes one JSON object of execution counters.
// Both run on `EVM.simulateProbed`, a separate specialization of the interpreter. The timed
// samples run on `EVM.simulate`, which contains no tracing code.

/// A buffered output file. `-` is standard output.
final class OutputFile {
    private let fd: Int32
    private var buffer = [UInt8]()

    init(path: String) {
        if path == "-" {
            fd = 1
        } else {
            fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if fd < 0 { die("cannot open \(path) for writing") }
        }
        buffer.reserveCapacity(1 << 20)
    }

    func append(_ byte: UInt8) { buffer.append(byte) }
    func append(_ bytes: [UInt8]) { buffer.append(contentsOf: bytes) }
    func append(_ text: String) { buffer.append(contentsOf: text.utf8) }

    func lineDone() {
        if buffer.count >= (1 << 20) - 4096 { flush() }
    }

    func flush() {
        var offset = 0
        buffer.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    die("write failed: \(String(cString: strerror(errno)))")
                }
                offset += n
            }
        }
        buffer.removeAll(keepingCapacity: true)
    }

    func finish() {
        flush()
        if fd != 1 { _ = close(fd) }
    }
}

private let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

extension [UInt8] {
    mutating func appendDecimal(_ value: UInt64) {
        if value == 0 {
            append(0x30)
            return
        }
        var digits: (UInt64, UInt64, UInt64) = (0, 0, 0)
        var count = 0
        var v = value
        Swift.withUnsafeMutableBytes(of: &digits) { scratch in
            while v > 0 {
                scratch[count] = UInt8(0x30 + v % 10)
                v /= 10
                count += 1
            }
            while count > 0 {
                count -= 1
                append(scratch[count])
            }
        }
    }

    mutating func appendText(_ text: String) { append(contentsOf: text.utf8) }

    /// `"0x..."` in lowercase with no leading zeros; zero is `"0x0"`.
    mutating func appendQuotedHex(_ word: UInt256) {
        append(0x22)
        append(0x30)
        append(0x78)
        var started = false
        for limb in [word.w3, word.w2, word.w1, word.w0] {
            var shift: UInt64 = 60
            while true {
                let nibble = Int((limb >> shift) & 15)
                if nibble != 0 || started {
                    append(hexDigits[nibble])
                    started = true
                }
                if shift == 0 { break }
                shift -= 4
            }
        }
        if !started { append(0x30) }
        append(0x22)
    }
}

/// Writes EIP-3155 step lines. A line is held back until the opcode's exact gas cost is
/// known: from the next step of the same frame, from the first step of the frame a call or
/// create started (cost includes the gas passed on), or from the end of the frame.
final class StepTracer {
    private let out: OutputFile
    private var head = [UInt8]()
    private var tail = [UInt8]()
    private var names = [[UInt8]]()
    /// Depth of the held-back step, 0 when none is held.
    private var pendingDepth = 0
    private var pendingGas: Int64 = 0
    private var pendingStatic: Int64 = 0
    private(set) var steps: UInt64 = 0

    init(out: OutputFile) {
        self.out = out
        for op in 0..<256 { names.append(Array(opcodeName(UInt8(op)).utf8)) }
    }

    private func emit(cost: Int64) {
        out.append(head)
        var digits = [UInt8]()
        digits.appendDecimal(UInt64(max(cost, 0)))
        out.append(digits)
        out.append(tail)
        out.lineDone()
        pendingDepth = 0
    }

    func step(_ s: ExecutionProbe.Step) {
        // A frame over empty code executes nothing (the interpreter reads an implicit STOP).
        if s.codeSize == 0 { return }
        if pendingDepth != 0 {
            if s.depth == pendingDepth {
                emit(cost: pendingGas - s.gas)
            } else if s.depth == pendingDepth + 1 {
                emit(cost: pendingGas - s.callerGas)
            } else {
                emit(cost: pendingStatic)
            }
        }
        head.removeAll(keepingCapacity: true)
        head.appendText("{\"step\":")
        head.appendDecimal(steps)
        head.appendText(",\"pc\":")
        head.appendDecimal(UInt64(s.pc))
        head.appendText(",\"op\":")
        head.appendDecimal(UInt64(s.op))
        head.appendText(",\"opName\":\"")
        head.append(contentsOf: names[Int(s.op)])
        head.appendText("\",\"gas\":")
        head.appendDecimal(UInt64(max(s.gas, 0)))
        head.appendText(",\"gasCost\":")

        tail.removeAll(keepingCapacity: true)
        tail.appendText(",\"depth\":")
        tail.appendDecimal(UInt64(s.depth))
        tail.appendText(",\"stack\":[")
        var first = true
        for word in s.stack {
            if !first { tail.append(0x2C) }
            first = false
            tail.appendQuotedHex(word)
        }
        tail.appendText("],\"memSize\":")
        tail.appendDecimal(UInt64(s.memSize))
        tail.appendText(",\"refund\":")
        tail.appendDecimal(UInt64(max(s.refund, 0)))
        tail.appendText(",\"tier\":0}\n")

        steps += 1
        pendingDepth = s.depth
        pendingGas = s.gas
        pendingStatic = Int64(s.staticCost)
    }

    func frameExit(depth: Int, gasLeft: Int64, failed: Bool) {
        if pendingDepth != depth { return }
        emit(cost: failed ? min(pendingStatic, pendingGas) : pendingGas - gasLeft)
    }

    func finish() {
        if pendingDepth != 0 { emit(cost: pendingStatic) }
    }
}

/// Runs `tx` once on Tier 0 with a step tracer and writes the NDJSON trace and its summary.
func writeTrace(path: String, evm: EVM, tx: Transaction, engine: String, workload: String) {
    let out = OutputFile(path: path)
    let tracer = StepTracer(out: out)
    let probe = ExecutionProbe()
    probe.onStep = { tracer.step($0) }
    probe.onFrameExit = { tracer.frameExit(depth: $0, gasLeft: $1, failed: $2) }
    evm.tierPolicy = .baseline
    evm.probe = probe
    let result = evm.simulateProbed(tx)
    tracer.finish()
    evm.probe = nil
    let output = result.error == nil ? Array(evm.output) : []
    out.append("{\"summary\":true,\"engine\":\"\(engine)\",\"workload\":\"\(jsonEscape(workload))\"")
    out.append(",\"success\":\(result.error == nil && result.success),\"gas_used\":\(result.gasUsed)")
    out.append(",\"output_hex\":\"\(bytesToHex(output))\",\"steps\":\(tracer.steps)")
    if let error = result.error { out.append(",\"error\":\"\(jsonEscape(error.rawValue))\"") }
    out.append("}\n")
    out.finish()
}

/// The counters of one `--trace-profile` run.
struct Profile {
    var engine = ""
    var workload = ""
    var hardfork = ""
    var mode = ""
    var success = false
    var gasUsed: UInt64 = 0
    var output = [UInt8]()
    var wallNs: UInt64 = 0
    var samples = 0
    /// The instrumented pass in the requested mode and tier policy.
    var tiered = ExecutionProbe()
    var blocksCompiled: UInt64 = 0
    var jumpdestProofs: UInt64 = 0
    /// The Tier 0 census pass: exact per-opcode counts.
    var census = ExecutionProbe()

    func json() -> String {
        var totalOps: UInt64 = 0
        var opcodes = [(String, UInt64)]()
        for op in 0..<256 {
            let n = census.count(of: UInt8(op))
            totalOps += n
            if n > 0 { opcodes.append((opcodeName(UInt8(op)), n)) }
        }
        func count(_ range: ClosedRange<UInt8>) -> UInt64 { range.reduce(0) { $0 + census.count(of: $1) } }
        func top(_ entries: [(String, UInt64)], _ limit: Int) -> String {
            let sorted = entries.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            return "[" + sorted.prefix(limit).map { "[\"\($0.0)\",\($0.1)]" }.joined(separator: ",") + "]"
        }
        let tier0 = tiered.tier0Ops
        let tier1 = totalOps > tier0 ? totalOps - tier0 : 0
        let tier1Dispatches = tiered.tier1Dispatches
        let trigrams = census.trigrams.map { key, n in
            ("\(opcodeName(UInt8(key >> 16))),\(opcodeName(UInt8((key >> 8) & 255))),\(opcodeName(UInt8(key & 255)))", n)
        }
        let precompiles = census.precompileTargets.sorted { $0.key < $1.key }.map { id, n in
            "\"0x\(id < 16 ? "0" : "")\(String(id, radix: 16))\":\(n)"
        }
        var s = "{\"schema_version\":1,\"engine\":\"\(engine)\",\"workload\":\"\(jsonEscape(workload))\",\"mode\":\"\(mode)\""
        s += ",\"hardfork\":\"\(jsonEscape(hardfork))\",\"success\":\(success),\"gas_used\":\(gasUsed),\"output_hex\":\"\(bytesToHex(output))\""
        s += ",\"wall_ns\":\(wallNs),\"wall_samples\":\(samples)"
        s += ",\"total_evm_ops\":\(totalOps),\"total_dispatches\":\(tier0 + tier1Dispatches)"
        s += ",\"tier0_ops\":\(tier0),\"tier1_ops\":\(tier1),\"tier1_dispatches\":\(tier1Dispatches)"
        s += ",\"tier_promotions\":\(tiered.promotions),\"blocks_compiled\":\(blocksCompiled),\"compile_ns\":\(tiered.compileNs)"
        s += ",\"jumpdest_proofs\":\(jumpdestProofs)"
        s += ",\"sload_count\":\(census.count(of: 0x54)),\"sstore_count\":\(census.count(of: 0x55))"
        s += ",\"tload_count\":\(census.count(of: 0x5C)),\"tstore_count\":\(census.count(of: 0x5D))"
        s += ",\"keccak_count\":\(census.count(of: 0x20))"
        s += ",\"call_count\":\(census.count(of: 0xF1) + census.count(of: 0xF2) + census.count(of: 0xF4) + census.count(of: 0xFA))"
        s += ",\"create_count\":\(census.count(of: 0xF0) + census.count(of: 0xF5)),\"log_count\":\(count(0xA0...0xA4))"
        s += ",\"precompile_calls\":{\(precompiles.joined(separator: ","))}"
        s += ",\"top_opcodes\":\(top(opcodes, 16))"
        s += ",\"top_fusions\":\(top(tiered.fusionCounts.map { ($0.name, $0.count) }, 16))"
        s += ",\"top_trigrams\":\(top(trigrams, 16))}\n"
        return s
    }
}
