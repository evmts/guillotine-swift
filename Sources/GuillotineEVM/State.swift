/// Immutable contract code with a zero-padded tail, a lazily built JUMPDEST bitmap, and the
/// lazily built Tier 1 dispatch schedule.
public final class Code {
    /// `count` code bytes followed by `Code.padding` zero bytes, so PUSH immediates and a
    /// program counter that runs off the end read zeros (STOP) without bounds checks.
    public let ptr: UnsafeMutablePointer<UInt8>
    public let count: Int
    static let padding = 40

    private var cachedHash = UInt256.zero
    private var hashed = false
    /// One bit per code byte; a set bit is a validated JUMPDEST. Filled in as jumps are validated.
    var jumpdests: UnsafeMutablePointer<UInt64>?
    /// True once the whole code was scanned: a clear bit then means "not a JUMPDEST".
    var jumpdestsComplete = false
    /// Tier 1 dispatch schedule, built once the code is hot.
    var schedule: Schedule?
    /// Number of frames that started on this code before it was analyzed.
    var runs: UInt32 = 0

    public init(start: UnsafePointer<UInt8>?, count: Int) {
        self.count = count
        ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: count + Code.padding)
        if count > 0 { ptr.update(from: start!, count: count) }
        (ptr + count).initialize(repeating: 0, count: Code.padding)
    }

    public convenience init(_ bytes: [UInt8]) {
        self.init(start: bytes, count: bytes.count)
    }

    deinit {
        ptr.deallocate()
        jumpdests?.deallocate()
    }

    public var bytes: [UInt8] { Array(UnsafeBufferPointer(start: ptr, count: count)) }

    public var hash: UInt256 {
        if !hashed {
            cachedHash = keccak256(ptr, count)
            hashed = true
        }
        return cachedHash
    }

    /// True for an EIP-7702 delegation designator: `0xef0100 || address`.
    @inline(__always)
    public var isDelegation: Bool {
        count == 23 && ptr[0] == 0xEF && ptr[1] == 0x01 && ptr[2] == 0x00
    }

    /// The delegate of a delegation designator.
    public var delegate: Address { Address(bytes: UnsafeRawPointer(ptr + 3)) }

    /// Distance to the nearest earlier PUSH whose immediate could cover `pc`, or 0 when `pc`
    /// provably starts an instruction however the preceding code is parsed.
    @inline(__always)
    private func coverBackstep(_ pc: Int) -> Int {
        var distance = 1
        let limit = Swift.min(pc, 32)
        while distance <= limit {
            let byte = Int(ptr[pc - distance])
            if byte >= 0x5F + distance && byte <= 0x7F { return distance }
            distance += 1
        }
        return 0
    }

    @inline(__always)
    private func marked(_ pc: Int) -> Bool {
        guard let map = jumpdests else { return false }
        return (map[pc >> 6] >> UInt64(pc & 63)) & 1 == 1
    }

    /// True when `target` holds a JUMPDEST opcode that is not PUSH data.
    ///
    /// Validates locally instead of scanning the whole contract: it steps back to a position
    /// that provably starts an instruction, then decodes forward to `target`. Valid
    /// destinations are cached in the bitmap. Falls back to a full scan when no such
    /// position is found within 64 steps.
    func validateJumpdest(_ target: Int) -> Bool {
        if target >= count || ptr[target] != 0x5B { return false }
        if marked(target) { return true }
        if jumpdestsComplete { return false }
        let map = jumpdests ?? allocateJumpdests()
        var boundary = target
        var steps = 0
        while true {
            let back = coverBackstep(boundary)
            if back == 0 { break }
            if steps == 64 {
                scanAllJumpdests(map)
                return marked(target)
            }
            boundary -= back
            steps += 1
        }
        var pc = boundary
        while pc < target {
            let op = ptr[pc]
            if op == 0x5B { map[pc >> 6] |= 1 << UInt64(pc & 63) }
            pc += op >= 0x60 && op <= 0x7F ? Int(op) - 0x5E : 1
        }
        if pc != target { return false }
        map[target >> 6] |= 1 << UInt64(target & 63)
        return true
    }

    private func allocateJumpdests() -> UnsafeMutablePointer<UInt64> {
        let words = (count + 63) / 64 + 1
        let map = UnsafeMutablePointer<UInt64>.allocate(capacity: words)
        map.initialize(repeating: 0, count: words)
        jumpdests = map
        return map
    }

    private func scanAllJumpdests(_ map: UnsafeMutablePointer<UInt64>) {
        var i = 0
        while i < count {
            let op = ptr[i]
            if op == 0x5B {
                map[i >> 6] |= 1 << UInt64(i & 63)
            } else if op >= 0x60 && op <= 0x7F {
                i += Int(op) - 0x5F
            }
            i += 1
        }
        jumpdestsComplete = true
    }
}

