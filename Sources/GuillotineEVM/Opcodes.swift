/// Static per-opcode facts for one fork: base gas and the stack heights the opcode accepts.
struct OpInfo {
    /// Gas charged before the opcode runs.
    var gas: UInt32
    /// Minimum stack height.
    var minStack: UInt16
    /// `maxHeight - minStack`: the opcode is valid when `height - minStack <= span` (unsigned).
    var span: UInt16

    static let undefined = OpInfo(gas: 0, minStack: 4096, span: 0)
}

enum Gas {
    static let stackLimit = 1024
    static let callDepthLimit = 1024
    static let maxCodeSize = 24576
    static let maxInitcodeSize = 49152
    static let coldAccountAccess: Int64 = 2600
    static let coldSload: Int64 = 2100
    static let warmAccess: Int64 = 100
    static let callValue: Int64 = 9000
    static let callStipend: Int64 = 2300
    static let newAccount: Int64 = 25000
    static let codeDeposit: Int64 = 200
    static let selfdestructRefund: Int64 = 24000
    static let txGasCapOsaka: UInt64 = 16_777_216
}

/// Builds the 256-entry opcode table of `fork` and the net stack effect of each opcode.
func makeOpTable(_ fork: Fork) -> ([OpInfo], [Int8]) {
    var table = [OpInfo](repeating: .undefined, count: 256)
    var deltas = [Int8](repeating: 0, count: 256)
    func def(_ op: Int, _ pops: Int, _ pushes: Int, _ gas: Int) {
        let maxHeight = Gas.stackLimit - max(0, pushes - pops)
        table[op] = OpInfo(gas: UInt32(gas), minStack: UInt16(pops), span: UInt16(maxHeight - pops))
        deltas[op] = Int8(pushes - pops)
    }
    let berlin = fork >= .berlin
    let tangerine = fork >= .tangerineWhistle
    let istanbul = fork >= .istanbul

    def(0x00, 0, 0, 0)
    def(0x01, 2, 1, 3)
    def(0x02, 2, 1, 5)
    def(0x03, 2, 1, 3)
    for op in 0x04...0x07 { def(op, 2, 1, 5) }
    def(0x08, 3, 1, 8)
    def(0x09, 3, 1, 8)
    def(0x0A, 2, 1, 10)
    def(0x0B, 2, 1, 5)
    for op in 0x10...0x14 { def(op, 2, 1, 3) }
    def(0x15, 1, 1, 3)
    for op in 0x16...0x18 { def(op, 2, 1, 3) }
    def(0x19, 1, 1, 3)
    def(0x1A, 2, 1, 3)
    if fork >= .constantinople {
        for op in 0x1B...0x1D { def(op, 2, 1, 3) }
    }
    if fork >= .osaka { def(0x1E, 1, 1, 5) }
    def(0x20, 2, 1, 30)
    def(0x30, 0, 1, 2)
    def(0x31, 1, 1, berlin ? 100 : istanbul ? 700 : tangerine ? 400 : 20)
    def(0x32, 0, 1, 2)
    def(0x33, 0, 1, 2)
    def(0x34, 0, 1, 2)
    def(0x35, 1, 1, 3)
    def(0x36, 0, 1, 2)
    def(0x37, 3, 0, 3)
    def(0x38, 0, 1, 2)
    def(0x39, 3, 0, 3)
    def(0x3A, 0, 1, 2)
    let extGas = berlin ? 100 : tangerine ? 700 : 20
    def(0x3B, 1, 1, extGas)
    def(0x3C, 4, 0, extGas)
    if fork >= .byzantium {
        def(0x3D, 0, 1, 2)
        def(0x3E, 3, 0, 3)
    }
    if fork >= .constantinople { def(0x3F, 1, 1, berlin ? 100 : istanbul ? 700 : 400) }
    def(0x40, 1, 1, 20)
    for op in 0x41...0x45 { def(op, 0, 1, 2) }
    if istanbul {
        def(0x46, 0, 1, 2)
        def(0x47, 0, 1, 5)
    }
    if fork >= .london { def(0x48, 0, 1, 2) }
    if fork >= .cancun {
        def(0x49, 1, 1, 3)
        def(0x4A, 0, 1, 2)
    }
    def(0x50, 1, 0, 2)
    def(0x51, 1, 1, 3)
    def(0x52, 2, 0, 3)
    def(0x53, 2, 0, 3)
    def(0x54, 1, 1, berlin ? 100 : istanbul ? 800 : tangerine ? 200 : 50)
    def(0x55, 2, 0, 0)
    def(0x56, 1, 0, 8)
    def(0x57, 2, 0, 10)
    def(0x58, 0, 1, 2)
    def(0x59, 0, 1, 2)
    def(0x5A, 0, 1, 2)
    def(0x5B, 0, 0, 1)
    if fork >= .cancun {
        def(0x5C, 1, 1, 100)
        def(0x5D, 2, 0, 100)
        def(0x5E, 3, 0, 3)
    }
    if fork >= .shanghai { def(0x5F, 0, 1, 2) }
    for op in 0x60...0x7F { def(op, 0, 1, 3) }
    for n in 1...16 { def(0x7F + n, n, n + 1, 3) }
    for n in 1...16 { def(0x8F + n, n + 1, n + 1, 3) }
    for n in 0...4 { def(0xA0 + n, n + 2, 0, 375 + 375 * n) }
    let callGas = berlin ? 100 : tangerine ? 700 : 40
    def(0xF0, 3, 1, 32000)
    def(0xF1, 7, 1, callGas)
    def(0xF2, 7, 1, callGas)
    def(0xF3, 2, 0, 0)
    if fork >= .homestead { def(0xF4, 6, 1, callGas) }
    if fork >= .constantinople { def(0xF5, 4, 1, 32000) }
    if fork >= .byzantium {
        def(0xFA, 6, 1, callGas)
        def(0xFD, 2, 0, 0)
    }
    def(0xFF, 1, 0, tangerine ? 5000 : 0)
    return (table, deltas)
}

/// Opcode tables of every fork, built once and shared by all EVM instances.
struct ForkTables: @unchecked Sendable {
    let ops: UnsafeMutablePointer<OpInfo>
    let deltas: UnsafeMutablePointer<Int8>

    static let shared: [ForkTables] = Fork.allCases.map { fork in
        let (infos, effects) = makeOpTable(fork)
        let ops = UnsafeMutablePointer<OpInfo>.allocate(capacity: 256)
        ops.initialize(from: infos, count: 256)
        let deltas = UnsafeMutablePointer<Int8>.allocate(capacity: 256)
        deltas.initialize(from: effects, count: 256)
        return ForkTables(ops: ops, deltas: deltas)
    }
}
