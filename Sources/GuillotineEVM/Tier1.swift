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
    /// PUSH of a wider value (constant pool index).
    case pushBig
    case dup, swap, log
    case create, create2, call, callcode, delegatecall, staticcall, ret, revert, selfdestruct

    // Static jump resolution.
    /// PUSH+JUMP to a valid JUMPDEST: `imm` is the target item index.
    case jumpStatic
    /// PUSH+JUMPI to a valid JUMPDEST.
    case jumpiStatic
    /// PUSH+JUMPI to an invalid destination: halts when the condition is nonzero.
    case jumpiInvalid

    // PUSH+OP with a 64-bit immediate.
    case addImm, subImm, mulImm, divImm, andImm, orImm, xorImm, shlImm, shrImm
    // PUSH+OP with a constant-pool operand.
    case addBig, subBig, mulBig, divBig, andBig, orBig, xorBig
    /// PUSH20 0xff..ff + AND: address mask.
    case andMask160

    // Compare-and-branch: OP + PUSH + JUMPI to a valid JUMPDEST.
    case iszeroJumpi, eqJumpi, ltJumpi, gtJumpi

    case dup2Mstore
    case swap1Sub, swap1Div, swap1Pop
    // DUPn + OP: `a` is n.
    case dupAdd, dupSub, dupMul, dupLt, dupGt, dupEq, dupAnd
    /// Consecutive POPs: `imm` is the count.
    case popN
    /// PUSH+MLOAD and PUSH+MSTORE with a constant offset.
    case mloadImm, mstoreImm
}

/// One entry of the flat dispatch schedule.
struct DispatchItem {
    var op: Op
    /// Small operand: DUP/SWAP index, LOG topic count, or a block's minimum stack height.
    var a: UInt16
    /// A block's static gas.
    var b: UInt32
    /// Inline immediate, constant-pool index, jump target item index, or a block's maximum stack growth.
    var imm: UInt64
}

/// The analyzed form of a contract: a contiguous dispatch schedule with basic-block gas and
/// stack batching, resolved static jumps and fused superinstructions.
final class Schedule {
    let items: UnsafeMutablePointer<DispatchItem>
    let count: Int
    let consts: UnsafeMutablePointer<UInt256>
    /// Item index of the block that starts at each JUMPDEST program counter, -1 elsewhere.
    let jumpMap: UnsafeMutablePointer<Int32>

    init(items: [DispatchItem], consts: [UInt256], jumpMap: [Int32]) {
        count = items.count
        self.items = UnsafeMutablePointer<DispatchItem>.allocate(capacity: items.count)
        self.items.initialize(from: items, count: items.count)
        self.consts = UnsafeMutablePointer<UInt256>.allocate(capacity: Swift.max(consts.count, 1))
        self.consts.initialize(from: consts, count: consts.count)
        self.jumpMap = UnsafeMutablePointer<Int32>.allocate(capacity: Swift.max(jumpMap.count, 1))
        self.jumpMap.initialize(from: jumpMap, count: jumpMap.count)
    }

    deinit {
        items.deallocate()
        consts.deallocate()
        jumpMap.deallocate()
    }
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

