import XCTest
@testable import GuillotineEVM

let sender = Address(hex: "0x1111111111111111111111111111111111111111")!
let target = Address(hex: "0xcccccccccccccccccccccccccccccccccccccccc")!
let other = Address(hex: "0xdddddddddddddddddddddddddddddddddddddddd")!

struct Run {
    var result: TxResult
    var output: [UInt8]
    var evm: EVM
}

/// Executes `code` at `target` in a fresh state and commits the transaction.
func execute(
    _ code: String, fork: Fork = .osaka, tier: TierPolicy = .baseline, input: String = "", gas: UInt64 = 1_000_000,
    value: UInt256 = .zero, extra: [(Address, String)] = [], storage: [(UInt256, UInt256)] = []
) -> Run {
    let state = State()
    state.setAccount(sender, balance: UInt256(0, 0, 1, 0), nonce: 0, code: [])
    state.setAccount(target, balance: UInt256(1000), nonce: 1, code: hexToBytes(code)!)
    for (key, slot) in storage { state.setStorage(target, key, slot) }
    for (address, bytecode) in extra { state.setAccount(address, balance: .zero, nonce: 1, code: hexToBytes(bytecode)!) }
    let evm = EVM(fork: fork, state: state)
    evm.tierPolicy = tier
    evm.block.gasLimit = 30_000_000
    evm.block.number = 100
    evm.block.timestamp = 1000
    var tx = Transaction()
    tx.sender = sender
    tx.to = target
    tx.data = hexToBytes(input)!
    tx.gasLimit = gas
    tx.value = value
    let result = evm.transact(tx)
    return Run(result: result, output: Array(evm.output), evm: evm)
}

let tiers: [TierPolicy] = [.baseline, .fused, .adaptive]

final class EVMTests: XCTestCase {
    func word(_ run: Run) -> UInt256 { UInt256(bigEndianBytes: run.output) }

    /// Wraps code that leaves one word on the stack so it returns that word.
    func returning(_ body: String) -> String { body + "5f5260205ff3" }

    func testArithmeticOnEveryTier() {
        for tier in tiers {
            XCTAssertEqual(word(execute(returning("6002600301"), tier: tier)), UInt256(5))
            XCTAssertEqual(word(execute(returning("6003600a03"), tier: tier)), UInt256(7))
            XCTAssertEqual(word(execute(returning("6003600a04"), tier: tier)), UInt256(3))
            XCTAssertEqual(word(execute(returning("6003600a06"), tier: tier)), UInt256(1))
            XCTAssertEqual(word(execute(returning("6007600560040860020a"), tier: tier)), UInt256(4))
            XCTAssertEqual(word(execute(returning("600560030260ff16"), tier: tier)), UInt256(15))
            XCTAssertEqual(word(execute(returning("60016004 1b".replacingOccurrences(of: " ", with: "")), tier: tier)), UInt256(16))
            XCTAssertEqual(word(execute(returning("60ff60041c"), tier: tier)), UInt256(15))
            XCTAssertEqual(word(execute(returning("60011e"), tier: tier)), UInt256(255))
        }
    }

    func testConstantDivisorDivAndModOnEveryTier() {
        // PUSH32 n; PUSH8 c; SWAP1; DIV|MOD computes n / c and n % c, fused into a
        // reciprocal, shift or mask in Tier 1. Gas must match the unfused opcodes.
        let divisors: [UInt64] = [0, 1, 2, 3, 8, 10, 0xFF, 0x8000_0000_0000_0000, 0x8000_0000_0000_0001, .max]
        let dividends: [UInt256] = [.zero, UInt256(5), UInt256(.max), UInt256(.max, .max, 0, 0), .max,
                                    UInt256(0x1234_5678_9ABC_DEF0, 0x0FED_CBA9_8765_4321, 0xAAAA_BBBB_CCCC_DDDD, 0x0101_0101_0101_0101)]
        for n in dividends {
            for c in divisors {
                let dividend = String(bytesToHex(n.bigEndianBytes).dropFirst(2))
                let divisor = String(bytesToHex(UInt256(c).bigEndianBytes).suffix(16))
                let push: String = "7f" + dividend + "67" + divisor + "90"
                for (opcode, expected) in [("04", n / UInt256(c)), ("06", n % UInt256(c))] {
                    var gas: UInt64?
                    for tier in tiers {
                        let run = execute(returning(push + opcode), tier: tier)
                        XCTAssertTrue(run.result.success)
                        XCTAssertEqual(word(run), expected, "\(n) op \(opcode) \(c) on \(tier)")
                        if let gas { XCTAssertEqual(run.result.gasUsed, gas, "gas on \(tier)") }
                        gas = run.result.gasUsed
                    }
                }
            }
        }
        XCTAssertEqual(UInt256(.max) / UInt256(10), UInt256(1_844_674_407_370_955_161))
    }

