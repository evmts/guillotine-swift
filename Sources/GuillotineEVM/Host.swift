import CEvmDeps
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Slow-path opcode implementations shared by both interpreter tiers.
///
/// Convention: `sp` points one past the top of the stack and is not moved here (the caller
/// adjusts it by the opcode's fixed stack effect). Each function takes the remaining gas and
/// returns the gas left afterwards; a negative result is an exceptional halt.
extension EVM {
    /// Copies `count` bytes from `src[offset...]` to `dst`, zero-filling past the end of the source.
    @inline(__always)
    static func copyPadded(_ dst: UnsafeMutablePointer<UInt8>, _ src: UnsafePointer<UInt8>?, _ srcLen: Int, _ offset: UInt256, _ count: Int) {
        if !offset.fitsUInt64 || offset.w0 >= UInt64(srcLen) {
            dst.update(repeating: 0, count: count)
            return
        }
        let start = Int(offset.w0)
        let n = Swift.min(count, srcLen - start)
        dst.update(from: src! + start, count: n)
        if n < count { (dst + n).update(repeating: 0, count: count - n) }
    }

    @inline(__always)
    static func wordCount(_ bytes: Int) -> Int64 { Int64((bytes + 31) >> 5) }

    @inline(never)
    func opKeccak(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let offset = sp[-1]
        let size = sp[-2]
        var gas = expandMemory(f, offset, size, gas)
        if gas < 0 { return gas }
        let n = Int(size.w0)
        gas -= 6 * EVM.wordCount(n)
        if gas < 0 { return gas }
        if n == 0 {
            sp[-2] = emptyCodeHash
        } else {
            // The C side writes the digest straight into the stack slot as four native limbs.
            cevm_keccak256_word(f.pointee.mem! + Int(offset.w0), n, UnsafeMutableRawPointer(sp - 2).assumingMemoryBound(to: UInt64.self))
        }
        return gas
    }

    @inline(never)
    func opBalance(_ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let address = Address(word: sp[-1])
        let i = state.accountIndex(address)
        var gas = gas
        if isBerlin && accessIsCold(i, address) { gas -= 2500 }
        sp[-1] = state.accounts[i].balance
        return gas
    }

