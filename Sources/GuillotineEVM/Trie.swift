/// Merkle Patricia Trie roots computed from sorted key-value pairs (a one-shot hash builder).
public enum Trie {
    @inline(__always)
    static func nibble(_ key: UInt256, _ i: Int) -> Int {
        let fromLow = 63 - i
        return Int((key.limb(fromLow >> 4) >> UInt64((fromLow & 15) << 2)) & 0xF)
    }

    /// Hex-prefix encoding of nibbles `from..<to` of `key`.
    static func hexPrefix(_ key: UInt256, _ from: Int, _ to: Int, leaf: Bool) -> [UInt8] {
        let count = to - from
        var out = [UInt8]()
        out.reserveCapacity(count / 2 + 1)
        var i = from
        let flag = leaf ? 2 : 0
        if count & 1 == 1 {
            out.append(UInt8((flag + 1) << 4 | nibble(key, i)))
            i += 1
        } else {
            out.append(UInt8(flag << 4))
        }
        while i < to {
            out.append(UInt8(nibble(key, i) << 4 | nibble(key, i + 1)))
            i += 2
        }
        return out
    }

    /// A child reference: the node itself when shorter than 32 bytes, else its hash.
    static func reference(_ node: [UInt8]) -> [UInt8] {
        node.count < 32 ? node : RLP.bytes(keccak256(node).bigEndianBytes)
    }

    static func build(_ entries: [(key: UInt256, value: [UInt8])], _ lo: Int, _ hi: Int, _ depth: Int) -> [UInt8] {
        if hi - lo == 1 {
            return RLP.list([RLP.bytes(hexPrefix(entries[lo].key, depth, 64, leaf: true)), RLP.bytes(entries[lo].value)])
        }
        let first = entries[lo].key
        let last = entries[hi - 1].key
        var common = depth
        while common < 64 && nibble(first, common) == nibble(last, common) { common += 1 }
        if common > depth {
            let child = build(entries, lo, hi, common)
            return RLP.list([RLP.bytes(hexPrefix(first, depth, common, leaf: false)), reference(child)])
        }
        var payload = [UInt8]()
        var at = lo
        for n in 0..<16 {
            var end = at
            while end < hi && nibble(entries[end].key, depth) == n { end += 1 }
            if end == at {
                payload.append(0x80)
            } else {
                payload.append(contentsOf: reference(build(entries, at, end, depth + 1)))
            }
            at = end
        }
        payload.append(0x80)
        return RLP.list(payload: payload)
    }

    /// Root of the trie that maps each 32-byte key to its value. Keys must be distinct.
    public static func root(_ entries: [(key: UInt256, value: [UInt8])]) -> UInt256 {
        if entries.isEmpty { return emptyTrieRoot }
        let sorted = entries.sorted { $0.key < $1.key }
        return keccak256(build(sorted, 0, sorted.count, 0))
    }
}

extension State {
    /// The state root: the secure Merkle Patricia Trie over every existing account.
    public func stateRoot() -> UInt256 {
        var storage: [Int32: [(key: UInt256, value: [UInt8])]] = [:]
        for position in 0...slots.mask {
            let slot = slots.entries[position]
            if slot.account < 0 || slot.current.isZero { continue }
            let account = accounts + Int(slot.account)
            if !account.pointee.exists || account.pointee.incarnation != slot.incarnation { continue }
            storage[slot.account, default: []].append((keccak256(slot.key.bigEndianBytes), RLP.scalar(slot.current)))
        }
        var entries: [(key: UInt256, value: [UInt8])] = []
        entries.reserveCapacity(accountCount)
        for i in 0..<accountCount where accounts[i].exists {
            let storageRoot = storage[Int32(i)].map { Trie.root($0) } ?? emptyTrieRoot
            let codeHash = accounts[i].code?.hash ?? emptyCodeHash
            let body = RLP.list([
                RLP.scalar(UInt256(accounts[i].nonce)),
                RLP.scalar(accounts[i].balance),
                RLP.bytes(storageRoot.bigEndianBytes),
                RLP.bytes(codeHash.bigEndianBytes),
            ])
            entries.append((keccak256(accounts[i].address.bytes), body))
        }
        return Trie.root(entries)
    }

    /// keccak256 of the RLP list of the transaction's logs, as state-test fixtures record it.
    public func logsHash() -> UInt256 {
        var payload = [UInt8]()
        for log in logs {
            let topics = [log.topic0, log.topic1, log.topic2, log.topic3].prefix(log.topicCount)
            let data = Array(logData[log.dataOffset..<(log.dataOffset + log.dataCount)])
            payload.append(contentsOf: RLP.list([
                RLP.bytes(log.address.bytes),
                RLP.list(topics.map { RLP.bytes($0.bigEndianBytes) }),
                RLP.bytes(data),
            ]))
        }
        return keccak256(RLP.list(payload: payload))
    }

    /// Makes a nonexistent account exist (journaled).
    func ensureExists(_ i: Int) {
        if !accounts[i].exists {
            journalAccount(i)
            accounts[i].exists = true
        }
    }
}
