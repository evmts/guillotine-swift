/// Tier 1 handler identifiers: one per plain opcode family plus the fused superinstructions.
enum Op: UInt8 {
    /// Basic-block header: charges the block's static gas and validates its stack bounds.
    case block
    case stop, invalid
    case add, mul, sub, div, sdiv, mod, smod, addmod, mulmod, exp, signextend
    case lt, gt, slt, sgt, eq, iszero, and, or, xor, not, byte, shl, shr, sar, clz
    case keccak
    case address, balance, origin, caller, callvalue, calldataload, calldatasize, calldatacopy
    case codesize, codecopy, gasprice, extcodesize, extcodecopy, returndatasize, returndatacopy, extcodehash
    case blockhash, coinbase, timestamp, number, prevrandao, gaslimit, chainid, selfbalance, basefee
    case blobhash, blobbasefee
    case pop, mload, mstore, mstore8, sload, sstore, jump, jumpi, msize, gas, tload, tstore, mcopy, push0
    /// PUSH of a value that fits in 64 bits (inline immediate); also PC.
    case pushSmall
    /// PUSH of a wider value: the 32-byte constant occupies the next two schedule slots.
    case pushBig
    case dup, swap, log
    /// Two small PUSHes: `imm` then `b`.
    case push2
    /// DUPa DUPb and SWAPa SWAPb: `a` and `b` are the two indices.
    case dupDup, swapSwap
    /// SWAPn POP: `a` is n.
    case swapPop
    case create, create2, call, callcode, delegatecall, staticcall, ret, revert, selfdestruct

    // Static jump resolution. `imm` holds the target program counter until the first taken
    // jump links it (`a` becomes 1 and `imm` the address of the target block header).
    /// PUSH+JUMP.
    case jumpStatic
    /// PUSH+JUMPI.
    case jumpiStatic
    /// PUSH+JUMPI to a destination that cannot be a JUMPDEST: halts when the condition is nonzero.
    case jumpiInvalid
    /// Falls through into a block that was compiled earlier: `imm` is its header address.
    case goto
    /// Fall-through of a JUMPI that has not run yet: `imm` is its program counter. The first
    /// execution compiles the block, in place when the stub is still the schedule's last item.
    case fall

    // PUSH+OP with a 64-bit immediate.
    case addImm, subImm, mulImm, divImm, andImm, orImm, xorImm, shlImm, shrImm
    // PUSH+OP with a 256-bit operand in the next two schedule slots.
    case addBig, subBig, mulBig, divBig, andBig, orBig, xorBig
    /// PUSH20 0xff..ff + AND: address mask.
    case andMask160

    // Compare-and-branch: OP + PUSH + JUMPI, linked like the static jumps.
    case iszeroJumpi, eqJumpi, ltJumpi, gtJumpi

    /// DUPn ISZERO PUSH JUMPI and DUPn PUSH JUMPI: `b` is n; linked like the static jumps.
    case dupIszeroJumpi, dupJumpi, dupPairLtJumpi
    case dup2Mstore
    case swap1Sub, swap1Div
    /// PUSH SWAP1 SUB: the top word minus the immediate.
    case subTopImm
    /// PUSH SWAP1 DIV and PUSH SWAP1 MOD by a constant that is not zero or a power of two:
    /// `imm` is the reciprocal, `b` the shift and the next slot's `imm` the normalized divisor.
    case divTopImm, modTopImm
    // DUPn + OP: `a` is n.
    case dupAdd, dupSub, dupMul, dupLt, dupGt, dupEq, dupAnd
    /// Consecutive POPs: `imm` is the count.
    case popN
    /// PUSH+MLOAD and PUSH+MSTORE with a constant offset.
    case mloadImm, mstoreImm
    case dupSwapMul, dupSwapAdd, dup2PairAdd
    case dupAddLoad, loadSar, sarImm
}

/// One 16-byte entry of the dispatch schedule.
struct DispatchItem {
    var op: Op
    /// Small operand: DUP/SWAP index, LOG topic count, a jump's linked flag, or a block's minimum stack height.
    var a: UInt16
    /// A block's static gas, or a second small operand.
    var b: UInt32
    /// Inline immediate, jump target, or a block's maximum stack growth.
    var imm: UInt64
}

/// The Tier 1 form of a contract: dispatch items with basic-block gas and stack batching,
/// resolved static jumps and fused superinstructions.
///
/// The schedule is built lazily, one unit of straight-line code at a time, the first time
/// execution reaches it. Items live in arena chunks that never move, so jumps link by address.
final class Schedule {
    let fork: Fork
    private var chunks: [UnsafeMutablePointer<DispatchItem>] = []
    private var chunkUsed = 0
    private var chunkCapacity = 0
    // Open-addressing map from the program counter of a block entry to its header item. A key
    // with a nil value is a block that execution reached but that is not compiled yet; `hits`
    // counts those arrivals.
    private var keys: UnsafeMutablePointer<Int32>
    private var values: UnsafeMutablePointer<UnsafeMutablePointer<DispatchItem>?>
    private var hits: UnsafeMutablePointer<UInt8>
    private var mask: Int
    private var used = 0
    /// Number of dispatch items compiled so far.
    private(set) var itemCount = 0

    init(fork: Fork) {
        self.fork = fork
        mask = 63
        keys = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
        keys.initialize(repeating: -1, count: 64)
        values = UnsafeMutablePointer<UnsafeMutablePointer<DispatchItem>?>.allocate(capacity: 64)
        values.initialize(repeating: nil, count: 64)
        hits = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        hits.initialize(repeating: 0, count: 64)
    }

    deinit {
        for chunk in chunks { chunk.deallocate() }
        keys.deallocate()
        values.deallocate()
        hits.deallocate()
    }

    @inline(__always)
    private func slot(_ pc: Int) -> Int {
        Int(truncatingIfNeeded: (UInt64(truncatingIfNeeded: pc) &* 0x9E37_79B9_7F4A_7C15) >> 40) & mask
    }

    /// The header item of the block compiled for `pc`, or nil.
    @inline(__always)
    func lookup(_ pc: Int) -> UnsafeMutablePointer<DispatchItem>? {
        var i = slot(pc)
        while true {
            let key = keys[i]
            if key == Int32(truncatingIfNeeded: pc) { return values[i] }
            if key < 0 { return nil }
            i = (i &+ 1) & mask
        }
    }

    /// Position of `pc` in the table, claiming an empty position when it is absent.
    private func position(_ pc: Int) -> Int {
        if (used + 1) * 2 > mask + 1 { grow() }
        var i = slot(pc)
        while keys[i] >= 0 && keys[i] != Int32(pc) { i = (i &+ 1) & mask }
        if keys[i] < 0 {
            used += 1
            keys[i] = Int32(pc)
        }
        return i
    }

    func insert(_ pc: Int, _ entry: UnsafeMutablePointer<DispatchItem>) {
        // `position` may reallocate the table, so resolve it before touching `values`.
        let i = position(pc)
        values[i] = entry
    }

    /// Counts an arrival at the uncompiled block `pc` and returns the count so far (saturating).
    func arrive(_ pc: Int) -> Int {
        let i = position(pc)
        if hits[i] < 255 { hits[i] += 1 }
        return Int(hits[i])
    }