    @inline(never)
    func opCalldataLoad(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>) {
        let offset = sp[-1]
        let len = f.pointee.inputLen
        if !offset.fitsUInt64 || offset.w0 >= UInt64(len) {
            sp[-1] = .zero
            return
        }
        let start = Int(offset.w0)
        if start + 32 <= len {
            sp[-1] = UInt256(bigEndian: UnsafeRawPointer(f.pointee.input! + start))
            return
        }
        sp[-1] = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32) { buf in
            EVM.copyPadded(buf.baseAddress!, f.pointee.input, len, offset, 32)
            return UInt256(bigEndian: UnsafeRawPointer(buf.baseAddress!))
        }
    }

    /// CALLDATACOPY, CODECOPY and the copy half of EXTCODECOPY: stack is (destOffset, offset, size) at `sp[-1...-3]`.
    @inline(__always)
    func copyToMemory(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64, _ src: UnsafePointer<UInt8>?, _ srcLen: Int) -> Int64 {
        let dest = sp[-1]
        let size = sp[-3]
        var gas = expandMemory(f, dest, size, gas)
        if gas < 0 { return gas }
        let n = Int(size.w0)
        if n == 0 { return gas }
        gas -= 3 * EVM.wordCount(n)
        if gas < 0 { return gas }
        EVM.copyPadded(f.pointee.mem! + Int(dest.w0), src, srcLen, sp[-2], n)
        return gas
    }

    @inline(never)
    func opCalldataCopy(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        copyToMemory(f, sp, gas, f.pointee.input, f.pointee.inputLen)
    }

    @inline(never)
    func opCodeCopy(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        copyToMemory(f, sp, gas, UnsafePointer(f.pointee.codePtr), f.pointee.codeLen)
    }

    @inline(never)
    func opExtCodeSize(_ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let address = Address(word: sp[-1])
        let i = state.accountIndex(address)
        var gas = gas
        if isBerlin && accessIsCold(i, address) { gas -= 2500 }
        sp[-1] = UInt256(UInt64(state.accounts[i].code?.count ?? 0))
        return gas
    }

    @inline(never)
    func opExtCodeCopy(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let address = Address(word: sp[-1])
        let i = state.accountIndex(address)
        var gas = gas
        if isBerlin && accessIsCold(i, address) { gas -= 2500 }
        if gas < 0 { return gas }
        let code = state.accounts[i].code
        return copyToMemory(f, sp - 1, gas, code.map { UnsafePointer($0.ptr) }, code?.count ?? 0)
    }

    @inline(never)
    func opExtCodeHash(_ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let address = Address(word: sp[-1])
        let i = state.accountIndex(address)
        var gas = gas
        if isBerlin && accessIsCold(i, address) { gas -= 2500 }
        if !state.accounts[i].exists || state.accounts[i].isEmpty {
            sp[-1] = .zero
        } else {
            sp[-1] = state.accounts[i].code?.hash ?? emptyCodeHash
        }
        return gas
    }

    @inline(never)
    func opReturnDataCopy(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let dest = sp[-1]
        let offset = sp[-2]
        let size = sp[-3]
        let available = UInt64(f.pointee.retLen)
        // Reading past the end of the return data is an exceptional halt (EIP-211).
        if !offset.fitsUInt64 || !size.fitsUInt64 || offset.w0 > available || size.w0 > available - offset.w0 { return -1 }
        var gas = expandMemory(f, dest, size, gas)
        if gas < 0 { return gas }
        let n = Int(size.w0)
        if n == 0 { return gas }
        gas -= 3 * EVM.wordCount(n)
        if gas < 0 { return gas }
        (f.pointee.mem! + Int(dest.w0)).update(from: f.pointee.ret! + Int(offset.w0), count: n)
        return gas
    }

    @inline(never)
    func opMcopy(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let dest = sp[-1]
        let src = sp[-2]
        let size = sp[-3]
        var gas = expandMemory(f, dest, size, gas)
        if gas < 0 { return gas }
        gas = expandMemory(f, src, size, gas)
        if gas < 0 { return gas }
        let n = Int(size.w0)
        if n == 0 { return gas }
        gas -= 3 * EVM.wordCount(n)
        if gas < 0 { return gas }
        let mem = f.pointee.mem!
        // The ranges may overlap; `update(from:count:)` has memmove semantics.
        (mem + Int(dest.w0)).update(from: mem + Int(src.w0), count: n)
        return gas
    }

    @inline(never)
    func opBlockHash(_ sp: UnsafeMutablePointer<UInt256>) {
        sp[-1] = blockHash(sp[-1])
    }

    @inline(never)
    func opBlobHash(_ sp: UnsafeMutablePointer<UInt256>) {
        let index = sp[-1]
        sp[-1] = index.fitsUInt64 && index.w0 < UInt64(blobHashes.count) ? blobHashes[Int(index.w0)] : .zero
    }

    @inline(never)
    func opSelfBalance(_ f: UnsafeMutablePointer<Frame>) -> UInt256 {
        state.accounts[f.pointee.addressIndex].balance
    }

    // MARK: Storage

    @inline(never)
    func opSload(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        let (value, cold) = state.sload(f.pointee.addressIndex, sp[-1])
        sp[-1] = value
        return cold && isBerlin ? gas - 2000 : gas
    }

    @inline(never)
    func opSstore(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        if f.pointee.isStatic { return -1 }
        // EIP-2200: SSTORE fails when no more than the call stipend is left.
        if fork >= .istanbul && gas <= Gas.callStipend { return -1 }
        let value = sp[-2]
        let (original, current, cold) = state.sstore(f.pointee.addressIndex, sp[-1], value)
        var cost: Int64
        if fork < .constantinople || fork == .petersburg {
            cost = current.isZero && !value.isZero ? 20000 : 5000
            if !current.isZero && value.isZero { state.refund += 15000 }
        } else {
            let sloadGas: Int64 = isBerlin ? 100 : fork >= .istanbul ? 800 : 200
            let resetGas: Int64 = isBerlin ? 2900 : 5000
            let clearRefund: Int64 = isLondon ? 4800 : 15000
            if current == value {
                cost = sloadGas
            } else if original == current {
                if original.isZero {
                    cost = 20000
                } else {
                    cost = resetGas
                    if value.isZero { state.refund += clearRefund }
                }
            } else {
                cost = sloadGas
                if !original.isZero {
                    if current.isZero {
                        state.refund -= clearRefund
                    } else if value.isZero {
                        state.refund += clearRefund
                    }
                }
                if original == value {
                    state.refund += original.isZero ? 20000 - sloadGas : resetGas - sloadGas
                }
            }
            if cold && isBerlin { cost += Gas.coldSload }
        }
        return gas - cost
    }

    @inline(never)
    func opTload(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>) {
        sp[-1] = state.tload(f.pointee.addressIndex, sp[-1])
    }

    @inline(never)
    func opTstore(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        if f.pointee.isStatic { return -1 }
        state.tstore(f.pointee.addressIndex, sp[-1], sp[-2])
        return gas
    }

    /// LOG0...LOG4: stack is (offset, size, topics...).
    @inline(never)
    func opLog(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64, _ topicCount: Int) -> Int64 {
        if f.pointee.isStatic { return -1 }
        let offset = sp[-1]
        let size = sp[-2]
        var gas = expandMemory(f, offset, size, gas)
        if gas < 0 { return gas }
        let n = Int(size.w0)
        gas -= 8 * Int64(n)
        if gas < 0 { return gas }
        // Topics are read in place from the stack: topic i is sp[-3 - i].
        state.addLog(
            f.pointee.address, topics: UnsafePointer(sp - 3), topicCount: topicCount,
            data: n > 0 ? UnsafePointer(f.pointee.mem! + Int(offset.w0)) : nil, dataCount: n)
        return gas
    }

    // MARK: SELFDESTRUCT

    @inline(never)
    func opSelfdestruct(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gas: Int64) -> Int64 {
        if f.pointee.isStatic { return -1 }
        let beneficiary = Address(word: sp[-1])
        let bi = state.accountIndex(beneficiary)
        let si = f.pointee.addressIndex
        var gas = gas
        if isBerlin && accessIsCold(bi, beneficiary) { gas -= Gas.coldAccountAccess }
        let balance = state.accounts[si].balance
        if isTangerine {
            if !isSpurious {
                if !state.accounts[bi].exists { gas -= Gas.newAccount }
            } else if !balance.isZero && (!state.accounts[bi].exists || state.accounts[bi].isEmpty) {
                gas -= Gas.newAccount
            }
        }
        if gas < 0 { return gas }
        if !isLondon && state.accounts[si].destructedEpoch != state.epoch { state.refund += Gas.selfdestructRefund }
        // EIP-6780: from Cancun only a contract created in this transaction is deleted.
        let destroy = !isCancun || state.accounts[si].createdEpoch == state.epoch
        if destroy {
            if bi != si {
                state.addBalance(bi, balance, create: !isSpurious)
                if isSpurious { state.touch(bi) }
            }
            state.markDestructed(si)
        } else if bi != si {
            state.setBalance(si, .zero)
            state.addBalance(bi, balance, create: false)
            state.touch(bi)
        }
        return gas
    }

    // MARK: CALL family

    /// CALL, CALLCODE, DELEGATECALL and STATICCALL.
    ///
    /// Returns 0 when the call completed inline (the result is in the result slot and
    /// `f.gas` holds the remaining gas), 1 on an exceptional halt, and 2 when a child frame
    /// was prepared at `depth + 1` (`f.gas` holds the caller's gas without the forwarded part).
    @inline(never)
    func opCall(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gasIn: Int64, _ op: UInt8) -> Int {
        let hasValue = op == 0xF1 || op == 0xF2
        let gasArg = sp[-1]
        let to = Address(word: sp[-2])
        let value = hasValue ? sp[-3] : UInt256.zero
        let args = hasValue ? sp - 4 : sp - 3
        let inOffset = args[0]
        let inSize = args[-1]
        let outOffset = args[-2]
        let outSize = args[-3]
        let resultSlot = args - 3
        let transfersValue = !value.isZero
        if op == 0xF1 && transfersValue && f.pointee.isStatic { return 1 }

        var gas = expandMemory(f, inOffset, inSize, gasIn)
        if gas < 0 { return 1 }
        gas = expandMemory(f, outOffset, outSize, gas)
        if gas < 0 { return 1 }

        let ti = state.accountIndex(to)
        if isBerlin && accessIsCold(ti, to) { gas -= 2500 }
        var code = state.accounts[ti].code
        if isPrague, let designator = code, designator.isDelegation {
            // EIP-7702: run the delegate's code in the context the call would have used.
            let delegate = designator.delegate
            let di = state.accountIndex(delegate)
            gas -= accessIsCold(di, delegate) ? Gas.coldAccountAccess : Gas.warmAccess
            code = state.accounts[di].code
        }
        if transfersValue { gas -= Gas.callValue }
        if op == 0xF1 {
            if !isSpurious {
                if !state.accounts[ti].exists { gas -= Gas.newAccount }
            } else if transfersValue && (!state.accounts[ti].exists || state.accounts[ti].isEmpty) {
                gas -= Gas.newAccount
            }
        }
        if gas < 0 { return 1 }

        var childGas: Int64
        if isTangerine {
            // EIP-150: forward at most all but one 64th of the remaining gas.
            let allowed = gas - gas / 64
            childGas = gasArg.fitsUInt64 && gasArg.w0 < UInt64(allowed) ? Int64(gasArg.w0) : allowed
        } else {
            if !gasArg.fitsUInt64 || gasArg.w0 > UInt64(gas) { return 1 }
            childGas = Int64(gasArg.w0)
        }
        gas -= childGas
        if transfersValue { childGas += Gas.callStipend }
        f.pointee.ret = nil
        f.pointee.retLen = 0

        let si = f.pointee.addressIndex
        if f.pointee.depth >= Gas.callDepthLimit || (transfersValue && state.accounts[si].balance < value) {
            resultSlot.pointee = .zero
            f.pointee.gas = gas + childGas
            return 0
        }

        let snapshot = state.snapshot()
        if op == 0xF1 {
            if transfersValue {
                state.setBalance(si, state.accounts[si].balance &- value)
                state.addBalance(ti, value, create: false)
            } else if !isSpurious {
                state.addBalance(ti, .zero, create: true)
            } else {
                state.touch(ti)
            }
        } else if op == 0xFA {
            state.touch(ti)
        }

        let inLen = Int(inSize.w0)
        let input: UnsafePointer<UInt8>? = inSize.isZero ? nil : UnsafePointer(f.pointee.mem! + Int(inOffset.w0))
        let outLen = outSize.isZero ? 0 : Int(outSize.w0)
        let outAt = outSize.isZero ? 0 : Int(outOffset.w0)

        let precompile = precompileID(to)
        if precompile != 0 {
            let left = runPrecompile(f, precompile, input, inSize.isZero ? 0 : inLen, childGas)
            if left < 0 {
                state.revert(to: snapshot)
                resultSlot.pointee = .zero
                f.pointee.gas = gas
            } else {
                let n = Swift.min(outLen, f.pointee.retLen)
                if n > 0 { (f.pointee.mem! + outAt).update(from: f.pointee.ret!, count: n) }
                resultSlot.pointee = .one
                f.pointee.gas = gas + left
            }
            return 0
        }

        guard let code else {
            resultSlot.pointee = .one
            f.pointee.gas = gas + childGas
            return 0
        }

        let child = enterFrame(f.pointee.depth + 1, code)
        child.pointee.gas = childGas
        child.pointee.input = input
        child.pointee.inputLen = inSize.isZero ? 0 : inLen
        child.pointee.isCreate = false
        child.pointee.snapshot = snapshot
        child.pointee.parentOutOffset = outAt
        child.pointee.parentOutSize = outLen
        switch op {
        case 0xF1:
            child.pointee.address = to
            child.pointee.addressIndex = ti
            child.pointee.caller = f.pointee.address
            child.pointee.value = value
            child.pointee.isStatic = f.pointee.isStatic
        case 0xF2:
            child.pointee.address = f.pointee.address
            child.pointee.addressIndex = si
            child.pointee.caller = f.pointee.address
            child.pointee.value = value
            child.pointee.isStatic = f.pointee.isStatic
        case 0xF4:
            child.pointee.address = f.pointee.address
            child.pointee.addressIndex = si
            child.pointee.caller = f.pointee.caller
            child.pointee.value = f.pointee.value
            child.pointee.isStatic = f.pointee.isStatic
        default:
            child.pointee.address = to
            child.pointee.addressIndex = ti
            child.pointee.caller = f.pointee.address
            child.pointee.value = .zero
            child.pointee.isStatic = true
        }
        f.pointee.gas = gas
        return 2
    }

    /// Runs a precompile with `gasLimit`. On success stores the output as the frame's return
    /// data and returns the gas left; returns -1 on failure.
    func runPrecompile(_ f: UnsafeMutablePointer<Frame>, _ id: UInt32, _ input: UnsafePointer<UInt8>?, _ inputLen: Int, _ gasLimit: Int64) -> Int64 {
        var used: UInt64 = 0
        var out: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        let ok = cevm_precompile_run(id, Int32(fork.rawValue), input, inputLen, UInt64(gasLimit), &used, &out, &outLen)
        if ok == 0 { return -1 }
        if outLen > 0 {
            if outLen > f.pointee.retCap {
                f.pointee.retBuf?.deallocate()
                let cap = Swift.max(outLen, 256)
                f.pointee.retBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
                f.pointee.retCap = cap
            }
            f.pointee.retBuf!.update(from: out!, count: outLen)
            f.pointee.ret = UnsafePointer(f.pointee.retBuf)
        }
        f.pointee.retLen = outLen
        free(out)
        return gasLimit - Int64(used)
    }

    // MARK: CREATE family

    /// CREATE and CREATE2. Same return convention as `opCall`.
    @inline(never)
    func opCreate(_ f: UnsafeMutablePointer<Frame>, _ sp: UnsafeMutablePointer<UInt256>, _ gasIn: Int64, _ isCreate2: Bool) -> Int {
        if f.pointee.isStatic { return 1 }
        let value = sp[-1]
        let offset = sp[-2]
        let size = sp[-3]
        let resultSlot = isCreate2 ? sp - 4 : sp - 3
        // EIP-3860: init code above the limit is an exceptional halt.
        if isShanghai && (!size.fitsUInt64 || size.w0 > UInt64(Gas.maxInitcodeSize)) { return 1 }
        var gas = expandMemory(f, offset, size, gasIn)
        if gas < 0 { return 1 }
        let len = Int(size.w0)
        let words = EVM.wordCount(len)
        if isShanghai { gas -= 2 * words }
        if isCreate2 { gas -= 6 * words }
        if gas < 0 { return 1 }
        f.pointee.ret = nil
        f.pointee.retLen = 0

        let si = f.pointee.addressIndex
        let nonce = state.accounts[si].nonce
        if f.pointee.depth >= Gas.callDepthLimit || state.accounts[si].balance < value || nonce == UInt64.max {
            resultSlot.pointee = .zero
            f.pointee.gas = gas
            return 0
        }
        var childGas = gas
        if isTangerine { childGas = gas - gas / 64 }
        gas -= childGas
        state.setNonce(si, nonce + 1)

        let initcode: UnsafePointer<UInt8>? = len > 0 ? UnsafePointer(f.pointee.mem! + Int(offset.w0)) : nil
        let address: Address
        if isCreate2 {
            address = create2Address(f.pointee.address, sp[-4], len > 0 ? keccak256(initcode, len) : emptyCodeHash)
        } else {
            address = createAddress(f.pointee.address, nonce)
        }
        let ni = state.accountIndex(address)
        if isBerlin { _ = state.warm(ni) }
        if hasCollision(ni) {
            resultSlot.pointee = .zero
            f.pointee.gas = gas
            return 0
        }
        let snapshot = state.snapshot()
        beginCreate(ni, from: si, value)

        let child = enterFrame(f.pointee.depth + 1, Code(start: initcode, count: len))
        child.pointee.gas = childGas
        child.pointee.input = nil
        child.pointee.inputLen = 0
        child.pointee.isCreate = true
        child.pointee.snapshot = snapshot
        child.pointee.parentOutOffset = 0
        child.pointee.parentOutSize = 0
        child.pointee.address = address
        child.pointee.addressIndex = ni
        child.pointee.caller = f.pointee.address
        child.pointee.value = value
        child.pointee.isStatic = false
        f.pointee.gas = gas
        return 2
    }

    /// True when a contract cannot be created at the account: it has a nonce, code, or storage (EIP-684, EIP-7610).
    func hasCollision(_ i: Int) -> Bool {
        state.accounts[i].nonce != 0 || state.accounts[i].code != nil || state.accounts[i].storageCount != 0
    }

    /// Brings the new contract account into existence and moves the endowment.
    func beginCreate(_ ni: Int, from si: Int, _ value: UInt256) {
        state.journalAccount(ni)
        state.accounts[ni].exists = true
        state.accounts[ni].createdEpoch = state.epoch
        if isSpurious { state.accounts[ni].nonce = 1 }
        if !value.isZero {
            state.setBalance(si, state.accounts[si].balance &- value)
            state.setBalance(ni, state.accounts[ni].balance &+ value)
        }
    }
}
