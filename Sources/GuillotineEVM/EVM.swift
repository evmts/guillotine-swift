import CEvmDeps

/// Why a frame stopped running.
enum Exit: UInt8 {
    /// STOP, SELFDESTRUCT or running off the end of the code: success with no output.
    case stop
    /// RETURN: success with output.
    case ret
    /// REVERT: state is rolled back, remaining gas is returned.
    case revert
    /// Exceptional halt: state is rolled back and all gas is consumed.
    case error
    /// Suspended on a CALL or CREATE: the child frame at `depth + 1` is ready to run.
    case call
    /// A Tier 0 frame proved hot at a backward jump: continue it on Tier 1 at `pc`.
    case promote
    /// An on-stack-replaced Tier 1 frame reached a cold block: continue it on Tier 0 at `pc`.
    case demote
}

/// One call frame. Plain data only: the interpreter loop reads and writes it through a raw
/// pointer, so nothing in the hot path is reference counted.
struct Frame {
    var codePtr: UnsafeMutablePointer<UInt8>
    var codeLen: Int
    /// Keeps the code alive while the frame exists.
    var code: Unmanaged<Code>?
    var pc: Int
    var gas: Int64
    /// Stack slab owned by this depth (allocated on first use and reused).
    var stackBase: UnsafeMutablePointer<UInt256>?
    /// One past the top of the stack.
    var sp: UnsafeMutablePointer<UInt256>
    /// Memory slab owned by this depth (allocated on first use and reused).
    var mem: UnsafeMutablePointer<UInt8>?
    /// Active memory size in bytes, always a multiple of 32.
    var memSize: Int
    var memCap: Int
    var input: UnsafePointer<UInt8>?
    var inputLen: Int
    /// Return data of the most recent call made by this frame.
    var ret: UnsafePointer<UInt8>?
    var retLen: Int
    /// Scratch buffer that holds precompile output for `ret` (owned by this depth).
    var retBuf: UnsafeMutablePointer<UInt8>?
    var retCap: Int
    var address: Address
    /// State index of `address`, the storage and balance context.
    var addressIndex: Int
    var caller: Address
    var value: UInt256
    var isStatic: Bool
    var isCreate: Bool
    var depth: Int
    /// Memory range of the RETURN or REVERT output.
    var outOffset: Int
    var outSize: Int
    /// State checkpoint taken when the frame was entered.
    var snapshot: Snapshot
    /// Where the caller wants the output copied.
    var parentOutOffset: Int
    var parentOutSize: Int
    /// JUMPDEST bitmap of the code, nil until the first jump builds it (Tier 0).
    var jumpdests: UnsafeMutablePointer<UInt64>?
    /// Tier 1 only: the schedule being run (retained) and the item to resume at.
    var schedule: Unmanaged<Schedule>?
    var ip: UnsafeMutablePointer<DispatchItem>?
    /// True when the frame entered Tier 1 by on-stack replacement of a hot loop.
    var osr: Bool
    /// Backward jumps this frame has taken on Tier 0.
    var backJumps: Int

    static func empty() -> Frame {
        let nowhere = UnsafeMutablePointer<UInt256>(bitPattern: 16)!
        let nocode = UnsafeMutablePointer<UInt8>(bitPattern: 16)!
        return Frame(
            codePtr: nocode, codeLen: 0, code: nil, pc: 0, gas: 0, stackBase: nil, sp: nowhere,
            mem: nil, memSize: 0, memCap: 0, input: nil, inputLen: 0, ret: nil, retLen: 0,
            retBuf: nil, retCap: 0, address: .zero, addressIndex: 0, caller: .zero, value: .zero,
            isStatic: false, isCreate: false, depth: 0, outOffset: 0, outSize: 0,
            snapshot: Snapshot(journal: 0, logs: 0, logData: 0, refund: 0),
            parentOutOffset: 0, parentOutSize: 0, jumpdests: nil, schedule: nil, ip: nil, osr: false, backJumps: 0)
    }
}

public struct BlockContext: Sendable {
    public var number: UInt64 = 0
    public var timestamp: UInt64 = 0
    public var coinbase = Address.zero
    public var gasLimit: UInt64 = 0
    public var baseFee = UInt256.zero
    /// DIFFICULTY before Paris, PREVRANDAO from Paris.
    public var prevrandao = UInt256.zero
    public var chainId = UInt256.one
    public var blobBaseFee = UInt256.zero

    public init() {}
}

/// Which interpreter tier runs contract code.
public enum TierPolicy: Sendable {
    /// Tier 0 only: raw bytecode, per-opcode gas and stack checks.
    case baseline
    /// Tier 1 for all code.
    case fused
    /// Tier 0 first; Tier 1 once the code is hot (entered often, or looping).
    case adaptive
}