    func testConstantDivisorCompilesToPreparedDivision() {
        let evm = EVM(fork: .osaka)
        func ops(_ hex: String) -> [Op] {
            let code = Code(hexToBytes(hex)!)
            let schedule = Schedule(fork: evm.fork)
            return withExtendedLifetime(schedule) {
                let entry = evm.compile(code, schedule, from: 0)
                return (0..<4).map { entry[$0].op }
            }
        }
        // PUSH1 x; PUSH1 c; SWAP1; DIV|MOD; STOP
        XCTAssertEqual(ops("6064600a900400"), [.block, .pushSmall, .divTopImm, .invalid])
        XCTAssertEqual(ops("6064600a900600"), [.block, .pushSmall, .modTopImm, .invalid])
        XCTAssertEqual(ops("60646008900400").prefix(3), [.block, .pushSmall, .shrImm])
        XCTAssertEqual(ops("60646008900600").prefix(3), [.block, .pushSmall, .andImm])
        XCTAssertEqual(ops("60645f900400").prefix(3), [.block, .pushSmall, .andImm])
        let schedule = Schedule(fork: evm.fork)
        withExtendedLifetime(schedule) {
            let entry = evm.compile(Code(hexToBytes("6064600a900400")!), schedule, from: 0)
            XCTAssertEqual(entry[3].imm, 10 << 60)
            XCTAssertEqual(entry[2].b, 60)
            XCTAssertEqual(entry[4].op, .stop)
        }
    }

    func testExactGasForStraightLineCode() {
        for tier in tiers {
            // PUSH1 PUSH1 ADD STOP: 21000 + 3 + 3 + 3.
            let run = execute("600160020100", tier: tier)
            XCTAssertTrue(run.result.success)
            XCTAssertEqual(run.result.gasUsed, 21009)
        }
    }

    func testLoopSumsOneToTen() {
        // acc = 0; i = 10; do { acc += i; i -= 1 } while (i != 0); return acc
        // PUSH0 PUSH1 10 JUMPDEST DUP1 SWAP2 ADD SWAP1 PUSH1 1 SWAP1 SUB DUP1 PUSH1 3 JUMPI POP PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
        let code = "5f600a5b809101906001900380600357505f5260205ff3"
        var gasByTier = [UInt64]()
        for tier in tiers {
            let run = execute(code, tier: tier)
            XCTAssertTrue(run.result.success, "tier \(tier)")
            XCTAssertEqual(word(run), UInt256(55), "tier \(tier)")
            gasByTier.append(run.result.gasUsed)
        }
        XCTAssertEqual(gasByTier[0], gasByTier[1])
        XCTAssertEqual(gasByTier[0], gasByTier[2])
    }

    func testInvalidJumpHaltsAndConsumesAllGas() {
        for tier in tiers {
            let run = execute("600456", tier: tier, gas: 100_000)
            XCTAssertFalse(run.result.success)
            XCTAssertEqual(run.result.gasUsed, 100_000)
            // A JUMPDEST byte inside PUSH data is not a valid destination.
            let inPush = execute("6003565b00", tier: tier, gas: 100_000)
            XCTAssertTrue(inPush.result.success)
            let pushData = execute("600456615b5b00", tier: tier, gas: 100_000)
            XCTAssertFalse(pushData.result.success)
        }
    }

    func testStackUnderflowAndOverflowHalt() {
        for tier in tiers {
            XCTAssertFalse(execute("01", tier: tier).result.success)
            // 1025 pushes overflow the stack.
            let overflow = String(repeating: "5f", count: 1025) + "00"
            XCTAssertFalse(execute(overflow, tier: tier, gas: 100_000).result.success)
            let full = String(repeating: "5f", count: 1024) + "00"
            XCTAssertTrue(execute(full, tier: tier, gas: 100_000).result.success)
        }
    }

    func testStorageGasAndRefund() {
        for tier in tiers {
            // SSTORE(0, 1) on a cold empty slot: 21000 + 3 + 2 + 22100.
            let set = execute("60015f5500", tier: tier)
            XCTAssertEqual(set.result.gasUsed, 21000 + 5 + 22100)
            XCTAssertEqual(set.evm.state.storageValue(target, .zero), .one)
            // Clearing a nonzero slot: 5000 with a 4800 refund, capped at gasUsed / 5.
            let clear = execute("5f5f5500", tier: tier, storage: [(.zero, UInt256(7))])
            let before = UInt64(21000 + 4 + 5000)
            XCTAssertEqual(clear.result.gasUsed, before - min(4800, before / 5))
            XCTAssertEqual(clear.evm.state.storageValue(target, .zero), .zero)
        }
    }

    func testRevertRollsBackState() {
        for tier in tiers {
            let run = execute("60015f555f5ffd", tier: tier)
            XCTAssertFalse(run.result.success)
            XCTAssertEqual(run.evm.state.storageValue(target, .zero), .zero)
        }
    }

    func testCallReturnsDataAndStaticCallBlocksWrites() {
        // Callee returns 0x2a; a second callee tries to SSTORE.
        let returns42 = "602a5f5260205ff3"
        let writes = "60015f5500"
        let dd = "73dddddddddddddddddddddddddddddddddddddddd"
        // CALL(gas, other, 0, 0, 0, 0, 32) then return memory[0..32].
        let call = "60205f5f5f5f" + dd + "5af15060205ff3"
        // STATICCALL(gas, other, 0, 0, 0, 0) and return its success flag.
        let staticCall = "5f5f5f5f" + dd + "5afa5f5260205ff3"
        for tier in tiers {
            XCTAssertEqual(word(execute(call, tier: tier, extra: [(other, returns42)])), UInt256(42))
            XCTAssertEqual(word(execute(staticCall, tier: tier, extra: [(other, writes)])), .zero)
            XCTAssertEqual(word(execute(staticCall, tier: tier, extra: [(other, returns42)])), .one)
        }
    }

