import CEvmDeps

public struct AccessListEntry: Sendable {
    public var address: Address
    public var keys: [UInt256]

    public init(address: Address, keys: [UInt256]) {
        self.address = address
        self.keys = keys
    }
}

/// One EIP-7702 authorization tuple.
public struct Authorization: Sendable {
    public var chainId: UInt256
    public var address: Address
    /// nil when the encoded nonce does not fit in 64 bits (the tuple is then skipped).
    public var nonce: UInt64?
    public var yParity: UInt256
    public var r: UInt256
    public var s: UInt256

    public init(chainId: UInt256, address: Address, nonce: UInt64?, yParity: UInt256, r: UInt256, s: UInt256) {
        self.chainId = chainId
        self.address = address
        self.nonce = nonce
        self.yParity = yParity
        self.r = r
        self.s = s
    }
}

/// Reasons a transaction is invalid. Raw values are the EEST `TransactionException` names.
public enum TxError: String, Error, Sendable {
    case intrinsicGasTooLow = "INTRINSIC_GAS_TOO_LOW"
    case intrinsicGasBelowFloor = "INTRINSIC_GAS_BELOW_FLOOR_GAS_COST"
    case nonceIsMax = "NONCE_IS_MAX"
    case initcodeSizeExceeded = "INITCODE_SIZE_EXCEEDED"
    case gasLimitExceedsMaximum = "GAS_LIMIT_EXCEEDS_MAXIMUM"
    case gasAllowanceExceeded = "GAS_ALLOWANCE_EXCEEDED"
    case blobGasAllowanceExceeded = "TYPE_3_TX_MAX_BLOB_GAS_ALLOWANCE_EXCEEDED"
    case blobCountExceeded = "TYPE_3_TX_BLOB_COUNT_EXCEEDED"
    case invalidSignature = "INVALID_SIGNATURE_VRS"
    case invalidChainId = "INVALID_CHAINID"
    case priorityGreaterThanMaxFee = "PRIORITY_GREATER_THAN_MAX_FEE_PER_GAS"
    case insufficientMaxFeePerGas = "INSUFFICIENT_MAX_FEE_PER_GAS"
    case zeroBlobs = "TYPE_3_TX_ZERO_BLOBS"
    case invalidBlobVersionedHash = "TYPE_3_TX_INVALID_BLOB_VERSIONED_HASH"
    case insufficientMaxFeePerBlobGas = "INSUFFICIENT_MAX_FEE_PER_BLOB_GAS"
    case blobCreate = "TYPE_3_TX_CONTRACT_CREATION"
    case setCodeCreate = "TYPE_4_TX_CONTRACT_CREATION"
    case emptyAuthorizationList = "TYPE_4_EMPTY_AUTHORIZATION_LIST"
    case nonceTooLow = "NONCE_MISMATCH_TOO_LOW"
    case nonceTooHigh = "NONCE_MISMATCH_TOO_HIGH"
    case gasPriceOverflow = "GASLIMIT_PRICE_PRODUCT_OVERFLOW"
    case insufficientFunds = "INSUFFICIENT_ACCOUNT_FUNDS"
    case senderNotEOA = "SENDER_NOT_EOA"
    case type1PreFork = "TYPE_1_TX_PRE_FORK"
    case type2PreFork = "TYPE_2_TX_PRE_FORK"
    case type3PreFork = "TYPE_3_TX_PRE_FORK"
    case type4PreFork = "TYPE_4_TX_PRE_FORK"
}

public struct Transaction: Sendable {
    /// EIP-2718 type: 0 legacy, 1 access list, 2 dynamic fee, 3 blob, 4 set code.
    public var type = 0
    public var sender = Address.zero
    /// nil for a contract creation.
    public var to: Address?
    public var value = UInt256.zero
    public var data: [UInt8] = []
    public var gasLimit: UInt64 = 0
    /// nil skips the nonce check.
    public var nonce: UInt64?
    /// Gas price of type 0 and 1 transactions.
    public var gasPrice = UInt256.zero
    public var maxFeePerGas = UInt256.zero
    public var maxPriorityFeePerGas = UInt256.zero
    public var accessList: [AccessListEntry] = []
    public var blobHashes: [UInt256] = []
    public var maxFeePerBlobGas = UInt256.zero
    public var authorizations: [Authorization] = []
    /// A signature or chain ID defect found while decoding the signed envelope. `transact`
    /// reports it at the point in the validation order where consensus clients report it.
    public var envelopeError: TxError?