/// A single-threaded EVM over an in-memory journaled state.
public final class EVM {
    public let fork: Fork
    public let state: State
    public var block = BlockContext()
    public var tierPolicy = TierPolicy.adaptive
    /// Number of frames a contract runs on Tier 0 before `adaptive` starts its frames on Tier 1.
    public var hotThreshold: UInt32 = 64

    // Transaction context.
    var origin = Address.zero
    var gasPrice = UInt256.zero
    var blobHashes: [UInt256] = []

    /// Shared per-fork opcode table (never freed).
    let opTable: UnsafeMutablePointer<OpInfo>
    /// Net stack effect (pushes - pops) per opcode, for Tier 1 block analysis.
    let deltaTable: UnsafeMutablePointer<Int8>
    let frames: UnsafeMutablePointer<Frame>
    static let frameCapacity = Gas.callDepthLimit + 2
    /// Frames `0..<framesReady` are initialized; deeper ones are set up on first use.
    var framesReady = 0

    // Fork switches, read on slow paths.
    let isTangerine: Bool
    let isSpurious: Bool
    let isBerlin: Bool
    let isLondon: Bool
    let isShanghai: Bool
    let isCancun: Bool
    let isPrague: Bool
    let maxPrecompile: UInt64
    let hasP256: Bool
    let expByteGas: Int64

    /// Compiler scratch space, reused by every Tier 1 compilation.
    var scratch: UnsafeMutablePointer<DispatchItem>?
    var scratchCapacity = 0
    var scratchMarks: ContiguousArray<(Int32, Int32)> = []
    /// Backward jumps a Tier 0 frame takes before `adaptive` moves it to Tier 1 mid-run.
    public var osrBackJumps = 64
    /// Arrivals at an uncompiled block that an on-stack-replaced frame runs on Tier 0 before
    /// the block is compiled.
    public var coldArrivals = 1

    /// Tier 1 blocks compiled and JUMPDEST validations that had to decode bytecode, since creation.
    public internal(set) var compiledBlocks: UInt64 = 0
    public internal(set) var jumpdestProofs: UInt64 = 0
    /// Receives steps and counters from `transactProbed` and `simulateProbed` only.
    public var probe: ExecutionProbe?

    /// Output of the last transaction (valid until the next one).
    var outputBuf: UnsafeMutablePointer<UInt8>?
    var outputCap = 0
    var outputLen = 0

    public init(fork: Fork, state: State = State()) {
        self.fork = fork
        self.state = state
        let tables = ForkTables.shared[Int(fork.rawValue)]
        opTable = tables.ops
        deltaTable = tables.deltas
        frames = UnsafeMutablePointer<Frame>.allocate(capacity: EVM.frameCapacity)
        isTangerine = fork >= .tangerineWhistle
        isSpurious = fork >= .spuriousDragon
        isBerlin = fork >= .berlin
        isLondon = fork >= .london
        isShanghai = fork >= .shanghai
        isCancun = fork >= .cancun
        isPrague = fork >= .prague
        hasP256 = fork >= .osaka
        expByteGas = fork >= .spuriousDragon ? 50 : 10
        if fork >= .prague {
            maxPrecompile = 0x11
        } else if fork >= .cancun {
            maxPrecompile = 0x0A
        } else if fork >= .istanbul {
            maxPrecompile = 9
        } else if fork >= .byzantium {
            maxPrecompile = 8
        } else {
            maxPrecompile = 4
        }
    }

    deinit {
        var i = 0
        while i < framesReady {
            if let stack = frames[i].stackBase { (stack - 1).deallocate() }
            frames[i].mem?.deallocate()
            frames[i].retBuf?.deallocate()
            i += 1
        }
        frames.deallocate()
        outputBuf?.deallocate()
        scratch?.deallocate()
    }

    /// The precompile number at `address` under this fork, or 0.
    @inline(__always)
    func precompileID(_ address: Address) -> UInt32 {
        let v = address.smallValue
        if v == 0 { return 0 }
        if v <= maxPrecompile { return UInt32(v) }
        if v == 0x100 && hasP256 { return 0x100 }
        return 0
    }

    /// Marks `index` warm (EIP-2929). Returns true when the access was cold. Precompiles are always warm.
    @inline(__always)
    func accessIsCold(_ index: Int, _ address: Address) -> Bool {
        if state.isWarm(index) { return false }
        if precompileID(address) != 0 { return false }
        return state.warm(index)
    }

    // MARK: Memory

    @inline(__always)
    static func memoryCost(_ words: Int) -> Int64 {
        let w = Int64(words)
        return 3 &* w &+ (w &* w) >> 9
    }