/// One account. A slot in `State.accounts` exists for every address the EVM has looked at;
/// `exists` says whether the account is in the state trie.
public struct Account {
    public var address: Address
    public var balance = UInt256.zero
    public var nonce: UInt64 = 0
    /// nil when the account has no code.
    public var code: Code?
    public var exists = false
    /// Transaction epoch in which the address became warm (EIP-2929).
    var warmEpoch: UInt32 = 0
    /// Transaction epoch in which the empty account was touched (EIP-161).
    var touchedEpoch: UInt32 = 0
    /// Transaction epoch in which the contract was created (EIP-6780).
    var createdEpoch: UInt32 = 0
    /// Transaction epoch in which SELFDESTRUCT scheduled the account for deletion.
    var destructedEpoch: UInt32 = 0
    /// Storage generation: deleting the account bumps it, which orphans every slot.
    var incarnation: UInt32 = 0
    /// Number of nonzero slots under the current incarnation.
    var storageCount: Int32 = 0

    init(address: Address) {
        self.address = address
    }

    @inline(__always)
    public var isEmpty: Bool { nonce == 0 && balance.isZero && code == nil }
}

/// One storage slot in the flat slot store.
struct SlotEntry {
    var key: UInt256
    var current: UInt256
    /// Value at the start of transaction `epoch`.
    var original: UInt256
    /// Owning account index; -1 marks an empty table position.
    var account: Int32
    /// Storage generation of the owning account this slot belongs to.
    var incarnation: UInt32
    /// Transaction epoch of the first access: the slot is warm in that transaction. For
    /// transient storage, the transaction the value belongs to.
    var epoch: UInt32
}

/// Open-addressing hash table of storage slots keyed by (account, incarnation, key).
/// Entries are never removed; a deleted account's slots are orphaned by its incarnation.
struct SlotTable {
    private(set) var entries: UnsafeMutablePointer<SlotEntry>
    private(set) var mask: Int
    private(set) var used = 0

    init(capacity: Int = 64) {
        mask = capacity - 1
        entries = SlotTable.allocate(capacity)
    }

    private static func allocate(_ capacity: Int) -> UnsafeMutablePointer<SlotEntry> {
        let entries = UnsafeMutablePointer<SlotEntry>.allocate(capacity: capacity)
        let empty = SlotEntry(key: .zero, current: .zero, original: .zero, account: -1, incarnation: 0, epoch: 0)
        entries.initialize(repeating: empty, count: capacity)
        return entries
    }

    func deallocate() {
        entries.deallocate()
    }

    @inline(__always)
    private func position(_ account: Int32, _ incarnation: UInt32, _ key: UInt256) -> Int {
        // Small integer keys need only one multiplicative mix before folding.
        let hash = key.fitsUInt64 ? key.w0 &* 0x9E37_79B9_7F4A_7C15 : key.mixed
        let h = hash ^ (UInt64(UInt32(bitPattern: account)) &* 0xD6E8_FEB8_6659_FD93) ^ (UInt64(incarnation) &* 0xC2B2_AE3D_27D4_EB4F)
        return Int(truncatingIfNeeded: h ^ (h >> 29)) & mask
    }

    /// The entry of the slot, or nil when the slot was never accessed.
    @inline(__always)
    func find(_ account: Int32, _ incarnation: UInt32, _ key: UInt256) -> UnsafeMutablePointer<SlotEntry>? {
        var i = position(account, incarnation, key)
        while true {
            let entry = entries + i
            if entry.pointee.account < 0 { return nil }
            if entry.pointee.account == account && entry.pointee.incarnation == incarnation && entry.pointee.key == key { return entry }
            i = (i &+ 1) & mask
        }
    }