    /// Single-pass analyzer: turns bytecode into a dispatch schedule.
    ///
    /// A basic block starts at offset 0, at every JUMPDEST, after JUMPI, and after every opcode
    /// that observes the gas counter (GAS, SSTORE, the CALL and CREATE families), so the counter
    /// is exact wherever it is read. Code after a terminator is dropped until the next JUMPDEST.
    func analyze(_ code: Code) -> Schedule {
        let bytes = code.ptr
        let count = code.count
        var items = [DispatchItem]()
        items.reserveCapacity(count + 2)
        var consts = [UInt256]()
        var jumpMap = [Int32](repeating: -1, count: count)
        var fixups = [(item: Int, pc: Int)]()

        // Block under construction: -1 when none is open.
        var blockItem = -1
        // True after a terminator: nothing is reachable until the next JUMPDEST.
        var dead = false
        var blockGas: UInt64 = 0
        var delta = 0
        var need = 0
        var grow = 0

        func closeBlock() {
            if blockItem >= 0 {
                items[blockItem].b = UInt32(blockGas)
                items[blockItem].a = UInt16(need)
                items[blockItem].imm = UInt64(grow)
                blockItem = -1
            }
        }
        func openBlock() {
            blockItem = items.count
            items.append(DispatchItem(op: .block, a: 0, b: 0, imm: 0))
            blockGas = 0
            delta = 0
            need = 0
            grow = 0
        }
        func account(_ opcode: UInt8) {
            if blockItem < 0 { openBlock() }
            let info = opTable[Int(opcode)]
            blockGas += UInt64(info.gas)
            need = Swift.max(need, Int(info.minStack) - delta)
            delta += Int(deltaTable[Int(opcode)])
            grow = Swift.max(grow, delta)
        }
        func emit(_ op: Op, a: Int = 0, imm: UInt64 = 0) {
            items.append(DispatchItem(op: op, a: UInt16(a), b: 0, imm: imm))
        }
        func defined(_ opcode: UInt8) -> Bool { opTable[Int(opcode)].minStack <= 1024 }
        func pushValue(_ pc: Int, _ n: Int) -> UInt256 {
            UInt256(bigEndian: UnsafeRawPointer(bytes + pc + 1)).shiftedRight((32 - n) << 3)
        }
        func validTarget(_ value: UInt256) -> Bool {
            value.fitsUInt64 && value.w0 < UInt64(count) && code.isJumpdest(Int(value.w0))
        }
        func constant(_ value: UInt256) -> UInt64 {
            consts.append(value)
            return UInt64(consts.count - 1)
        }

        var pc = 0
        while pc < count {
            let opcode = bytes[pc]
            if opcode == 0x5B {
                closeBlock()
                dead = false
                openBlock()
                jumpMap[pc] = Int32(blockItem)
                account(0x5B)
                pc += 1
                continue
            }
            let pushLen = opcode >= 0x60 && opcode <= 0x7F ? Int(opcode) - 0x5F : 0
            if dead {
                pc += 1 + pushLen
                continue
            }
            // Keep a block's static gas within the 32-bit field of its header.
            if blockItem >= 0 && blockGas > 1 << 30 { closeBlock() }
            if !defined(opcode) {
                if blockItem < 0 { openBlock() }
                emit(.invalid)
                closeBlock()
                dead = true
                pc += 1
                continue
            }

            // PUSH0..PUSH32 and PC: constant pushes, fused with the consumer when possible.
            if opcode == 0x5F || pushLen > 0 || opcode == 0x58 {
                let value = opcode == 0x58 ? UInt256(UInt64(pc)) : (opcode == 0x5F ? UInt256.zero : pushValue(pc, pushLen))
                let next = pc + 1 + pushLen
                let follower = bytes[next]
                let small = value.fitsUInt64
                if follower == 0x56 && defined(follower) {
                    account(opcode)
                    account(follower)
                    if validTarget(value) {
                        fixups.append((items.count, Int(value.w0)))
                        emit(.jumpStatic)
                    } else {
                        emit(.invalid)
                    }
                    closeBlock()
                    dead = true
                    pc = next + 1
                    continue
                }
                if follower == 0x57 {
                    account(opcode)
                    account(follower)
                    if validTarget(value) {
                        fixups.append((items.count, Int(value.w0)))
                        emit(.jumpiStatic)
                    } else {
                        emit(.jumpiInvalid)
                    }
                    closeBlock()
                    pc = next + 1
                    continue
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
                case 0x1B: fused = small && value.w0 < 256 && defined(follower) ? .shlImm : nil
                case 0x1C: fused = small && value.w0 < 256 && defined(follower) ? .shrImm : nil
                case 0x51: fused = small && value.w0 < 0x1_0000_0000 ? .mloadImm : nil
                case 0x52: fused = small && value.w0 < 0x1_0000_0000 ? .mstoreImm : nil
                default: fused = nil
                }
                if let fused {
                    account(opcode)
                    account(follower)
                    let wide = fused == .addBig || fused == .subBig || fused == .mulBig || fused == .divBig
                        || fused == .andBig || fused == .orBig || fused == .xorBig
                    emit(fused, imm: wide ? constant(value) : value.w0)
                    pc = next + 1
                    continue
                }
                account(opcode)
                if small {
                    emit(.pushSmall, imm: value.w0)
                } else {
                    emit(.pushBig, imm: constant(value))
                }
                pc = next
                continue
            }

            // ISZERO/EQ/LT/GT + PUSH + JUMPI to a valid destination.
            if opcode == 0x15 || opcode == 0x14 || opcode == 0x10 || opcode == 0x11 {
                let p = bytes[pc + 1]
                if p >= 0x60 && p <= 0x7F {
                    let n = Int(p) - 0x5F
                    let target = pushValue(pc + 1, n)
                    if bytes[pc + 2 + n] == 0x57 && validTarget(target) {
                        account(opcode)
                        account(p)
                        account(0x57)
                        fixups.append((items.count, Int(target.w0)))
                        emit(opcode == 0x15 ? .iszeroJumpi : opcode == 0x14 ? .eqJumpi : opcode == 0x10 ? .ltJumpi : .gtJumpi)
                        closeBlock()
                        pc += 3 + n
                        continue
                    }
                }
            }

            // DUPn + OP.
            if opcode >= 0x80 && opcode <= 0x8F {
                let n = Int(opcode) - 0x7F
                let follower = bytes[pc + 1]
                if n == 2 && follower == 0x52 {
                    account(opcode)
                    account(follower)
                    emit(.dup2Mstore)
                    pc += 2
                    continue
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
                    account(opcode)
                    account(follower)
                    emit(fused, a: n)
                    pc += 2
                    continue
                }
                account(opcode)
                emit(.dup, a: n)
                pc += 1
                continue
            }

            // SWAPn, with SWAP1 + OP fusion.
            if opcode >= 0x90 && opcode <= 0x9F {
                let n = Int(opcode) - 0x8F
                if n == 1 {
                    var fused: Op?
                    switch bytes[pc + 1] {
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
                    case 0x50: fused = .swap1Pop
                    default: fused = nil
                    }
                    if let fused {
                        account(opcode)
                        account(bytes[pc + 1])
                        emit(fused)
                        pc += 2
                        continue
                    }
                }
                account(opcode)
                emit(.swap, a: n)
                pc += 1
                continue
            }

            // Runs of POP.
            if opcode == 0x50 {
                var run = 1
                while bytes[pc + run] == 0x50 && run < 16 { run += 1 }
                for _ in 0..<run { account(0x50) }
                if run == 1 {
                    emit(.pop)
                } else {
                    emit(.popN, imm: UInt64(run))
                }
                pc += run
                continue
            }

            if opcode >= 0xA0 && opcode <= 0xA4 {
                account(opcode)
                emit(.log, a: Int(opcode) - 0xA0)
                pc += 1
                continue
            }

            account(opcode)
            let op = EVM.plainOp(opcode)
            emit(op)
            pc += 1
            switch opcode {
            case 0x00, 0x56, 0xF3, 0xFD, 0xFF:
                closeBlock()
                dead = true
            case 0x57, 0x5A, 0x55, 0xF0, 0xF1, 0xF2, 0xF4, 0xF5, 0xFA:
                closeBlock()
            default:
                break
            }
        }
        // Running off the end of the code is a STOP.
        if !dead {
            if blockItem < 0 { openBlock() }
            emit(.stop)
            closeBlock()
        }

        for fixup in fixups { items[fixup.item].imm = UInt64(jumpMap[fixup.pc]) }
        return Schedule(items: items, consts: consts, jumpMap: jumpMap)
    }

