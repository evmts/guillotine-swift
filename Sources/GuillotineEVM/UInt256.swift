import CEvmDeps

/// 256-bit unsigned integer as four little-endian 64-bit limbs (`w0` is least significant).
///
/// All arithmetic wraps modulo 2^256, which is the EVM word semantics.
@frozen
public struct UInt256: Equatable, Hashable, Sendable {
    public var w0: UInt64
    public var w1: UInt64
    public var w2: UInt64
    public var w3: UInt64

    @inline(__always)
    public init(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) {
        self.w0 = w0
        self.w1 = w1
        self.w2 = w2
        self.w3 = w3
    }

    @inline(__always)
    public init(_ v: UInt64) {
        self.init(v, 0, 0, 0)
    }

    @inline(__always)
    public init() {
        self.init(0, 0, 0, 0)
    }

    public static let zero = UInt256()
    public static let one = UInt256(1)
    public static let max = UInt256(.max, .max, .max, .max)

    @inline(__always)
    public var isZero: Bool { (w0 | w1 | w2 | w3) == 0 }

    /// True when the value fits in the low limb.
    @inline(__always)
    public var fitsUInt64: Bool { (w1 | w2 | w3) == 0 }

    @inline(__always)
    public var isNegative: Bool { Int64(bitPattern: w3) < 0 }

    @inline(__always)
    public func hash(into hasher: inout Hasher) {
        hasher.combine(mixed)
    }

    /// A 64-bit mix of all four limbs for hash tables.
    @inline(__always)
    public var mixed: UInt64 {
        var h = w0 &* 0x9E37_79B9_7F4A_7C15
        h = (h ^ (h >> 29)) &+ w1
        h = h &* 0xBF58_476D_1CE4_E5B9
        h = (h ^ (h >> 32)) &+ w2
        h = h &* 0x94D0_49BB_1331_11EB
        h = (h ^ (h >> 31)) &+ w3
        h = h &* 0x9E37_79B9_7F4A_7C15
        return h ^ (h >> 32)
    }

    // MARK: Byte conversion

    /// Reads 32 big-endian bytes.
    @inline(__always)
    public init(bigEndian p: UnsafeRawPointer) {
        w3 = p.loadUnaligned(as: UInt64.self).byteSwapped
        w2 = p.loadUnaligned(fromByteOffset: 8, as: UInt64.self).byteSwapped
        w1 = p.loadUnaligned(fromByteOffset: 16, as: UInt64.self).byteSwapped
        w0 = p.loadUnaligned(fromByteOffset: 24, as: UInt64.self).byteSwapped
    }

    /// Writes 32 big-endian bytes.
    @inline(__always)
    public func storeBigEndian(_ p: UnsafeMutableRawPointer) {
        p.storeBytes(of: w3.byteSwapped, as: UInt64.self)
        p.storeBytes(of: w2.byteSwapped, toByteOffset: 8, as: UInt64.self)
        p.storeBytes(of: w1.byteSwapped, toByteOffset: 16, as: UInt64.self)
        p.storeBytes(of: w0.byteSwapped, toByteOffset: 24, as: UInt64.self)
    }

    /// Reads up to 32 big-endian bytes, as PUSHn does (the bytes are the low-order end).
    public init(bigEndianBytes bytes: UnsafeBufferPointer<UInt8>) {
        self.init()
        let n = Swift.min(bytes.count, 32)
        var i = 0
        while i < n {
            let b = UInt64(bytes[n - 1 - i])
            let shift = UInt64((i & 7) << 3)
            switch i >> 3 {
            case 0: w0 |= b << shift
            case 1: w1 |= b << shift
            case 2: w2 |= b << shift
            default: w3 |= b << shift
            }
            i += 1
        }
    }

    public init(bigEndianBytes bytes: [UInt8]) {
        self = bytes.withUnsafeBufferPointer { UInt256(bigEndianBytes: $0) }
    }

    public var bigEndianBytes: [UInt8] {
        var out = [UInt8](repeating: 0, count: 32)
        out.withUnsafeMutableBytes { storeBigEndian($0.baseAddress!) }
        return out
    }