    /// The entry of the slot, inserted as zero and cold when absent. The pointer is valid until the next insertion.
    @inline(__always)
    mutating func findOrInsert(_ account: Int32, _ incarnation: UInt32, _ key: UInt256) -> UnsafeMutablePointer<SlotEntry> {
        var i = position(account, incarnation, key)
        while true {
            let entry = entries + i
            if entry.pointee.account < 0 { break }
            if entry.pointee.account == account && entry.pointee.incarnation == incarnation && entry.pointee.key == key { return entry }
            i = (i &+ 1) & mask
        }
        return insert(account, incarnation, key, at: i)
    }

    @inline(never)
    private mutating func insert(_ account: Int32, _ incarnation: UInt32, _ key: UInt256, at index: Int) -> UnsafeMutablePointer<SlotEntry> {
        var i = index
        if (used + 1) * 8 > (mask + 1) * 5 {
            grow()
            i = position(account, incarnation, key)
            while entries[i].account >= 0 { i = (i &+ 1) & mask }
        }
        used += 1
        entries[i] = SlotEntry(key: key, current: .zero, original: .zero, account: account, incarnation: incarnation, epoch: 0)
        return entries + i
    }

    private mutating func grow() {
        let old = entries
        let oldCapacity = mask + 1
        let capacity = oldCapacity * 2
        entries = SlotTable.allocate(capacity)
        mask = capacity - 1
        for j in 0..<oldCapacity where old[j].account >= 0 {
            var i = position(old[j].account, old[j].incarnation, old[j].key)
            while entries[i].account >= 0 { i = (i &+ 1) & mask }
            entries[i] = old[j]
        }
        old.deallocate()
    }

    /// Empties the table, keeping a small capacity.
    mutating func reset() {
        entries.deallocate()
        mask = 63
        used = 0
        entries = SlotTable.allocate(64)
    }
}

/// One decoded log record. `State` stores logs RLP-encoded; `State.logs` decodes them.
public struct LogEntry: Equatable {
    public var address: Address
    public var topics: [UInt256]
    public var data: [UInt8]
}

/// One undo record. Plain data, appended to a flat buffer.
struct JournalEntry {
    enum Kind: UInt8 {
        case balance, nonce, code, storage, transient, warmAccount, warmSlot, touch, account
    }

    var kind: Kind
    var account: Int32
    var a: UInt256
    var b: UInt256
}

public struct Snapshot {
    var journal: Int
    /// Number of logs emitted.
    var logs: Int
    /// Length of the RLP log payload in `State.logBuffer`.
    var logData: Int
    var refund: Int64
}

/// Journaled world state: accounts, the flat slot store, transient storage, logs and the refund counter.
///
/// Warmth, touches and creation marks are tagged with a transaction epoch, so starting a
/// transaction resets all of them by incrementing one counter.
public final class State {
    // Open-addressing map from address to account index.
    private var indexKeys: UnsafeMutablePointer<Address>
    private var indexValues: UnsafeMutablePointer<Int32>
    private var indexMask: Int
    /// Account records. Index with `accountIndex(_:)`; valid for `0..<accountCount`.
    public private(set) var accounts: UnsafeMutablePointer<Account>
    public private(set) var accountCount = 0
    private var accountCapacity: Int
    var slots = SlotTable()
    var transient = SlotTable()
    // Flat undo log.
    private var journal: UnsafeMutablePointer<JournalEntry>
    private var journalCount = 0
    private var journalCapacity: Int
    var codeUndo: ContiguousArray<Code?> = []
    var accountUndo: ContiguousArray<Account> = []
    /// The transaction's logs as one append-only RLP payload: each log is encoded as
    /// `[address, [topics...], data]` when it is emitted. Reverting truncates, and the logs
    /// hash is one Keccak over the payload behind its list header. The payload starts at
    /// `logBuffer + State.logHeadroom`; the headroom holds that list header.
    private var logBuffer: UnsafeMutablePointer<UInt8>?
    private var logCapacity = 0
    /// Length of the RLP log payload.
    public private(set) var logBytes = 0
    /// Number of logs emitted.
    public private(set) var logCount = 0
    static let logHeadroom = 9
    public var refund: Int64 = 0
    var epoch: UInt32 = 1
    var touchedList: ContiguousArray<Int32> = []
    var destructList: ContiguousArray<Int32> = []
    /// Index of the RIPEMD-160 precompile account, whose touch survives a revert (the
    /// mainnet block 2,675,119 consensus quirk every client reproduces). -1 until looked up.
    var ripemdIndex: Int32 = -1

