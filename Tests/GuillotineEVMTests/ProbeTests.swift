import XCTest
@testable import GuillotineEVM

/// Executes `code` at `target` on the instrumented interpreter with `probe` attached.
private func probed(
    _ code: String, tier: TierPolicy, probe: ExecutionProbe, extra: [(Address, String)] = [], runs: Int = 1
) -> Run {
    let state = State()
    state.setAccount(sender, balance: UInt256(0, 0, 1, 0), nonce: 0, code: [])
    state.setAccount(target, balance: UInt256(1000), nonce: 1, code: hexToBytes(code)!)
    for (address, bytecode) in extra { state.setAccount(address, balance: .zero, nonce: 1, code: hexToBytes(bytecode)!) }
    let evm = EVM(fork: .osaka, state: state)
    evm.tierPolicy = tier
    evm.block.gasLimit = 30_000_000
    evm.probe = probe
    var tx = Transaction()
    tx.sender = sender
    tx.to = target
    tx.gasLimit = 1_000_000
    var result = TxResult()
    for _ in 0..<runs { result = evm.simulateProbed(tx) }
    return Run(result: result, output: Array(evm.output), evm: evm)
}

final class ProbeTests: XCTestCase {
    /// A 200-iteration loop that returns 20100.
    let loop = "5f60c85b809101906001900380600357505f5260205ff3"

    func testStepsReportStateBeforeEachOpcode() {
        // PUSH1 1, PUSH1 2, ADD, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
        let probe = ExecutionProbe()
        var steps = [(pc: Int, op: UInt8, gas: Int64, depth: Int, stack: [UInt256], memSize: Int, cost: UInt32)]()
        var exits = [(Int, Int64, Bool)]()
        probe.onStep = { steps.append(($0.pc, $0.op, $0.gas, $0.depth, Array($0.stack), $0.memSize, $0.staticCost)) }
        probe.onFrameExit = { exits.append(($0, $1, $2)) }
        let run = probed("60016002015f5260205ff3", tier: .baseline, probe: probe)
        XCTAssertTrue(run.result.success)
        XCTAssertEqual(steps.map(\.pc), [0, 2, 4, 5, 6, 7, 9, 10])
        XCTAssertEqual(steps.map(\.op), [0x60, 0x60, 0x01, 0x5F, 0x52, 0x60, 0x5F, 0xF3])
        XCTAssertEqual(steps.map(\.gas), [979_000, 978_997, 978_994, 978_991, 978_989, 978_983, 978_980, 978_978])
        XCTAssertEqual(steps.map(\.depth), [Int](repeating: 1, count: 8))
        XCTAssertEqual(steps[0].stack, [])
        // Bottom to top: the last element is the top of the stack.
        XCTAssertEqual(steps[2].stack, [UInt256(1), UInt256(2)])
        XCTAssertEqual(steps[4].stack, [UInt256(3), .zero])
        XCTAssertEqual(steps[4].memSize, 0)
        XCTAssertEqual(steps[5].memSize, 32)
        XCTAssertEqual(steps[4].cost, 3)
        XCTAssertEqual(exits.count, 1)
        XCTAssertEqual(exits[0].0, 1)
        XCTAssertEqual(exits[0].1, 978_978)
        XCTAssertFalse(exits[0].2)
        XCTAssertEqual(probe.tier0Ops, 8)
    }

    func testNestedCallStepsCarryDepthAndCallerGas() {
        // CALL(gas, other, 0, 0, 0, 0, 0) then STOP; the callee runs PUSH1 1, STOP.
        let probe = ExecutionProbe()
        var depths = [Int]()
        var callerGas = [Int64]()
        var gas = [Int64]()
        var exits = [Int]()
        probe.onStep = {
            depths.append($0.depth)
            callerGas.append($0.callerGas)
            gas.append($0.gas)
        }
        probe.onFrameExit = { depth, _, _ in exits.append(depth) }
        let caller = "5f5f5f5f5f73dddddddddddddddddddddddddddddddddddddddd5af100"
        let run = probed(caller, tier: .baseline, probe: probe, extra: [(other, "600100")])
        XCTAssertTrue(run.result.success)
        XCTAssertEqual(depths, [1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 1])
        XCTAssertEqual(exits, [2, 1])
        // The CALL keeps one 64th after the cold account access; the child gets the rest.
        let beforeCall = gas[7]
        let kept = (beforeCall - 2600) / 64
        XCTAssertEqual(callerGas[8], kept)
        XCTAssertEqual(gas[8], beforeCall - 2600 - kept)
        XCTAssertEqual(callerGas[0], 0)
    }