    private func grow() {
        let oldKeys = keys
        let oldValues = values
        let oldHits = hits
        let oldCapacity = mask + 1
        let capacity = oldCapacity * 2
        mask = capacity - 1
        keys = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
        keys.initialize(repeating: -1, count: capacity)
        values = UnsafeMutablePointer<UnsafeMutablePointer<DispatchItem>?>.allocate(capacity: capacity)
        values.initialize(repeating: nil, count: capacity)
        hits = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        hits.initialize(repeating: 0, count: capacity)
        for j in 0..<oldCapacity where oldKeys[j] >= 0 {
            var i = slot(Int(oldKeys[j]))
            while keys[i] >= 0 { i = (i &+ 1) & mask }
            keys[i] = oldKeys[j]
            values[i] = oldValues[j]
            hits[i] = oldHits[j]
        }
        oldKeys.deallocate()
        oldValues.deallocate()
        oldHits.deallocate()
    }

    /// Extends the schedule by `count` items when `item` is its last item and the chunk has
    /// room, so a unit can be written over `item`. Returns false (and changes nothing) otherwise.
    func extendsTail(_ item: UnsafeMutablePointer<DispatchItem>, by count: Int) -> Bool {
        guard let chunk = chunks.last, item + 1 == chunk + chunkUsed, chunkUsed + count <= chunkCapacity else { return false }
        chunkUsed += count
        itemCount += count
        return true
    }

    /// Room for `count` contiguous items at a stable address.
    func allocate(_ count: Int) -> UnsafeMutablePointer<DispatchItem> {
        if chunkUsed + count > chunkCapacity {
            chunkCapacity = Swift.max(count, 1024)
            chunkUsed = 0
            chunks.append(UnsafeMutablePointer<DispatchItem>.allocate(capacity: chunkCapacity))
        }
        let at = chunks[chunks.count - 1] + chunkUsed
        chunkUsed += count
        itemCount += count
        return at
    }
}

/// Builds one compilation unit in a scratch buffer, tracking the open block's gas and stack bounds.
struct Emitter {
    var items: UnsafeMutablePointer<DispatchItem>?
    var capacity: Int
    let ops: UnsafeMutablePointer<OpInfo>
    let deltas: UnsafeMutablePointer<Int8>
    var n = 0
    /// Offset of the open block's header, -1 when no block is open.
    var blockItem = -1
    var blockGas: UInt64 = 0
    var delta = 0
    var need = 0
    var grow = 0

    init(items: UnsafeMutablePointer<DispatchItem>?, capacity: Int, ops: UnsafeMutablePointer<OpInfo>, deltas: UnsafeMutablePointer<Int8>) {
        self.items = items
        self.capacity = capacity
        self.ops = ops
        self.deltas = deltas
    }

    @inline(never)
    private mutating func growBuffer() {
        let larger = Swift.max(capacity * 2, 256)
        let fresh = UnsafeMutablePointer<DispatchItem>.allocate(capacity: larger)
        if let old = items {
            UnsafeMutableRawPointer(fresh).copyMemory(from: old, byteCount: n * MemoryLayout<DispatchItem>.stride)
            old.deallocate()
        }
        items = fresh
        capacity = larger
    }

    @inline(__always)
    mutating func emit(_ op: Op, a: Int = 0, b: Int = 0, imm: UInt64 = 0) {
        if n + 3 > capacity { growBuffer() }
        items.unsafelyUnwrapped[n] = DispatchItem(op: op, a: UInt16(truncatingIfNeeded: a), b: UInt32(truncatingIfNeeded: b), imm: imm)
        n += 1
    }

    /// Writes a 256-bit constant into the next two slots (room is reserved by `emit`).
    @inline(__always)
    mutating func emitWord(_ value: UInt256) {
        UnsafeMutableRawPointer(items.unsafelyUnwrapped + n).storeBytes(of: value, as: UInt256.self)
        n += 2
    }

    @inline(__always)
    mutating func closeBlock() {
        if blockItem >= 0 {
            let header = items.unsafelyUnwrapped + blockItem
            header.pointee.b = UInt32(truncatingIfNeeded: blockGas)
            // Oversized initcode can require more than UInt16.max stack words.
            header.pointee.a = UInt16(min(need, Gas.stackLimit + 1))
            header.pointee.imm = UInt64(grow)
            blockItem = -1
        }
    }

    @inline(__always)
    mutating func openBlock() {
        blockItem = n
        emit(.block)
        blockGas = 0
        delta = 0
        need = 0
        grow = 0
    }

    /// Adds one opcode's static gas and stack effect to the open block (opening one if needed).
    @inline(__always)
    mutating func account(_ opcode: UInt8) {
        if blockItem < 0 { openBlock() }
        let info = ops[Int(opcode)]
        blockGas += UInt64(info.gas)
        need = Swift.max(need, Int(info.minStack) - delta)
        delta += Int(deltas[Int(opcode)])
        grow = Swift.max(grow, delta)
    }

    @inline(__always)
    func defined(_ opcode: UInt8) -> Bool { ops[Int(opcode)].minStack <= 1024 }
}

extension EVM {
    /// The plain Tier 1 handler of an opcode. PUSH, DUP, SWAP, LOG and PC are handled by the analyzer.
    static func plainOp(_ opcode: UInt8) -> Op {
        switch opcode {
        case 0x00: return .stop
        case 0x01: return .add
        case 0x02: return .mul
        case 0x03: return .sub
        case 0x04: return .div
        case 0x05: return .sdiv
        case 0x06: return .mod
        case 0x07: return .smod
        case 0x08: return .addmod
        case 0x09: return .mulmod
        case 0x0A: return .exp
        case 0x0B: return .signextend
        case 0x10: return .lt
        case 0x11: return .gt
        case 0x12: return .slt
        case 0x13: return .sgt
        case 0x14: return .eq
        case 0x15: return .iszero
        case 0x16: return .and
        case 0x17: return .or
        case 0x18: return .xor
        case 0x19: return .not
        case 0x1A: return .byte
        case 0x1B: return .shl
        case 0x1C: return .shr
        case 0x1D: return .sar
        case 0x1E: return .clz
        case 0x20: return .keccak
        case 0x30: return .address
        case 0x31: return .balance
        case 0x32: return .origin
        case 0x33: return .caller
        case 0x34: return .callvalue
        case 0x35: return .calldataload
        case 0x36: return .calldatasize
        case 0x37: return .calldatacopy
        case 0x38: return .codesize
        case 0x39: return .codecopy
        case 0x3A: return .gasprice
        case 0x3B: return .extcodesize
        case 0x3C: return .extcodecopy
        case 0x3D: return .returndatasize
        case 0x3E: return .returndatacopy
        case 0x3F: return .extcodehash
        case 0x40: return .blockhash
        case 0x41: return .coinbase
        case 0x42: return .timestamp
        case 0x43: return .number
        case 0x44: return .prevrandao
        case 0x45: return .gaslimit
        case 0x46: return .chainid
        case 0x47: return .selfbalance
        case 0x48: return .basefee
        case 0x49: return .blobhash
        case 0x4A: return .blobbasefee
        case 0x50: return .pop
        case 0x51: return .mload
        case 0x52: return .mstore
        case 0x53: return .mstore8
        case 0x54: return .sload
        case 0x55: return .sstore
        case 0x56: return .jump
        case 0x57: return .jumpi
        case 0x59: return .msize
        case 0x5A: return .gas
        case 0x5C: return .tload
        case 0x5D: return .tstore
        case 0x5E: return .mcopy
        case 0x5F: return .push0
        case 0xF0: return .create
        case 0xF1: return .call
        case 0xF2: return .callcode
        case 0xF3: return .ret
        case 0xF4: return .delegatecall
        case 0xF5: return .create2
        case 0xFA: return .staticcall
        case 0xFD: return .revert
        case 0xFF: return .selfdestruct
        default: return .invalid
        }
    }

