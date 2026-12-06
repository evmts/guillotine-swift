/// Tier 0: the cold baseline interpreter.
///
/// Runs raw bytecode with no upfront analysis. Every opcode pays its static gas and has its
/// stack bounds checked from one table lookup; jump destinations are validated locally and
/// cached lazily, so a cold contract is never scanned in full.
/// The program counter, stack pointer and gas counter live in locals for the whole loop.
extension EVM {
    @inline(__always)
    private func halt(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        f.pointee.gas = 0
        return .error
    }

    /// Validates a jump destination the frame's bitmap does not know yet.
    @inline(never)
    private func validateJump(_ f: UnsafeMutablePointer<Frame>, _ dest: Int) -> Bool {
        let code = f.pointee.code!.takeUnretainedValue()
        let valid = code.validateJumpdest(dest, &jumpdestProofs)
        f.pointee.jumpdests = code.jumpdests
        return valid
    }

    @inline(never)
    func runTier0(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        tier0Loop(f, NoHook.self)
    }

    /// Tier 0 with the probe's step callback before every opcode.
    @inline(never)
    func runTier0Probed(_ f: UnsafeMutablePointer<Frame>) -> Exit {
        tier0Loop(f, ProbeHook.self)
    }

    @inline(__always)
    private func tier0Loop<H: ExecHook>(_ f: UnsafeMutablePointer<Frame>, _: H.Type) -> Exit {
        let code = f.pointee.codePtr
        let codeLen = UInt64(f.pointee.codeLen)
        let base = f.pointee.stackBase!
        let table = opTable
        var pc = f.pointee.pc
        var sp = f.pointee.sp
        var gas = f.pointee.gas
        // Backward jumps taken by this frame on Tier 0; past the limit the frame moves to Tier 1.
        var backJumps = f.pointee.backJumps
        let promoteAfter = tierPolicy == .adaptive ? osrBackJumps : Int.max

        while true {
            let op = code[pc]
            H.step(self, f, pc, op, gas, sp)
            let info = table[Int(op)]
            gas &-= Int64(info.gas)
            let height = sp - base
            if gas < 0 || UInt(bitPattern: height &- Int(info.minStack)) > UInt(info.span) { return halt(f) }

            switch op {
            case 0x00:
                f.pointee.gas = gas
                return .stop
            case 0x01:
                sp[-2] = sp[-1] &+ sp[-2]
                sp -= 1
            case 0x02:
                sp[-2] = sp[-1] &* sp[-2]
                sp -= 1
            case 0x03:
                sp[-2] = sp[-1] &- sp[-2]
                sp -= 1
            case 0x04:
                sp[-2] = sp[-1] / sp[-2]
                sp -= 1
            case 0x05:
                sp[-2] = sp[-1].signedDivided(by: sp[-2])
                sp -= 1
            case 0x06:
                sp[-2] = sp[-1] % sp[-2]
                sp -= 1
            case 0x07:
                sp[-2] = sp[-1].signedRemainder(dividingBy: sp[-2])
                sp -= 1
            case 0x08:
                sp[-3] = UInt256.addMod(sp[-1], sp[-2], sp[-3])
                sp -= 2
            case 0x09:
                sp[-3] = UInt256.mulMod(sp[-1], sp[-2], sp[-3])
                sp -= 2
            case 0x0A:
                let exponent = sp[-2]
                gas &-= expByteGas &* Int64(exponent.byteLength)
                if gas < 0 { return halt(f) }
                sp[-2] = sp[-1].power(exponent)
                sp -= 1
            case 0x0B:
                sp[-2] = sp[-2].signExtend(sp[-1])
                sp -= 1
            case 0x10:
                sp[-2] = sp[-1] < sp[-2] ? .one : .zero
                sp -= 1
            case 0x11:
                sp[-2] = sp[-2] < sp[-1] ? .one : .zero
                sp -= 1
            case 0x12:
                sp[-2] = sp[-1].signedLessThan(sp[-2]) ? .one : .zero
                sp -= 1
            case 0x13:
                sp[-2] = sp[-2].signedLessThan(sp[-1]) ? .one : .zero
                sp -= 1
            case 0x14:
                sp[-2] = sp[-1] == sp[-2] ? .one : .zero
                sp -= 1
            case 0x15:
                sp[-1] = sp[-1].isZero ? .one : .zero
            case 0x16:
                sp[-2] = sp[-1] & sp[-2]
                sp -= 1
            case 0x17:
                sp[-2] = sp[-1] | sp[-2]
                sp -= 1
            case 0x18:
                sp[-2] = sp[-1] ^ sp[-2]
                sp -= 1
            case 0x19:
                sp[-1] = ~sp[-1]
            case 0x1A:
                sp[-2] = sp[-2].byte(sp[-1])
                sp -= 1
            case 0x1B:
                sp[-2] = sp[-2].shl(sp[-1])
                sp -= 1
            case 0x1C:
                sp[-2] = sp[-2].shr(sp[-1])
                sp -= 1
            case 0x1D:
                sp[-2] = sp[-2].sar(sp[-1])
                sp -= 1
            case 0x1E:
                sp[-1] = UInt256(UInt64(sp[-1].leadingZeroBitCount))
            case 0x20:
                gas = opKeccak(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 1

            case 0x30:
                sp.pointee = f.pointee.address.word
                sp += 1
            case 0x31:
                gas = opBalance(sp, gas)
                if gas < 0 { return halt(f) }
            case 0x32:
                sp.pointee = origin.word
                sp += 1
            case 0x33:
                sp.pointee = f.pointee.caller.word
                sp += 1
            case 0x34:
                sp.pointee = f.pointee.value
                sp += 1
            case 0x35:
                opCalldataLoad(f, sp)
            case 0x36:
                sp.pointee = UInt256(UInt64(f.pointee.inputLen))
                sp += 1
            case 0x37:
                gas = opCalldataCopy(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 3
            case 0x38:
                sp.pointee = UInt256(codeLen)
                sp += 1
            case 0x39:
                gas = opCodeCopy(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 3
            case 0x3A:
                sp.pointee = gasPrice
                sp += 1
            case 0x3B:
                gas = opExtCodeSize(sp, gas)
                if gas < 0 { return halt(f) }
            case 0x3C:
                gas = opExtCodeCopy(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 4
            case 0x3D:
                sp.pointee = UInt256(UInt64(f.pointee.retLen))
                sp += 1
            case 0x3E:
                gas = opReturnDataCopy(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 3
            case 0x3F:
                gas = opExtCodeHash(sp, gas)
                if gas < 0 { return halt(f) }

            case 0x40:
                opBlockHash(sp)
            case 0x41:
                sp.pointee = block.coinbase.word
                sp += 1
            case 0x42:
                sp.pointee = UInt256(block.timestamp)
                sp += 1
            case 0x43:
                sp.pointee = UInt256(block.number)
                sp += 1
            case 0x44:
                sp.pointee = block.prevrandao
                sp += 1
            case 0x45:
                sp.pointee = UInt256(block.gasLimit)
                sp += 1
            case 0x46:
                sp.pointee = block.chainId
                sp += 1
            case 0x47:
                sp.pointee = opSelfBalance(f)
                sp += 1
            case 0x48:
                sp.pointee = block.baseFee
                sp += 1
            case 0x49:
                opBlobHash(sp)
            case 0x4A:
                sp.pointee = block.blobBaseFee
                sp += 1

            case 0x50:
                sp -= 1
            case 0x51:
                let offset = sp[-1]
                gas = expandMemory(f, offset, fixed: 32, gas)
                if gas < 0 { return halt(f) }
                sp[-1] = UInt256(bigEndian: UnsafeRawPointer(f.pointee.mem! + Int(offset.w0)))
            case 0x52:
                let offset = sp[-1]
                gas = expandMemory(f, offset, fixed: 32, gas)
                if gas < 0 { return halt(f) }
                sp[-2].storeBigEndian(UnsafeMutableRawPointer(f.pointee.mem! + Int(offset.w0)))
                sp -= 2
            case 0x53:
                let offset = sp[-1]
                gas = expandMemory(f, offset, fixed: 1, gas)
                if gas < 0 { return halt(f) }
                f.pointee.mem![Int(offset.w0)] = UInt8(truncatingIfNeeded: sp[-2].w0)
                sp -= 2
            case 0x54:
                gas = opSload(f, sp, gas)
                if gas < 0 { return halt(f) }
            case 0x55:
                gas = opSstore(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 2
            case 0x56:
                let target = sp[-1]
                sp -= 1
                if !target.fitsUInt64 || target.w0 >= codeLen { return halt(f) }
                let dest = Int(target.w0)
                if code[dest] != 0x5B { return halt(f) }
                if let map = f.pointee.jumpdests, (map[dest >> 6] >> UInt64(dest & 63)) & 1 == 1 {
                } else if !validateJump(f, dest) {
                    return halt(f)
                }
                if dest <= pc {
                    backJumps &+= 1
                    if backJumps > promoteAfter {
                        f.pointee.backJumps = backJumps
                        f.pointee.pc = dest
                        f.pointee.sp = sp
                        f.pointee.gas = gas
                        return .promote
                    }
                }
                pc = dest
                continue
            case 0x57:
                let target = sp[-1]
                let condition = sp[-2]
                sp -= 2
                if !condition.isZero {
                    if !target.fitsUInt64 || target.w0 >= codeLen { return halt(f) }
                    let dest = Int(target.w0)
                    if code[dest] != 0x5B { return halt(f) }
                    if let map = f.pointee.jumpdests, (map[dest >> 6] >> UInt64(dest & 63)) & 1 == 1 {
                    } else if !validateJump(f, dest) {
                        return halt(f)
                    }
                    if dest <= pc {
                        backJumps &+= 1
                        if backJumps > promoteAfter {
                            f.pointee.backJumps = backJumps
                            f.pointee.pc = dest
                            f.pointee.sp = sp
                            f.pointee.gas = gas
                            return .promote
                        }
                    }
                    pc = dest
                    continue
                }
            case 0x58:
                sp.pointee = UInt256(UInt64(pc))
                sp += 1
            case 0x59:
                sp.pointee = UInt256(UInt64(f.pointee.memSize))
                sp += 1
            case 0x5A:
                sp.pointee = UInt256(UInt64(gas))
                sp += 1
            case 0x5B:
                break
            case 0x5C:
                opTload(f, sp)
            case 0x5D:
                gas = opTstore(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 2
            case 0x5E:
                gas = opMcopy(f, sp, gas)
                if gas < 0 { return halt(f) }
                sp -= 3
            case 0x5F:
                sp.pointee = .zero
                sp += 1

            case 0x60:
                sp.pointee = UInt256(UInt64(code[pc &+ 1]))
                sp += 1
                pc &+= 1
            case 0x61...0x67:
                let n = Int(op) &- 0x5F
                let raw = UnsafeRawPointer(code + pc + 1).loadUnaligned(as: UInt64.self).byteSwapped
                sp.pointee = UInt256(raw >> UInt64((8 &- n) << 3))
                sp += 1
                pc &+= n
            case 0x68...0x7F:
                let n = Int(op) &- 0x5F
                sp.pointee = UInt256(bigEndian: UnsafeRawPointer(code + pc + 1)).shiftedRight((32 &- n) << 3)
                sp += 1
                pc &+= n

            case 0x80...0x8F:
                sp.pointee = sp[0x7F &- Int(op)]
                sp += 1
            case 0x90...0x9F:
                let n = Int(op) &- 0x8F
                let top = sp[-1]
                sp[-1] = sp[-1 &- n]
                sp[-1 &- n] = top

            case 0xA0...0xA4:
                let topics = Int(op) &- 0xA0
                gas = opLog(f, sp, gas, topics)
                if gas < 0 { return halt(f) }
                sp -= 2 + topics

            case 0xF0, 0xF5:
                f.pointee.pc = pc &+ 1
                let status = opCreate(f, sp, gas, op == 0xF5)
                if status == 1 { return halt(f) }
                sp -= op == 0xF5 ? 3 : 2
                gas = f.pointee.gas
                if status == 2 {
                    f.pointee.sp = sp
                    f.pointee.backJumps = backJumps
                    return .call
                }
            case 0xF1, 0xF2, 0xF4, 0xFA:
                f.pointee.pc = pc &+ 1
                let status = opCall(f, sp, gas, op)
                if status == 1 { return halt(f) }
                sp -= op == 0xF1 || op == 0xF2 ? 6 : 5
                gas = f.pointee.gas
                if status == 2 {
                    f.pointee.sp = sp
                    f.pointee.backJumps = backJumps
                    return .call
                }
            case 0xF3, 0xFD:
                let offset = sp[-1]
                let size = sp[-2]
                gas = expandMemory(f, offset, size, gas)
                if gas < 0 { return halt(f) }
                f.pointee.outSize = Int(size.w0)
                f.pointee.outOffset = size.isZero ? 0 : Int(offset.w0)
                f.pointee.gas = gas
                return op == 0xF3 ? .ret : .revert
            case 0xFF:
                gas = opSelfdestruct(f, sp, gas)
                if gas < 0 { return halt(f) }
                f.pointee.gas = gas
                return .stop
            default:
                return halt(f)
            }
            pc &+= 1
        }
    }
}