    func testCaughtChildRevertRollsBackOnlyChildWrites() {
        // Write slot 0 before CALL and slot 1 afterwards. Return the CALL flag.
        let dd = "73dddddddddddddddddddddddddddddddddddddddd"
        let parent = "60075f555f5f5f5f5f" + dd + "5af1602a6001555f5260205ff3"
        // Both children write 1 to their own slot 0. Only the first commits.
        for tier in tiers {
            for (child, expected) in [("60015f5500", UInt256.one), ("60015f555f5ffd", .zero)] {
                let run = execute(parent, tier: tier, extra: [(other, child)])
                XCTAssertTrue(run.result.success)
                XCTAssertEqual(run.output.count, 32)
                XCTAssertEqual(word(run), expected)
                XCTAssertEqual(run.evm.state.storageValue(other, .zero), expected)
                XCTAssertEqual(run.evm.state.storageValue(target, .zero), UInt256(7))
                XCTAssertEqual(run.evm.state.storageValue(target, .one), UInt256(42))
            }
        }
    }

    func testDelegateCallUsesCallerStorage() {
        let writes = "602a5f5500"
        let dd = "73dddddddddddddddddddddddddddddddddddddddd"
        let delegate = "5f5f5f5f" + dd + "5af400"
        for tier in tiers {
            let run = execute(delegate, tier: tier, extra: [(other, writes)])
            XCTAssertTrue(run.result.success)
            XCTAssertEqual(run.evm.state.storageValue(target, .zero), UInt256(42))
            XCTAssertEqual(run.evm.state.storageValue(other, .zero), .zero)
        }
    }

    func testCreateDeploysCodeAtDerivedAddress() {
        // Init code returns the single byte 0x00: PUSH1 0 PUSH1 0 MSTORE8 PUSH1 1 PUSH1 0 RETURN.
        // MSTORE(0, initcode) leaves the 7 bytes at memory[25..<32]; CREATE(0, 25, 7); return the address.
        let initcode = "5f5f5360015ff3"
        let code = "66" + initcode + "5f52" + "600760195ff0" + "5f5260205ff3"
        for tier in tiers {
            let run = execute(code, tier: tier)
            XCTAssertTrue(run.result.success)
            let created = Address(word: word(run))
            XCTAssertEqual(created, run.evm.createAddress(target, 1))
            let index = run.evm.state.accountIndex(created)
            XCTAssertEqual(run.evm.state.accounts[index].code?.bytes, [0])
            XCTAssertEqual(run.evm.state.accounts[index].nonce, 1)
        }
    }

    func testKnownCreateAddresses() {
        let evm = EVM(fork: .osaka)
        let deployer = Address(hex: "0x6ac7ea33f8831ea9dcc53393aaa88b25a785dbf0")!
        XCTAssertEqual(evm.createAddress(deployer, 0), Address(hex: "0xcd234a471b72ba2f1ccf0a70fcaba648a5eecd8d")!)
        XCTAssertEqual(evm.createAddress(deployer, 1), Address(hex: "0x343c43a37d37dff08ae8c4a11544c718abb4fcf8")!)
        // EIP-1014 example 1.
        let created = evm.create2Address(.zero, .zero, keccak256([0x00]))
        XCTAssertEqual(created, Address(hex: "0x4d1a2e2bb4f88f0250f26ffff098b0b30b26bf38")!)
    }

    func testSelfdestructRules() {
        let dd = "73dddddddddddddddddddddddddddddddddddddddd"
        // Before Cancun the account is deleted; from Cancun only the balance moves.
        let london = execute(dd + "ff", fork: .london)
        XCTAssertTrue(london.result.success)
        XCTAssertFalse(london.evm.state.accounts[london.evm.state.accountIndex(target)].exists)
        XCTAssertEqual(london.evm.state.accounts[london.evm.state.accountIndex(other)].balance, UInt256(1000))
        let cancun = execute(dd + "ff", fork: .cancun)
        let index = cancun.evm.state.accountIndex(target)
        XCTAssertTrue(cancun.evm.state.accounts[index].exists)
        XCTAssertEqual(cancun.evm.state.accounts[index].balance, .zero)
        XCTAssertNotNil(cancun.evm.state.accounts[index].code)
    }

    func testForkGatesOpcodes() {
        // PUSH0 is undefined before Shanghai; CLZ before Osaka.
        XCTAssertFalse(execute("5f00", fork: .paris).result.success)
        XCTAssertTrue(execute("5f00", fork: .shanghai).result.success)
        XCTAssertFalse(execute("60011e00", fork: .prague).result.success)
        XCTAssertTrue(execute("60011e00", fork: .osaka).result.success)
    }