    /// Single-pass compiler for one unit of code starting at `start` (offset 0, a validated
    /// JUMPDEST, or the fall-through of a JUMPI). Returns the header item of the unit's first block.
    ///
    /// A basic block starts at `start`, at every JUMPDEST, and after every opcode that observes
    /// the gas counter (GAS, SSTORE, the CALL and CREATE families), so the counter is exact
    /// wherever it is read. The unit ends at the first JUMPI (its fall-through is compiled when
    /// execution first gets there), at a terminator (JUMP, STOP, RETURN, REVERT, SELFDESTRUCT,
    /// an undefined opcode), at a JUMPDEST that is already compiled, or at the end of the code.
    /// Only code that executes is ever compiled.
    ///
    /// `stub` is the `.fall` item this unit continues, if any. When the stub is still the last
    /// item of the schedule the unit is written over it, so the fall-through costs no jump.
    @inline(never)
    func compile(
        _ code: Code, _ schedule: Schedule, from start: Int, replacing stub: UnsafeMutablePointer<DispatchItem>? = nil
    ) -> UnsafeMutablePointer<DispatchItem> {
        let bytes = code.ptr
        let count = code.count
        var e = Emitter(items: scratch, capacity: scratchCapacity, ops: opTable, deltas: deltaTable)
        // JUMPDESTs passed inside the unit: (pc, item offset). The unit start is implicit.
        var marks = 0

        @inline(__always) func pushValue(_ pc: Int, _ length: Int) -> UInt256 {
            UInt256(bigEndian: UnsafeRawPointer(bytes + pc + 1)).shiftedRight((32 - length) << 3)
        }
        /// Cheap necessary condition for a jump target; the exact check runs when the jump links.
        @inline(__always) func plausibleTarget(_ value: UInt256) -> Bool {
            value.fitsUInt64 && value.w0 < UInt64(count) && bytes[Int(value.w0)] == 0x5B
        }
        /// PUSH1..PUSH32 at `at` followed by JUMPI with a plausible destination: the destination, else nil.
        @inline(__always) func branchTarget(_ at: Int) -> (target: UInt64, length: Int)? {
            let p = bytes[at]
            if p < 0x60 || p > 0x7F { return nil }
            let length = Int(p) - 0x5F
            let target = pushValue(at, length)
            if bytes[at + 1 + length] != 0x57 || !plausibleTarget(target) { return nil }
            return (target.w0, length)
        }
        /// True when the DUP at `at` fuses with the opcodes after it.
        func dupFuses(_ at: Int) -> Bool {
            let follower = bytes[at + 1]
            switch follower {
            case 0x01, 0x02, 0x03, 0x10, 0x11, 0x14, 0x16: return true
            case 0x52: return bytes[at] == 0x81
            case 0x15: return branchTarget(at + 2) != nil
            default: return branchTarget(at + 1) != nil
            }
        }
        /// True when the SWAP at `at` fuses with the opcode after it.
        func swapFuses(_ at: Int) -> Bool {
            let follower = bytes[at + 1]
            if follower == 0x50 { return true }
            if bytes[at] != 0x90 { return false }
            switch follower {
            case 0x01, 0x02, 0x03, 0x04, 0x10, 0x11, 0x14, 0x16, 0x17, 0x18: return true
            default: return false
            }
        }

        var pc = start
        e.openBlock()
        if pc < count && bytes[pc] == 0x5B {
            e.account(0x5B)
            pc += 1
        }
        // Set when the unit ended in a terminator or a link; otherwise the code ran out.
        var done = false
        unit: while pc < count {
            let opcode = bytes[pc]
            if opcode == 0x5B {
                e.closeBlock()
                if let existing = schedule.lookup(pc) {
                    e.emit(.goto, imm: UInt64(UInt(bitPattern: existing)))
                    done = true
                    break unit
                }
                e.openBlock()
                if marks == 0 { scratchMarks.removeAll(keepingCapacity: true) }
                scratchMarks.append((Int32(pc), Int32(e.blockItem)))
                marks += 1
                e.account(0x5B)
                pc += 1
                continue
            }
            // Keep a block's static gas within the 32-bit field of its header.
            if e.blockItem >= 0 && e.blockGas > 1 << 30 { e.closeBlock() }
            if !e.defined(opcode) {
                if e.blockItem < 0 { e.openBlock() }
                e.emit(.invalid)
                e.closeBlock()
                done = true
                break unit
            }
            let pushLen = opcode >= 0x60 && opcode <= 0x7F ? Int(opcode) - 0x5F : 0

            if opcode == 0x51 && bytes[pc + 1] == 0x60 && bytes[pc + 3] == 0x1D && e.defined(0x1D) {
                e.account(opcode)
                e.account(0x60)
                e.account(0x1D)
                e.emit(.loadSar, imm: UInt64(bytes[pc + 2]))
                pc += 4
                continue
            }
            // PUSH0..PUSH32 and PC: constant pushes, fused with the consumer when possible.
            if opcode == 0x5F || pushLen > 0 || opcode == 0x58 {
                let value = opcode == 0x58 ? UInt256(UInt64(pc)) : (opcode == 0x5F ? UInt256.zero : pushValue(pc, pushLen))
                let next = pc + 1 + pushLen
                let follower = bytes[next]
                let small = value.fitsUInt64
                if follower == 0x56 {
                    e.account(opcode)
                    e.account(follower)
                    if plausibleTarget(value) {
                        e.emit(.jumpStatic, imm: value.w0)
                    } else {
                        e.emit(.invalid)
                    }
                    e.closeBlock()
                    done = true
                    break unit
                }
                if follower == 0x57 {
                    e.account(opcode)
                    e.account(follower)
                    if plausibleTarget(value) {
                        e.emit(.jumpiStatic, imm: value.w0)
                    } else {
                        e.emit(.jumpiInvalid)
                    }
                    e.closeBlock()
                    e.emit(.fall, imm: UInt64(next + 1))
                    done = true
                    break unit
                }
                var fused: Op?
                switch follower {
                case 0x01: fused = small ? .addImm : .addBig
                case 0x03: fused = small ? .subImm : .subBig
                case 0x02: fused = small ? .mulImm : .mulBig
                case 0x04: fused = small ? .divImm : .divBig
                case 0x16:
                    if small {
                        fused = .andImm
                    } else if value == UInt256(.max, .max, 0xFFFF_FFFF, 0) {
                        fused = .andMask160
                    } else {
                        fused = .andBig
                    }
                case 0x17: fused = small ? .orImm : .orBig
                case 0x18: fused = small ? .xorImm : .xorBig
                case 0x1B: fused = small && value.w0 < 256 && e.defined(follower) ? .shlImm : nil
                case 0x1D: fused = small && value.w0 < 256 && e.defined(follower) ? .sarImm : nil
                case 0x1C: fused = small && value.w0 < 256 && e.defined(follower) ? .shrImm : nil
                case 0x51: fused = small && value.w0 < 0x1_0000_0000 ? .mloadImm : nil
                case 0x52: fused = small && value.w0 < 0x1_0000_0000 ? .mstoreImm : nil
                default: fused = nil
                }
                if let fused {
                    e.account(opcode)
                    e.account(follower)
                    let wide = fused == .addBig || fused == .subBig || fused == .mulBig || fused == .divBig
                        || fused == .andBig || fused == .orBig || fused == .xorBig
                    if wide {
                        e.emit(fused)
                        e.emitWord(value)
                    } else {
                        e.emit(fused, imm: value.w0)
                    }
                    pc = next + 1
                    continue
                }
                if small && follower == 0x90 && (bytes[next + 1] == 0x03 || bytes[next + 1] == 0x04 || bytes[next + 1] == 0x06) {
                    let consumer = bytes[next + 1]
                    e.account(opcode)
                    e.account(0x90)
                    e.account(consumer)
                    let d = value.w0
                    if consumer == 0x03 {
                        e.emit(.subTopImm, imm: d)
                    } else if d & (d &- 1) == 0 {
                        // Zero yields zero; a power of two 2^k divides by a shift or reduces by a mask.
                        let k = d.trailingZeroBitCount
                        if consumer == 0x04 {
                            e.emit(d == 0 ? .andImm : .shrImm, imm: d == 0 ? 0 : UInt64(k))
                        } else {
                            e.emit(.andImm, imm: d == 0 ? 0 : d &- 1)
                        }
                    } else {
                        let divisor = LimbDivisor(d)
                        e.emit(consumer == 0x04 ? .divTopImm : .modTopImm, b: Int(divisor.shift), imm: divisor.reciprocal)
                        e.emit(.invalid, imm: divisor.normalized)
                    }
                    pc = next + 2
                    continue
                }
                e.account(opcode)
                if small {
                    // Pair with a following small PUSH unless that PUSH fuses with its own consumer.
                    if follower >= 0x5F && follower <= 0x63 && e.defined(follower) {
                        let secondLength = follower == 0x5F ? 0 : Int(follower) - 0x5F
                        let after = bytes[next + 1 + secondLength]
                        let consumed = after == 0x56 || after == 0x57 || after == 0x01 || after == 0x02 || after == 0x03
                            || after == 0x04 || after == 0x16 || after == 0x17 || after == 0x18 || after == 0x1B
                            || after == 0x1C || after == 0x1D || after == 0x51 || after == 0x52 || after == 0x90
                            || (after >= 0x5F && after <= 0x63)
                        if !consumed {
                            let second = follower == 0x5F ? UInt256.zero : pushValue(next, secondLength)
                            e.account(follower)
                            e.emit(.push2, b: Int(second.w0), imm: value.w0)
                            pc = next + 1 + secondLength
                            continue
                        }
                    }
                    e.emit(.pushSmall, imm: value.w0)
                } else {
                    e.emit(.pushBig)
                    e.emitWord(value)
                }
                pc = next
                continue
            }

            // ISZERO/EQ/LT/GT + PUSH + JUMPI.
            if opcode == 0x15 || opcode == 0x14 || opcode == 0x10 || opcode == 0x11 {
                if let branch = branchTarget(pc + 1) {
                    e.account(opcode)
                    e.account(bytes[pc + 1])
                    e.account(0x57)
                    e.emit(opcode == 0x15 ? .iszeroJumpi : opcode == 0x14 ? .eqJumpi : opcode == 0x10 ? .ltJumpi : .gtJumpi, imm: branch.target)
                    e.closeBlock()
                    e.emit(.fall, imm: UInt64(pc + 3 + branch.length))
                    done = true
                    break unit
                }
            }

            // DUPn, fused with what follows.
            if opcode >= 0x80 && opcode <= 0x8F {
                let index = Int(opcode) - 0x7F
                let follower = bytes[pc + 1]
                if follower >= 0x80 && follower <= 0x8F && bytes[pc + 2] == 0x10,
                   let branch = branchTarget(pc + 3) {
                    e.account(opcode)
                    e.account(follower)
                    e.account(0x10)
                    e.account(bytes[pc + 3])
                    e.account(0x57)
                    // a is reserved for linking. The second DUP sees one extra word.
                    e.emit(.dupPairLtJumpi, b: index | ((Int(follower) - 0x80) << 8), imm: branch.target)
                    e.closeBlock()
                    e.emit(.fall, imm: UInt64(pc + 5 + branch.length))
                    done = true
                    break unit
                }
                if index == 1 && follower == 0x91 && (bytes[pc + 2] == 0x02 || bytes[pc + 2] == 0x01) {
                    e.account(opcode)
                    e.account(follower)
                    e.account(bytes[pc + 2])
                    e.emit(bytes[pc + 2] == 0x02 ? .dupSwapMul : .dupSwapAdd)
                    pc += 3
                    continue
                }
                if index == 2 && follower == 0x81 && bytes[pc + 2] == 0x01 {
                    e.account(opcode)
                    e.account(follower)
                    e.account(0x01)
                    e.emit(.dup2PairAdd)
                    pc += 3
                    continue
                }
                if follower == 0x01 && bytes[pc + 2] == 0x51 {
                    e.account(opcode)
                    e.account(follower)
                    e.account(0x51)
                    if bytes[pc + 3] == 0x60 && bytes[pc + 5] == 0x1D && e.defined(0x1D) {
                        e.account(0x60)
                        e.account(0x1D)
                        e.emit(.loadSar, a: index, imm: UInt64(bytes[pc + 4]))
                        pc += 6
                    } else {
                        e.emit(.dupAddLoad, a: index)
                        pc += 3
                    }
                    continue
                }
                if index == 2 && follower == 0x52 {
                    e.account(opcode)
                    e.account(follower)
                    e.emit(.dup2Mstore)
                    pc += 2
                    continue
                }
                if follower == 0x15, let branch = branchTarget(pc + 2) {
                    e.account(opcode)
                    e.account(0x15)
                    e.account(bytes[pc + 2])
                    e.account(0x57)
                    e.emit(.dupIszeroJumpi, b: index, imm: branch.target)
                    e.closeBlock()
                    e.emit(.fall, imm: UInt64(pc + 4 + branch.length))
                    done = true
                    break unit
                }
                if let branch = branchTarget(pc + 1) {
                    e.account(opcode)
                    e.account(bytes[pc + 1])
                    e.account(0x57)
                    e.emit(.dupJumpi, b: index, imm: branch.target)
                    e.closeBlock()
                    e.emit(.fall, imm: UInt64(pc + 3 + branch.length))
                    done = true
                    break unit
                }
                var fused: Op?
                switch follower {
                case 0x01: fused = .dupAdd
                case 0x03: fused = .dupSub
                case 0x02: fused = .dupMul
                case 0x10: fused = .dupLt
                case 0x11: fused = .dupGt
                case 0x14: fused = .dupEq
                case 0x16: fused = .dupAnd
                default: fused = nil
                }
                if let fused {
                    e.account(opcode)
                    e.account(follower)
                    e.emit(fused, a: index)
                    pc += 2
                    continue
                }
                // Two DUPs in a row, unless the second fuses better with its own follower.
                if follower >= 0x80 && follower <= 0x8F && !dupFuses(pc + 1) {
                    e.account(opcode)
                    e.account(follower)
                    e.emit(.dupDup, a: index, b: Int(follower) - 0x7F)
                    pc += 2
                    continue
                }
                e.account(opcode)
                e.emit(.dup, a: index)
                pc += 1
                continue
            }

            // SWAPn, fused with what follows.
            if opcode >= 0x90 && opcode <= 0x9F {
                let index = Int(opcode) - 0x8F
                let follower = bytes[pc + 1]
                if follower == 0x50 {
                    e.account(opcode)
                    e.account(follower)
                    e.emit(.swapPop, a: index)
                    pc += 2
                    continue
                }
                if index == 1 {
                    var fused: Op?
                    switch follower {
                    case 0x01: fused = .add
                    case 0x02: fused = .mul
                    case 0x16: fused = .and
                    case 0x17: fused = .or
                    case 0x18: fused = .xor
                    case 0x14: fused = .eq
                    case 0x10: fused = .gt
                    case 0x11: fused = .lt
                    case 0x03: fused = .swap1Sub
                    case 0x04: fused = .swap1Div
                    default: fused = nil
                    }
                    if let fused {
                        e.account(opcode)
                        e.account(follower)
                        // `a` is unused by these handlers; 1 tells the probe a SWAP1 was fused in.
                        e.emit(fused, a: 1)
                        pc += 2
                        continue
                    }
                }
                // Two SWAPs in a row, unless the second fuses better with its own follower.
                if follower >= 0x90 && follower <= 0x9F && !swapFuses(pc + 1) {
                    e.account(opcode)
                    e.account(follower)
                    e.emit(.swapSwap, a: index, b: Int(follower) - 0x8F)
                    pc += 2
                    continue
                }
                e.account(opcode)
                e.emit(.swap, a: index)
                pc += 1
                continue
            }

            // Runs of POP.
            if opcode == 0x50 {
                var run = 1
                while bytes[pc + run] == 0x50 && run < 16 { run += 1 }
                for _ in 0..<run { e.account(0x50) }
                if run == 1 {
                    e.emit(.pop)
                } else {
                    e.emit(.popN, imm: UInt64(run))
                }
                pc += run
                continue
            }

            if opcode >= 0xA0 && opcode <= 0xA4 {
                e.account(opcode)
                e.emit(.log, a: Int(opcode) - 0xA0)
                pc += 1
                continue
            }

            e.account(opcode)
            e.emit(EVM.plainOp(opcode))
            pc += 1
            switch opcode {
            case 0x00, 0x56, 0xF3, 0xFD, 0xFF:
                e.closeBlock()
                done = true
                break unit
            case 0x57:
                e.closeBlock()
                e.emit(.fall, imm: UInt64(pc))
                done = true
                break unit
            case 0x5A, 0x55, 0xF0, 0xF1, 0xF2, 0xF4, 0xF5, 0xFA:
                e.closeBlock()
            default:
                break
            }
        }
        if !done {
            // Running off the end of the code is a STOP.
            if e.blockItem < 0 { e.openBlock() }
            e.emit(.stop)
            e.closeBlock()
        }
        scratch = e.items
        scratchCapacity = e.capacity

        let n = e.n
        let base: UnsafeMutablePointer<DispatchItem>
        if let stub, schedule.extendsTail(stub, by: n - 1) {
            base = stub
        } else {
            base = schedule.allocate(n)
            stub?.pointee = DispatchItem(op: .goto, a: 0, b: 0, imm: UInt64(UInt(bitPattern: base)))
        }
        // Wide literals are raw bytes, potentially invalid as enum tags.
        UnsafeMutableRawPointer(base).copyMemory(from: e.items.unsafelyUnwrapped, byteCount: n * MemoryLayout<DispatchItem>.stride)
        schedule.insert(start, base)
        if marks > 0 {
            for mark in scratchMarks { schedule.insert(Int(mark.0), base + Int(mark.1)) }
        }
        compiledBlocks &+= UInt64(1 + marks)
        return base
    }

