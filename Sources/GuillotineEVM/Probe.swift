#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Compile-time instrumentation points of the interpreter.
///
/// The frame driver and both interpreter loops are generic over a hook type and are
/// specialized twice: with `NoHook`, whose members are empty and vanish, for `transact` and
/// `simulate`; and with `ProbeHook` for `transactProbed` and `simulateProbed`. The untraced
/// specialization therefore contains no tracing code and no branch on a tracing flag.
protocol ExecHook {
    static func run0(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) -> Exit
    static func run1(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) -> Exit
    /// Tier 0, before each opcode: `gas` is the gas left before the opcode's static charge.
    static func step(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ pc: Int, _ op: UInt8, _ gas: Int64, _ sp: UnsafeMutablePointer<UInt256>)
    /// Tier 1, before each dispatched schedule item.
    static func dispatch(_ evm: EVM, _ item: DispatchItem)
    /// Around every call that can compile a Tier 1 block.
    static func slowEnter(_ evm: EVM)
    static func slowLeave(_ evm: EVM)
    /// Around the tier selection of a frame that is about to start.
    static func frameWillStart(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>)
    static func frameDidStart(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>)
    /// A frame finished (not suspended, promoted or demoted).
    static func frameExit(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ exit: Exit)
    /// A Tier 0 frame is about to continue on Tier 1 (on-stack replacement).
    static func promoted(_ evm: EVM)
    /// The transaction itself calls precompile `id`.
    static func precompileTransaction(_ evm: EVM, _ id: UInt32)
}

enum NoHook: ExecHook {
    @inline(__always) static func run0(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) -> Exit { evm.runTier0(f) }
    @inline(__always) static func run1(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) -> Exit { evm.runTier1(f) }
    @inline(__always) static func step(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ pc: Int, _ op: UInt8, _ gas: Int64, _ sp: UnsafeMutablePointer<UInt256>) {}
    @inline(__always) static func dispatch(_ evm: EVM, _ item: DispatchItem) {}
    @inline(__always) static func slowEnter(_ evm: EVM) {}
    @inline(__always) static func slowLeave(_ evm: EVM) {}
    @inline(__always) static func frameWillStart(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) {}
    @inline(__always) static func frameDidStart(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) {}
    @inline(__always) static func frameExit(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ exit: Exit) {}
    @inline(__always) static func promoted(_ evm: EVM) {}
    @inline(__always) static func precompileTransaction(_ evm: EVM, _ id: UInt32) {}
}

enum ProbeHook: ExecHook {
    @inline(__always) static func run0(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) -> Exit { evm.runTier0Probed(f) }
    @inline(__always) static func run1(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) -> Exit { evm.runTier1Probed(f) }
    @inline(__always) static func step(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ pc: Int, _ op: UInt8, _ gas: Int64, _ sp: UnsafeMutablePointer<UInt256>) {
        evm.probe.unsafelyUnwrapped.step(evm, f, pc, op, gas, sp)
    }
    @inline(__always) static func dispatch(_ evm: EVM, _ item: DispatchItem) {
        evm.probe.unsafelyUnwrapped.dispatch(item)
    }
    @inline(__always) static func slowEnter(_ evm: EVM) { evm.probe.unsafelyUnwrapped.slowEnter(evm) }
    @inline(__always) static func slowLeave(_ evm: EVM) { evm.probe.unsafelyUnwrapped.slowLeave(evm) }
    @inline(__always) static func frameWillStart(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) {
        let probe = evm.probe.unsafelyUnwrapped
        probe.startedWithoutSchedule = f.pointee.code!.takeUnretainedValue().schedule == nil
        probe.slowEnter(evm)
    }
    @inline(__always) static func frameDidStart(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>) {
        let probe = evm.probe.unsafelyUnwrapped
        probe.slowLeave(evm)
        if probe.startedWithoutSchedule && f.pointee.schedule != nil { probe.promotions &+= 1 }
    }
    @inline(__always) static func frameExit(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ exit: Exit) {
        if let onFrameExit = evm.probe.unsafelyUnwrapped.onFrameExit {
            onFrameExit(f.pointee.depth + 1, exit == .error ? 0 : f.pointee.gas, exit == .error)
        }
    }
    @inline(__always) static func promoted(_ evm: EVM) { evm.probe.unsafelyUnwrapped.promotions &+= 1 }
    @inline(__always) static func precompileTransaction(_ evm: EVM, _ id: UInt32) {
        let probe = evm.probe.unsafelyUnwrapped
        if probe.census { probe.precompileTargets[id, default: 0] &+= 1 }
    }
}

