import CEvmDeps

/// Ethereum hardforks in activation order. Raw values match the `CEVM_*` ordinals in CEvmDeps.
public enum Fork: UInt8, Comparable, Sendable, CaseIterable {
    case frontier = 0
    case homestead
    case tangerineWhistle
    case spuriousDragon
    case byzantium
    case constantinople
    case petersburg
    case istanbul
    case berlin
    case london
    case paris
    case shanghai
    case cancun
    case prague
    case osaka

    @inline(__always)
    public static func < (a: Fork, b: Fork) -> Bool { a.rawValue < b.rawValue }

    /// Parses fixture and workload fork names such as `ConstantinopleFix`, `Paris` or `OSAKA`.
    public init?(name: String) {
        switch name.lowercased() {
        case "frontier": self = .frontier
        case "homestead": self = .homestead
        case "tangerinewhistle", "eip150": self = .tangerineWhistle
        case "spuriousdragon", "eip158": self = .spuriousDragon
        case "byzantium": self = .byzantium
        case "constantinople": self = .constantinople
        case "constantinoplefix", "petersburg": self = .petersburg
        case "istanbul": self = .istanbul
        case "berlin": self = .berlin
        case "london": self = .london
        case "paris", "merge": self = .paris
        case "shanghai": self = .shanghai
        case "cancun": self = .cancun
        case "prague": self = .prague
        case "osaka": self = .osaka
        default: return nil
        }
    }
}

/// 20-byte account address stored as the low 160 bits of a word.
@frozen
public struct Address: Hashable, Sendable {
    public var w0: UInt64
    public var w1: UInt64
    public var w2: UInt32

    @inline(__always)
    public init(w0: UInt64, w1: UInt64, w2: UInt32) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
    }

    /// Truncates a word to its low 160 bits.
    @inline(__always)
    public init(word: UInt256) {
        w0 = word.w0
        w1 = word.w1
        w2 = UInt32(truncatingIfNeeded: word.w2)
    }

    public static let zero = Address(w0: 0, w1: 0, w2: 0)

    @inline(__always)
    public var word: UInt256 { UInt256(w0, w1, UInt64(w2), 0) }

    @inline(__always)
    public func hash(into hasher: inout Hasher) {
        var h = w0 &* 0x9E37_79B9_7F4A_7C15
        h = (h ^ (h >> 29)) &+ w1
        h = h &* 0xBF58_476D_1CE4_E5B9
        h = (h ^ (h >> 32)) &+ UInt64(w2)
        hasher.combine(h)
    }

    /// Reads 20 big-endian bytes.
    public init(bytes p: UnsafeRawPointer) {
        w2 = p.loadUnaligned(as: UInt32.self).byteSwapped
        w1 = p.loadUnaligned(fromByteOffset: 4, as: UInt64.self).byteSwapped
        w0 = p.loadUnaligned(fromByteOffset: 12, as: UInt64.self).byteSwapped
    }

    /// Writes 20 big-endian bytes.
    @inline(__always)
    public func store(_ p: UnsafeMutableRawPointer) {
        p.storeBytes(of: w2.byteSwapped, as: UInt32.self)
        p.storeBytes(of: w1.byteSwapped, toByteOffset: 4, as: UInt64.self)
        p.storeBytes(of: w0.byteSwapped, toByteOffset: 12, as: UInt64.self)
    }

    public var bytes: [UInt8] {
        var out = [UInt8](repeating: 0, count: 20)
        out.withUnsafeMutableBytes { store($0.baseAddress!) }
        return out
    }

    public init?(hex: String) {
        guard let word = UInt256(hex: hex), word.w3 == 0, word.w2 >> 32 == 0 else { return nil }
        self.init(word: word)
    }

    /// The precompile number when the address is in the range a precompile can occupy, else 0.
    @inline(__always)
    public var smallValue: UInt64 { (w1 == 0 && w2 == 0 && w0 <= 0x100) ? w0 : 0 }
}

extension Address: CustomStringConvertible {
    public var description: String {
        let hex = bytes.map { byte -> String in
            let digits = Array("0123456789abcdef")
            return String([digits[Int(byte >> 4)], digits[Int(byte & 15)]])
        }
        return "0x" + hex.joined()
    }
}

/// Keccak-256 of `count` bytes at `p`, as a big-endian word.
@inline(__always)
public func keccak256(_ p: UnsafePointer<UInt8>?, _ count: Int) -> UInt256 {
    if count == 0 { return emptyCodeHash }
    var word = UInt256()
    withUnsafeMutableBytes(of: &word) { cevm_keccak256_word(p, count, $0.baseAddress!.assumingMemoryBound(to: UInt64.self)) }
    return word
}

public func keccak256(_ bytes: [UInt8]) -> UInt256 {
    bytes.withUnsafeBufferPointer { keccak256($0.baseAddress, $0.count) }
}

/// keccak256 of the empty string: the code hash of an account without code.
public let emptyCodeHash = UInt256(0x7bfa_d804_5d85_a470, 0xe500_b653_ca82_273b, 0x927e_7db2_dcc7_03c0, 0xc5d2_4601_86f7_233c)

/// Root of the empty Merkle Patricia trie: keccak256(rlp("")).
public let emptyTrieRoot = UInt256(0x0162_2fb5_e363_b421, 0x5b48_e01b_996c_adc0, 0xff83_45e6_92c0_f86e, 0x56e8_1f17_1bcc_55a6)

/// Decodes hex with an optional `0x` prefix. Returns nil on an odd length or a bad digit.
public func hexToBytes(_ s: String) -> [UInt8]? {
    var utf8 = Array(s.utf8)
    if utf8.count >= 2, utf8[0] == 0x30, utf8[1] == 0x78 || utf8[1] == 0x58 { utf8.removeFirst(2) }
    if utf8.count % 2 != 0 { return nil }
    var out = [UInt8]()
    out.reserveCapacity(utf8.count / 2)
    @inline(__always) func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x61...0x66: return c - 0x61 + 10
        case 0x41...0x46: return c - 0x41 + 10
        default: return nil
        }
    }
    var i = 0
    while i < utf8.count {
        guard let hi = nibble(utf8[i]), let lo = nibble(utf8[i + 1]) else { return nil }
        out.append(hi << 4 | lo)
        i += 2
    }
    return out
}

public func bytesToHex(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
    let digits: [UInt8] = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(bytes.count * 2 + 2)
    out.append(0x30)
    out.append(0x78)
    for b in bytes {
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 15)])
    }
    return String(decoding: out, as: UTF8.self)
}

public func bytesToHex(_ bytes: [UInt8]) -> String {
    bytes.withUnsafeBufferPointer { bytesToHex($0) }
}