    public init() {
        indexMask = 63
        indexKeys = UnsafeMutablePointer<Address>.allocate(capacity: 64)
        indexValues = UnsafeMutablePointer<Int32>.allocate(capacity: 64)
        indexValues.initialize(repeating: -1, count: 64)
        accountCapacity = 32
        accounts = UnsafeMutablePointer<Account>.allocate(capacity: 32)
        journalCapacity = 256
        journal = UnsafeMutablePointer<JournalEntry>.allocate(capacity: 256)
    }

    deinit {
        indexKeys.deallocate()
        indexValues.deallocate()
        accounts.deinitialize(count: accountCount)
        accounts.deallocate()
        journal.deallocate()
        slots.deallocate()
        transient.deallocate()
        logBuffer?.deallocate()
    }

    // MARK: Accounts

    @inline(__always)
    private func indexPosition(_ address: Address) -> Int {
        var h = address.w0 &* 0x9E37_79B9_7F4A_7C15
        h = (h ^ (h >> 29)) &+ address.w1
        h = h &* 0xBF58_476D_1CE4_E5B9
        h = (h ^ (h >> 32)) &+ UInt64(address.w2)
        h = h &* 0x94D0_49BB_1331_11EB
        return Int(truncatingIfNeeded: h ^ (h >> 31)) & indexMask
    }

    /// Index of the account record for `address`, created (as nonexistent) on first use.
    @inline(__always)
    public func accountIndex(_ address: Address) -> Int {
        var i = indexPosition(address)
        while true {
            let value = indexValues[i]
            if value < 0 { return newAccount(address) }
            if indexKeys[i] == address { return Int(value) }
            i = (i &+ 1) & indexMask
        }
    }

    /// Index of the account record for `address`, or nil when the EVM never looked at it.
    public func existingIndex(_ address: Address) -> Int? {
        var i = indexPosition(address)
        while true {
            let value = indexValues[i]
            if value < 0 { return nil }
            if indexKeys[i] == address { return Int(value) }
            i = (i &+ 1) & indexMask
        }
    }

    @inline(never)
    private func newAccount(_ address: Address) -> Int {
        if (accountCount + 1) * 2 > indexMask + 1 { growIndex() }
        if accountCount == accountCapacity {
            let capacity = accountCapacity * 2
            let fresh = UnsafeMutablePointer<Account>.allocate(capacity: capacity)
            fresh.moveInitialize(from: accounts, count: accountCount)
            accounts.deallocate()
            accounts = fresh
            accountCapacity = capacity
        }
        let index = accountCount
        (accounts + index).initialize(to: Account(address: address))
        accountCount += 1
        var i = indexPosition(address)
        while indexValues[i] >= 0 { i = (i &+ 1) & indexMask }
        indexKeys[i] = address
        indexValues[i] = Int32(index)
        if address.w0 == 3 && address.w1 == 0 && address.w2 == 0 { ripemdIndex = Int32(index) }
        return index
    }

    private func growIndex() {
        let capacity = (indexMask + 1) * 2
        indexKeys.deallocate()
        indexValues.deallocate()
        indexKeys = UnsafeMutablePointer<Address>.allocate(capacity: capacity)
        indexValues = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
        indexValues.initialize(repeating: -1, count: capacity)
        indexMask = capacity - 1
        for index in 0..<accountCount {
            var i = indexPosition(accounts[index].address)
            while indexValues[i] >= 0 { i = (i &+ 1) & indexMask }
            indexKeys[i] = accounts[index].address
            indexValues[i] = Int32(index)
        }
    }

    /// Sets an account without journaling. For building pre-state.
    public func setAccount(_ address: Address, balance: UInt256, nonce: UInt64, code: [UInt8]) {
        let i = accountIndex(address)
        accounts[i].balance = balance
        accounts[i].nonce = nonce
        accounts[i].code = code.isEmpty ? nil : Code(code)
        accounts[i].exists = true
    }

    /// Sets a storage slot without journaling. For building pre-state.
    public func setStorage(_ address: Address, _ key: UInt256, _ value: UInt256) {
        let i = accountIndex(address)
        let entry = slots.findOrInsert(Int32(i), accounts[i].incarnation, key)
        if entry.pointee.current.isZero != value.isZero { accounts[i].storageCount += value.isZero ? -1 : 1 }
        entry.pointee.current = value
        entry.pointee.original = value
        entry.pointee.epoch = 0
    }

