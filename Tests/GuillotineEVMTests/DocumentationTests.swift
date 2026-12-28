import XCTest
import GuillotineEVM

final class DocumentationTests: XCTestCase {
    func testReadmeTransactionAndSimulation() {
        let sender = Address(word: UInt256(0x1000))
        let contract = Address(word: UInt256(0x2000))
        let bytecode: [UInt8] = [
            0x60, 0x2a, 0x5f, 0x52,  // PUSH1 42, PUSH0, MSTORE
            0x60, 0x20, 0x5f, 0xf3,  // PUSH1 32, PUSH0, RETURN
        ]

        let state = State()
        state.setAccount(sender, balance: UInt256(1_000_000_000), nonce: 0, code: [])
        state.setAccount(contract, balance: .zero, nonce: 1, code: bytecode)

        let evm = EVM(fork: .osaka, state: state)
        evm.block.gasLimit = 30_000_000

        var tx = Transaction()
        tx.sender = sender
        tx.to = contract
        tx.gasLimit = 100_000

        let initial = state.stateRoot()
        XCTAssertTrue(evm.simulate(tx).success)
        XCTAssertEqual(state.stateRoot(), initial)

        let result = evm.transact(tx)
        let output = Array(evm.output)
        XCTAssertTrue(result.success)
        XCTAssertEqual(output, UInt256(42).bigEndianBytes)
        XCTAssertEqual(output.count, 32)
        XCTAssertEqual(UInt256(bigEndianBytes: output).description, "0x2a")
        XCTAssertNotEqual(state.stateRoot(), initial)
    }
}