    /// Parses hexadecimal with an optional `0x` prefix. Returns nil on a bad digit or overflow.
    public init?(hex: String) {
        self.init()
        var digits = 0
        var started = false
        var index = 0
        let utf8 = Array(hex.utf8)
        if utf8.count >= 2, utf8[0] == 0x30, utf8[1] == 0x78 || utf8[1] == 0x58 { index = 2 }
        while index < utf8.count {
            let c = utf8[index]
            let d: UInt64
            switch c {
            case 0x30...0x39: d = UInt64(c - 0x30)
            case 0x61...0x66: d = UInt64(c - 0x61 + 10)
            case 0x41...0x46: d = UInt64(c - 0x41 + 10)
            default: return nil
            }
            if started || d != 0 {
                started = true
                digits += 1
                if digits > 64 { return nil }
            }
            self = self.shiftedLeft(4)
            w0 |= d
            index += 1
        }
    }

    public var hexString: String {
        var s = "0x"
        var started = false
        for limb in [w3, w2, w1, w0] {
            var shift = 60
            while shift >= 0 {
                let d = Int((limb >> UInt64(shift)) & 0xF)
                if d != 0 || started {
                    started = true
                    s.append(Character(UnicodeScalar(UInt8(d < 10 ? 0x30 + d : 0x61 + d - 10))))
                }
                shift -= 4
            }
        }
        if !started { s.append("0") }
        return s
    }

    // MARK: Addition and subtraction

    // The halves as 128-bit integers: LLVM lowers 128-bit add, subtract and compare to
    // branch-free ADD/ADC, SUB/SBB and CMP/SBB chains.
    @inline(__always)
    var low128: UInt128 { UInt128(truncatingIfNeeded: w0) | (UInt128(truncatingIfNeeded: w1) << 64) }
    @inline(__always)
    var high128: UInt128 { UInt128(truncatingIfNeeded: w2) | (UInt128(truncatingIfNeeded: w3) << 64) }

    @inline(__always)
    init(low: UInt128, high: UInt128) {
        self.init(
            UInt64(truncatingIfNeeded: low), UInt64(truncatingIfNeeded: low >> 64),
            UInt64(truncatingIfNeeded: high), UInt64(truncatingIfNeeded: high >> 64))
    }

    @inline(__always)
    public static func &+ (a: UInt256, b: UInt256) -> UInt256 {
        let (low, carry) = a.low128.addingReportingOverflow(b.low128)
        let high = a.high128 &+ b.high128 &+ (carry ? 1 : 0)
        return UInt256(low: low, high: high)
    }

    @inline(__always)
    public func addingReportingOverflow(_ b: UInt256) -> (UInt256, Bool) {
        let (low, carry) = low128.addingReportingOverflow(b.low128)
        let (partial, overflow1) = high128.addingReportingOverflow(b.high128)
        let (high, overflow2) = partial.addingReportingOverflow(carry ? 1 : 0)
        return (UInt256(low: low, high: high), overflow1 != overflow2)
    }

    @inline(__always)
    public static func &- (a: UInt256, b: UInt256) -> UInt256 {
        let (low, borrow) = a.low128.subtractingReportingOverflow(b.low128)
        let high = a.high128 &- b.high128 &- (borrow ? 1 : 0)
        return UInt256(low: low, high: high)
    }

    @inline(__always)
    public func subtractingReportingOverflow(_ b: UInt256) -> (UInt256, Bool) {
        let (low, borrow) = low128.subtractingReportingOverflow(b.low128)
        let (partial, overflow1) = high128.subtractingReportingOverflow(b.high128)
        let (high, overflow2) = partial.subtractingReportingOverflow(borrow ? 1 : 0)
        return (UInt256(low: low, high: high), overflow1 != overflow2)
    }

    @inline(__always)
    public var negated: UInt256 { UInt256.zero &- self }

    // MARK: Comparison

    @inline(__always)
    public static func == (a: UInt256, b: UInt256) -> Bool {
        ((a.w0 ^ b.w0) | (a.w1 ^ b.w1) | (a.w2 ^ b.w2) | (a.w3 ^ b.w3)) == 0
    }

    @inline(__always)
    public static func < (a: UInt256, b: UInt256) -> Bool {
        // The borrow out of a - b.
        let borrow = a.low128 < b.low128
        let (partial, overflow1) = a.high128.subtractingReportingOverflow(b.high128)
        let (_, overflow2) = partial.subtractingReportingOverflow(borrow ? 1 : 0)
        return overflow1 != overflow2
    }