    public func storageValue(_ address: Address, _ key: UInt256) -> UInt256 {
        guard let i = existingIndex(address) else { return .zero }
        return slots.find(Int32(i), accounts[i].incarnation, key)?.pointee.current ?? .zero
    }

    @inline(__always)
    func push(_ kind: JournalEntry.Kind, _ account: Int, _ a: UInt256 = .zero, _ b: UInt256 = .zero) {
        if journalCount == journalCapacity { growJournal() }
        (journal + journalCount).initialize(to: JournalEntry(kind: kind, account: Int32(truncatingIfNeeded: account), a: a, b: b))
        journalCount &+= 1
    }

    @inline(never)
    private func growJournal() {
        let capacity = journalCapacity * 2
        let fresh = UnsafeMutablePointer<JournalEntry>.allocate(capacity: capacity)
        fresh.update(from: journal, count: journalCount)
        journal.deallocate()
        journal = fresh
        journalCapacity = capacity
    }

    /// Records the whole account so a revert restores it.
    func journalAccount(_ i: Int) {
        accountUndo.append(accounts[i])
        push(.account, i)
    }

    @inline(__always)
    func setBalance(_ i: Int, _ value: UInt256) {
        push(.balance, i, accounts[i].balance)
        accounts[i].balance = value
    }

    /// Credits `value`. A nonexistent account starts to exist when `create` is set or `value` is nonzero.
    func addBalance(_ i: Int, _ value: UInt256, create: Bool) {
        if !accounts[i].exists {
            if value.isZero && !create { return }
            journalAccount(i)
            accounts[i].exists = true
        }
        if value.isZero { return }
        setBalance(i, accounts[i].balance &+ value)
    }

    @inline(__always)
    func setNonce(_ i: Int, _ value: UInt64) {
        push(.nonce, i, UInt256(accounts[i].nonce))
        accounts[i].nonce = value
    }

    func setCode(_ i: Int, _ code: Code?) {
        codeUndo.append(accounts[i].code)
        push(.code, i)
        accounts[i].code = code
    }

    /// Marks an existing empty account as touched (EIP-161): it is deleted at the end of the transaction.
    @inline(__always)
    func touch(_ i: Int) {
        if accounts[i].touchedEpoch != epoch && accounts[i].exists && accounts[i].isEmpty {
            accounts[i].touchedEpoch = epoch
            push(.touch, i)
            touchedList.append(Int32(i))
        }
    }

    /// Marks the address warm. Returns true when it was cold.
    @inline(__always)
    func warm(_ i: Int) -> Bool {
        if accounts[i].warmEpoch == epoch { return false }
        accounts[i].warmEpoch = epoch
        push(.warmAccount, i)
        return true
    }

    @inline(__always)
    func isWarm(_ i: Int) -> Bool { accounts[i].warmEpoch == epoch }

    /// Schedules the account for deletion at the end of the transaction and zeroes its balance.
    func markDestructed(_ i: Int) {
        journalAccount(i)
        accounts[i].balance = .zero
        if accounts[i].destructedEpoch != epoch {
            accounts[i].destructedEpoch = epoch
            destructList.append(Int32(i))
        }
    }

    // MARK: Storage

    /// Loads a slot and marks it warm. Returns the value and whether the slot was cold.
    @inline(__always)
    func sload(_ i: Int, _ key: UInt256) -> (UInt256, Bool) {
        let entry = slots.findOrInsert(Int32(truncatingIfNeeded: i), accounts[i].incarnation, key)
        let current = entry.pointee.current
        if entry.pointee.epoch == epoch { return (current, false) }
        entry.pointee.original = current
        entry.pointee.epoch = epoch
        push(.warmSlot, i, key)
        return (current, true)
    }