/// Collects execution counters and per-opcode steps from `EVM.transactProbed` and
/// `EVM.simulateProbed`. Attach one with `EVM.probe`. `transact` and `simulate` never read it.
public final class ExecutionProbe {
    /// The machine state before one Tier 0 opcode.
    public struct Step {
        public let pc: Int
        public let op: UInt8
        /// Length of the running code; 0 when the frame runs empty code.
        public let codeSize: Int
        /// Gas left before the opcode.
        public let gas: Int64
        /// The opcode's static gas under the active fork (0 for an undefined opcode).
        public let staticCost: UInt32
        /// 1 for the transaction's top-level frame.
        public let depth: Int
        /// The stack from bottom to top. Valid only during the callback.
        public let stack: UnsafeBufferPointer<UInt256>
        public let memSize: Int
        public let refund: Int64
        /// Gas the calling frame kept when it started this frame (0 at depth 1).
        public let callerGas: Int64
    }

    /// Called before every opcode that runs on Tier 0.
    public var onStep: ((Step) -> Void)?
    /// Called when a frame finishes: its 1-based depth, the gas it returns and whether it halted exceptionally.
    public var onFrameExit: ((_ depth: Int, _ gasLeft: Int64, _ failed: Bool) -> Void)?
    /// Count opcodes, opcode trigrams and precompile call targets on Tier 0.
    public var census = false

    /// Opcodes executed by Tier 0.
    public private(set) var tier0Ops: UInt64 = 0
    /// Frames that moved to Tier 1: on-stack replacements plus frames whose code got its schedule on entry.
    public internal(set) var promotions: UInt64 = 0
    /// Time spent in calls that compiled at least one Tier 1 block.
    public private(set) var compileNs: UInt64 = 0
    /// Executions of three consecutive opcodes, keyed by `first << 16 | second << 8 | third`.
    public private(set) var trigrams: [UInt32: UInt64] = [:]
    /// CALL-family opcodes whose target is an active precompile, plus a transaction sent
    /// straight to one, keyed by precompile address.
    public internal(set) var precompileTargets: [UInt32: UInt64] = [:]

    private let opcodeCounts: UnsafeMutablePointer<UInt64>
    /// Tier 1 dispatches by handler; the second half counts SWAP1 fused into a plain binary handler.
    private let dispatchCounts: UnsafeMutablePointer<UInt64>
    private var history: UInt32 = 0
    private var historyLength = 0
    var startedWithoutSchedule = false
    private var slowStart: UInt64 = 0
    private var slowBlocks: UInt64 = 0

    public init() {
        opcodeCounts = UnsafeMutablePointer<UInt64>.allocate(capacity: 256)
        opcodeCounts.initialize(repeating: 0, count: 256)
        dispatchCounts = UnsafeMutablePointer<UInt64>.allocate(capacity: 512)
        dispatchCounts.initialize(repeating: 0, count: 512)
    }

    deinit {
        opcodeCounts.deallocate()
        dispatchCounts.deallocate()
    }

    /// Executions of `opcode` on Tier 0 (collected when `census` is set).
    public func count(of opcode: UInt8) -> UInt64 { opcodeCounts[Int(opcode)] }

    /// Schedule items dispatched by Tier 1, block headers and links included.
    public var tier1Dispatches: UInt64 {
        var total: UInt64 = 0
        for i in 0..<256 { total &+= dispatchCounts[i] }
        return total
    }

    /// Tier 1 dispatches of superinstructions, by handler name, most frequent first.
    public var fusionCounts: [(name: String, count: UInt64)] {
        var out = [(name: String, count: UInt64)]()
        for raw in 0..<256 {
            guard let op = Op(rawValue: UInt8(raw)) else { break }
            let fusedWithSwap = dispatchCounts[256 + raw]
            if fusedWithSwap > 0 { out.append(("SWAP1_" + ExecutionProbe.handlerName(op), fusedWithSwap)) }
            if op.isFusion && dispatchCounts[raw] > 0 { out.append((ExecutionProbe.handlerName(op), dispatchCounts[raw])) }
        }
        return out.sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    /// `dupAddLoad` becomes `DUP_ADD_LOAD`.
    static func handlerName(_ op: Op) -> String {
        var out = ""
        for scalar in "\(op)".unicodeScalars {
            let upper = scalar.value >= 65 && scalar.value <= 90
            if upper && !out.isEmpty { out.append("_") }
            out.append(String(scalar).uppercased())
        }
        return out
    }

    @inline(__always)
    private static func now() -> UInt64 {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) &* 1_000_000_000 &+ UInt64(ts.tv_nsec)
    }

    @inline(never)
    func step(_ evm: EVM, _ f: UnsafeMutablePointer<Frame>, _ pc: Int, _ op: UInt8, _ gas: Int64, _ sp: UnsafeMutablePointer<UInt256>) {
        tier0Ops &+= 1
        let height = sp - f.pointee.stackBase!
        if census {
            opcodeCounts[Int(op)] &+= 1
            history = (history << 8 | UInt32(op)) & 0xFF_FFFF
            historyLength += 1
            if historyLength >= 3 { trigrams[history, default: 0] &+= 1 }
            if (op == 0xF1 || op == 0xF2 || op == 0xF4 || op == 0xFA) && height >= 2 {
                let id = evm.precompileID(Address(word: sp[-2]))
                if id != 0 { precompileTargets[id, default: 0] &+= 1 }
            }
        }
        if let onStep {
            let info = evm.opTable[Int(op)]
            let depth = f.pointee.depth
            onStep(Step(
                pc: pc, op: op, codeSize: f.pointee.codeLen, gas: gas, staticCost: info.minStack <= 1024 ? info.gas : 0, depth: depth + 1,
                stack: UnsafeBufferPointer(start: f.pointee.stackBase, count: height),
                memSize: f.pointee.memSize, refund: evm.state.refund,
                callerGas: depth > 0 ? evm.frames[depth - 1].gas : 0))
        }
    }

