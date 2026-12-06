import CEvmDeps
import Foundation
import GuillotineEVM

// Cross-EVM benchmark CLI, compatible with `guillotine-compare` and `evm-hillclimb`.
//
// Loads one canonical workload JSON, executes its transaction in-process, verifies that
// every sample reproduces the first run exactly (success, gas used, output bytes), and
// prints one JSON line of timings to stdout.

struct Options {
    var workload = ""
    var engine = "guillotine-swift"
    var mode = "warm"
    var warmup = 20
    var minSamples = 15
    var maxSamples = 200
    var targetMs: UInt64 = 1500
}

func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data("guillotine-swift-bench: \(message)\n".utf8))
    exit(1)
}

func parseOptions() -> Options {
    var options = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    func value(_ flag: String) -> String {
        guard !args.isEmpty else { die("missing value for \(flag)") }
        return args.removeFirst()
    }
    func number(_ flag: String) -> Int {
        guard let n = Int(value(flag)), n >= 0 else { die("bad number for \(flag)") }
        return n
    }
    while !args.isEmpty {
        let arg = args.removeFirst()
        switch arg {
        case "--workload": options.workload = value(arg)
        case "--engine": options.engine = value(arg)
        case "--mode": options.mode = value(arg)
        case "--warmup": options.warmup = number(arg)
        case "--min-samples": options.minSamples = number(arg)
        case "--max-samples": options.maxSamples = number(arg)
        case "--iterations":
            options.minSamples = number(arg)
            options.maxSamples = options.minSamples
        case "--target-ms": options.targetMs = UInt64(number(arg))
        default: die("unknown argument \(arg)")
        }
    }
    if options.workload.isEmpty { die("missing --workload") }
    if options.maxSamples == 0 { die("--max-samples must be positive") }
    if options.mode != "warm" && options.mode != "cold" { die("--mode must be warm or cold") }
    let engines = ["guillotine-swift", "guillotine-swift-baseline", "guillotine-swift-fused"]
    if !engines.contains(options.engine) { die("unknown engine \(options.engine)") }
    return options
}

@inline(__always)
func nowNs() -> UInt64 {
    var ts = timespec()
    clock_gettime(CLOCK_MONOTONIC, &ts)
    return UInt64(ts.tv_sec) * 1_000_000_000 + UInt64(ts.tv_nsec)
}

func hexWord(_ json: JSON, _ what: String) -> UInt256 {
    guard let s = json.string else { die("workload: missing \(what)") }
    if s == "0x" || s.isEmpty { return .zero }
    guard let v = UInt256(hex: s) else { die("workload: bad \(what)") }
    return v
}

func hexU64(_ json: JSON, _ what: String) -> UInt64 {
    let v = hexWord(json, what)
    guard v.fitsUInt64 else { die("workload: \(what) exceeds 64 bits") }
    return v.w0
}

func hexAddress(_ json: JSON, _ what: String) -> Address {
    let v = hexWord(json, what)
    guard v.w3 == 0, v.w2 >> 32 == 0 else { die("workload: bad address \(what)") }
    return Address(word: v)
}

func hexBytes(_ json: JSON, _ what: String) -> [UInt8] {
    guard let s = json.string, let b = hexToBytes(s) else { die("workload: bad \(what)") }
    return b
}