    /// Stores a slot and marks it warm. Returns the original value (at transaction start), the
    /// value before this store, and whether the slot was cold.
    @inline(__always)
    func sstore(_ i: Int, _ key: UInt256, _ value: UInt256) -> (original: UInt256, current: UInt256, cold: Bool) {
        let entry = slots.findOrInsert(Int32(truncatingIfNeeded: i), accounts[i].incarnation, key)
        let current = entry.pointee.current
        var cold = false
        if entry.pointee.epoch != epoch {
            entry.pointee.original = current
            entry.pointee.epoch = epoch
            push(.warmSlot, i, key)
            cold = true
        }
        if current != value {
            push(.storage, i, key, current)
            entry.pointee.current = value
            if current.isZero != value.isZero { accounts[i].storageCount += value.isZero ? -1 : 1 }
        }
        return (entry.pointee.original, current, cold)
    }

    /// Transient storage (EIP-1153): a value is live only in the transaction that wrote it.
    @inline(__always)
    func tload(_ i: Int, _ key: UInt256) -> UInt256 {
        guard let entry = transient.find(Int32(truncatingIfNeeded: i), 0, key), entry.pointee.epoch == epoch else { return .zero }
        return entry.pointee.current
    }

    @inline(__always)
    func tstore(_ i: Int, _ key: UInt256, _ value: UInt256) {
        let entry = transient.findOrInsert(Int32(truncatingIfNeeded: i), 0, key)
        let previous = entry.pointee.epoch == epoch ? entry.pointee.current : UInt256.zero
        entry.pointee.current = value
        entry.pointee.epoch = epoch
        push(.transient, i, key, previous)
    }

    // MARK: Logs

    @inline(never)
    private func growLogBuffer(_ need: Int) {
        let capacity = Swift.max(2 * logCapacity, logBytes + need, 1024)
        let next = UnsafeMutablePointer<UInt8>.allocate(capacity: State.logHeadroom + capacity)
        if let old = logBuffer {
            (next + State.logHeadroom).update(from: old + State.logHeadroom, count: logBytes)
            old.deallocate()
        }
        logBuffer = next
        logCapacity = capacity
    }

    /// Appends the RLP encoding of a log. Topic `i` is `topics[-i]` (the EVM stack order of
    /// LOG1...LOG4 operands, read in place).
    func addLog(_ address: Address, topics: UnsafePointer<UInt256>, topicCount: Int, data: UnsafePointer<UInt8>?, dataCount: Int) {
        let dataHeader = dataCount == 1 && data![0] < 0x80 ? 0 : RLP.headerLength(dataCount)
        let topicsLength = 33 * topicCount
        let body = 21 + 1 + (topicsLength >= 56 ? 1 : 0) + topicsLength + dataHeader + dataCount
        let need = RLP.headerLength(body) + body
        if logBytes + need > logCapacity { growLogBuffer(need) }
        var p = logBuffer! + State.logHeadroom + logBytes
        p += RLP.writeHeader(p, body, 0xC0)
        p[0] = 0x94
        address.store(p + 1)
        p += 21
        p += RLP.writeHeader(p, topicsLength, 0xC0)
        var i = 0
        while i < topicCount {
            p[0] = 0xA0
            topics[-i].storeBigEndian(p + 1)
            p += 33
            i += 1
        }
        if dataHeader > 0 { p += RLP.writeHeader(p, dataCount, 0x80) }
        if dataCount > 0 { p.update(from: data!, count: dataCount) }
        logBytes += need
        logCount += 1
    }

    /// keccak256 of the RLP list of the transaction's logs, as state-test fixtures record it.
    public func logsHash() -> UInt256 {
        if logBuffer == nil { growLogBuffer(0) }
        let headerLength = RLP.headerLength(logBytes)
        let start = logBuffer! + State.logHeadroom - headerLength
        _ = RLP.writeHeader(start, logBytes, 0xC0)
        return keccak256(start, headerLength + logBytes)
    }

    /// The RLP log payload (the concatenated log encodings, without the list header).
    public var logPayload: [UInt8] {
        guard let buffer = logBuffer else { return [] }
        return Array(UnsafeBufferPointer(start: buffer + State.logHeadroom, count: logBytes))
    }

    /// The transaction's logs, decoded from the RLP payload.
    public var logs: [LogEntry] {
        let payload = logPayload
        var out = [LogEntry]()
        var at = 0
        while at < payload.count, let item = RLP.decode(payload, at: at), let fields = RLP.children(payload, of: item), fields.count == 3 {
            let address = payload.withUnsafeBufferPointer { Address(bytes: UnsafeRawPointer($0.baseAddress! + fields[0].payload.lowerBound)) }
            let topics = (RLP.children(payload, of: fields[1]) ?? []).map { UInt256(bigEndianBytes: Array(payload[$0.payload])) }
            out.append(LogEntry(address: address, topics: topics, data: Array(payload[fields[2].payload])))
            at = item.end
        }
        return out
    }