    @inline(__always)
    func dispatch(_ item: DispatchItem) {
        let raw = Int(item.op.rawValue)
        if item.a == 1 {
            switch item.op {
            case .add, .mul, .and, .or, .xor, .eq, .lt, .gt:
                dispatchCounts[256 + raw] &+= 1
            default:
                break
            }
        }
        dispatchCounts[raw] &+= 1
    }

    @inline(never)
    func slowEnter(_ evm: EVM) {
        slowBlocks = evm.compiledBlocks
        slowStart = ExecutionProbe.now()
    }

    @inline(never)
    func slowLeave(_ evm: EVM) {
        if evm.compiledBlocks != slowBlocks { compileNs &+= ExecutionProbe.now() &- slowStart }
    }
}

extension Op {
    /// True for handlers that execute more than one opcode.
    var isFusion: Bool {
        switch self {
        case .goto, .fall: return false
        case .create, .create2, .call, .callcode, .delegatecall, .staticcall, .ret, .revert, .selfdestruct: return false
        default: return rawValue >= Op.push2.rawValue
        }
    }
}

/// The standard name of an opcode byte, `INVALID` when the byte is not assigned.
public func opcodeName(_ op: UInt8) -> String {
    switch op {
    case 0x60...0x7F: return "PUSH\(Int(op) - 0x5F)"
    case 0x80...0x8F: return "DUP\(Int(op) - 0x7F)"
    case 0x90...0x9F: return "SWAP\(Int(op) - 0x8F)"
    case 0xA0...0xA4: return "LOG\(Int(op) - 0xA0)"
    default: return opcodeNames[op] ?? "INVALID"
    }
}

private let opcodeNames: [UInt8: String] = [
    0x00: "STOP", 0x01: "ADD", 0x02: "MUL", 0x03: "SUB", 0x04: "DIV", 0x05: "SDIV", 0x06: "MOD", 0x07: "SMOD",
    0x08: "ADDMOD", 0x09: "MULMOD", 0x0A: "EXP", 0x0B: "SIGNEXTEND",
    0x10: "LT", 0x11: "GT", 0x12: "SLT", 0x13: "SGT", 0x14: "EQ", 0x15: "ISZERO", 0x16: "AND", 0x17: "OR",
    0x18: "XOR", 0x19: "NOT", 0x1A: "BYTE", 0x1B: "SHL", 0x1C: "SHR", 0x1D: "SAR", 0x1E: "CLZ",
    0x20: "KECCAK256",
    0x30: "ADDRESS", 0x31: "BALANCE", 0x32: "ORIGIN", 0x33: "CALLER", 0x34: "CALLVALUE", 0x35: "CALLDATALOAD",
    0x36: "CALLDATASIZE", 0x37: "CALLDATACOPY", 0x38: "CODESIZE", 0x39: "CODECOPY", 0x3A: "GASPRICE",
    0x3B: "EXTCODESIZE", 0x3C: "EXTCODECOPY", 0x3D: "RETURNDATASIZE", 0x3E: "RETURNDATACOPY", 0x3F: "EXTCODEHASH",
    0x40: "BLOCKHASH", 0x41: "COINBASE", 0x42: "TIMESTAMP", 0x43: "NUMBER", 0x44: "PREVRANDAO", 0x45: "GASLIMIT",
    0x46: "CHAINID", 0x47: "SELFBALANCE", 0x48: "BASEFEE", 0x49: "BLOBHASH", 0x4A: "BLOBBASEFEE",
    0x50: "POP", 0x51: "MLOAD", 0x52: "MSTORE", 0x53: "MSTORE8", 0x54: "SLOAD", 0x55: "SSTORE", 0x56: "JUMP",
    0x57: "JUMPI", 0x58: "PC", 0x59: "MSIZE", 0x5A: "GAS", 0x5B: "JUMPDEST", 0x5C: "TLOAD", 0x5D: "TSTORE",
    0x5E: "MCOPY", 0x5F: "PUSH0",
    0xF0: "CREATE", 0xF1: "CALL", 0xF2: "CALLCODE", 0xF3: "RETURN", 0xF4: "DELEGATECALL", 0xF5: "CREATE2",
    0xFA: "STATICCALL", 0xFD: "REVERT", 0xFE: "INVALID", 0xFF: "SELFDESTRUCT",
]