    /// True when an on-stack-replaced frame should leave Tier 1 instead of compiling the block
    /// at `pc`: the frame entered Tier 1 for a hot loop, and this block has not been reached
    /// often enough to be worth compiling. Sets `f.pc` for the Tier 0 resume.
    @inline(__always)
    private func shouldDemote(_ f: UnsafeMutablePointer<Frame>, _ schedule: Schedule, _ pc: Int) -> Bool {
        if !f.pointee.osr || schedule.arrive(pc) > coldArrivals { return false }
        f.pointee.pc = pc
        return true
    }

    /// Compiles (or finds) the fall-through block a `.fall` stub stands for. Returns nil when
    /// the frame should continue on Tier 0 at `f.pc` instead.
    @inline(never)
    func continuation(_ f: UnsafeMutablePointer<Frame>, _ stub: UnsafeMutablePointer<DispatchItem>) -> UnsafeMutablePointer<DispatchItem>? {
        let code = f.pointee.code!.takeUnretainedValue()
        let schedule = f.pointee.schedule!.takeUnretainedValue()
        let pc = Int(stub.pointee.imm)
        if let existing = schedule.lookup(pc) {
            stub.pointee = DispatchItem(op: .goto, a: 0, b: 0, imm: UInt64(UInt(bitPattern: existing)))
            return existing
        }
        if shouldDemote(f, schedule, pc) { return nil }
        return compile(code, schedule, from: pc, replacing: stub)
    }