    /// Picks the tier for a frame that is about to start and attaches the schedule for Tier 1.
    @inline(__always)
    func selectTier(_ f: UnsafeMutablePointer<Frame>) {
        if tierPolicy == .baseline || f.pointee.isCreate { return }
        attachSchedule(f)
    }

    @inline(never)
    private func attachSchedule(_ f: UnsafeMutablePointer<Frame>) {
        let code = f.pointee.code!.takeUnretainedValue()
        var schedule = code.schedule
        if schedule == nil {
            code.runs &+= 1
            if tierPolicy == .adaptive && code.runs <= hotThreshold { return }
            schedule = analyze(code)
            code.schedule = schedule
        }
        let s = schedule!
        f.pointee.schedule = Unmanaged.passRetained(s)
        f.pointee.items = s.items
        f.pointee.consts = s.consts
        f.pointee.jumpMap = s.jumpMap
        f.pointee.ip = 0
    }

    @inline(__always)
    private func halt1(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        f.pointee.gas = 0
        return .error
    }

    /// Tier 1: runs the fused dispatch schedule. Gas and stack bounds are checked once per
    /// basic block; the instruction pointer, stack pointer and gas counter live in locals.
    @inline(never)
    func runTier1(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        let items = f.pointee.items!
        let consts = f.pointee.consts!
        let base = f.pointee.stackBase!
        var ip = items + f.pointee.ip
        var sp = f.pointee.sp
        var gas = f.pointee.gas

        while true {
            let item = ip.pointee
            switch item.op {
            case .block:
                gas &-= Int64(item.b)
                let height = sp - base
                if gas < 0 || height < Int(item.a) || height &+ Int(item.imm) > Gas.stackLimit { return halt1(f) }
            case .stop:
                f.pointee.gas = gas
                return .stop
            case .invalid:
                return halt1(f)

            case .add:
                sp[-2] = sp[-1] &+ sp[-2]
                sp -= 1
            case .mul:
                sp[-2] = sp[-1] &* sp[-2]
                sp -= 1
            case .sub:
                sp[-2] = sp[-1] &- sp[-2]
                sp -= 1
            case .div:
                sp[-2] = sp[-1] / sp[-2]
                sp -= 1
            case .sdiv:
                sp[-2] = sp[-1].signedDivided(by: sp[-2])
                sp -= 1
            case .mod:
                sp[-2] = sp[-1] % sp[-2]
                sp -= 1
            case .smod:
                sp[-2] = sp[-1].signedRemainder(dividingBy: sp[-2])
                sp -= 1
            case .addmod:
                sp[-3] = UInt256.addMod(sp[-1], sp[-2], sp[-3])
                sp -= 2
            case .mulmod:
                sp[-3] = UInt256.mulMod(sp[-1], sp[-2], sp[-3])
                sp -= 2
            case .exp:
                let exponent = sp[-2]
                gas &-= expByteGas &* Int64(exponent.byteLength)
                if gas < 0 { return halt1(f) }
                sp[-2] = sp[-1].power(exponent)
                sp -= 1
            case .signextend:
                sp[-2] = sp[-2].signExtend(sp[-1])
                sp -= 1
            case .lt:
                sp[-2] = sp[-1] < sp[-2] ? .one : .zero
                sp -= 1
            case .gt:
                sp[-2] = sp[-2] < sp[-1] ? .one : .zero
                sp -= 1
            case .slt:
                sp[-2] = sp[-1].signedLessThan(sp[-2]) ? .one : .zero
                sp -= 1
            case .sgt:
                sp[-2] = sp[-2].signedLessThan(sp[-1]) ? .one : .zero
                sp -= 1
            case .eq:
                sp[-2] = sp[-1] == sp[-2] ? .one : .zero
                sp -= 1
            case .iszero:
                sp[-1] = sp[-1].isZero ? .one : .zero
            case .and:
                sp[-2] = sp[-1] & sp[-2]
                sp -= 1
            case .or:
                sp[-2] = sp[-1] | sp[-2]
                sp -= 1
            case .xor:
                sp[-2] = sp[-1] ^ sp[-2]
                sp -= 1
            case .not:
                sp[-1] = ~sp[-1]
            case .byte:
                sp[-2] = sp[-2].byte(sp[-1])
                sp -= 1
            case .shl:
                sp[-2] = sp[-2].shl(sp[-1])
                sp -= 1
            case .shr:
                sp[-2] = sp[-2].shr(sp[-1])
                sp -= 1
            case .sar:
                sp[-2] = sp[-2].sar(sp[-1])
                sp -= 1
            case .clz:
                sp[-1] = UInt256(UInt64(sp[-1].leadingZeroBitCount))
            case .keccak:
                gas = opKeccak(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 1

            case .address:
                sp.pointee = f.pointee.address.word
                sp += 1
            case .balance:
                gas = opBalance(sp, gas)
                if gas < 0 { return halt1(f) }
            case .origin:
                sp.pointee = origin.word
                sp += 1
            case .caller:
                sp.pointee = f.pointee.caller.word
                sp += 1
            case .callvalue:
                sp.pointee = f.pointee.value
                sp += 1
            case .calldataload:
                opCalldataLoad(f, sp)
            case .calldatasize:
                sp.pointee = UInt256(UInt64(f.pointee.inputLen))
                sp += 1
            case .calldatacopy:
                gas = opCalldataCopy(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 3
            case .codesize:
                sp.pointee = UInt256(UInt64(f.pointee.codeLen))
                sp += 1
            case .codecopy:
                gas = opCodeCopy(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 3
            case .gasprice:
                sp.pointee = gasPrice
                sp += 1
            case .extcodesize:
                gas = opExtCodeSize(sp, gas)
                if gas < 0 { return halt1(f) }
            case .extcodecopy:
                gas = opExtCodeCopy(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 4
            case .returndatasize:
                sp.pointee = UInt256(UInt64(f.pointee.retLen))
                sp += 1
            case .returndatacopy:
                gas = opReturnDataCopy(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 3
            case .extcodehash:
                gas = opExtCodeHash(sp, gas)
                if gas < 0 { return halt1(f) }

            case .blockhash:
                opBlockHash(sp)
            case .coinbase:
                sp.pointee = block.coinbase.word
                sp += 1
            case .timestamp:
                sp.pointee = UInt256(block.timestamp)
                sp += 1
            case .number:
                sp.pointee = UInt256(block.number)
                sp += 1
            case .prevrandao:
                sp.pointee = block.prevrandao
                sp += 1
            case .gaslimit:
                sp.pointee = UInt256(block.gasLimit)
                sp += 1
            case .chainid:
                sp.pointee = block.chainId
                sp += 1
            case .selfbalance:
                sp.pointee = opSelfBalance(f)
                sp += 1
            case .basefee:
                sp.pointee = block.baseFee
                sp += 1
            case .blobhash:
                opBlobHash(sp)
            case .blobbasefee:
                sp.pointee = block.blobBaseFee
                sp += 1

            case .pop:
                sp -= 1
            case .mload:
                let offset = sp[-1]
                gas = expandMemory(f, offset, fixed: 32, gas)
                if gas < 0 { return halt1(f) }
                sp[-1] = UInt256(bigEndian: UnsafeRawPointer(f.pointee.mem! + Int(offset.w0)))
            case .mstore:
                let offset = sp[-1]
                gas = expandMemory(f, offset, fixed: 32, gas)
                if gas < 0 { return halt1(f) }
                sp[-2].storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem! + Int(offset.w0)))
                sp -= 2
            case .mstore8:
                let offset = sp[-1]
                gas = expandMemory(f, offset, fixed: 1, gas)
                if gas < 0 { return halt1(f) }
                f.pointee.mem![Int(offset.w0)] = UInt8(truncatingIfNeeded: sp[-2].w0)
                sp -= 2
            case .sload:
                gas = opSload(f, sp, gas)
                if gas < 0 { return halt1(f) }
            case .sstore:
                gas = opSstore(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 2
            case .jump:
                let target = sp[-1]
                sp -= 1
                if !target.fitsUInt64 || target.w0 >= UInt64(f.pointee.codeLen) { return halt1(f) }
                let index = f.pointee.jumpMap![Int(target.w0)]
                if index < 0 { return halt1(f) }
                ip = items + Int(index)
                continue
            case .jumpi:
                let target = sp[-1]
                let condition = sp[-2]
                sp -= 2
                if !condition.isZero {
                    if !target.fitsUInt64 || target.w0 >= UInt64(f.pointee.codeLen) { return halt1(f) }
                    let index = f.pointee.jumpMap![Int(target.w0)]
                    if index < 0 { return halt1(f) }
                    ip = items + Int(index)
                    continue
                }
            case .msize:
                sp.pointee = UInt256(UInt64(f.pointee.memSize))
                sp += 1
            case .gas:
                sp.pointee = UInt256(UInt64(gas))
                sp += 1
            case .tload:
                opTload(f, sp)
            case .tstore:
                gas = opTstore(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 2
            case .mcopy:
                gas = opMcopy(f, sp, gas)
                if gas < 0 { return halt1(f) }
                sp -= 3
            case .push0:
                sp.pointee = .zero
                sp += 1
            case .pushSmall:
                sp.pointee = UInt256(item.imm)
                sp += 1
            case .pushBig:
                sp.pointee = consts[Int(item.imm)]
                sp += 1
            case .dup:
                sp.pointee = sp[-Int(item.a)]
                sp += 1
            case .swap:
                let n = Int(item.a)
                let top = sp[-1]
                sp[-1] = sp[-1 &- n]
                sp[-1 &- n] = top
            case .log:
                let topics = Int(item.a)
                gas = opLog(f, sp, gas, topics)
                if gas < 0 { return halt1(f) }
                sp -= 2 + topics

            case .create, .create2:
                f.pointee.ip = (ip - items) + 1
                let status = opCreate(f, sp, gas, item.op == .create2)
                if status == 1 { return halt1(f) }
                sp -= item.op == .create2 ? 3 : 2
                gas = f.pointee.gas
                if status == 2 {
                    f.pointee.sp = sp
                    return .call
                }
            case .call, .callcode:
                f.pointee.ip = (ip - items) + 1
                let status = opCall(f, sp, gas, item.op == .call ? 0xF1 : 0xF2)
                if status == 1 { return halt1(f) }
                sp -= 6
                gas = f.pointee.gas
                if status == 2 {
                    f.pointee.sp = sp
                    return .call
                }
            case .delegatecall, .staticcall:
                f.pointee.ip = (ip - items) + 1
                let status = opCall(f, sp, gas, item.op == .delegatecall ? 0xF4 : 0xFA)
                if status == 1 { return halt1(f) }
                sp -= 5
                gas = f.pointee.gas
                if status == 2 {
                    f.pointee.sp = sp
                    return .call
                }
            case .ret, .revert:
                let offset = sp[-1]
                let size = sp[-2]
                gas = expandMemory(f, offset, size, gas)
                if gas < 0 { return halt1(f) }
                f.pointee.outSize = Int(size.w0)
                f.pointee.outOffset = size.isZero ? 0 : Int(offset.w0)
                f.pointee.gas = gas
                return item.op == .ret ? .ret : .revert
            case .selfdestruct:
                gas = opSelfdestruct(f, sp, gas)
                if gas < 0 { return halt1(f) }
                f.pointee.gas = gas
                return .stop

            case .jumpStatic:
                ip = items + Int(item.imm)
                continue
            case .jumpiStatic:
                sp -= 1
                if !sp.pointee.isZero {
                    ip = items + Int(item.imm)
                    continue
                }
            case .jumpiInvalid:
                sp -= 1
                if !sp.pointee.isZero { return halt1(f) }

            case .addImm:
                sp[-1] = sp[-1] &+ UInt256(item.imm)
            case .subImm:
                sp[-1] = UInt256(item.imm) &- sp[-1]
            case .mulImm:
                sp[-1] = UInt256(item.imm) &* sp[-1]
            case .divImm:
                sp[-1] = UInt256(item.imm) / sp[-1]
            case .andImm:
                sp[-1] = UInt256(sp[-1].w0 & item.imm)
            case .orImm:
                sp[-1].w0 |= item.imm
            case .xorImm:
                sp[-1].w0 ^= item.imm
            case .shlImm:
                sp[-1] = sp[-1].shiftedLeft(Int(item.imm))
            case .shrImm:
                sp[-1] = sp[-1].shiftedRight(Int(item.imm))
            case .addBig:
                sp[-1] = sp[-1] &+ consts[Int(item.imm)]
            case .subBig:
                sp[-1] = consts[Int(item.imm)] &- sp[-1]
            case .mulBig:
                sp[-1] = consts[Int(item.imm)] &* sp[-1]
            case .divBig:
                sp[-1] = consts[Int(item.imm)] / sp[-1]
            case .andBig:
                sp[-1] = sp[-1] & consts[Int(item.imm)]
            case .orBig:
                sp[-1] = sp[-1] | consts[Int(item.imm)]
            case .xorBig:
                sp[-1] = sp[-1] ^ consts[Int(item.imm)]
            case .andMask160:
                sp[-1].w2 &= 0xFFFF_FFFF
                sp[-1].w3 = 0

            case .iszeroJumpi:
                sp -= 1
                if sp.pointee.isZero {
                    ip = items + Int(item.imm)
                    continue
                }
            case .eqJumpi:
                sp -= 2
                if sp[1] == sp[0] {
                    ip = items + Int(item.imm)
                    continue
                }
            case .ltJumpi:
                sp -= 2
                if sp[1] < sp[0] {
                    ip = items + Int(item.imm)
                    continue
                }
            case .gtJumpi:
                sp -= 2
                if sp[0] < sp[1] {
                    ip = items + Int(item.imm)
                    continue
                }

            case .dup2Mstore:
                // DUP2 MSTORE: store the top value at the offset below it, keep the offset.
                let offset = sp[-2]
                gas = expandMemory(f, offset, fixed: 32, gas)
                if gas < 0 { return halt1(f) }
                sp[-1].storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem! + Int(offset.w0)))
                sp -= 1
            case .swap1Sub:
                sp[-2] = sp[-2] &- sp[-1]
                sp -= 1
            case .swap1Div:
                sp[-2] = sp[-2] / sp[-1]
                sp -= 1
            case .swap1Pop:
                sp[-2] = sp[-1]
                sp -= 1
            case .dupAdd:
                sp[-1] = sp[-Int(item.a)] &+ sp[-1]
            case .dupSub:
                sp[-1] = sp[-Int(item.a)] &- sp[-1]
            case .dupMul:
                sp[-1] = sp[-Int(item.a)] &* sp[-1]
            case .dupLt:
                sp[-1] = sp[-Int(item.a)] < sp[-1] ? .one : .zero
            case .dupGt:
                sp[-1] = sp[-1] < sp[-Int(item.a)] ? .one : .zero
            case .dupEq:
                sp[-1] = sp[-Int(item.a)] == sp[-1] ? .one : .zero
            case .dupAnd:
                sp[-1] = sp[-Int(item.a)] & sp[-1]
            case .popN:
                sp -= Int(item.imm)
            case .mloadImm:
                let end = Int(item.imm) &+ 32
                if end > f.pointee.memSize {
                    gas = growMemory(f, end, gas)
                    if gas < 0 { return halt1(f) }
                }
                sp.pointee = UInt256(bigEndian: UnsafeRawPointer(f.pointee.mem! + Int(item.imm)))
                sp += 1
            case .mstoreImm:
                let end = Int(item.imm) &+ 32
                if end > f.pointee.memSize {
                    gas = growMemory(f, end, gas)
                    if gas < 0 { return halt1(f) }
                }
                sp[-1].storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem! + Int(item.imm)))
                sp -= 1
            }
            ip += 1
        }
    }
}
