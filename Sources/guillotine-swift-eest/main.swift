import CEvmDeps
import Foundation
import GuillotineEVM

// Parallel Ethereum Execution Spec Tests (EEST) state-test runner.
//
// For every post entry of every fixture it builds the pre-state, executes the transaction,
// and requires the exact post-state root, the exact logs hash, and the expected transaction
// exception (when the fixture names one).

struct Options {
    var dir = ""
    var filter: String?
    var threads = ProcessInfo.processInfo.activeProcessorCount
    var tier = TierPolicy.adaptive
    var maxFailuresShown = 40
    /// Adaptive-policy overrides, for stressing tier transitions.
    var hotThreshold: UInt32?
    var osrBackJumps: Int?
    var coldArrivals: Int?
}

func usage() -> Never {
    FileHandle.standardError.write(Data("usage: guillotine-swift-eest --dir <path> [--filter <substr>] [--threads N] [--tier baseline|fused|adaptive] [--show-failures N] [--hot-threshold N] [--osr-backjumps N] [--cold-arrivals N]\n".utf8))
    exit(2)
}

func parseOptions() -> Options {
    var options = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    func value() -> String {
        guard !args.isEmpty else { usage() }
        return args.removeFirst()
    }
    while !args.isEmpty {
        let arg = args.removeFirst()
        switch arg {
        case "--dir": options.dir = value()
        case "--filter": options.filter = value()
        case "--threads":
            guard let n = Int(value()), n > 0 else { usage() }
            options.threads = n
        case "--tier":
            switch value() {
            case "baseline", "0": options.tier = .baseline
            case "fused", "1": options.tier = .fused
            case "adaptive", "auto": options.tier = .adaptive
            default: usage()
            }
        case "--show-failures":
            guard let n = Int(value()) else { usage() }
            options.maxFailuresShown = n
        case "--hot-threshold":
            guard let n = UInt32(value()) else { usage() }
            options.hotThreshold = n
        case "--osr-backjumps":
            guard let n = Int(value()) else { usage() }
            options.osrBackJumps = n
        case "--cold-arrivals":
            guard let n = Int(value()) else { usage() }
            options.coldArrivals = n
        default: usage()
        }
    }
    if options.dir.isEmpty { usage() }
    return options
}

/// The fork a post-state key selects at the fixture's timestamp, or nil for forks this EVM
/// does not implement (Amsterdam and later).
func resolveFork(_ name: String, timestamp: UInt64) -> Fork? {
    if let fork = Fork(name: name) { return fork }
    // Transition forks: `<From>To<To>AtTime15k` activates `<To>` at timestamp 15,000.
    guard let toRange = name.range(of: "To"), let atRange = name.range(of: "AtTime15k") else { return nil }
    guard let from = Fork(name: String(name[..<toRange.lowerBound])),
          let to = Fork(name: String(name[toRange.upperBound..<atRange.lowerBound]))
    else { return nil }
    return timestamp >= 15000 ? to : from
}

struct PreAccount {
    var address: Address
    var balance: UInt256
    var nonce: UInt64
    var code: [UInt8]
    var storage: [(UInt256, UInt256)]
}

struct FixtureError: Error {
    var message: String
}

func word(_ json: JSON, _ what: String) throws -> UInt256 {
    guard let s = json.string, let v = UInt256(hex: s) else { throw FixtureError(message: "bad \(what)") }
    return v
}

func optionalWord(_ json: JSON) -> UInt256? {
    guard let s = json.string else { return nil }
    return UInt256(hex: s)
}

func u64(_ json: JSON, _ what: String) throws -> UInt64 {
    let v = try word(json, what)
    guard v.fitsUInt64 else { throw FixtureError(message: "\(what) exceeds 64 bits") }
    return v.w0
}

func address(_ json: JSON, _ what: String) throws -> Address {
    guard let s = json.string, let a = Address(hex: s) else { throw FixtureError(message: "bad \(what)") }
    return a
}