    public init() {}
}

public struct TxResult: Sendable {
    /// Set when the transaction is invalid: nothing was executed and state is unchanged.
    public var error: TxError?
    /// True when execution finished without a revert or an exceptional halt.
    public var success = false
    public var gasUsed: UInt64 = 0
    /// Number of output bytes; read them from `EVM.output`.
    public var outputCount = 0
    public var createdAddress: Address?

    public init() {}
}

extension EVM {
    static let gasPerBlob: UInt64 = 131_072

    /// Blob base fee for `excessBlobGas` (EIP-4844 `fake_exponential` with the fork's update fraction).
    public static func blobBaseFee(excessBlobGas: UInt64, fork: Fork) -> UInt256 {
        let denominator = UInt256(fork >= .prague ? 5_007_716 : 3_338_477)
        let numerator = UInt256(excessBlobGas)
        var i = UInt256.one
        var output = UInt256.zero
        var accumulator = denominator
        while !accumulator.isZero {
            output = output &+ accumulator
            accumulator = (accumulator &* numerator) / (denominator &* i)
            i = i &+ .one
        }
        return output / denominator
    }

    /// Maximum blobs per block under `fork`.
    public static func maxBlobsPerBlock(_ fork: Fork) -> Int { fork >= .prague ? 9 : 6 }

    /// Output bytes of the last transaction. Valid until the next call to `transact` or `simulate`.
    public var output: UnsafeBufferPointer<UInt8> {
        UnsafeBufferPointer(start: outputBuf, count: outputLen)
    }

    /// Intrinsic gas and the EIP-7623 calldata floor (0 before Prague).
    func intrinsicGas(_ tx: Transaction) -> (UInt64, UInt64) {
        var zeros: UInt64 = 0
        tx.data.withUnsafeBufferPointer { data in
            for byte in data where byte == 0 { zeros += 1 }
        }
        let nonzeros = UInt64(tx.data.count) - zeros
        var gas: UInt64 = 21000 + zeros * 4 + nonzeros * (fork >= .istanbul ? 16 : 68)
        if tx.to == nil {
            if fork >= .homestead { gas += 32000 }
            if isShanghai { gas += 2 * UInt64((tx.data.count + 31) / 32) }
        }
        if isBerlin {
            for entry in tx.accessList { gas += 2400 + 1900 * UInt64(entry.keys.count) }
        }
        if isPrague { gas += 25000 * UInt64(tx.authorizations.count) }
        let floor: UInt64 = isPrague ? 21000 + 10 * (zeros + 4 * nonzeros) : 0
        return (gas, floor)
    }

    /// `a * b`, or nil when the product overflows 256 bits.
    static func checkedMul(_ a: UInt256, _ b: UInt64) -> UInt256? {
        var carry: UInt64 = 0
        var r0: UInt64, r1: UInt64, r2: UInt64, r3: UInt64
        (r0, carry) = UInt256.mac(0, a.w0, b, 0)
        (r1, carry) = UInt256.mac(0, a.w1, b, carry)
        (r2, carry) = UInt256.mac(0, a.w2, b, carry)
        (r3, carry) = UInt256.mac(0, a.w3, b, carry)
        return carry == 0 ? UInt256(r0, r1, r2, r3) : nil
    }

    /// Executes `tx` and discards every state change, as `eth_call` does.
    public func simulate(_ tx: Transaction) -> TxResult {
        let result = transact(tx)
        state.revert(to: Snapshot(journal: 0, logs: 0, logData: 0, refund: 0))
        return result
    }

    /// Validates and executes `tx` against the state, charging fees and paying the coinbase.
    public func transact(_ tx: Transaction) -> TxResult {
        execute(tx, NoHook.self)
    }

    /// `transact` on the instrumented interpreter: reports steps and counters to `probe`, which must be set.
    public func transactProbed(_ tx: Transaction) -> TxResult {
        precondition(probe != nil, "transactProbed requires EVM.probe")
        return execute(tx, ProbeHook.self)
    }

    /// `simulate` on the instrumented interpreter.
    public func simulateProbed(_ tx: Transaction) -> TxResult {
        let result = transactProbed(tx)
        state.revert(to: Snapshot(journal: 0, logs: 0, logData: 0, refund: 0))
        return result
    }