    @inline(__always)
    public static func > (a: UInt256, b: UInt256) -> Bool { b < a }
    @inline(__always)
    public static func <= (a: UInt256, b: UInt256) -> Bool { !(b < a) }
    @inline(__always)
    public static func >= (a: UInt256, b: UInt256) -> Bool { !(a < b) }

    /// Two's-complement signed less-than.
    @inline(__always)
    public func signedLessThan(_ b: UInt256) -> Bool {
        // Flipping the sign bits maps signed order onto unsigned order.
        let bias = UInt256(0, 0, 0, 0x8000_0000_0000_0000)
        return (self ^ bias) < (b ^ bias)
    }

    // MARK: Bitwise

    @inline(__always)
    public static func & (a: UInt256, b: UInt256) -> UInt256 {
        UInt256(a.w0 & b.w0, a.w1 & b.w1, a.w2 & b.w2, a.w3 & b.w3)
    }

    @inline(__always)
    public static func | (a: UInt256, b: UInt256) -> UInt256 {
        UInt256(a.w0 | b.w0, a.w1 | b.w1, a.w2 | b.w2, a.w3 | b.w3)
    }

    @inline(__always)
    public static func ^ (a: UInt256, b: UInt256) -> UInt256 {
        UInt256(a.w0 ^ b.w0, a.w1 ^ b.w1, a.w2 ^ b.w2, a.w3 ^ b.w3)
    }

    @inline(__always)
    public static prefix func ~ (a: UInt256) -> UInt256 {
        UInt256(~a.w0, ~a.w1, ~a.w2, ~a.w3)
    }

    /// Limb `i` (0 = least significant). `i` must be in 0...3.
    @inline(__always)
    public func limb(_ i: Int) -> UInt64 {
        switch i {
        case 0: return w0
        case 1: return w1
        case 2: return w2
        default: return w3
        }
    }

    /// Logical left shift by `n` bits, `n` in 0..<256.
    @inline(__always)
    public func shiftedLeft(_ n: Int) -> UInt256 {
        let bit = UInt64(n & 63)
        let inv = 64 &- bit
        // `>>` with a count of 64 yields 0 for Swift's smart shifts, which is what bit == 0 needs.
        switch n >> 6 {
        case 0: return UInt256(w0 << bit, (w1 << bit) | (w0 >> inv), (w2 << bit) | (w1 >> inv), (w3 << bit) | (w2 >> inv))
        case 1: return UInt256(0, w0 << bit, (w1 << bit) | (w0 >> inv), (w2 << bit) | (w1 >> inv))
        case 2: return UInt256(0, 0, w0 << bit, (w1 << bit) | (w0 >> inv))
        default: return UInt256(0, 0, 0, w0 << bit)
        }
    }

    /// Logical right shift by `n` bits, `n` in 0..<256.
    @inline(__always)
    public func shiftedRight(_ n: Int) -> UInt256 {
        let bit = UInt64(n & 63)
        let inv = 64 &- bit
        switch n >> 6 {
        case 0: return UInt256((w0 >> bit) | (w1 << inv), (w1 >> bit) | (w2 << inv), (w2 >> bit) | (w3 << inv), w3 >> bit)
        case 1: return UInt256((w1 >> bit) | (w2 << inv), (w2 >> bit) | (w3 << inv), w3 >> bit, 0)
        case 2: return UInt256((w2 >> bit) | (w3 << inv), w3 >> bit, 0, 0)
        default: return UInt256(w3 >> bit, 0, 0, 0)
        }
    }

    /// EVM SHL: `self << shift`, zero when `shift >= 256`.
    @inline(__always)
    public func shl(_ shift: UInt256) -> UInt256 {
        if !shift.fitsUInt64 || shift.w0 >= 256 { return .zero }
        return shiftedLeft(Int(shift.w0))
    }

    /// EVM SHR: `self >> shift`, zero when `shift >= 256`.
    @inline(__always)
    public func shr(_ shift: UInt256) -> UInt256 {
        if !shift.fitsUInt64 || shift.w0 >= 256 { return .zero }
        return shiftedRight(Int(shift.w0))
    }

    /// EVM SAR: arithmetic right shift; saturates to 0 or -1 when `shift >= 256`.
    @inline(__always)
    public func sar(_ shift: UInt256) -> UInt256 {
        let fill = UInt256(repeatingLimb: isNegative ? .max : 0)
        if !shift.fitsUInt64 || shift.w0 >= 256 { return fill }
        let n = Int(shift.w0)
        if n == 0 { return self }
        return shiftedRight(n) | fill.shiftedLeft(256 - n)
    }