func bytes(_ json: JSON, _ what: String) throws -> [UInt8] {
    guard let s = json.string, let b = hexToBytes(s) else { throw FixtureError(message: "bad \(what)") }
    return b
}

struct Signature {
    var type: Int
    var v: UInt256
    var r: UInt256
    var s: UInt256
}

/// Reads the transaction type and the trailing `v, r, s` fields of a signed envelope.
/// Returns nil for the signature when a field is wider than 256 bits.
func decodeSignature(_ tx: [UInt8]) throws -> (type: Int, signature: Signature?) {
    guard !tx.isEmpty else { throw FixtureError(message: "empty txbytes") }
    var type = 0
    var start = 0
    if tx[0] < 0x80 {
        type = Int(tx[0])
        start = 1
    }
    guard let list = RLP.decode(tx, at: start), list.isList, let fields = RLP.children(tx, of: list), fields.count >= 3 else {
        throw FixtureError(message: "txbytes is not a signed transaction")
    }
    var scalars = [UInt256]()
    for field in fields.suffix(3) {
        if field.isList { throw FixtureError(message: "signature field is a list") }
        if field.payload.count > 32 { return (type, nil) }
        scalars.append(UInt256(bigEndianBytes: Array(tx[field.payload])))
    }
    return (type, Signature(type: type, v: scalars[0], r: scalars[1], s: scalars[2]))
}

let secp256k1P = UInt256(0xFFFF_FFFE_FFFF_FC2F, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF)

/// True when `x` is the x-coordinate of a secp256k1 point (Euler's criterion on x^3 + 7),
/// which public-key recovery requires of `r`.
func isCurveX(_ x: UInt256) -> Bool {
    let p = secp256k1P
    if x >= p { return false }
    let cubed = UInt256.mulMod(UInt256.mulMod(x, x, p), x, p)
    let ySquared = UInt256.addMod(cubed, UInt256(7), p)
    if ySquared.isZero { return true }
    // ySquared ^ ((p - 1) / 2) mod p
    let exponent = (p &- .one).shiftedRight(1)
    var result = UInt256.one
    var base = ySquared
    for i in 0..<256 {
        if (exponent.limb(i >> 6) >> UInt64(i & 63)) & 1 == 1 { result = UInt256.mulMod(result, base, p) }
        base = UInt256.mulMod(base, base, p)
    }
    return result == .one
}

func checkSignature(fork: Fork, chainId: UInt256, txChainId: UInt256?, _ sig: Signature) -> TxError? {
    if sig.type == 0 {
        if sig.v != UInt256(27) && sig.v != UInt256(28) {
            if fork < .spuriousDragon || sig.v < UInt256(35) { return .invalidSignature }
            if (sig.v &- UInt256(35)).shiftedRight(1) != chainId { return .invalidChainId }
        }
    } else {
        if let txChainId, txChainId != chainId { return .invalidChainId }
        if sig.v > .one { return .invalidSignature }
    }
    if sig.r.isZero || sig.r >= secp256k1Order { return .invalidSignature }
    if sig.s.isZero || sig.s >= secp256k1Order { return .invalidSignature }
    if fork >= .homestead && sig.s > secp256k1HalfOrder { return .invalidSignature }
    if !isCurveX(sig.r) { return .invalidSignature }
    return nil
}

enum Outcome {
    case pass
    case fail(String)
}

/// One parsed fixture test: shared by all of its post entries.
struct TestCase {
    var name: String
    var env: JSON
    var transaction: JSON
    var pre: [PreAccount]
    var chainId: UInt256
}

func parsePre(_ json: JSON) throws -> [PreAccount] {
    var out = [PreAccount]()
    for (key, account) in json.members {
        guard let addr = Address(hex: key) else { throw FixtureError(message: "bad pre address") }
        var storage = [(UInt256, UInt256)]()
        for (slot, value) in account["storage"].members {
            guard let k = UInt256(hex: slot) else { throw FixtureError(message: "bad storage key") }
            storage.append((k, try word(value, "storage value")))
        }
        out.append(PreAccount(
            address: addr, balance: try word(account["balance"], "balance"), nonce: try u64(account["nonce"], "nonce"),
            code: try bytes(account["code"], "code"), storage: storage))
    }
    return out
}