    func testTransactionValidation() {
        let state = State()
        state.setAccount(sender, balance: UInt256(1_000_000), nonce: 5, code: [])
        let evm = EVM(fork: .osaka, state: state)
        evm.block.gasLimit = 30_000_000
        var tx = Transaction()
        tx.sender = sender
        tx.to = target
        tx.gasLimit = 20_999
        XCTAssertEqual(evm.transact(tx).error, .intrinsicGasTooLow)
        tx.gasLimit = 21_000
        tx.nonce = 4
        XCTAssertEqual(evm.transact(tx).error, .nonceTooLow)
        tx.nonce = 6
        XCTAssertEqual(evm.transact(tx).error, .nonceTooHigh)
        tx.nonce = 5
        tx.gasPrice = UInt256(1000)
        XCTAssertEqual(evm.transact(tx).error, .insufficientFunds)
        tx.gasPrice = .one
        tx.gasLimit = 16_777_217
        XCTAssertEqual(evm.transact(tx).error, .gasLimitExceedsMaximum)
        tx.gasLimit = 21_000
        let ok = evm.transact(tx)
        XCTAssertNil(ok.error)
        XCTAssertEqual(ok.gasUsed, 21_000)
        XCTAssertEqual(state.accounts[state.accountIndex(sender)].balance, UInt256(1_000_000 - 21_000))
        XCTAssertEqual(state.accounts[state.accountIndex(sender)].nonce, 6)
    }

    func testSimulateLeavesStateUntouched() {
        let state = State()
        state.setAccount(sender, balance: UInt256(0, 1, 0, 0), nonce: 0, code: [])
        state.setAccount(target, balance: .zero, nonce: 1, code: hexToBytes("60015f5500")!)
        let evm = EVM(fork: .osaka, state: state)
        evm.block.gasLimit = 30_000_000
        let rootBefore = state.stateRoot()
        var tx = Transaction()
        tx.sender = sender
        tx.to = target
        tx.gasLimit = 100_000
        let first = evm.simulate(tx)
        let second = evm.simulate(tx)
        XCTAssertTrue(first.success)
        XCTAssertEqual(first.gasUsed, second.gasUsed)
        XCTAssertEqual(state.stateRoot(), rootBefore)
        XCTAssertEqual(state.storageValue(target, .zero), .zero)
    }

    func testPrecompilesThroughCalls() {
        // STATICCALL identity (0x04) with 32 bytes of 0xaa.. and return the copy.
        let code = "7f" + String(repeating: "aa", count: 32) + "5f52" + "6020602060205f6004" + "5afa50" + "60206020f3"
        for tier in tiers {
            let run = execute(code, tier: tier)
            XCTAssertTrue(run.result.success)
            XCTAssertEqual(run.output, [UInt8](repeating: 0xAA, count: 32))
        }
        // A transaction straight to SHA256 with empty input.
        let state = State()
        state.setAccount(sender, balance: UInt256(0, 1, 0, 0), nonce: 0, code: [])
        let evm = EVM(fork: .osaka, state: state)
        evm.block.gasLimit = 30_000_000
        var tx = Transaction()
        tx.sender = sender
        tx.to = Address(hex: "0x02")!
        tx.gasLimit = 100_000
        let result = evm.transact(tx)
        XCTAssertTrue(result.success)
        XCTAssertEqual(result.gasUsed, 21_060)
        XCTAssertEqual(bytesToHex(Array(evm.output)), "0xe3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testTiersAgreeOnMixedProgram() {
        // acc = 0; for i in 5...1 { acc += keccak256(i) & 0xff }; sstore(0, acc); return acc.
        // Exercises PUSH+MSTORE, PUSH+AND, DUP+ADD, SWAP1+SUB and compare-and-branch fusion.
        let code = "5f60055b805f5260205f2060ff1682019150600190038060035750805f555f5260205ff3"
        var reference: (UInt64, [UInt8], UInt256)?
        for tier in tiers {
            let run = execute(code, tier: tier)
            XCTAssertTrue(run.result.success, "tier \(tier)")
            XCTAssertEqual(run.evm.state.storageValue(target, .zero), word(run))
            XCTAssertFalse(word(run).isZero)
            let observed = (run.result.gasUsed, run.output, run.evm.state.stateRoot())
            if let reference {
                XCTAssertEqual(reference.0, observed.0, "gas on \(tier)")
                XCTAssertEqual(reference.1, observed.1, "output on \(tier)")
                XCTAssertEqual(reference.2, observed.2, "state root on \(tier)")
            } else {
                reference = observed
            }
        }
    }

    func testCompilerFusesBlocksAndLinksLazily() {
        let evm = EVM(fork: .osaka)
        // PUSH1 4; JUMP; INVALID; JUMPDEST; PUSH1 1; PUSH1 2; ADD; ISZERO; PUSH1 4; JUMPI; STOP
        let code = Code(hexToBytes("600456fe5b600160020115600457" + "00")!)
        let schedule = Schedule(fork: evm.fork)
        // The entry run stops at the first terminator: one block holding the fused PUSH+JUMP.
        let entry = evm.compile(code, schedule, from: 0)
        XCTAssertEqual(schedule.itemCount, 2)
        XCTAssertEqual(entry[0].op, .block)
        XCTAssertEqual(entry[0].b, 11)
        XCTAssertEqual(entry[1].op, .jumpStatic)
        XCTAssertEqual(entry[1].a, 0)
        XCTAssertEqual(entry[1].imm, 4)
        XCTAssertNil(schedule.lookup(4))
        // The jump target compiles on demand: JUMPDEST + 2 PUSH + ADD + ISZERO + PUSH + JUMPI.
        // The unit ends at the JUMPI; its fall-through is a stub until execution gets there.
        var proofs: UInt64 = 0
        XCTAssertTrue(code.validateJumpdest(4, &proofs))
        XCTAssertEqual(proofs, 1)
        let target = evm.compile(code, schedule, from: 4)
        let ops = (0..<4).map { target[$0].op }
        XCTAssertEqual(ops, [.block, .pushSmall, .addImm, .iszeroJumpi])
        XCTAssertEqual(target[0].b, 1 + 3 + 3 + 3 + 3 + 3 + 10)
        XCTAssertEqual(target[4].op, .fall)
        XCTAssertEqual(target[4].imm, 14)
        XCTAssertEqual(schedule.lookup(4), target)
        XCTAssertEqual(schedule.lookup(0), entry)
        // The fall-through (STOP) is written over the stub, so falling through costs no jump.
        let before = schedule.itemCount
        let continued = evm.compile(code, schedule, from: 14, replacing: target + 4)
        XCTAssertEqual(continued, target + 4)
        XCTAssertEqual(target[4].op, .block)
        XCTAssertEqual(target[5].op, .stop)
        XCTAssertEqual(schedule.itemCount, before + 1)
    }

    func testLocalJumpdestValidation() {
        // 0x5B bytes inside PUSH data are not destinations, wherever the scan starts.
        let code = Code(hexToBytes("7f" + String(repeating: "5b", count: 32) + "5b" + "615b5b" + "5b" + "60" + "5b" + "5b00")!)
        var valid = [Int]()
        var proofs: UInt64 = 0
        for pc in 0..<code.count where code.validateJumpdest(pc, &proofs) { valid.append(pc) }
        XCTAssertEqual(valid, [33, 37, 40])
        // Agrees with a full scan on a contract with many PUSH32 runs.
        var bytes = [UInt8]()
        for i in 0..<400 {
            bytes.append(UInt8(0x60 + (i * 7) % 32))
            for j in 0..<((i * 7) % 32 + 1) { bytes.append(j % 3 == 0 ? 0x5B : UInt8(0x60 + (i + j) % 32)) }
            bytes.append(0x5B)
        }
        var expected = [Int]()
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x5B { expected.append(i) }
            if bytes[i] >= 0x60 && bytes[i] <= 0x7F { i += Int(bytes[i]) - 0x5F }
            i += 1
        }
        let big = Code(bytes)
        var found = [Int]()
        for pc in stride(from: bytes.count - 1, through: 0, by: -1) where big.validateJumpdest(pc, &proofs) { found.append(pc) }
        XCTAssertEqual(found.reversed(), expected)
    }