    @inline(__always)
    init(repeatingLimb l: UInt64) {
        self.init(l, l, l, l)
    }

    /// EVM BYTE: byte `index` counted from the most significant end, zero when `index >= 32`.
    @inline(__always)
    public func byte(_ index: UInt256) -> UInt256 {
        if !index.fitsUInt64 || index.w0 >= 32 { return .zero }
        let i = 31 - Int(index.w0)
        return UInt256((limb(i >> 3) >> UInt64((i & 7) << 3)) & 0xFF)
    }

    /// EVM SIGNEXTEND: extends the sign bit of byte `index` (0 = least significant byte).
    @inline(__always)
    public func signExtend(_ index: UInt256) -> UInt256 {
        if !index.fitsUInt64 || index.w0 >= 31 { return self }
        let bitIndex = Int(index.w0) * 8 + 7
        let negative = (limb(bitIndex >> 6) >> UInt64(bitIndex & 63)) & 1 == 1
        // Bits above bitIndex.
        let mask = UInt256.max.shiftedLeft(bitIndex).shiftedLeft(1)
        return negative ? (self | mask) : (self & ~mask)
    }

    /// Number of leading zero bits, 256 for zero.
    @inline(__always)
    public var leadingZeroBitCount: Int {
        if w3 != 0 { return w3.leadingZeroBitCount }
        if w2 != 0 { return 64 + w2.leadingZeroBitCount }
        if w1 != 0 { return 128 + w1.leadingZeroBitCount }
        return 192 + w0.leadingZeroBitCount
    }

    /// Minimal number of bytes that hold the value, 0 for zero.
    @inline(__always)
    public var byteLength: Int { (256 - leadingZeroBitCount + 7) >> 3 }

    // MARK: Multiplication