    /// Resolves jump target `pc` to the address bits of its block header, compiling the unit
    /// on first use. Returns 0 when `pc` is not a valid JUMPDEST and 1 when the frame should
    /// continue on Tier 0 at `f.pc` instead.
    @inline(never)
    func blockEntry(_ f: UnsafeMutablePointer<Frame>, _ pc: Int) -> UInt {
        let code = f.pointee.code!.takeUnretainedValue()
        let schedule = f.pointee.schedule!.takeUnretainedValue()
        if pc >= code.count || code.ptr[pc] != 0x5B { return 0 }
        if let entry = schedule.lookup(pc) { return UInt(bitPattern: entry) }
        if !code.validateJumpdest(pc, &jumpdestProofs) { return 0 }
        if shouldDemote(f, schedule, pc) { return 1 }
        return UInt(bitPattern: compile(code, schedule, from: pc))
    }

    /// Links a static jump on its first taken execution. Same return convention as `blockEntry`.
    @inline(never)
    func linkJump(_ f: UnsafeMutablePointer<Frame>, _ ip: UnsafeMutablePointer<DispatchItem>) -> UInt {
        let bits = blockEntry(f, Int(ip.pointee.imm))
        if bits > 1 {
            ip.pointee.imm = UInt64(bits)
            ip.pointee.a = 1
        }
        return bits
    }

    /// Picks the tier for a frame that is about to start and attaches the schedule for Tier 1.
    @inline(__always)
    func selectTier(_ f: UnsafeMutablePointer<Frame>) {
        if tierPolicy == .baseline { return }
        selectTierSlow(f)
    }

    @inline(never)
    private func selectTierSlow(_ f: UnsafeMutablePointer<Frame>) {
        let code = f.pointee.code!.takeUnretainedValue()
        if tierPolicy == .adaptive {
            if code.runs <= hotThreshold {
                code.runs &+= 1
                return
            }
        }
        attachSchedule(f, code, at: 0)
    }

    /// Switches a frame to Tier 1, entering at offset 0 or at a validated JUMPDEST.
    func attachSchedule(_ f: UnsafeMutablePointer<Frame>, _ code: Code, at pc: Int) {
        let schedule: Schedule
        if let existing = code.schedule, existing.fork == fork {
            schedule = existing
        } else {
            schedule = Schedule(fork: fork)
            code.schedule = schedule
        }
        f.pointee.schedule = Unmanaged.passRetained(schedule)
        f.pointee.ip = schedule.lookup(pc) ?? compile(code, schedule, from: pc)
    }

    /// On-stack replacement: a Tier 0 frame whose loop proved hot continues on Tier 1 at
    /// `f.pc`, a JUMPDEST it has just validated. Such a frame compiles only blocks it keeps
    /// coming back to; when it reaches a cold block it goes back to Tier 0 (`demote`).
    func promote(_ f: UnsafeMutablePointer<Frame>) {
        attachSchedule(f, f.pointee.code!.takeUnretainedValue(), at: f.pointee.pc)
        f.pointee.osr = true
    }

    /// Returns an on-stack-replaced frame to Tier 0 at `f.pc`.
    func demote(_ f: UnsafeMutablePointer<Frame>) {
        f.pointee.schedule?.release()
        f.pointee.schedule = nil
        f.pointee.ip = nil
    }

    @inline(__always)
    private func halt1(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        f.pointee.gas = 0
        return .error
    }