    func testOnStackReplacementKeepsResults() {
        // A 200-iteration loop: adaptive starts on Tier 0 and moves to Tier 1 mid-frame.
        let code = "5f60c85b809101906001900380600357505f5260205ff3"
        let baseline = execute(code, tier: .baseline)
        let adaptive = execute(code, tier: .adaptive)
        XCTAssertTrue(adaptive.result.success)
        XCTAssertEqual(word(adaptive), UInt256(20100))
        XCTAssertEqual(adaptive.result.gasUsed, baseline.result.gasUsed)
        XCTAssertNotNil(adaptive.evm.state.accounts[adaptive.evm.state.accountIndex(target)].code?.schedule)
        XCTAssertNil(baseline.evm.state.accounts[baseline.evm.state.accountIndex(target)].code?.schedule)
    }
}

final class TrieTests: XCTestCase {
    func testRLP() {
        XCTAssertEqual(RLP.bytes(Array("dog".utf8)), [0x83, 0x64, 0x6F, 0x67])
        XCTAssertEqual(RLP.list([RLP.bytes(Array("cat".utf8)), RLP.bytes(Array("dog".utf8))]), [0xC8, 0x83, 0x63, 0x61, 0x74, 0x83, 0x64, 0x6F, 0x67])
        XCTAssertEqual(RLP.bytes([]), [0x80])
        XCTAssertEqual(RLP.scalar(.zero), [0x80])
        XCTAssertEqual(RLP.scalar(UInt256(15)), [0x0F])
        XCTAssertEqual(RLP.scalar(UInt256(1024)), [0x82, 0x04, 0x00])
        let long = [UInt8](repeating: 0x61, count: 56)
        XCTAssertEqual(Array(RLP.bytes(long).prefix(2)), [0xB8, 56])
        let encoded = RLP.list([RLP.scalar(UInt256(1)), RLP.bytes(long)])
        let item = RLP.decode(encoded, at: 0)!
        XCTAssertTrue(item.isList)
        let children = RLP.children(encoded, of: item)!
        XCTAssertEqual(children.count, 2)
        XCTAssertEqual(Array(encoded[children[1].payload]), long)
    }

    func testHashConstants() {
        XCTAssertEqual(keccak256([]), emptyCodeHash)
        XCTAssertEqual(keccak256([0x80]), emptyTrieRoot)
        XCTAssertEqual(Trie.root([]), emptyTrieRoot)
        XCTAssertEqual(bytesToHex(keccak256(Array("abc".utf8)).bigEndianBytes), "0x4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45")
    }

    func testSecureTrieVector() {
        // ethereum/tests TrieTests/trieanyorder_secureTrie.json, case "puppy".
        func root(_ pairs: [(String, String)]) -> String {
            let entries = pairs.map { (key: keccak256(Array($0.0.utf8)), value: Array($0.1.utf8)) }
            return bytesToHex(Trie.root(entries).bigEndianBytes)
        }
        XCTAssertEqual(
            root([("do", "verb"), ("horse", "stallion"), ("doge", "coin"), ("dog", "puppy")]),
            "0x29b235a58c3c25ab83010c327d5932bcf05324b7d6b1185e650798034783ca9d")
    }