    /// `acc + a * b + carry` as (low, high). Cannot overflow 128 bits.
    @inline(__always)
    static func mac(_ acc: UInt64, _ a: UInt64, _ b: UInt64, _ carry: UInt64) -> (UInt64, UInt64) {
        let (hi, lo) = a.multipliedFullWidth(by: b)
        let (s1, c1) = lo.addingReportingOverflow(acc)
        let (s2, c2) = s1.addingReportingOverflow(carry)
        return (s2, hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0))
    }

    @inline(__always)
    public static func &* (a: UInt256, b: UInt256) -> UInt256 {
        if a.fitsUInt64 && b.fitsUInt64 {
            let (hi, lo) = a.w0.multipliedFullWidth(by: b.w0)
            return UInt256(lo, hi, 0, 0)
        }
        return mulSlow(a, b)
    }

    /// A single row of the truncated product when one factor is a machine word.
    @inline(__always)
    func multiplied(byWord b: UInt64) -> UInt256 {
        let (r0, c0) = Self.mac(0, w0, b, 0)
        let (r1, c1) = Self.mac(0, w1, b, c0)
        let (r2, c2) = Self.mac(0, w2, b, c1)
        return UInt256(r0, r1, r2, w3 &* b &+ c2)
    }

    @inline(never)
    static func mulSlow(_ a: UInt256, _ b: UInt256) -> UInt256 {
        if a.fitsUInt64 { return b.multiplied(byWord: a.w0) }
        if b.fitsUInt64 { return a.multiplied(byWord: b.w0) }
        // Column-wise (product-scanning) schoolbook product truncated to 256 bits: six full
        // and four low products, each column summed in 128 bits.
        let p00 = a.w0.multipliedFullWidth(by: b.w0)
        let p01 = a.w0.multipliedFullWidth(by: b.w1)
        let p10 = a.w1.multipliedFullWidth(by: b.w0)
        let p02 = a.w0.multipliedFullWidth(by: b.w2)
        let p11 = a.w1.multipliedFullWidth(by: b.w1)
        let p20 = a.w2.multipliedFullWidth(by: b.w0)
        let c1 = UInt128(p00.high) &+ UInt128(p01.low) &+ UInt128(p10.low)
        let c2 = (c1 >> 64) &+ UInt128(p01.high) &+ UInt128(p10.high)
            &+ UInt128(p02.low) &+ UInt128(p11.low) &+ UInt128(p20.low)
        let r3 = UInt64(truncatingIfNeeded: c2 >> 64) &+ p02.high &+ p11.high &+ p20.high
            &+ a.w0 &* b.w3 &+ a.w1 &* b.w2 &+ a.w2 &* b.w1 &+ a.w3 &* b.w0
        return UInt256(p00.low, UInt64(truncatingIfNeeded: c1), UInt64(truncatingIfNeeded: c2), r3)
    }

    // MARK: Division

    /// Quotient and remainder. Division by zero yields (0, 0), as the EVM defines.
    @inline(__always)
    public func quotientAndRemainder(dividingBy d: UInt256) -> (UInt256, UInt256) {
        if fitsUInt64 && d.fitsUInt64 {
            if d.w0 == 0 { return (.zero, .zero) }
            return (UInt256(w0 / d.w0), UInt256(w0 % d.w0))
        }
        return divremSlow(d)
    }

    /// Multi-limb division: Knuth Algorithm D in C, where the 128-by-64 step is one native
    /// instruction (Swift's `dividingFullWidth` compiles to a 128-by-128 library call).
    @inline(never)
    func divremSlow(_ d: UInt256) -> (UInt256, UInt256) {
        if d.isZero { return (.zero, .zero) }
        if self < d { return (.zero, self) }
        var numerator = self
        var quotient = UInt256.zero
        if d.fitsUInt64 {
            let remainder = withUnsafePointer(to: &numerator) { n in
                withUnsafeMutablePointer(to: &quotient) { q in
                    cevm_divrem256_by64(
                        UnsafeRawPointer(n).assumingMemoryBound(to: UInt64.self), d.w0,
                        UnsafeMutableRawPointer(q).assumingMemoryBound(to: UInt64.self))
                }
            }
            return (quotient, UInt256(remainder))
        }
        var denominator = d
        var remainder = UInt256.zero
        withUnsafePointer(to: &numerator) { n in
            withUnsafePointer(to: &denominator) { v in
                withUnsafeMutablePointer(to: &quotient) { q in
                    withUnsafeMutablePointer(to: &remainder) { r in
                        cevm_divrem256(
                            UnsafeRawPointer(n).assumingMemoryBound(to: UInt64.self),
                            UnsafeRawPointer(v).assumingMemoryBound(to: UInt64.self),
                            UnsafeMutableRawPointer(q).assumingMemoryBound(to: UInt64.self),
                            UnsafeMutableRawPointer(r).assumingMemoryBound(to: UInt64.self))
                    }
                }
            }
        }
        return (quotient, remainder)
    }

    /// Quotient and remainder by a divisor prepared once by `LimbDivisor`: one multiply-based
    /// step per significant limb and no hardware division.
    @inline(__always)
    func quotientAndRemainder(dividingBy d: LimbDivisor) -> (UInt256, UInt64) {
        let s = d.shift
        // `>>` by 64 yields 0 for Swift's smart shifts, which is what s == 0 needs.
        let inv = 64 &- s
        var q = UInt256.zero
        var r: UInt64
        if w3 != 0 {
            r = w3 >> inv
            q.w3 = d.step(&r, (w3 << s) | (w2 >> inv))
            q.w2 = d.step(&r, (w2 << s) | (w1 >> inv))
            q.w1 = d.step(&r, (w1 << s) | (w0 >> inv))
        } else if w2 != 0 {
            r = w2 >> inv
            q.w2 = d.step(&r, (w2 << s) | (w1 >> inv))
            q.w1 = d.step(&r, (w1 << s) | (w0 >> inv))
        } else if w1 != 0 {
            r = w1 >> inv
            q.w1 = d.step(&r, (w1 << s) | (w0 >> inv))
        } else {
            r = w0 >> inv
        }
        q.w0 = d.step(&r, w0 << s)
        return (q, r >> s)
    }

    @inline(__always)
    public static func / (a: UInt256, b: UInt256) -> UInt256 { a.quotientAndRemainder(dividingBy: b).0 }
    @inline(__always)
    public static func % (a: UInt256, b: UInt256) -> UInt256 { a.quotientAndRemainder(dividingBy: b).1 }

    /// EVM SDIV: truncating signed division; x / 0 = 0 and MIN / -1 = MIN.
    public func signedDivided(by d: UInt256) -> UInt256 {
        if d.isZero { return .zero }
        let na = isNegative
        let nb = d.isNegative
        let a = na ? negated : self
        let b = nb ? d.negated : d
        let q = a / b
        return na != nb ? q.negated : q
    }

    /// EVM SMOD: the result takes the sign of the dividend; x % 0 = 0.
    public func signedRemainder(dividingBy d: UInt256) -> UInt256 {
        if d.isZero { return .zero }
        let na = isNegative
        let a = na ? negated : self
        let b = d.isNegative ? d.negated : d
        let r = a % b
        return na ? r.negated : r
    }

    /// EVM ADDMOD: `(a + b) % m` over the exact 257-bit sum; 0 when `m == 0`.
    public static func addMod(_ a: UInt256, _ b: UInt256, _ m: UInt256) -> UInt256 {
        if m.isZero { return .zero }
        let (sum, carry) = a.addingReportingOverflow(b)
        if !carry { return sum % m }
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 13) { limbs in
            let p = limbs.baseAddress!
            p[0] = sum.w0
            p[1] = sum.w1
            p[2] = sum.w2
            p[3] = sum.w3
            p[4] = 1
            p[5] = m.w0
            p[6] = m.w1
            p[7] = m.w2
            p[8] = m.w3
            cevm_mod_wide(p, 5, p + 5, p + 9)
            return UInt256(p[9], p[10], p[11], p[12])
        }
    }

    /// EVM MULMOD: `(a * b) % m` over the exact 512-bit product; 0 when `m == 0`.
    public static func mulMod(_ a: UInt256, _ b: UInt256, _ m: UInt256) -> UInt256 {
        if m.isZero { return .zero }
        if a.fitsUInt64 && b.fitsUInt64 {
            let (hi, lo) = a.w0.multipliedFullWidth(by: b.w0)
            return UInt256(lo, hi, 0, 0) % m
        }
        return withUnsafeTemporaryAllocation(of: UInt256.self, capacity: 4) { buffer in
            let words = buffer.baseAddress!
            words[0] = a
            words[1] = b
            words[2] = m
            UnsafeMutableRawPointer(words).withMemoryRebound(to: UInt64.self, capacity: 16) { limbs in
                cevm_mulmod256(limbs, limbs + 4, limbs + 8, limbs + 12)
            }
            return words[3]
        }
    }

    /// EVM EXP: `self ** e` modulo 2^256 by square-and-multiply.
    public func power(_ e: UInt256) -> UInt256 {
        var result = UInt256.one
        var base = self
        let bits = 256 - e.leadingZeroBitCount
        var i = 0
        while i < bits {
            if (e.limb(i >> 6) >> UInt64(i & 63)) & 1 == 1 { result = result &* base }
            base = base &* base
            i += 1
        }
        return result
    }
}