    /// Makes `[offset, offset + size)` addressable and charges the expansion.
    /// Returns the remaining gas, negative when out of gas or when the range is beyond any payable size.
    @inline(__always)
    func expandMemory(_ f: UnsafeMutablePointer<Frame>, _ offset: UInt256, _ size: UInt256, _ gas: Int64) -> Int64 {
        if size.isZero { return gas }
        if !offset.fitsUInt64 || !size.fitsUInt64 || offset.w0 > 0xFFFF_FFFF || size.w0 > 0xFFFF_FFFF { return -1 }
        let end = Int(offset.w0) &+ Int(size.w0)
        if end <= f.pointee.memSize { return gas }
        return growMemory(f, end, gas)
    }

    /// Same as `expandMemory` for a fixed nonzero `size`.
    @inline(__always)
    func expandMemory(_ f: UnsafeMutablePointer<Frame>, _ offset: UInt256, fixed size: Int, _ gas: Int64) -> Int64 {
        if !offset.fitsUInt64 || offset.w0 > 0xFFFF_FFFF { return -1 }
        let end = Int(offset.w0) &+ size
        if end <= f.pointee.memSize { return gas }
        return growMemory(f, end, gas)
    }

    @inline(never)
    func growMemory(_ f: UnsafeMutablePointer<Frame>, _ end: Int, _ gas: Int64) -> Int64 {
        let oldSize = f.pointee.memSize
        let newWords = (end + 31) >> 5
        let left = gas - (EVM.memoryCost(newWords) - EVM.memoryCost(oldSize >> 5))
        if left < 0 { return left }
        let newSize = newWords << 5
        if newSize > f.pointee.memCap {
            var cap = Swift.max(f.pointee.memCap * 2, 4096)
            while cap < newSize { cap *= 2 }
            let fresh = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
            if let old = f.pointee.mem {
                if oldSize > 0 { fresh.update(from: old, count: oldSize) }
                old.deallocate()
            }
            f.pointee.mem = fresh
            f.pointee.memCap = cap
        }
        (f.pointee.mem! + oldSize).update(repeating: 0, count: newSize - oldSize)
        f.pointee.memSize = newSize
        return left
    }

    // MARK: Frames

    /// Prepares the frame at `depth` to run `code` from the start with an empty stack and memory.
    @inline(__always)
    func enterFrame(_ depth: Int, _ code: Code) -> UnsafeMutablePointer<Frame> {
        let f = frames + depth
        if depth >= framesReady { prepareFrame(depth) }
        f.pointee.code = Unmanaged.passRetained(code)
        f.pointee.codePtr = code.ptr
        f.pointee.codeLen = code.count
        f.pointee.pc = 0
        f.pointee.sp = f.pointee.stackBase!
        f.pointee.memSize = 0
        f.pointee.ret = nil
        f.pointee.retLen = 0
        f.pointee.depth = depth
        f.pointee.outOffset = 0
        f.pointee.outSize = 0
        f.pointee.jumpdests = code.jumpdests
        f.pointee.schedule = nil
        f.pointee.ip = nil
        f.pointee.osr = false
        f.pointee.backJumps = 0
        return f
    }

    @inline(never)
    func prepareFrame(_ depth: Int) {
        while framesReady <= depth {
            (frames + framesReady).initialize(to: Frame.empty())
            // One slack slot below the base: Tier 1 flushes its cached top word to `sp[-1]` even when the stack is empty.
            let slab = UnsafeMutablePointer<UInt256>.allocate(capacity: Gas.stackLimit + 9)
            slab.initialize(to: .zero)
            frames[framesReady].stackBase = slab + 1
            framesReady += 1
        }
    }

    @inline(__always)
    func leaveFrame(_ f: UnsafeMutablePointer<Frame>) {
        f.pointee.code?.release()
        f.pointee.code = nil
        f.pointee.schedule?.release()
        f.pointee.schedule = nil
    }

    /// Runs the frame at `start` to completion, including every nested call, without native recursion.
    @inline(__always)
    func runFrames<H: ExecHook>(_ start: Int, _: H.Type) -> Exit {
        var depth = start
        while true {
            let f = frames + depth
            let exit = f.pointee.schedule != nil ? H.run1(self, f) : H.run0(self, f)
            if exit == .call {
                depth += 1
                H.frameWillStart(self, frames + depth)
                selectTier(frames + depth)
                H.frameDidStart(self, frames + depth)
                continue
            }
            if exit == .promote {
                H.promoted(self)
                H.slowEnter(self)
                promote(f)
                H.slowLeave(self)
                continue
            }
            if exit == .demote {
                demote(f)
                continue
            }
            H.frameExit(self, f, exit)
            if depth == start { return exit }
            finishChild(f, frames + (depth - 1), exit)
            depth -= 1
        }
    }