    func testStateRootIgnoresNonexistentAccountsAndZeroSlots() {
        let state = State()
        XCTAssertEqual(state.stateRoot(), emptyTrieRoot)
        _ = state.accountIndex(other)
        XCTAssertEqual(state.stateRoot(), emptyTrieRoot)
        state.setAccount(target, balance: .one, nonce: 0, code: [])
        let plain = state.stateRoot()
        state.setStorage(target, UInt256(1), .zero)
        XCTAssertEqual(state.stateRoot(), plain)
        state.setStorage(target, UInt256(1), UInt256(2))
        XCTAssertNotEqual(state.stateRoot(), plain)
    }
}

extension EVMTests {
    func testOversizedStackRequirementCannotWrap() {
        XCTAssertFalse(execute(String(repeating: "50", count: 65536), fork: .paris, tier: .fused).result.success)
    }

    func testScheduleCannotCrossForks() {
        let state = State()
        state.setAccount(sender, balance: .one, nonce: 0, code: [])
        state.setAccount(target, balance: .zero, nonce: 1, code: [0x5f, 0])
        var tx = Transaction()
        tx.sender = sender
        tx.to = target
        tx.gasLimit = 50000
        for fork in [Fork.shanghai, .paris, .osaka] {
            let evm = EVM(fork: fork, state: state)
            evm.tierPolicy = .fused
            evm.block.gasLimit = tx.gasLimit
            XCTAssertEqual(evm.simulate(tx).success, fork >= .shanghai)
        }
    }

    func testEpochWrapClearsTags() {
        let state = State()
        let i = state.accountIndex(target)
        _ = state.warm(i)
        state.tstore(i, .one, .one)
        _ = state.sstore(i, .one, .one)
        state.epoch = .max
        state.beginTransaction()
        XCTAssertFalse(state.isWarm(i))
        XCTAssertEqual(state.tload(i, .one), .zero)
        let (value, cold) = state.sload(i, .one)
        XCTAssertTrue(cold)
        XCTAssertEqual(value, .one)
    }

    func testJSONUInt64RequiresUnsignedInteger() throws {
        let bytes = #"{"zero":0,"max":18446744073709551615,"invalid":[-1,1.5,18446744073709551616,"42",true,null]}"#.utf8
        let root = try XCTUnwrap(JSONDocument(Array(bytes))).root
        XCTAssertEqual(root["zero"].uint64, 0)
        XCTAssertEqual(root["max"].uint64, UInt64.max)
        XCTAssertNil(root["missing"].uint64)
        let invalid = root["invalid"].array
        XCTAssertEqual(invalid.count, 6)
        for (index, item) in invalid.enumerated() {
            XCTAssertNil(item.uint64, "invalid[\(index)]")
        }
    }