func runCase(_ test: TestCase, forkName: String, fork: Fork, post: JSON, options: Options) throws -> Outcome {
    let env = test.env
    let state = State()
    for account in test.pre {
        state.setAccount(account.address, balance: account.balance, nonce: account.nonce, code: account.code)
        for (key, value) in account.storage where !value.isZero { state.setStorage(account.address, key, value) }
    }
    let evm = EVM(fork: fork, state: state)
    evm.tierPolicy = options.tier
    if let hotThreshold = options.hotThreshold { evm.hotThreshold = hotThreshold }
    if let osrBackJumps = options.osrBackJumps { evm.osrBackJumps = osrBackJumps }
    if let coldArrivals = options.coldArrivals { evm.coldArrivals = coldArrivals }
    evm.block.number = try u64(env["currentNumber"], "currentNumber")
    evm.block.timestamp = try u64(env["currentTimestamp"], "currentTimestamp")
    evm.block.coinbase = try address(env["currentCoinbase"], "currentCoinbase")
    let blockGasLimit = try word(env["currentGasLimit"], "currentGasLimit")
    evm.block.gasLimit = blockGasLimit.fitsUInt64 ? blockGasLimit.w0 : UInt64.max
    evm.block.chainId = test.chainId
    if fork >= .london { evm.block.baseFee = try word(env["currentBaseFee"], "currentBaseFee") }
    if fork >= .paris {
        evm.block.prevrandao = try word(env["currentRandom"], "currentRandom")
    } else {
        evm.block.prevrandao = try word(env["currentDifficulty"], "currentDifficulty")
    }
    if fork >= .cancun {
        let excess = optionalWord(env["currentExcessBlobGas"]) ?? .zero
        evm.block.blobBaseFee = EVM.blobBaseFee(excessBlobGas: excess.fitsUInt64 ? excess.w0 : UInt64.max, fork: fork)
    }

    let t = test.transaction
    let indexes = post["indexes"]
    guard let di = indexes["data"].uint64, let gi = indexes["gas"].uint64, let vi = indexes["value"].uint64 else {
        throw FixtureError(message: "bad indexes")
    }
    let dataList = t["data"].array
    let gasList = t["gasLimit"].array
    let valueList = t["value"].array
    guard di < UInt64(dataList.count), gi < UInt64(gasList.count), vi < UInt64(valueList.count) else {
        throw FixtureError(message: "index out of range")
    }

    var tx = Transaction()
    tx.sender = try address(t["sender"], "sender")
    if let to = t["to"].string, !to.isEmpty, to != "0x" { tx.to = try address(t["to"], "to") }
    tx.value = try word(valueList[Int(vi)], "value")
    tx.data = try bytes(dataList[Int(di)], "data")
    let gasLimit = try word(gasList[Int(gi)], "gasLimit")
    tx.gasLimit = gasLimit.fitsUInt64 ? gasLimit.w0 : UInt64.max
    let nonce = try word(t["nonce"], "nonce")
    tx.nonce = nonce.fitsUInt64 ? nonce.w0 : UInt64.max
    if let price = optionalWord(t["gasPrice"]) { tx.gasPrice = price }
    if let maxFee = optionalWord(t["maxFeePerGas"]) { tx.maxFeePerGas = maxFee }
    if let priority = optionalWord(t["maxPriorityFeePerGas"]) { tx.maxPriorityFeePerGas = priority }
    let accessLists = t["accessLists"]
    if accessLists.isArray {
        let lists = accessLists.array
        if Int(di) < lists.count {
            for entry in lists[Int(di)].array {
                var keys = [UInt256]()
                for key in entry["storageKeys"].array { keys.append(try word(key, "storage key")) }
                tx.accessList.append(AccessListEntry(address: try address(entry["address"], "access list address"), keys: keys))
            }
        }
    }
    for hash in t["blobVersionedHashes"].array { tx.blobHashes.append(try word(hash, "blob hash")) }
    if let maxBlobFee = optionalWord(t["maxFeePerBlobGas"]) { tx.maxFeePerBlobGas = maxBlobFee }
    for auth in t["authorizationList"].array {
        let authNonce = try word(auth["nonce"], "authorization nonce")
        let parity = auth["yParity"].exists ? auth["yParity"] : auth["v"]
        tx.authorizations.append(Authorization(
            chainId: try word(auth["chainId"], "authorization chainId"),
            address: try address(auth["address"], "authorization address"),
            nonce: authNonce.fitsUInt64 ? authNonce.w0 : nil,
            yParity: try word(parity, "authorization yParity"),
            r: try word(auth["r"], "authorization r"),
            s: try word(auth["s"], "authorization s")))
    }

    let txBytes = try bytes(post["txbytes"], "txbytes")
    let (type, signature) = try decodeSignature(txBytes)
    tx.type = type
    var early: TxError?
    if type == 1 && fork < .berlin { early = .type1PreFork }
    if type == 2 && fork < .london { early = .type2PreFork }
    if type == 3 && fork < .cancun { early = .type3PreFork }
    if type == 4 && fork < .prague { early = .type4PreFork }
    if type > 4 { throw FixtureError(message: "unsupported transaction type \(type)") }
    if let signature {
        tx.envelopeError = checkSignature(fork: fork, chainId: test.chainId, txChainId: optionalWord(t["chainId"]), signature)
    } else {
        tx.envelopeError = .invalidSignature
    }

    var result = TxResult()
    if let early {
        result.error = early
    } else {
        result = evm.transact(tx)
    }

    let expected = post["expectException"].string
    if post["expectException"].exists && expected == nil { return .fail("malformed expectException") }
    if let expected {
        guard let error = result.error else { return .fail("expected \(expected), transaction was accepted") }
        let names = expected.split(separator: "|").map { $0.trimmingPrefix("TransactionException.") }
        if !names.contains(Substring(error.rawValue)) { return .fail("expected \(expected), got \(error.rawValue)") }
    } else if let error = result.error {
        return .fail("unexpected rejection \(error.rawValue)")
    }
    let root = state.stateRoot()
    let expectedRoot = try word(post["hash"], "hash")
    if root != expectedRoot {
        return .fail("state root \(bytesToHex(root.bigEndianBytes)) != \(bytesToHex(expectedRoot.bigEndianBytes)) (gasUsed \(result.gasUsed), success \(result.success))")
    }
    let logs = state.logsHash()
    let expectedLogs = try word(post["logs"], "logs")
    if logs != expectedLogs { return .fail("logs hash mismatch") }
    return .pass
}