extension UInt256: Comparable {}

extension UInt256: CustomStringConvertible {
    public var description: String { hexString }
}

extension UInt256: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: UInt64) {
        self.init(value)
    }
}

/// A nonzero 64-bit divisor prepared for repeated division (Moller and Granlund, "Improved
/// division by invariant integers", Algorithm 4): the normalized divisor `d << shift`, its
/// reciprocal `floor((2^128 - 1) / normalized) - 2^64`, and the shift.
struct LimbDivisor {
    var normalized: UInt64
    var reciprocal: UInt64
    var shift: UInt64

    init(_ d: UInt64) {
        precondition(d != 0, "LimbDivisor requires a nonzero divisor")
        shift = UInt64(d.leadingZeroBitCount)
        normalized = d << shift
        reciprocal = cevm_reciprocal64(normalized)
    }

    init(normalized: UInt64, reciprocal: UInt64, shift: UInt64) {
        self.normalized = normalized
        self.reciprocal = reciprocal
        self.shift = shift
    }

    /// One quotient digit of `(r:u0) / normalized` with `r < normalized`; leaves the
    /// remainder in `r`.
    @inline(__always)
    func step(_ r: inout UInt64, _ u0: UInt64) -> UInt64 {
        let u1 = r
        let product = reciprocal.multipliedFullWidth(by: u1)
        let estimate = (UInt128(product.high) << 64 | UInt128(product.low))
            &+ (UInt128(u1) << 64 | UInt128(u0))
        var q1 = UInt64(truncatingIfNeeded: estimate >> 64) &+ 1
        let q0 = UInt64(truncatingIfNeeded: estimate)
        var rem = u0 &- q1 &* normalized
        if rem > q0 {
            q1 &-= 1
            rem &+= normalized
        }
        if _slowPath(rem >= normalized) {
            q1 &+= 1
            rem &-= normalized
        }
        r = rem
        return q1
    }
}