    /// Tier 1: runs the fused dispatch schedule. Gas and stack bounds are checked once per
    /// basic block; the instruction pointer, stack pointer, gas counter and the top stack word
    /// live in locals.
    ///
    /// Top-of-stack caching: `top` holds the top word in registers and its home slot `sp[-1]`
    /// is stale. A push first writes `top` to its home slot; a pop reloads `top` from the new
    /// home slot. Before a slow-path helper reads the stack, `top` is flushed to `sp[-1]`.
    @inline(never)
    func runTier1(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        tier1Loop(f, NoHook.self)
    }

    /// Tier 1 with the probe's dispatch counter and compile timer.
    @inline(never)
    func runTier1Probed(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        tier1Loop(f, ProbeHook.self)
    }

    @inline(__always)
    private func tier1Loop<H: ExecHook>(_ f: UnsafeMutablePointer<Frame>, _: H.Type) -> Exit {
        let base = f.pointee.stackBase!
        var ip = f.pointee.ip!
        var sp = f.pointee.sp
        var gas = f.pointee.gas
        // With an empty stack this reads the slack slot below the stack base.
        var top = sp[-1]

        while true {
            // Straight-line dispatch. Every taken jump sets `ip` to the target block header and
            // breaks out to the shared block entry below, which saves one dispatch per jump.
            inner: while true {
                let item = ip.pointee
                H.dispatch(self, item)
                switch item.op {
                case .block:
                    gas &-= Int64(item.b)
                    let height = sp - base
                    if gas < 0 || height < Int(item.a) || height &+ Int(truncatingIfNeeded: item.imm) > Gas.stackLimit { return halt1(f) }
                case .stop:
                    f.pointee.gas = gas
                    return .stop
                case .invalid:
                    return halt1(f)

                case .add:
                    top = top &+ sp[-2]
                    sp -= 1
                case .mul:
                    top = top &* sp[-2]
                    sp -= 1
                case .sub:
                    top = top &- sp[-2]
                    sp -= 1
                case .div:
                    top = top / sp[-2]
                    sp -= 1
                case .sdiv:
                    top = top.signedDivided(by: sp[-2])
                    sp -= 1
                case .mod:
                    top = top % sp[-2]
                    sp -= 1
                case .smod:
                    top = top.signedRemainder(dividingBy: sp[-2])
                    sp -= 1
                case .addmod:
                    top = UInt256.addMod(top, sp[-2], sp[-3])
                    sp -= 2
                case .mulmod:
                    top = UInt256.mulMod(top, sp[-2], sp[-3])
                    sp -= 2
                case .exp:
                    let exponent = sp[-2]
                    gas &-= expByteGas &* Int64(exponent.byteLength)
                    if gas < 0 { return halt1(f) }
                    top = top.power(exponent)
                    sp -= 1
                case .signextend:
                    top = sp[-2].signExtend(top)
                    sp -= 1
                case .lt:
                    top = top < sp[-2] ? .one : .zero
                    sp -= 1
                case .gt:
                    top = sp[-2] < top ? .one : .zero
                    sp -= 1
                case .slt:
                    top = top.signedLessThan(sp[-2]) ? .one : .zero
                    sp -= 1
                case .sgt:
                    top = sp[-2].signedLessThan(top) ? .one : .zero
                    sp -= 1
                case .eq:
                    top = top == sp[-2] ? .one : .zero
                    sp -= 1
                case .iszero:
                    top = top.isZero ? .one : .zero
                case .and:
                    top = top & sp[-2]
                    sp -= 1
                case .or:
                    top = top | sp[-2]
                    sp -= 1
                case .xor:
                    top = top ^ sp[-2]
                    sp -= 1
                case .not:
                    top = ~top
                case .byte:
                    top = sp[-2].byte(top)
                    sp -= 1
                case .shl:
                    top = sp[-2].shl(top)
                    sp -= 1
                case .shr:
                    top = sp[-2].shr(top)
                    sp -= 1
                case .sar:
                    top = sp[-2].sar(top)
                    sp -= 1
                case .clz:
                    top = UInt256(UInt64(top.leadingZeroBitCount))
                case .keccak:
                    sp[-1] = top
                    gas = opKeccak(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 1
                    top = sp[-1]

                case .address:
                    sp[-1] = top
                    sp += 1
                    top = f.pointee.address.word
                case .balance:
                    sp[-1] = top
                    gas = opBalance(sp, gas)
                    if gas < 0 { return halt1(f) }
                    top = sp[-1]
                case .origin:
                    sp[-1] = top
                    sp += 1
                    top = origin.word
                case .caller:
                    sp[-1] = top
                    sp += 1
                    top = f.pointee.caller.word
                case .callvalue:
                    sp[-1] = top
                    sp += 1
                    top = f.pointee.value
                case .calldataload:
                    if top.fitsUInt64 && top.w0 &+ 32 <= UInt64(f.pointee.inputLen) && top.w0 < 0x7FFF_FFFF {
                        top = UInt256(bigEndian: UnsafeRawPointer(f.pointee.input.unsafelyUnwrapped + Int(top.w0)))
                    } else {
                        sp[-1] = top
                        opCalldataLoad(f, sp)
                        top = sp[-1]
                    }
                case .calldatasize:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(UInt64(f.pointee.inputLen))
                case .calldatacopy:
                    sp[-1] = top
                    gas = opCalldataCopy(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 3
                    top = sp[-1]
                case .codesize:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(UInt64(f.pointee.codeLen))
                case .codecopy:
                    sp[-1] = top
                    gas = opCodeCopy(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 3
                    top = sp[-1]
                case .gasprice:
                    sp[-1] = top
                    sp += 1
                    top = gasPrice
                case .extcodesize:
                    sp[-1] = top
                    gas = opExtCodeSize(sp, gas)
                    if gas < 0 { return halt1(f) }
                    top = sp[-1]
                case .extcodecopy:
                    sp[-1] = top
                    gas = opExtCodeCopy(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 4
                    top = sp[-1]
                case .returndatasize:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(UInt64(f.pointee.retLen))
                case .returndatacopy:
                    sp[-1] = top
                    gas = opReturnDataCopy(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 3
                    top = sp[-1]
                case .extcodehash:
                    sp[-1] = top
                    gas = opExtCodeHash(sp, gas)
                    if gas < 0 { return halt1(f) }
                    top = sp[-1]

                case .blockhash:
                    sp[-1] = top
                    opBlockHash(sp)
                    top = sp[-1]
                case .coinbase:
                    sp[-1] = top
                    sp += 1
                    top = block.coinbase.word
                case .timestamp:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(block.timestamp)
                case .number:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(block.number)
                case .prevrandao:
                    sp[-1] = top
                    sp += 1
                    top = block.prevrandao
                case .gaslimit:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(block.gasLimit)
                case .chainid:
                    sp[-1] = top
                    sp += 1
                    top = block.chainId
                case .selfbalance:
                    sp[-1] = top
                    sp += 1
                    top = opSelfBalance(f)
                case .basefee:
                    sp[-1] = top
                    sp += 1
                    top = block.baseFee
                case .blobhash:
                    sp[-1] = top
                    opBlobHash(sp)
                    top = sp[-1]
                case .blobbasefee:
                    sp[-1] = top
                    sp += 1
                    top = block.blobBaseFee

                case .pop:
                    sp -= 1
                    top = sp[-1]
                case .mload:
                    gas = expandMemory(f, top, fixed: 32, gas)
                    if gas < 0 { return halt1(f) }
                    top = UInt256(bigEndian: UnsafeRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(top.w0)))
                case .mstore:
                    gas = expandMemory(f, top, fixed: 32, gas)
                    if gas < 0 { return halt1(f) }
                    sp[-2].storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(top.w0)))
                    sp -= 2
                    top = sp[-1]
                case .mstore8:
                    gas = expandMemory(f, top, fixed: 1, gas)
                    if gas < 0 { return halt1(f) }
                    f.pointee.mem.unsafelyUnwrapped[Int(top.w0)] = UInt8(truncatingIfNeeded: sp[-2].w0)
                    sp -= 2
                    top = sp[-1]
                case .sload:
                    sp[-1] = top
                    gas = opSload(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    top = sp[-1]
                case .sstore:
                    sp[-1] = top
                    gas = opSstore(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 2
                    top = sp[-1]
                case .jump:
                    let target = top
                    sp -= 1
                    top = sp[-1]
                    if !target.fitsUInt64 || target.w0 >= UInt64(f.pointee.codeLen) { return halt1(f) }
                    let pc = Int(target.w0)
                    if f.pointee.codePtr[pc] != 0x5B { return halt1(f) }
                    if let entry = f.pointee.schedule.unsafelyUnwrapped._withUnsafeGuaranteedRef({ $0.lookup(pc) }) {
                        ip = entry
                    } else {
                        H.slowEnter(self)
                        let bits = blockEntry(f, pc)
                        H.slowLeave(self)
                        if bits <= 1 {
                            if bits == 0 { return halt1(f) }
                            sp[-1] = top
                            f.pointee.sp = sp
                            f.pointee.gas = gas
                            return .demote
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: bits).unsafelyUnwrapped
                    }
                    break inner
                case .jumpi:
                    let target = top
                    let condition = sp[-2]
                    sp -= 2
                    top = sp[-1]
                    if !condition.isZero {
                        if !target.fitsUInt64 || target.w0 >= UInt64(f.pointee.codeLen) { return halt1(f) }
                        let pc = Int(target.w0)
                        if f.pointee.codePtr[pc] != 0x5B { return halt1(f) }
                        if let entry = f.pointee.schedule.unsafelyUnwrapped._withUnsafeGuaranteedRef({ $0.lookup(pc) }) {
                            ip = entry
                        } else {
                            H.slowEnter(self)
                            let bits = blockEntry(f, pc)
                            H.slowLeave(self)
                            if bits <= 1 {
                                if bits == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                            ip = UnsafeMutablePointer<DispatchItem>(bitPattern: bits).unsafelyUnwrapped
                        }
                        break inner
                    }
                case .msize:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(UInt64(f.pointee.memSize))
                case .gas:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(UInt64(gas))
                case .tload:
                    sp[-1] = top
                    opTload(f, sp)
                    top = sp[-1]
                case .tstore:
                    sp[-1] = top
                    gas = opTstore(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 2
                    top = sp[-1]
                case .mcopy:
                    sp[-1] = top
                    gas = opMcopy(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    sp -= 3
                    top = sp[-1]
                case .push0:
                    sp[-1] = top
                    sp += 1
                    top = .zero
                case .pushSmall:
                    sp[-1] = top
                    sp += 1
                    top = UInt256(item.imm)
                case .pushBig:
                    sp[-1] = top
                    sp += 1
                    top = UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self)
                    ip += 2
                case .push2:
                    // Advance sp between stores: Apple Swift 6.2.4 SIL DSE otherwise
                    // miscompiles `sp[-1] = top; sp[0] = ...` and drops `sp[-1] = top`.
                    sp[-1] = top
                    sp += 1
                    sp[-1] = UInt256(item.imm)
                    sp += 1
                    top = UInt256(UInt64(item.b))
                case .dup:
                    sp[-1] = top
                    top = sp[-Int(item.a)]
                    sp += 1
                case .dupDup:
                    // DUPa DUPb: the second index counts from the stack after the first push.
                    sp[-1] = top
                    sp[0] = sp[-Int(item.a)]
                    top = sp[1 &- Int(item.b)]
                    sp += 2
                case .swap:
                    let n = Int(item.a)
                    let lower = sp[-1 &- n]
                    sp[-1 &- n] = top
                    top = lower
                case .swapSwap:
                    let first = sp[-1 &- Int(item.a)]
                    sp[-1 &- Int(item.a)] = top
                    let second = sp[-1 &- Int(item.b)]
                    sp[-1 &- Int(item.b)] = first
                    top = second
                case .swapPop:
                    // SWAPn POP: the top word replaces the word n below it.
                    sp[-1 &- Int(item.a)] = top
                    sp -= 1
                    top = sp[-1]
                case .log:
                    let topics = Int(item.a)
                    sp[-1] = top
                    gas = opLog(f, sp, gas, topics)
                    if gas < 0 { return halt1(f) }
                    sp -= 2 + topics
                    top = sp[-1]

                case .create, .create2:
                    sp[-1] = top
                    f.pointee.ip = ip + 1
                    let status = opCreate(f, sp, gas, item.op == .create2)
                    if status == 1 { return halt1(f) }
                    sp -= item.op == .create2 ? 3 : 2
                    gas = f.pointee.gas
                    if status == 2 {
                        f.pointee.sp = sp
                        return .call
                    }
                    top = sp[-1]
                case .call, .callcode:
                    sp[-1] = top
                    f.pointee.ip = ip + 1
                    let status = opCall(f, sp, gas, item.op == .call ? 0xF1 : 0xF2)
                    if status == 1 { return halt1(f) }
                    sp -= 6
                    gas = f.pointee.gas
                    if status == 2 {
                        f.pointee.sp = sp
                        return .call
                    }
                    top = sp[-1]
                case .delegatecall, .staticcall:
                    sp[-1] = top
                    f.pointee.ip = ip + 1
                    let status = opCall(f, sp, gas, item.op == .delegatecall ? 0xF4 : 0xFA)
                    if status == 1 { return halt1(f) }
                    sp -= 5
                    gas = f.pointee.gas
                    if status == 2 {
                        f.pointee.sp = sp
                        return .call
                    }
                    top = sp[-1]
                case .ret, .revert:
                    let size = sp[-2]
                    gas = expandMemory(f, top, size, gas)
                    if gas < 0 { return halt1(f) }
                    f.pointee.outSize = Int(size.w0)
                    f.pointee.outOffset = size.isZero ? 0 : Int(top.w0)
                    f.pointee.gas = gas
                    return item.op == .ret ? .ret : .revert
                case .selfdestruct:
                    sp[-1] = top
                    gas = opSelfdestruct(f, sp, gas)
                    if gas < 0 { return halt1(f) }
                    f.pointee.gas = gas
                    return .stop

                case .jumpStatic:
                    var target = UInt(truncatingIfNeeded: item.imm)
                    if item.a == 0 {
                        H.slowEnter(self)
                        target = linkJump(f, ip)
                        H.slowLeave(self)
                        if target <= 1 {
                            if target == 0 { return halt1(f) }
                            sp[-1] = top
                            f.pointee.sp = sp
                            f.pointee.gas = gas
                            return .demote
                        }
                    }
                    ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                    break inner
                case .jumpiStatic:
                    let condition = top
                    sp -= 1
                    top = sp[-1]
                    if !condition.isZero {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .jumpiInvalid:
                    let condition = top
                    sp -= 1
                    top = sp[-1]
                    if !condition.isZero { return halt1(f) }
                case .goto:
                    ip = UnsafeMutablePointer<DispatchItem>(bitPattern: UInt(truncatingIfNeeded: item.imm)).unsafelyUnwrapped
                    break inner
                case .fall:
                    H.slowEnter(self)
                    let resumed = continuation(f, ip)
                    H.slowLeave(self)
                    guard let entry = resumed else {
                        sp[-1] = top
                        f.pointee.sp = sp
                        f.pointee.gas = gas
                        return .demote
                    }
                    ip = entry
                    break inner

                case .addImm:
                    top = top &+ UInt256(item.imm)
                case .subImm:
                    top = UInt256(item.imm) &- top
                case .subTopImm:
                    top = top &- UInt256(item.imm)
                case .mulImm:
                    top = top.multiplied(byWord: item.imm)
                case .divImm:
                    top = UInt256(item.imm) / top
                case .divTopImm:
                    let divisor = LimbDivisor(normalized: ip[1].imm, reciprocal: item.imm, shift: UInt64(item.b))
                    top = top.quotientAndRemainder(dividingBy: divisor).0
                    ip += 1
                case .modTopImm:
                    let divisor = LimbDivisor(normalized: ip[1].imm, reciprocal: item.imm, shift: UInt64(item.b))
                    top = UInt256(top.quotientAndRemainder(dividingBy: divisor).1)
                    ip += 1
                case .andImm:
                    top = UInt256(top.w0 & item.imm)
                case .orImm:
                    top.w0 |= item.imm
                case .xorImm:
                    top.w0 ^= item.imm
                case .shlImm:
                    top = top.shiftedLeft(Int(truncatingIfNeeded: item.imm))
                case .shrImm:
                    top = top.shiftedRight(Int(truncatingIfNeeded: item.imm))
                case .addBig:
                    top = top &+ UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self)
                    ip += 2
                case .subBig:
                    top = UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self) &- top
                    ip += 2
                case .mulBig:
                    top = UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self) &* top
                    ip += 2
                case .divBig:
                    top = UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self) / top
                    ip += 2
                case .andBig:
                    top = top & UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self)
                    ip += 2
                case .orBig:
                    top = top | UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self)
                    ip += 2
                case .xorBig:
                    top = top ^ UnsafeRawPointer(ip + 1).loadUnaligned(as: UInt256.self)
                    ip += 2
                case .andMask160:
                    top.w2 &= 0xFFFF_FFFF
                    top.w3 = 0

                case .iszeroJumpi:
                    let condition = top
                    sp -= 1
                    top = sp[-1]
                    if condition.isZero {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .eqJumpi:
                    let taken = top == sp[-2]
                    sp -= 2
                    top = sp[-1]
                    if taken {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .ltJumpi:
                    let taken = top < sp[-2]
                    sp -= 2
                    top = sp[-1]
                    if taken {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .gtJumpi:
                    let taken = sp[-2] < top
                    sp -= 2
                    top = sp[-1]
                    if taken {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .dupPairLtJumpi:
                    let first = Int(item.b & 255)
                    let second = Int(item.b >> 8)
                    let rhs = first == 1 ? top : sp[-first]
                    // DUP1 of the first duplicate compares it to itself.
                    if second != 0 && (second == 1 ? top : sp[-second]) < rhs {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .dupIszeroJumpi:
                    // DUPn ISZERO PUSH JUMPI: branch on a stack word without consuming it.
                    if (item.b == 1 ? top : sp[-Int(item.b)]).isZero {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }
                case .dupJumpi:
                    // DUPn PUSH JUMPI.
                    if !(item.b == 1 ? top : sp[-Int(item.b)]).isZero {
                        var target = UInt(truncatingIfNeeded: item.imm)
                        if item.a == 0 {
                            H.slowEnter(self)
                            target = linkJump(f, ip)
                            H.slowLeave(self)
                            if target <= 1 {
                                if target == 0 { return halt1(f) }
                                sp[-1] = top
                                f.pointee.sp = sp
                                f.pointee.gas = gas
                                return .demote
                            }
                        }
                        ip = UnsafeMutablePointer<DispatchItem>(bitPattern: target).unsafelyUnwrapped
                        break inner
                    }

                case .dupSwapMul:
                    // [a, b] -> [b, b, a] -> [b, a * b]
                    let a = sp[-2]
                    sp[-2] = top
                    top = a &* top
                case .dupSwapAdd:
                    let a = sp[-2]
                    sp[-2] = top
                    top = a &+ top
                case .dup2PairAdd:
                    // [a, b] -> [a, b, a + b], with a transient peak of four.
                    sp[-1] = top
                    top = top &+ sp[-2]
                    sp += 1
                case .dupAddLoad:
                    let offset = top &+ (item.a == 1 ? top : sp[-Int(item.a)])
                    gas = expandMemory(f, offset, fixed: 32, gas)
                    if gas < 0 { return halt1(f) }
                    top = UInt256(bigEndian: UnsafeRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(offset.w0)))
                case .loadSar:
                    if item.a != 0 { top = top &+ (item.a == 1 ? top : sp[-Int(item.a)]) }
                    gas = expandMemory(f, top, fixed: 32, gas)
                    if gas < 0 { return halt1(f) }
                    let ptr = UnsafeRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(top.w0))
                    if item.imm >= 192 {
                        // Only the most significant limb survives. Charge the full MLOAD above.
                        let high = Int64(bitPattern: ptr.loadUnaligned(as: UInt64.self).byteSwapped)
                        let fill = UInt64(bitPattern: high >> 63)
                        top = UInt256(UInt64(bitPattern: high &>> (item.imm &- 192)), fill, fill, fill)
                    } else {
                        top = UInt256(bigEndian: ptr).sar(UInt256(item.imm))
                    }
                case .sarImm:
                    top = top.sar(UInt256(item.imm))
                case .dup2Mstore:
                    // DUP2 MSTORE: store the top word at the offset below it; the offset stays.
                    let offset = sp[-2]
                    gas = expandMemory(f, offset, fixed: 32, gas)
                    if gas < 0 { return halt1(f) }
                    top.storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(offset.w0)))
                    sp -= 1
                    top = offset
                case .swap1Sub:
                    top = sp[-2] &- top
                    sp -= 1
                case .swap1Div:
                    top = sp[-2] / top
                    sp -= 1
                case .dupAdd:
                    sp[-1] = top
                    top = sp[-Int(item.a)] &+ top
                case .dupSub:
                    sp[-1] = top
                    top = sp[-Int(item.a)] &- top
                case .dupMul:
                    sp[-1] = top
                    top = sp[-Int(item.a)] &* top
                case .dupLt:
                    sp[-1] = top
                    top = sp[-Int(item.a)] < top ? .one : .zero
                case .dupGt:
                    sp[-1] = top
                    top = top < sp[-Int(item.a)] ? .one : .zero
                case .dupEq:
                    sp[-1] = top
                    top = sp[-Int(item.a)] == top ? .one : .zero
                case .dupAnd:
                    sp[-1] = top
                    top = sp[-Int(item.a)] & top
                case .popN:
                    sp -= Int(truncatingIfNeeded: item.imm)
                    top = sp[-1]
                case .mloadImm:
                    let end = Int(truncatingIfNeeded: item.imm) &+ 32
                    if end > f.pointee.memSize {
                        gas = growMemory(f, end, gas)
                        if gas < 0 { return halt1(f) }
                    }
                    sp[-1] = top
                    sp += 1
                    top = UInt256(bigEndian: UnsafeRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(truncatingIfNeeded: item.imm)))
                case .mstoreImm:
                    let end = Int(truncatingIfNeeded: item.imm) &+ 32
                    if end > f.pointee.memSize {
                        gas = growMemory(f, end, gas)
                        if gas < 0 { return halt1(f) }
                    }
                    top.storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem.unsafelyUnwrapped + Int(truncatingIfNeeded: item.imm)))
                    sp -= 1
                    top = sp[-1]
                }
                ip += 1
            }
            // Block entry after a taken jump: charge the block and check its stack bounds.
            let header = ip.pointee
            gas &-= Int64(header.b)
            let height = sp - base
            if gas < 0 || height < Int(header.a) || height &+ Int(truncatingIfNeeded: header.imm) > Gas.stackLimit { return halt1(f) }
            ip += 1
        }
    }
}
