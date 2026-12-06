/// Recursive Length Prefix encoding and the small decoder the transaction envelope needs.
public enum RLP {
    static func prefix(_ length: Int, _ offset: UInt8, into out: inout [UInt8]) {
        if length < 56 {
            out.append(offset + UInt8(length))
            return
        }
        var bytes = [UInt8]()
        var n = length
        while n > 0 {
            bytes.insert(UInt8(truncatingIfNeeded: n), at: 0)
            n >>= 8
        }
        out.append(offset + 55 + UInt8(bytes.count))
        out.append(contentsOf: bytes)
    }

    /// Length of an RLP string or list header for a payload of `length` bytes.
    @inline(__always)
    public static func headerLength(_ length: Int) -> Int {
        length < 56 ? 1 : 1 + (8 - (UInt64(length).leadingZeroBitCount >> 3))
    }

    /// Writes the RLP header for a payload of `length` bytes (`base` 0x80 string, 0xC0 list).
    @inline(__always)
    public static func writeHeader(_ p: UnsafeMutablePointer<UInt8>, _ length: Int, _ base: UInt8) -> Int {
        if length < 56 {
            p[0] = base &+ UInt8(truncatingIfNeeded: length)
            return 1
        }
        let n = 8 - (UInt64(length).leadingZeroBitCount >> 3)
        p[0] = base &+ 55 &+ UInt8(truncatingIfNeeded: n)
        var i = n
        var v = UInt64(length)
        while i > 0 {
            p[i] = UInt8(truncatingIfNeeded: v)
            v >>= 8
            i -= 1
        }
        return 1 + n
    }

    /// Encodes a byte string.
    public static func bytes(_ value: [UInt8]) -> [UInt8] {
        if value.count == 1 && value[0] < 0x80 { return value }
        var out = [UInt8]()
        out.reserveCapacity(value.count + 9)
        prefix(value.count, 0x80, into: &out)
        out.append(contentsOf: value)
        return out
    }

    /// Encodes an integer as its minimal big-endian byte string.
    public static func scalar(_ value: UInt256) -> [UInt8] {
        let all = value.bigEndianBytes
        return bytes(Array(all[(32 - value.byteLength)...]))
    }

    /// Wraps already-encoded items in a list.
    public static func list(_ items: [[UInt8]]) -> [UInt8] {
        var length = 0
        for item in items { length += item.count }
        var out = [UInt8]()
        out.reserveCapacity(length + 9)
        prefix(length, 0xC0, into: &out)
        for item in items { out.append(contentsOf: item) }
        return out
    }

    /// Wraps an already-encoded payload in a list.
    public static func list(payload: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(payload.count + 9)
        prefix(payload.count, 0xC0, into: &out)
        out.append(contentsOf: payload)
        return out
    }

    public struct Item {
        public var isList: Bool
        /// Range of the payload in the decoded buffer.
        public var payload: Range<Int>
        /// One past the end of the whole item.
        public var end: Int
    }

    /// Decodes the item that starts at `start`. Returns nil when the encoding is truncated.
    public static func decode(_ data: [UInt8], at start: Int) -> Item? {
        guard start >= 0, start < data.count else { return nil }
        let first = data[start]
        func long(_ lengthBytes: Int, _ isList: Bool) -> Item? {
            guard start + 1 + lengthBytes <= data.count, lengthBytes <= 8 else { return nil }
            var length = 0
            for i in 0..<lengthBytes { length = length << 8 | Int(data[start + 1 + i]) }
            let from = start + 1 + lengthBytes
            guard length >= 0, length <= data.count - from else { return nil }
            return Item(isList: isList, payload: from..<(from + length), end: from + length)
        }
        func short(_ length: Int, _ isList: Bool) -> Item? {
            guard start + 1 + length <= data.count else { return nil }
            return Item(isList: isList, payload: (start + 1)..<(start + 1 + length), end: start + 1 + length)
        }
        switch first {
        case 0x00...0x7F: return Item(isList: false, payload: start..<(start + 1), end: start + 1)
        case 0x80...0xB7: return short(Int(first) - 0x80, false)
        case 0xB8...0xBF: return long(Int(first) - 0xB7, false)
        case 0xC0...0xF7: return short(Int(first) - 0xC0, true)
        default: return long(Int(first) - 0xF7, true)
        }
    }

    /// Decodes the direct children of a list item.
    public static func children(_ data: [UInt8], of list: Item) -> [Item]? {
        var items = [Item]()
        var at = list.payload.lowerBound
        while at < list.payload.upperBound {
            guard let item = decode(data, at: at), item.end <= list.payload.upperBound else { return nil }
            items.append(item)
            at = item.end
        }
        return items
    }
}