func jsonEscape(_ s: String) -> String {
    var out = ""
    for scalar in s.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        default:
            if scalar.value < 0x20 {
                out += String(format: "\\u%04x", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    return out
}

func main() -> Never {
    let options = parseOptions()
    guard let data = FileManager.default.contents(atPath: options.workload), let document = JSONDocument([UInt8](data)) else {
        die("cannot read or parse \(options.workload)")
    }
    let w = document.root
    let name = w["name"].string ?? "unknown"
    let forkName = w["hardfork"].string ?? ""
    guard let fork = Fork(name: forkName) else { die("unsupported hardfork \(forkName)") }

    let state = State()
    for account in w["accounts"].array {
        let address = hexAddress(account["address"], "account address")
        state.setAccount(
            address, balance: hexWord(account["balance"], "balance"), nonce: account["nonce"].uint64 ?? 0,
            code: hexBytes(account["code"], "code"))
        for pair in account["storage"].array {
            let kv = pair.array
            guard kv.count == 2 else { die("workload: storage entry is not a [key, value] pair") }
            state.setStorage(address, hexWord(kv[0], "storage key"), hexWord(kv[1], "storage value"))
        }
    }

    var block = BlockContext()
    let b = w["block"]
    block.number = hexU64(b["number"], "block.number")
    block.timestamp = hexU64(b["timestamp"], "block.timestamp")
    block.coinbase = hexAddress(b["coinbase"], "block.coinbase")
    block.baseFee = hexWord(b["basefee"], "block.basefee")
    block.prevrandao = hexWord(b["prevrandao"], "block.prevrandao")
    block.gasLimit = hexU64(b["gas_limit"], "block.gas_limit")
    block.chainId = hexWord(b["chain_id"], "block.chain_id")
    block.blobBaseFee = .one

    let t = w["tx"]
    var tx = Transaction()
    tx.sender = hexAddress(t["caller"], "tx.caller")
    tx.to = hexAddress(t["to"], "tx.to")
    tx.value = hexWord(t["value"], "tx.value")
    tx.data = hexBytes(t["input"], "tx.input")
    tx.gasLimit = hexU64(t["gas_limit"], "tx.gas_limit")
    tx.gasPrice = hexWord(t["gas_price"], "tx.gas_price")
    tx.nonce = nil
    for entry in t["access_list"].array {
        var keys = [UInt256]()
        for key in entry["storage_keys"].array { keys.append(hexWord(key, "access list key")) }
        tx.accessList.append(AccessListEntry(address: hexAddress(entry["address"], "access list address"), keys: keys))
    }
    if !tx.accessList.isEmpty { tx.type = 1 }

    let policy: TierPolicy = options.engine == "guillotine-swift-baseline" ? .baseline : options.engine == "guillotine-swift-fused" ? .fused : .adaptive
    // Tuning knobs for the adaptive policy (defaults come from the library).
    let environment = ProcessInfo.processInfo.environment
    let hotThreshold = environment["GUILLOTINE_HOT_THRESHOLD"].flatMap { UInt32($0) }
    let osrBackJumps = environment["GUILLOTINE_OSR_BACKJUMPS"].flatMap { Int($0) }
    let coldArrivals = environment["GUILLOTINE_COLD_ARRIVALS"].flatMap { Int($0) }
    func makeEVM() -> EVM {
        let evm = EVM(fork: fork, state: state)
        evm.block = block
        evm.tierPolicy = policy
        if let hotThreshold { evm.hotThreshold = hotThreshold }
        if let osrBackJumps { evm.osrBackJumps = osrBackJumps }
        if let coldArrivals { evm.coldArrivals = coldArrivals }
        return evm
    }

    func emitFailure(_ gasUsed: UInt64, _ outputBytes: Int, _ reason: String) -> Never {
        print("{\"status\":\"failed\",\"engine\":\"\(options.engine)\",\"mode\":\"\(options.mode)\",\"workload\":\"\(jsonEscape(name))\",\"hardfork\":\"\(forkName)\",\"success\":false,\"gas_used\":\(gasUsed),\"output_bytes\":\(outputBytes),\"reason\":\"\(jsonEscape(reason))\"}")
        exit(0)
    }

    let isCold = options.mode == "cold"
    let machine = makeEVM()

    // Preflight: the reference result every later run must reproduce.
    let preflightStart = nowNs()
    let preflight = machine.simulate(tx)
    let preflightNs = nowNs() - preflightStart
    if let error = preflight.error { emitFailure(0, 0, "invalid transaction: \(error.rawValue)") }
    if !preflight.success { emitFailure(preflight.gasUsed, preflight.outputCount, "preflight execution reverted or failed") }
    let refGas = preflight.gasUsed
    let refOutput = Array(machine.output)

    @inline(__always)
    func matches(_ evm: EVM, _ result: TxResult) -> Bool {
        if result.error != nil || !result.success || result.gasUsed != refGas || result.outputCount != refOutput.count { return false }
        let out = evm.output
        return refOutput.withUnsafeBufferPointer { ref in
            ref.count == 0 || memcmp(ref.baseAddress!, out.baseAddress!, ref.count) == 0
        }
    }

    /// One run. Cold: a fresh EVM over code with no cached analysis; the timed region covers
    /// EVM construction and execution. Warm: the long-lived EVM with warmed analysis caches.
    func sample() -> UInt64? {
        if isCold {
            state.resetCodeCaches()
            let t0 = nowNs()
            let evm = makeEVM()
            let result = evm.simulate(tx)
            let elapsed = nowNs() - t0
            return matches(evm, result) ? elapsed : nil
        }
        let t0 = nowNs()
        let result = machine.simulate(tx)
        let elapsed = nowNs() - t0
        return matches(machine, result) ? elapsed : nil
    }

    // Adaptive warmup, capped so slow workloads do not stall.
    var warmupRuns = options.warmup
    if preflightNs > 0 {
        warmupRuns = max(2, min(options.warmup, Int(500_000_000 / max(preflightNs, 1))))
    }
    for _ in 0..<warmupRuns {
        if sample() == nil { emitFailure(refGas, refOutput.count, "\(options.mode) warmup non-determinism") }
    }

    var samples = [UInt64]()
    samples.reserveCapacity(options.maxSamples)
    let targetNs = options.targetMs * 1_000_000
    var elapsedNs: UInt64 = 0
    while samples.count < options.maxSamples {
        if samples.count >= options.minSamples && elapsedNs >= targetNs { break }
        guard let ns = sample() else { emitFailure(refGas, refOutput.count, "\(options.mode) measurement non-determinism") }
        samples.append(ns)
        elapsedNs += ns
    }

    let sorted = samples.sorted()
    let n = sorted.count
    let median = n % 2 == 1 ? Double(sorted[n / 2]) : (Double(sorted[n / 2 - 1]) + Double(sorted[n / 2])) / 2
    let mean = Double(sorted.reduce(0, +)) / Double(n)
    let p95 = Double(sorted[min(n - 1, (n * 95 + 99) / 100 - 1)])
    let p25 = Double(sorted[n / 4])
    let p75 = Double(sorted[(n * 3) / 4])
    let mgas = median > 0 ? Double(refGas) * 1000 / median : 0
    func f2(_ v: Double) -> String { String(format: "%.2f", v) }
    var line = "{\"status\":\"ok\",\"engine\":\"\(options.engine)\",\"mode\":\"\(options.mode)\",\"workload\":\"\(jsonEscape(name))\",\"hardfork\":\"\(forkName)\",\"success\":true"
    line += ",\"gas_used\":\(refGas),\"output_hex\":\"\(bytesToHex(refOutput))\""
    line += ",\"median_ns\":\(f2(median)),\"mean_ns\":\(f2(mean)),\"p95_ns\":\(f2(p95)),\"samples\":\(n)"
    line += ",\"warmup_runs\":\(warmupRuns),\"sample_count\":\(n),\"min_ns\":\(f2(Double(sorted[0]))),\"max_ns\":\(f2(Double(sorted[n - 1])))"
    line += ",\"p25_ns\":\(f2(p25)),\"p75_ns\":\(f2(p75)),\"iqr_ns\":\(f2(p75 - p25)),\"mgas_per_sec\":\(f2(mgas))"
    line += ",\"samples_ns\":[\(samples.map(String.init).joined(separator: ","))]}"
    print(line)
    exit(0)
}

main()