final class Shared: @unchecked Sendable {
    let lock = NSLock()
    let files: [String]
    var next = 0
    var passed = 0
    var failed = 0
    var skipped = 0
    var failures: [String] = []
    var failedByFork: [String: Int] = [:]
    var passedByFork: [String: Int] = [:]

    init(files: [String]) {
        self.files = files
    }

    func take() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if next >= files.count { return nil }
        next += 1
        return files[next - 1]
    }
}

func runFile(_ path: String, options: Options, shared: Shared) {
    var passed = 0
    var failed = 0
    var skipped = 0
    var failures = [String]()
    var failedByFork = [String: Int]()
    var passedByFork = [String: Int]()
    func record(_ fork: String, _ id: String, _ outcome: Outcome) {
        switch outcome {
        case .pass:
            passed += 1
            passedByFork[fork, default: 0] += 1
        case .fail(let reason):
            failed += 1
            failedByFork[fork, default: 0] += 1
            failures.append("\(id): \(reason)")
        }
    }
    defer {
        shared.lock.lock()
        shared.passed += passed
        shared.failed += failed
        shared.skipped += skipped
        shared.failures.append(contentsOf: failures)
        for (fork, n) in failedByFork { shared.failedByFork[fork, default: 0] += n }
        for (fork, n) in passedByFork { shared.passedByFork[fork, default: 0] += n }
        shared.lock.unlock()
    }
    guard let data = FileManager.default.contents(atPath: path), let document = JSONDocument([UInt8](data)) else {
        failed += 1
        failures.append("\(path): unreadable or invalid JSON")
        return
    }
    for (name, body) in document.root.members {
        if let filter = options.filter, !path.contains(filter), !name.contains(filter) { continue }
        let posts = body["post"].members
        var test: TestCase
        do {
            var chainId = UInt256.one
            if let chain = optionalWord(body["config"]["chainid"]) { chainId = chain }
            test = TestCase(name: name, env: body["env"], transaction: body["transaction"], pre: try parsePre(body["pre"]), chainId: chainId)
        } catch {
            for (forkName, entries) in posts {
                for index in 0..<entries.count { record(forkName, "\(name) [\(forkName) #\(index)]", .fail("fixture error: \(error)")) }
            }
            continue
        }
        let timestamp = optionalWord(body["env"]["currentTimestamp"])?.w0 ?? 0
        for (forkName, entries) in posts {
            guard let fork = resolveFork(forkName, timestamp: timestamp) else {
                if forkName == "Amsterdam" {
                    skipped += entries.count
                } else {
                    record(forkName, name, .fail("unrecognized fork \(forkName)"))
                }
                continue
            }
            for (index, post) in entries.array.enumerated() {
                let id = "\(name) [\(forkName) #\(index)]"
                do {
                    record(forkName, id, try runCase(test, forkName: forkName, fork: fork, post: post, options: options))
                } catch {
                    record(forkName, id, .fail("fixture error: \(error)"))
                }
            }
        }
    }
}