    /// Completes a nested call or create: settles state, then hands the result to the parent frame.
    func finishChild(_ child: UnsafeMutablePointer<Frame>, _ parent: UnsafeMutablePointer<Frame>, _ exit: Exit) {
        var exit = exit
        var output: UnsafePointer<UInt8>?
        var outputLen = 0
        if exit == .ret || exit == .revert {
            outputLen = child.pointee.outSize
            if outputLen > 0 { output = UnsafePointer(child.pointee.mem! + child.pointee.outOffset) }
        }
        if child.pointee.isCreate {
            if exit == .stop || exit == .ret {
                if !deployCode(child, output, outputLen) { exit = .error }
            }
            switch exit {
            case .stop, .ret:
                parent.pointee.sp[-1] = child.pointee.address.word
                parent.pointee.ret = nil
                parent.pointee.retLen = 0
                parent.pointee.gas += child.pointee.gas
            case .revert:
                state.revert(to: child.pointee.snapshot)
                parent.pointee.sp[-1] = .zero
                parent.pointee.ret = output
                parent.pointee.retLen = outputLen
                parent.pointee.gas += child.pointee.gas
            default:
                state.revert(to: child.pointee.snapshot)
                parent.pointee.sp[-1] = .zero
                parent.pointee.ret = nil
                parent.pointee.retLen = 0
            }
        } else {
            switch exit {
            case .stop, .ret:
                parent.pointee.sp[-1] = .one
                parent.pointee.gas += child.pointee.gas
            case .revert:
                state.revert(to: child.pointee.snapshot)
                parent.pointee.sp[-1] = .zero
                parent.pointee.gas += child.pointee.gas
            default:
                state.revert(to: child.pointee.snapshot)
                parent.pointee.sp[-1] = .zero
            }
            parent.pointee.ret = output
            parent.pointee.retLen = outputLen
            let n = Swift.min(outputLen, child.pointee.parentOutSize)
            if n > 0 { (parent.pointee.mem! + child.pointee.parentOutOffset).update(from: output!, count: n) }
        }
        leaveFrame(child)
    }

    /// Validates and stores the code a create frame returned, charging the deposit from the frame's gas.
    /// Returns false when the creation fails exceptionally.
    func deployCode(_ f: UnsafeMutablePointer<Frame>, _ output: UnsafePointer<UInt8>?, _ count: Int) -> Bool {
        if isSpurious && count > Gas.maxCodeSize { return false }
        if isLondon && count > 0 && output![0] == 0xEF { return false }
        let cost = Gas.codeDeposit * Int64(count)
        if f.pointee.gas < cost {
            // Frontier keeps the account with empty code and does not charge; later forks fail.
            return fork == .frontier
        }
        f.pointee.gas -= cost
        if count > 0 { state.setCode(f.pointee.addressIndex, Code(start: output, count: count)) }
        return true
    }

    // MARK: Addresses

    /// CREATE address: keccak256(rlp([sender, nonce]))[12:].
    func createAddress(_ sender: Address, _ nonce: UInt64) -> Address {
        var buf = [UInt8](repeating: 0, count: 32)
        var nonceBytes = [UInt8]()
        var n = nonce
        while n > 0 {
            nonceBytes.insert(UInt8(truncatingIfNeeded: n), at: 0)
            n >>= 8
        }
        var payload = 21
        buf[1] = 0x94
        buf.withUnsafeMutableBytes { sender.store($0.baseAddress! + 2) }
        var at = 22
        if nonce == 0 {
            buf[at] = 0x80
            at += 1
            payload += 1
        } else if nonce < 0x80 {
            buf[at] = UInt8(nonce)
            at += 1
            payload += 1
        } else {
            buf[at] = 0x80 + UInt8(nonceBytes.count)
            at += 1
            for b in nonceBytes {
                buf[at] = b
                at += 1
            }
            payload += 1 + nonceBytes.count
        }
        buf[0] = 0xC0 + UInt8(payload)
        let hash = buf.withUnsafeBufferPointer { keccak256($0.baseAddress, at) }
        return Address(word: hash)
    }

    /// CREATE2 address: keccak256(0xff ++ sender ++ salt ++ keccak256(initcode))[12:].
    func create2Address(_ sender: Address, _ salt: UInt256, _ initcodeHash: UInt256) -> Address {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 85) { buf in
            let p = UnsafeMutableRawPointer(buf.baseAddress!)
            buf[0] = 0xFF
            sender.store(p + 1)
            salt.storeBigEndian(p + 21)
            initcodeHash.storeBigEndian(p + 53)
            return Address(word: keccak256(buf.baseAddress, 85))
        }
    }

    /// BLOCKHASH for the 256 most recent blocks. State tests define the hash of block `n` as
    /// keccak256 of its decimal string (the convention every state-test runner uses).
    func blockHash(_ number: UInt256) -> UInt256 {
        if !number.fitsUInt64 { return .zero }
        let n = number.w0
        if n >= block.number || block.number - n > 256 { return .zero }
        return keccak256(Array(String(n).utf8))
    }
}