    @inline(__always)
    private func execute<H: ExecHook>(_ tx: Transaction, _: H.Type) -> TxResult {
        var result = TxResult()
        outputLen = 0
        state.beginTransaction()
        let si = state.accountIndex(tx.sender)

        // Validation, in the order consensus clients report the exceptions.
        let (intrinsic, floor) = intrinsicGas(tx)
        func reject(_ error: TxError) -> TxResult {
            result.error = error
            return result
        }
        if tx.gasLimit < intrinsic { return reject(.intrinsicGasTooLow) }
        if tx.gasLimit < floor { return reject(.intrinsicGasBelowFloor) }
        if let nonce = tx.nonce, nonce == UInt64.max { return reject(.nonceIsMax) }
        if isShanghai && tx.to == nil && tx.data.count > Gas.maxInitcodeSize { return reject(.initcodeSizeExceeded) }
        if fork >= .osaka && tx.gasLimit > Gas.txGasCapOsaka { return reject(.gasLimitExceedsMaximum) }
        if tx.gasLimit > block.gasLimit || tx.gasLimit > UInt64(Int64.max) { return reject(.gasAllowanceExceeded) }
        if tx.type == 3 {
            if tx.blobHashes.count > EVM.maxBlobsPerBlock(fork) { return reject(.blobGasAllowanceExceeded) }
            if fork >= .osaka && tx.blobHashes.count > 6 { return reject(.blobCountExceeded) }
        }
        if let error = tx.envelopeError { return reject(error) }

        let baseFee = isLondon ? block.baseFee : UInt256.zero
        let effectiveGasPrice: UInt256
        let maxFeePerGas: UInt256
        if tx.type >= 2 {
            if tx.maxFeePerGas < tx.maxPriorityFeePerGas { return reject(.priorityGreaterThanMaxFee) }
            if tx.maxFeePerGas < baseFee { return reject(.insufficientMaxFeePerGas) }
            let headroom = tx.maxFeePerGas &- baseFee
            effectiveGasPrice = baseFee &+ (tx.maxPriorityFeePerGas < headroom ? tx.maxPriorityFeePerGas : headroom)
            maxFeePerGas = tx.maxFeePerGas
        } else {
            if tx.gasPrice < baseFee { return reject(.insufficientMaxFeePerGas) }
            effectiveGasPrice = tx.gasPrice
            maxFeePerGas = tx.gasPrice
        }

        var blobFee = UInt256.zero
        var maxBlobFee = UInt256.zero
        if tx.type == 3 {
            if tx.blobHashes.isEmpty { return reject(.zeroBlobs) }
            for hash in tx.blobHashes where hash.w3 >> 56 != 0x01 { return reject(.invalidBlobVersionedHash) }
            if tx.maxFeePerBlobGas < block.blobBaseFee { return reject(.insufficientMaxFeePerBlobGas) }
            let blobGas = EVM.gasPerBlob * UInt64(tx.blobHashes.count)
            blobFee = block.blobBaseFee &* UInt256(blobGas)
            guard let maxFee = EVM.checkedMul(tx.maxFeePerBlobGas, blobGas) else { return reject(.insufficientFunds) }
            maxBlobFee = maxFee
            if tx.to == nil { return reject(.blobCreate) }
        }
        if tx.type == 4 {
            if tx.to == nil { return reject(.setCodeCreate) }
            if tx.authorizations.isEmpty { return reject(.emptyAuthorizationList) }
        }

        let senderNonce = state.accounts[si].nonce
        if let nonce = tx.nonce {
            if senderNonce > nonce { return reject(.nonceTooLow) }
            if senderNonce < nonce { return reject(.nonceTooHigh) }
        } else if senderNonce == UInt64.max {
            return reject(.nonceIsMax)
        }
        guard let maxGasFee = EVM.checkedMul(maxFeePerGas, tx.gasLimit) else { return reject(.gasPriceOverflow) }
        let (withBlobs, overflow1) = maxGasFee.addingReportingOverflow(maxBlobFee)
        if overflow1 { return reject(.insufficientFunds) }
        let (total, overflow2) = withBlobs.addingReportingOverflow(tx.value)
        if overflow2 { return reject(.insufficientFunds) }
        if state.accounts[si].balance < total { return reject(.insufficientFunds) }
        // EIP-3607: the sender must not have code. From Prague a delegation designator is allowed.
        if let code = state.accounts[si].code, !(isPrague && code.isDelegation) { return reject(.senderNotEOA) }

        // Buy gas and bump the nonce.
        state.ensureExists(si)
        let upfront = effectiveGasPrice &* UInt256(tx.gasLimit) &+ blobFee
        state.setBalance(si, state.accounts[si].balance &- upfront)
        state.setNonce(si, senderNonce + 1)
        origin = tx.sender
        gasPrice = effectiveGasPrice
        blobHashes = tx.blobHashes

        let ci = state.accountIndex(block.coinbase)
        if isBerlin {
            _ = state.warm(si)
            if isShanghai { _ = state.warm(ci) }
            for entry in tx.accessList {
                let ai = state.accountIndex(entry.address)
                _ = state.warm(ai)
                for key in entry.keys { _ = state.sload(ai, key) }
            }
        }
        if isPrague && !tx.authorizations.isEmpty { applyAuthorizations(tx.authorizations) }

        var gasLeft = Int64(tx.gasLimit - intrinsic)
        let snapshot: Snapshot
        var exit = Exit.stop
        var outPtr: UnsafePointer<UInt8>?
        var outLen = 0

        if let to = tx.to {
            let ti = state.accountIndex(to)
            if isBerlin { _ = state.warm(ti) }
            snapshot = state.snapshot()
            if !tx.value.isZero {
                state.setBalance(si, state.accounts[si].balance &- tx.value)
                state.addBalance(ti, tx.value, create: false)
            } else if !isSpurious {
                state.addBalance(ti, .zero, create: true)
            } else {
                state.touch(ti)
            }
            var code = state.accounts[ti].code
            if isPrague, let designator = code, designator.isDelegation {
                let di = state.accountIndex(designator.delegate)
                _ = state.warm(di)
                code = state.accounts[di].code
            }
            let precompile = precompileID(to)
            if precompile != 0 {
                H.precompileTransaction(self, precompile)
                if framesReady == 0 { prepareFrame(0) }
                let f = frames
                f.pointee.ret = nil
                f.pointee.retLen = 0
                let left = tx.data.withUnsafeBufferPointer { runPrecompile(f, precompile, $0.baseAddress, $0.count, gasLeft) }
                if left < 0 {
                    exit = .error
                    gasLeft = 0
                } else {
                    gasLeft = left
                    outPtr = f.pointee.ret
                    outLen = f.pointee.retLen
                }
            } else if let code {
                let f = enterFrame(0, code)
                f.pointee.gas = gasLeft
                f.pointee.isCreate = false
                f.pointee.snapshot = snapshot
                f.pointee.address = to
                f.pointee.addressIndex = ti
                f.pointee.caller = tx.sender
                f.pointee.value = tx.value
                f.pointee.isStatic = false
                exit = tx.data.withUnsafeBufferPointer { data -> Exit in
                    f.pointee.input = data.baseAddress
                    f.pointee.inputLen = data.count
                    H.frameWillStart(self, f)
                    selectTier(f)
                    H.frameDidStart(self, f)
                    return runFrames(0, H.self)
                }
                gasLeft = exit == .error ? 0 : f.pointee.gas
                if exit == .ret || exit == .revert {
                    outLen = f.pointee.outSize
                    if outLen > 0 { outPtr = UnsafePointer(f.pointee.mem! + f.pointee.outOffset) }
                }
                leaveFrame(f)
            }
            if exit == .revert || exit == .error { state.revert(to: snapshot) }
        } else {
            let address = createAddress(tx.sender, senderNonce)
            let ni = state.accountIndex(address)
            if isBerlin { _ = state.warm(ni) }
            snapshot = state.snapshot()
            if hasCollision(ni) {
                exit = .error
                gasLeft = 0
            } else {
                beginCreate(ni, from: si, tx.value)
                let f = enterFrame(0, Code(tx.data))
                f.pointee.gas = gasLeft
                f.pointee.input = nil
                f.pointee.inputLen = 0
                f.pointee.isCreate = true
                f.pointee.snapshot = snapshot
                f.pointee.address = address
                f.pointee.addressIndex = ni
                f.pointee.caller = tx.sender
                f.pointee.value = tx.value
                f.pointee.isStatic = false
                H.frameWillStart(self, f)
                selectTier(f)
                H.frameDidStart(self, f)
                exit = runFrames(0, H.self)
                if exit == .stop || exit == .ret {
                    let count = exit == .ret ? f.pointee.outSize : 0
                    let code: UnsafePointer<UInt8>? = count > 0 ? UnsafePointer(f.pointee.mem! + f.pointee.outOffset) : nil
                    if deployCode(f, code, count) {
                        exit = .stop
                        result.createdAddress = address
                    } else {
                        exit = .error
                    }
                } else if exit == .revert {
                    outLen = f.pointee.outSize
                    if outLen > 0 { outPtr = UnsafePointer(f.pointee.mem! + f.pointee.outOffset) }
                }
                gasLeft = exit == .error ? 0 : f.pointee.gas
                leaveFrame(f)
                if exit == .revert || exit == .error { state.revert(to: snapshot) }
            }
        }

        if outLen > 0 {
            if outLen > outputCap {
                outputBuf?.deallocate()
                outputCap = Swift.max(outLen, 1024)
                outputBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outputCap)
            }
            outputBuf!.update(from: outPtr!, count: outLen)
            outputLen = outLen
        }