func collectFiles(_ dir: String) -> [String] {
    var files = [String]()
    guard let enumerator = FileManager.default.enumerator(atPath: dir) else { return files }
    for case let relative as String in enumerator where relative.hasSuffix(".json") {
        files.append(dir + "/" + relative)
    }
    return files.sorted()
}

func runSuite() -> Int32 {
    let options = parseOptions()
    let files = collectFiles(options.dir)
    if files.isEmpty {
        FileHandle.standardError.write(Data("no .json fixtures under \(options.dir)\n".utf8))
        return 2
    }
    let shared = Shared(files: files)
    let started = Date()
    let group = DispatchGroup()
    for _ in 0..<options.threads {
        let thread = Thread {
            while let path = shared.take() { runFile(path, options: options, shared: shared) }
            group.leave()
        }
        thread.stackSize = 64 << 20
        group.enter()
        thread.start()
    }
    group.wait()

    let elapsed = Date().timeIntervalSince(started)
    for failure in shared.failures.sorted().prefix(options.maxFailuresShown) { print("FAIL \(failure)") }
    if shared.failures.count > options.maxFailuresShown {
        print("... \(shared.failures.count - options.maxFailuresShown) more failures")
    }
    let forks = Set(shared.passedByFork.keys).union(shared.failedByFork.keys).sorted()
    for fork in forks {
        print("  \(fork): passed=\(shared.passedByFork[fork] ?? 0) failed=\(shared.failedByFork[fork] ?? 0)")
    }
    print("files=\(files.count) skipped_unsupported_forks=\(shared.skipped) tier=\(options.tier) threads=\(options.threads) seconds=\(String(format: "%.1f", elapsed))")
    print("EEST SUMMARY: passed=\(shared.passed) failed=\(shared.failed) total=\(shared.passed + shared.failed)")
    return shared.failed == 0 ? 0 : 1
}

// Leave the worker scope and release the dispatch group before process exit.
exit(runSuite())