    // MARK: Snapshots

    @inline(__always)
    func snapshot() -> Snapshot {
        Snapshot(journal: journalCount, logs: logCount, logData: logBytes, refund: refund)
    }

    func revert(to snapshot: Snapshot) {
        while journalCount > snapshot.journal {
            journalCount -= 1
            let entry = journal[journalCount]
            let i = Int(entry.account)
            switch entry.kind {
            case .balance:
                accounts[i].balance = entry.a
            case .nonce:
                accounts[i].nonce = entry.a.w0
            case .code:
                accounts[i].code = codeUndo.removeLast()
            case .storage:
                if let slot = slots.find(entry.account, accounts[i].incarnation, entry.a) {
                    if slot.pointee.current.isZero != entry.b.isZero { accounts[i].storageCount += entry.b.isZero ? -1 : 1 }
                    slot.pointee.current = entry.b
                }
            case .transient:
                if let slot = transient.find(entry.account, 0, entry.a) { slot.pointee.current = entry.b }
            case .warmAccount:
                accounts[i].warmEpoch = 0
            case .warmSlot:
                if let slot = slots.find(entry.account, accounts[i].incarnation, entry.a) { slot.pointee.epoch = 0 }
            case .touch:
                if entry.account != ripemdIndex { accounts[i].touchedEpoch = 0 }
            case .account:
                accounts[i] = accountUndo.removeLast()
            }
        }
        logCount = snapshot.logs
        logBytes = snapshot.logData
        refund = snapshot.refund
    }

    /// Starts a transaction: everything warm, touched, created or transient is forgotten.
    func beginTransaction() {
        epoch &+= 1
        if epoch == 0 {
            // Zero is the cold sentinel. Clear all tags before reusing epoch one.
            for i in 0..<accountCount {
                accounts[i].warmEpoch = 0
                accounts[i].touchedEpoch = 0
                accounts[i].createdEpoch = 0
                accounts[i].destructedEpoch = 0
            }
            for i in 0...slots.mask { slots.entries[i].epoch = 0 }
            transient.reset()
            epoch = 1
        }
        journalCount = 0
        if !codeUndo.isEmpty { codeUndo.removeAll(keepingCapacity: true) }
        if !accountUndo.isEmpty { accountUndo.removeAll(keepingCapacity: true) }
        logCount = 0
        logBytes = 0
        if !touchedList.isEmpty { touchedList.removeAll(keepingCapacity: true) }
        if !destructList.isEmpty { destructList.removeAll(keepingCapacity: true) }
        // Stale transient entries are ignored by their epoch; drop them once they pile up.
        if transient.used > 4096 { transient.reset() }
        refund = 0
    }

    /// Ends a transaction: deletes self-destructed accounts and, from Spurious Dragon, touched empty accounts.
    func finalizeTransaction(deleteTouchedEmpty: Bool) {
        for raw in destructList {
            let i = Int(raw)
            if accounts[i].destructedEpoch == epoch { deleteAccount(i) }
        }
        if deleteTouchedEmpty {
            for raw in touchedList {
                let i = Int(raw)
                if accounts[i].touchedEpoch == epoch && accounts[i].exists && accounts[i].isEmpty { deleteAccount(i) }
            }
        }
    }

    private func deleteAccount(_ i: Int) {
        journalAccount(i)
        accounts[i].balance = .zero
        accounts[i].nonce = 0
        accounts[i].code = nil
        accounts[i].exists = false
        accounts[i].incarnation &+= 1
        accounts[i].storageCount = 0
        accounts[i].destructedEpoch = 0
    }
}

extension State {
    /// Drops every cached analysis (JUMPDEST bitmaps, Tier 1 schedules, run counters), so the
    /// next execution starts from raw bytecode as a cold node would.
    public func resetCodeCaches() {
        for i in 0..<accountCount {
            guard let code = accounts[i].code else { continue }
            code.schedule = nil
            code.runs = 0
            code.jumpdests?.deallocate()
            code.jumpdests = nil
            code.jumpdestsComplete = false
        }
    }
}