    func testProbedExecutionMatchesPlainExecutionOnEveryTier() {
        for tier in tiers {
            let plain = execute(loop, tier: tier)
            let run = probed(loop, tier: tier, probe: ExecutionProbe())
            XCTAssertEqual(run.result.success, plain.result.success)
            XCTAssertEqual(run.result.gasUsed, plain.result.gasUsed)
            XCTAssertEqual(run.output, plain.output)
        }
    }

    func testCensusCountsOpcodesTrigramsAndPrecompileTargets() {
        let probe = ExecutionProbe()
        probe.census = true
        let run = probed(loop, tier: .baseline, probe: probe)
        XCTAssertTrue(run.result.success)
        var total: UInt64 = 0
        for op in 0...255 { total += probe.count(of: UInt8(op)) }
        XCTAssertEqual(total, probe.tier0Ops)
        // Two pushes, 200 iterations of eleven opcodes, six to return.
        XCTAssertEqual(total, 2 + 200 * 11 + 6)
        XCTAssertEqual(probe.count(of: 0x5B), 200)
        XCTAssertEqual(probe.count(of: 0x57), 200)
        // JUMPDEST DUP1 SWAP2 opens every iteration.
        XCTAssertEqual(probe.trigrams[0x5B << 16 | 0x80 << 8 | 0x91], 200)
        XCTAssertEqual(probe.trigrams.values.reduce(0, +), total - 2)

        // STATICCALL to the identity precompile (0x04).
        let calls = ExecutionProbe()
        calls.census = true
        _ = probed("5f5f5f5f60045afa00", tier: .baseline, probe: calls)
        XCTAssertEqual(calls.precompileTargets, [4: 1])
    }

    func testAdaptiveRunReportsTiersPromotionAndFusions() {
        let probe = ExecutionProbe()
        let run = probed(loop, tier: .adaptive, probe: probe)
        XCTAssertTrue(run.result.success)
        XCTAssertEqual(probe.promotions, 1)
        XCTAssertGreaterThan(probe.tier0Ops, 0)
        XCTAssertLessThan(probe.tier0Ops, 2 + 200 * 11 + 6)
        XCTAssertGreaterThan(probe.tier1Dispatches, 0)
        XCTAssertGreaterThan(run.evm.compiledBlocks, 0)
        XCTAssertGreaterThan(run.evm.jumpdestProofs, 0)
        XCTAssertFalse(probe.fusionCounts.isEmpty)
        // Fused dispatch: fewer dispatches than opcodes.
        XCTAssertLessThan(probe.tier0Ops + probe.tier1Dispatches, 2 + 200 * 11 + 6)

        // A fused-only run never steps on Tier 0, and a warm rerun compiles nothing.
        let fused = ExecutionProbe()
        let warm = probed(loop, tier: .fused, probe: fused, runs: 2)
        XCTAssertEqual(fused.tier0Ops, 0)
        XCTAssertEqual(fused.promotions, 1)
        let compiled = warm.evm.compiledBlocks
        var tx = Transaction()
        tx.sender = sender
        tx.to = target
        tx.gasLimit = 1_000_000
        _ = warm.evm.simulateProbed(tx)
        XCTAssertEqual(warm.evm.compiledBlocks, compiled)
    }

    func testSwapFusedIntoPlainHandlerIsReported() {
        // PUSH1 1, PUSH1 2, SWAP1, ADD, then return the word.
        let probe = ExecutionProbe()
        let run = probed("600160029001" + "5f5260205ff3", tier: .fused, probe: probe)
        XCTAssertEqual(UInt256(bigEndianBytes: run.output), UInt256(3))
        XCTAssertEqual(probe.fusionCounts.first { $0.name == "SWAP1_ADD" }?.count, 1)
    }

    func testNames() {
        XCTAssertEqual(ExecutionProbe.handlerName(.dupAddLoad), "DUP_ADD_LOAD")
        XCTAssertEqual(ExecutionProbe.handlerName(.add), "ADD")
        XCTAssertEqual(ExecutionProbe.handlerName(.push2), "PUSH2")
        XCTAssertTrue(Op.dupAddLoad.isFusion)
        XCTAssertFalse(Op.add.isFusion)
        XCTAssertFalse(Op.goto.isFusion)
        XCTAssertFalse(Op.call.isFusion)
        XCTAssertEqual(opcodeName(0x00), "STOP")
        XCTAssertEqual(opcodeName(0x1E), "CLZ")
        XCTAssertEqual(opcodeName(0x60), "PUSH1")
        XCTAssertEqual(opcodeName(0x7F), "PUSH32")
        XCTAssertEqual(opcodeName(0x8F), "DUP16")
        XCTAssertEqual(opcodeName(0x90), "SWAP1")
        XCTAssertEqual(opcodeName(0xA4), "LOG4")
        XCTAssertEqual(opcodeName(0x0C), "INVALID")
        XCTAssertEqual(opcodeName(0xFE), "INVALID")
    }
}