    func testEscapedJSONAndMalformedRLP() {
        let child = JSONDocument(Array(#"{"a":[42]}"#.utf8))!.root["a"].array[0]
        XCTAssertEqual(child.uint64, 42)
        XCTAssertNil(RLP.decode([0xbf, 0x7f] + Array(repeating: 0xff, count: 7), at: 0))
        XCTAssertNil(RLP.decode([0], at: -1))
    }
}

extension EVMTests {
    func testFusionsMatchRawExecution() {
        func compare(_ body: String, fork: Fork = .osaka) {
            let raw = execute(body, fork: fork, tier: .baseline)
            let fused = execute(body, fork: fork, tier: .fused)
            XCTAssertEqual(fused.result.success, raw.result.success, body)
            XCTAssertEqual(fused.result.gasUsed, raw.result.gasUsed, body)
            XCTAssertEqual(fused.output, raw.output, body)
        }
        // Return both remaining words to expose incorrect stack shuffles.
        for op in ["809102", "809101", "81810150"] {
            compare("60036007" + op + "5f5260205260405ff3")
        }
        for first in ["80", "81"] {
            for second in ["80", "81", "82"] {
                compare("60036007" + first + second + "10600d576000005b600160005260206000f3")
            }
        }
        for shift in ["00", "3f", "40", "bf", "c0", "f8", "ff"] {
            for high in ["7f", "80"] {
                let store = "7f" + high + String(repeating: "a5", count: 31) + "600352"
                for address in ["60038050", "600160028101", "60008001"] {
                    compare(returning(store + address + "5160" + shift + "1d"))
                }
            }
        }
        compare("600080505160ff1d00", fork: .byzantium)
        compare("6001809102")
        compare(String(repeating: "5f", count: 1023) + "81810100")
        compare("7f" + String(repeating: "ff", count: 32) + "8018015100")
    }
}

final class LogTests: XCTestCase {
    /// Reference encoding built from the generic RLP helpers.
    func encode(_ address: Address, _ topics: [UInt256], _ data: [UInt8]) -> [UInt8] {
        RLP.list([RLP.bytes(address.bytes), RLP.list(topics.map { RLP.bytes($0.bigEndianBytes) }), RLP.bytes(data)])
    }

    func testDirectRLPLogsAndRevertedCall() {
        // target: LOG2(28, 4, 0x11, 0x22) of 0xdeadbeef; CALL other (logs 100 bytes, then reverts);
        // LOG0 with no data; LOG1(0, 1, 0x33) of byte 0x05; LOG4(0, 70, 4, 3, 2, 1).
        let code = "63deadbeef5f52" + "60226011" + "6004601ca2"
            + "5f5f5f5f5f73" + String(repeating: "dd", count: 20) + "5af150"
            + "5f5fa0"
            + "60055f53" + "603360015fa1"
            + "6001600260036004" + "60465fa4" + "00"
        let reverting = "60645fa0" + "5f5ffd"
        var memory = [UInt8](repeating: 0, count: 96)
        memory[0] = 0x05
        memory.replaceSubrange(28..<32, with: [0xde, 0xad, 0xbe, 0xef])
        let expected = [
            LogEntry(address: target, topics: [UInt256(0x11), UInt256(0x22)], data: [0xde, 0xad, 0xbe, 0xef]),
            LogEntry(address: target, topics: [], data: []),
            LogEntry(address: target, topics: [UInt256(0x33)], data: [0x05]),
            LogEntry(address: target, topics: [UInt256(4), UInt256(3), UInt256(2), UInt256(1)], data: Array(memory[0..<70])),
        ]
        let payload = expected.flatMap { encode($0.address, $0.topics, $0.data) }
        for tier in tiers {
            let run = execute(code, tier: tier, extra: [(other, reverting)])
            XCTAssertTrue(run.result.success)
            let state = run.evm.state
            XCTAssertEqual(state.logCount, 4)
            XCTAssertEqual(state.logs, expected)
            XCTAssertEqual(state.logPayload, payload)
            XCTAssertEqual(state.logsHash(), keccak256(RLP.list(payload: payload)))
        }
    }

    func testRevertedTransactionHasNoLogs() {
        // LOG1 of 60 bytes, then REVERT: the whole payload is truncated.
        for tier in tiers {
            let run = execute("6001603c5fa1" + "5f5ffd", tier: tier)
            XCTAssertFalse(run.result.success)
            XCTAssertEqual(run.evm.state.logCount, 0)
            XCTAssertEqual(run.evm.state.logs, [])
            XCTAssertEqual(run.evm.state.logsHash(), keccak256([0xc0]))
        }
    }

    func testLongPayloadHeader() {
        // 300 LOG0s of 32 bytes: the payload needs a three-byte list header.
        let code = String(repeating: "60205fa0", count: 300) + "00"
        let entry = encode(target, [], [UInt8](repeating: 0, count: 32))
        let run = execute(code, gas: 10_000_000)
        XCTAssertTrue(run.result.success)
        let payload = Array([[UInt8]](repeating: entry, count: 300).joined())
        XCTAssertEqual(run.evm.state.logPayload, payload)
        XCTAssertEqual(run.evm.state.logsHash(), keccak256(RLP.list(payload: payload)))
    }
}

/// Slot table: memo, dense indices and index-based undo.
extension EVMTests {
    func testMemoHitAfterRevertSeesRestoredValue() {
        let state = State()
        state.setAccount(target, balance: .zero, nonce: 1, code: [])
        state.setStorage(target, .one, UInt256(7))
        let i = state.accountIndex(target)
        state.beginTransaction()
        XCTAssertEqual(state.sstore(i, .one, UInt256(8)).original, UInt256(7))
        let snap = state.snapshot()
        _ = state.sstore(i, .one, .zero)
        XCTAssertEqual(state.accounts[i].storageCount, 0)
        XCTAssertEqual(state.sload(i, .one).0, .zero)
        state.revert(to: snap)
        let (value, cold) = state.sload(i, .one)
        XCTAssertEqual(value, UInt256(8))
        XCTAssertFalse(cold)
        XCTAssertEqual(state.accounts[i].storageCount, 1)
        state.revert(to: Snapshot(journal: 0, logs: 0, logData: 0, refund: 0))
        XCTAssertEqual(state.storageValue(target, .one), UInt256(7))
        XCTAssertTrue(state.sload(i, .one).1)
    }

    func testSlotsSurviveTableGrowth() {
        let state = State()
        state.setAccount(target, balance: .zero, nonce: 1, code: [])
        let i = state.accountIndex(target)
        // Small keys and keys that differ only in the high limbs.
        let keys = (0..<1500).map { n in n % 2 == 0 ? UInt256(UInt64(n)) : UInt256(0, 0, 0, UInt64(n)) }
        for (n, key) in keys.prefix(10).enumerated() { state.setStorage(target, key, UInt256(UInt64(n + 1))) }
        state.beginTransaction()
        // Warm and memoize the early slots before the table grows several times.
        for n in 0..<10 { XCTAssertEqual(state.sload(i, keys[n]).0, UInt256(UInt64(n + 1))) }
        for (n, key) in keys.enumerated() { _ = state.sstore(i, key, UInt256(UInt64(n + 1000))) }
        for (n, key) in keys.enumerated() {
            let (value, cold) = state.sload(i, key)
            XCTAssertEqual(value, UInt256(UInt64(n + 1000)))
            XCTAssertFalse(cold)
        }
        XCTAssertEqual(state.accounts[i].storageCount, Int32(keys.count))
        state.revert(to: Snapshot(journal: 0, logs: 0, logData: 0, refund: 0))
        for (n, key) in keys.enumerated() {
            XCTAssertEqual(state.storageValue(target, key), n < 10 ? UInt256(UInt64(n + 1)) : .zero)
        }
        XCTAssertEqual(state.accounts[i].storageCount, 10)
        state.beginTransaction()
        XCTAssertTrue(state.sload(i, keys[0]).1)
        // Pre-state writes that grow the table land in the moved entries.
        for (n, key) in keys.enumerated() { state.setStorage(other, key, UInt256(UInt64(n + 1))) }
        for (n, key) in keys.enumerated() { XCTAssertEqual(state.storageValue(other, key), UInt256(UInt64(n + 1))) }
        XCTAssertEqual(state.accounts[state.accountIndex(other)].storageCount, Int32(keys.count))
    }

    func testSameKeyUnderTwoAccounts() {
        let state = State()
        let a = state.accountIndex(target)
        let b = state.accountIndex(other)
        state.beginTransaction()
        _ = state.sstore(a, .one, UInt256(1))
        XCTAssertEqual(state.sload(b, .one).0, .zero)
        _ = state.sstore(b, .one, UInt256(2))
        XCTAssertEqual(state.sload(a, .one).0, UInt256(1))
        XCTAssertEqual(state.sload(b, .one).0, UInt256(2))
        state.tstore(a, .one, UInt256(3))
        XCTAssertEqual(state.tload(b, .one), .zero)
        XCTAssertEqual(state.tload(a, .one), UInt256(3))
    }

    func testDeletedAccountDoesNotSeeOldSlots() {
        let state = State()
        state.setAccount(target, balance: .one, nonce: 1, code: [0])
        state.setStorage(target, .one, UInt256(5))
        let i = state.accountIndex(target)
        state.beginTransaction()
        XCTAssertEqual(state.sload(i, .one).0, UInt256(5))
        state.markDestructed(i)
        state.finalizeTransaction(deleteTouchedEmpty: true)
        XCTAssertFalse(state.accounts[i].exists)
        // The memo still holds the old slot; the incarnation check must reject it.
        let (value, cold) = state.sload(i, .one)
        XCTAssertEqual(value, .zero)
        XCTAssertTrue(cold)
        XCTAssertEqual(state.storageValue(target, .one), .zero)
        XCTAssertEqual(state.accounts[i].storageCount, 0)
        // Undoing the deletion (as `simulate` does) brings the old storage back.
        state.revert(to: Snapshot(journal: 0, logs: 0, logData: 0, refund: 0))
        XCTAssertEqual(state.storageValue(target, .one), UInt256(5))
        XCTAssertEqual(state.accounts[i].storageCount, 1)
        // Deleting for real, then re-creating, starts from empty storage.
        state.beginTransaction()
        state.markDestructed(i)
        state.finalizeTransaction(deleteTouchedEmpty: true)
        state.beginTransaction()
        state.ensureExists(i)
        XCTAssertEqual(state.sload(i, .one).0, .zero)
        _ = state.sstore(i, UInt256(2), UInt256(9))
        XCTAssertEqual(state.storageValue(target, .one), .zero)
        XCTAssertEqual(state.storageValue(target, UInt256(2)), UInt256(9))
        XCTAssertEqual(state.accounts[i].storageCount, 1)
    }

    func testTransientStorageClearedAcrossTransactions() {
        let state = State()
        let i = state.accountIndex(target)
        state.beginTransaction()
        state.tstore(i, .one, UInt256(4))
        let snap = state.snapshot()
        state.tstore(i, .one, UInt256(5))
        state.revert(to: snap)
        XCTAssertEqual(state.tload(i, .one), UInt256(4))
        state.beginTransaction()
        XCTAssertEqual(state.tload(i, .one), .zero)
        // Through the EVM: return TLOAD(0), then TSTORE(0, 1). Every transaction sees zero.
        let code = "5f5c" + "60015f5d" + "5f5260205ff3"
        for tier in tiers {
            let run = execute(code, tier: tier)
            XCTAssertEqual(word(run), .zero)
            var tx = Transaction()
            tx.sender = sender
            tx.to = target
            tx.gasLimit = 100_000
            tx.nonce = 1
            XCTAssertTrue(run.evm.transact(tx).success)
            XCTAssertEqual(UInt256(bigEndianBytes: Array(run.evm.output)), .zero)
        }
    }

    func testSlotColdAgainAfterRevertedSubcall() {
        let dd = "73dddddddddddddddddddddddddddddddddddddddd"
        // DELEGATECALL other (it reads our slot 0), then return the gas of PUSH0 SLOAD POP GAS.
        let code = "5f5f5f5f" + dd + "5af450" + "5a5f54505a9003" + "5f5260205ff3"
        for tier in tiers {
            let reverted = execute(code, tier: tier, extra: [(other, "5f54505f5ffd")], storage: [(.zero, UInt256(3))])
            XCTAssertTrue(reverted.result.success)
            XCTAssertEqual(word(reverted), UInt256(2 + 2100 + 2 + 2), "tier \(tier)")
            let kept = execute(code, tier: tier, extra: [(other, "5f545000")], storage: [(.zero, UInt256(3))])
            XCTAssertEqual(word(kept), UInt256(2 + 100 + 2 + 2), "tier \(tier)")
        }
    }
}
