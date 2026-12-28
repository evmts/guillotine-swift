import XCTest
@testable import GuillotineEVM

final class TransactionBoundaryTests: XCTestCase {
    private func funded(_ fork: Fork) -> EVM {
        let state = State()
        state.setAccount(sender, balance: UInt256(100_000_000), nonce: 0, code: [])
        let vm = EVM(fork: fork, state: state)
        vm.block.gasLimit = 10_000_000
        vm.block.coinbase = other
        return vm
    }

    private func transfer() -> Transaction {
        var tx = Transaction()
        tx.sender = sender
        tx.to = target
        tx.gasLimit = 100_000
        tx.nonce = 0
        tx.value = UInt256(17)
        return tx
    }

    func testExactGasAndSettlementAcrossForks() {
        var seed: UInt64 = 0x7623_3860
        for fork in Fork.allCases {
            for create in [false, true] {
                for n in [0, 1, 2, 31, 32, 33, 63, 64, 65, 255, 256, 257] {
                    let evm = funded(fork)
                    let state = evm.state
                    let before = state.stateRoot()
                    var tx = transfer()
                    if create { tx.to = nil }
                    evm.block.baseFee = fork >= .london ? .one : .zero
                    tx.gasPrice = UInt256(2)
                    // Price each byte independently. Initcode starts with STOP,
                    // so an accepted transaction pays only the admission cost.
                    var intrinsic: UInt64 = create && fork >= .homestead ? 53_000 : 21_000
                    var floor: UInt64 = fork >= .prague ? 21_000 : 0
                    for i in 0..<n {
                        seed = seed &* 6364136223846793005 &+ 1
                        let zero = (create && i == 0) || seed & 1 == 0
                        let b: UInt8 = zero ? 0 : UInt8(truncatingIfNeeded: seed >> 32)
                        tx.data.append(b)
                        intrinsic += b == 0 ? 4 : (fork >= .istanbul ? 16 : 68)
                        if fork >= .prague { floor += b == 0 ? 10 : 40 }
                        if create && fork >= .shanghai && i % 32 == 0 { intrinsic += 2 }
                    }
                    let label = "\(fork) create=\(create) bytes=\(n)"
                    let exact = max(intrinsic, floor)
                    let measured = evm.intrinsicGas(tx)
                    XCTAssertEqual(measured.0, intrinsic, label)
                    XCTAssertEqual(measured.1, floor, label)
                    tx.gasLimit = exact - 1
                    let reason: TxError = intrinsic < floor ? .intrinsicGasBelowFloor : .intrinsicGasTooLow
                    XCTAssertEqual(evm.transact(tx).error, reason, label)
                    XCTAssertEqual(state.stateRoot(), before, label)

                    tx.gasLimit = exact
                    let dry = evm.simulate(tx)
                    XCTAssertTrue(dry.success, label)
                    XCTAssertEqual(dry.gasUsed, exact, label)
                    XCTAssertEqual(state.stateRoot(), before, label)
                    let result = evm.transact(tx)
                    XCTAssertNil(result.error, label)
                    XCTAssertTrue(result.success, label)
                    XCTAssertEqual(result.gasUsed, exact, label)
                    XCTAssertEqual(result.createdAddress, dry.createdAddress, label)
                    XCTAssertEqual(result.createdAddress != nil, create, label)
                    let payer = state.accountIndex(sender)
                    let recipient = state.accountIndex(result.createdAddress ?? target)
                    let miner = state.accountIndex(other)
                    XCTAssertEqual(state.accounts[payer].nonce, 1, label)
                    XCTAssertEqual(state.accounts[payer].balance, UInt256(99_999_983 - 2 * exact), label)
                    XCTAssertEqual(state.accounts[recipient].balance, tx.value, label)
                    XCTAssertEqual(state.accounts[miner].balance, UInt256(fork >= .london ? exact : 2 * exact), label)
                }
            }
        }
    }

    func testRejectedEnvelopesPreserveStateAndNonce() {
        let evm = funded(.osaka)
        let before = evm.state.stateRoot()
        func reject(_ tx: Transaction, _ reason: TxError, line: UInt = #line) {
            let result = evm.transact(tx)
            XCTAssertEqual(result.error, reason, line: line)
            XCTAssertFalse(result.success, line: line)
            XCTAssertEqual(result.gasUsed, 0, line: line)
            XCTAssertTrue(evm.output.isEmpty, line: line)
            XCTAssertEqual(evm.state.stateRoot(), before, line: line)
        }
        var tx = transfer()
        tx.nonce = .max
        reject(tx, .nonceIsMax)
        tx = transfer()
        tx.gasLimit = 10_000_001
        reject(tx, .gasAllowanceExceeded)
        tx.gasLimit = 1_000_000
        tx.to = nil
        tx.data = [UInt8](repeating: 0, count: 49_153)
        reject(tx, .initcodeSizeExceeded)

        tx = transfer()
        tx.type = 3
        evm.block.blobBaseFee = .one
        reject(tx, .zeroBlobs)
        tx.blobHashes = [.one]
        reject(tx, .invalidBlobVersionedHash)
        let hash = UInt256(0, 0, 0, 1 << 56)
        tx.blobHashes = [hash]
        reject(tx, .insufficientMaxFeePerBlobGas)
        tx.maxFeePerBlobGas = .max
        reject(tx, .insufficientFunds)
        tx.maxFeePerBlobGas = .one
        tx.blobHashes = Array(repeating: hash, count: 10)
        reject(tx, .blobGasAllowanceExceeded)
        tx.blobHashes = Array(repeating: hash, count: 7)
        reject(tx, .blobCountExceeded)
        tx.blobHashes = [hash]
        tx.to = nil
        reject(tx, .blobCreate)

        tx = transfer()
        tx.type = 4
        reject(tx, .emptyAuthorizationList)
        tx.to = nil
        reject(tx, .setCodeCreate)
        evm.block.baseFee = .one
        tx = transfer()
        reject(tx, .insufficientMaxFeePerGas)
        tx.type = 2
        reject(tx, .insufficientMaxFeePerGas)
        tx.maxPriorityFeePerGas = .one
        reject(tx, .priorityGreaterThanMaxFee)
        tx.maxFeePerGas = .max
        reject(tx, .gasPriceOverflow)

        // The sender's original nonce remains usable. Charge the effective
        // base fee and tip, refund unused gas and warm the listed storage.
        tx.maxFeePerGas = UInt256(5)
        tx.accessList = [AccessListEntry(address: target, keys: [.zero, .one])]
        let result = evm.transact(tx)
        XCTAssertTrue(result.success)
        XCTAssertEqual(result.gasUsed, 21_000 + 2400 + 2 * 1900)
        let payer = evm.state.accountIndex(sender)
        XCTAssertEqual(evm.state.accounts[payer].nonce, 1)
        XCTAssertEqual(evm.state.accounts[payer].balance, UInt256(99_945_583))
    }
}
