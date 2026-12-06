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
    /// One bit per code byte; set where a JUMPDEST opcode is not PUSH data. Built on the first jump.
    var jumpdests: UnsafeMutablePointer<UInt64>?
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

    /// True when `pc` holds a JUMPDEST opcode that is not PUSH data.
    @inline(__always)
    func isJumpdest(_ pc: Int) -> Bool {
        if pc >= count || ptr[pc] != 0x5B { return false }
        let map = jumpdests ?? buildJumpdests()
        return (map[pc >> 6] >> UInt64(pc & 63)) & 1 == 1
    }

    @inline(never)
    func buildJumpdests() -> UnsafeMutablePointer<UInt64> {
        let words = (count + 63) / 64 + 1
        let map = UnsafeMutablePointer<UInt64>.allocate(capacity: words)
        map.initialize(repeating: 0, count: words)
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
        jumpdests = map
        return map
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

struct SlotKey: Hashable {
    var key: UInt256
    var account: Int32
    var incarnation: UInt32

    @inline(__always)
    func hash(into hasher: inout Hasher) {
        hasher.combine(key.mixed ^ (UInt64(UInt32(bitPattern: account)) &* 0xD6E8_FEB8_6659_FD93) ^ (UInt64(incarnation) << 40))
    }
}

struct Slot {
    var current: UInt256
    /// Value at the start of the transaction `epoch`.
    var original: UInt256
    /// Transaction epoch of the first access: the slot is warm in that transaction.
    var epoch: UInt32
}

public struct LogEntry {
    public var address: Address
    public var topicCount: Int
    public var topic0 = UInt256.zero
    public var topic1 = UInt256.zero
    public var topic2 = UInt256.zero
    public var topic3 = UInt256.zero
    /// Range of the data bytes in `State.logData`.
    public var dataOffset: Int
    public var dataCount: Int
}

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
    var logs: Int
    var logData: Int
    var refund: Int64
}

/// Journaled world state: accounts, the flat slot store, transient storage, logs and the refund counter.
///
/// Warmth, touches and creation marks are tagged with a transaction epoch, so starting a
/// transaction resets all of them by incrementing one counter.
public final class State {
    var index: [Address: Int32] = [:]
    public internal(set) var accounts: ContiguousArray<Account> = []
    var slots: [SlotKey: Slot] = [:]
    var transient: [SlotKey: UInt256] = [:]
    var journal: ContiguousArray<JournalEntry> = []
    var codeUndo: ContiguousArray<Code?> = []
    var accountUndo: ContiguousArray<Account> = []
    public internal(set) var logs: ContiguousArray<LogEntry> = []
    public internal(set) var logData: ContiguousArray<UInt8> = []
    public var refund: Int64 = 0
    var epoch: UInt32 = 1
    var touchedList: ContiguousArray<Int32> = []
    var destructList: ContiguousArray<Int32> = []
    /// Index of the RIPEMD-160 precompile account, whose touch survives a revert (the
    /// mainnet block 2,675,119 consensus quirk every client reproduces). -1 until looked up.
    var ripemdIndex: Int32 = -1

    public init() {
        journal.reserveCapacity(256)
        accounts.reserveCapacity(64)
    }

    // MARK: Accounts

    /// Index of the account record for `address`, created (as nonexistent) on first use.
    @inline(__always)
    public func accountIndex(_ address: Address) -> Int {
        if let i = index[address] { return Int(i) }
        return newAccount(address)
    }

    @inline(never)
    private func newAccount(_ address: Address) -> Int {
        let i = accounts.count
        accounts.append(Account(address: address))
        index[address] = Int32(i)
        if address.w0 == 3 && address.w1 == 0 && address.w2 == 0 { ripemdIndex = Int32(i) }
        return i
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
        let k = SlotKey(key: key, account: Int32(i), incarnation: accounts[i].incarnation)
        let old = slots[k]?.current ?? .zero
        if old.isZero != value.isZero { accounts[i].storageCount += value.isZero ? -1 : 1 }
        slots[k] = Slot(current: value, original: value, epoch: 0)
    }

    public func storageValue(_ address: Address, _ key: UInt256) -> UInt256 {
        guard let i = index[address] else { return .zero }
        return slots[SlotKey(key: key, account: i, incarnation: accounts[Int(i)].incarnation)]?.current ?? .zero
    }

    @inline(__always)
    func push(_ kind: JournalEntry.Kind, _ account: Int, _ a: UInt256 = .zero, _ b: UInt256 = .zero) {
        journal.append(JournalEntry(kind: kind, account: Int32(account), a: a, b: b))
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
        let k = SlotKey(key: key, account: Int32(i), incarnation: accounts[i].incarnation)
        if let position = slots.index(forKey: k) {
            if slots.values[position].epoch == epoch { return (slots.values[position].current, false) }
            let current = slots.values[position].current
            slots.values[position].original = current
            slots.values[position].epoch = epoch
            push(.warmSlot, i, key)
            return (current, true)
        }
        slots[k] = Slot(current: .zero, original: .zero, epoch: epoch)
        push(.warmSlot, i, key)
        return (.zero, true)
    }