        // Refunds, the calldata floor, and fee settlement.
        var gasUsed = tx.gasLimit - UInt64(gasLeft)
        let counter = UInt64(Swift.max(state.refund, 0))
        let cap = gasUsed / (isLondon ? 5 : 2)
        gasUsed -= Swift.min(counter, cap)
        if gasUsed < floor { gasUsed = floor }
        let unused = UInt256(tx.gasLimit - gasUsed)
        if !unused.isZero && !effectiveGasPrice.isZero {
            state.setBalance(si, state.accounts[si].balance &+ unused &* effectiveGasPrice)
        }
        let tip = isLondon ? effectiveGasPrice &- baseFee : effectiveGasPrice
        state.addBalance(ci, tip &* UInt256(gasUsed), create: !isSpurious)
        if isSpurious { state.touch(ci) }
        state.finalizeTransaction(deleteTouchedEmpty: isSpurious)

        result.success = exit == .stop || exit == .ret
        result.gasUsed = gasUsed
        result.outputCount = outLen
        return result
    }

    /// EIP-7702: applies each valid authorization tuple, setting or clearing the authority's delegation.
    func applyAuthorizations(_ authorizations: [Authorization]) {
        for auth in authorizations {
            if !auth.chainId.isZero && auth.chainId != block.chainId { continue }
            guard let nonce = auth.nonce, nonce != UInt64.max else { continue }
            guard let authority = recoverAuthority(auth) else { continue }
            let ai = state.accountIndex(authority)
            _ = state.warm(ai)
            if let code = state.accounts[ai].code, !code.isDelegation { continue }
            if state.accounts[ai].nonce != nonce { continue }
            if state.accounts[ai].exists { state.refund += 12500 }
            if auth.address == .zero {
                state.setCode(ai, nil)
            } else {
                var designator: [UInt8] = [0xEF, 0x01, 0x00]
                designator.append(contentsOf: auth.address.bytes)
                state.setCode(ai, Code(designator))
            }
            state.ensureExists(ai)
            state.setNonce(ai, nonce + 1)
        }
    }

    /// Recovers the signer of an authorization tuple, or nil when the signature is invalid.
    func recoverAuthority(_ auth: Authorization) -> Address? {
        guard let nonce = auth.nonce else { return nil }
        if !auth.yParity.fitsUInt64 || auth.yParity.w0 > 1 { return nil }
        if auth.r.isZero || auth.s.isZero || auth.r >= secp256k1Order || auth.s > secp256k1HalfOrder { return nil }
        var message: [UInt8] = [0x05]
        message.append(contentsOf: RLP.list([
            RLP.scalar(auth.chainId),
            RLP.bytes(auth.address.bytes),
            RLP.scalar(UInt256(nonce)),
        ]))
        let hash = keccak256(message).bigEndianBytes
        var out = [UInt8](repeating: 0, count: 20)
        let ok = cevm_ecrecover(hash, auth.r.bigEndianBytes, auth.s.bigEndianBytes, Int32(auth.yParity.w0), &out)
        if ok == 0 { return nil }
        return out.withUnsafeBytes { Address(bytes: $0.baseAddress!) }
    }
}

/// Order of the secp256k1 group.
public let secp256k1Order = UInt256(0xBFD2_5E8C_D036_4141, 0xBAAE_DCE6_AF48_A03B, 0xFFFF_FFFF_FFFF_FFFE, 0xFFFF_FFFF_FFFF_FFFF)
/// Half the secp256k1 group order: the largest `s` EIP-2 accepts.
public let secp256k1HalfOrder = UInt256(0xDFE9_2F46_681B_20A0, 0x5D57_6E73_57A4_501D, 0xFFFF_FFFF_FFFF_FFFF, 0x7FFF_FFFF_FFFF_FFFF)