    /// Stores a slot and marks it warm. Returns the original value (at transaction start), the
    /// value before this store, and whether the slot was cold.
    @inline(__always)
    func sstore(_ i: Int, _ key: UInt256, _ value: UInt256) -> (original: UInt256, current: UInt256, cold: Bool) {
        let k = SlotKey(key: key, account: Int32(i), incarnation: accounts[i].incarnation)
        var cold = false
        var position: Dictionary<SlotKey, Slot>.Index
        if let found = slots.index(forKey: k) {
            position = found
            if slots.values[position].epoch != epoch {
                slots.values[position].original = slots.values[position].current
                slots.values[position].epoch = epoch
                push(.warmSlot, i, key)
                cold = true
            }
        } else {
            slots[k] = Slot(current: .zero, original: .zero, epoch: epoch)
            push(.warmSlot, i, key)
            cold = true
            position = slots.index(forKey: k)!
        }
        let original = slots.values[position].original
        let current = slots.values[position].current
        if current != value {
            push(.storage, i, key, current)
            slots.values[position].current = value
            if current.isZero != value.isZero { accounts[i].storageCount += value.isZero ? -1 : 1 }
        }
        return (original, current, cold)
    }

    @inline(__always)
    func tload(_ i: Int, _ key: UInt256) -> UInt256 {
        transient[SlotKey(key: key, account: Int32(i), incarnation: 0)] ?? .zero
    }

    @inline(__always)
    func tstore(_ i: Int, _ key: UInt256, _ value: UInt256) {
        let k = SlotKey(key: key, account: Int32(i), incarnation: 0)
        let previous = transient.updateValue(value, forKey: k) ?? .zero
        push(.transient, i, key, previous)
    }

    // MARK: Logs

    func addLog(_ address: Address, topics: UnsafePointer<UInt256>, topicCount: Int, data: UnsafePointer<UInt8>?, dataCount: Int) {
        var entry = LogEntry(address: address, topicCount: topicCount, dataOffset: logData.count, dataCount: dataCount)
        if topicCount > 0 { entry.topic0 = topics[0] }
        if topicCount > 1 { entry.topic1 = topics[1] }
        if topicCount > 2 { entry.topic2 = topics[2] }
        if topicCount > 3 { entry.topic3 = topics[3] }
        if dataCount > 0 { logData.append(contentsOf: UnsafeBufferPointer(start: data, count: dataCount)) }
        logs.append(entry)
    }

    // MARK: Snapshots

    @inline(__always)
    func snapshot() -> Snapshot {
        Snapshot(journal: journal.count, logs: logs.count, logData: logData.count, refund: refund)
    }

    func revert(to snapshot: Snapshot) {
        while journal.count > snapshot.journal {
            let entry = journal.removeLast()
            let i = Int(entry.account)
            switch entry.kind {
            case .balance:
                accounts[i].balance = entry.a
            case .nonce:
                accounts[i].nonce = entry.a.w0
            case .code:
                accounts[i].code = codeUndo.removeLast()
            case .storage:
                let k = SlotKey(key: entry.a, account: entry.account, incarnation: accounts[i].incarnation)
                if let position = slots.index(forKey: k) {
                    let current = slots.values[position].current
                    if current.isZero != entry.b.isZero { accounts[i].storageCount += entry.b.isZero ? -1 : 1 }
                    slots.values[position].current = entry.b
                }
            case .transient:
                transient[SlotKey(key: entry.a, account: entry.account, incarnation: 0)] = entry.b
            case .warmAccount:
                accounts[i].warmEpoch = 0
            case .warmSlot:
                let k = SlotKey(key: entry.a, account: entry.account, incarnation: accounts[i].incarnation)
                if let position = slots.index(forKey: k) { slots.values[position].epoch = 0 }
            case .touch:
                if entry.account != ripemdIndex { accounts[i].touchedEpoch = 0 }
            case .account:
                accounts[i] = accountUndo.removeLast()
            }
        }
        if logs.count > snapshot.logs { logs.removeSubrange(snapshot.logs...) }
        if logData.count > snapshot.logData { logData.removeSubrange(snapshot.logData...) }
        refund = snapshot.refund
    }

    /// Starts a transaction: everything warm, touched, created or transient is forgotten.
    func beginTransaction() {
        epoch &+= 1
        journal.removeAll(keepingCapacity: true)
        codeUndo.removeAll(keepingCapacity: true)
        accountUndo.removeAll(keepingCapacity: true)
        logs.removeAll(keepingCapacity: true)
        logData.removeAll(keepingCapacity: true)
        touchedList.removeAll(keepingCapacity: true)
        destructList.removeAll(keepingCapacity: true)
        if !transient.isEmpty { transient.removeAll(keepingCapacity: true) }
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
        for account in accounts {
            guard let code = account.code else { continue }
            code.schedule = nil
            code.runs = 0
            code.jumpdests?.deallocate()
            code.jumpdests = nil
        }
    }
}
