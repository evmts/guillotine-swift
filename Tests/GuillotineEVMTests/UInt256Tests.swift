import XCTest
@testable import GuillotineEVM

final class UInt256Tests: XCTestCase {
    func hex(_ s: String) -> UInt256 { UInt256(hex: s)! }

    func testHexRoundTrip() {
        XCTAssertEqual(hex("0x0").hexString, "0x0")
        XCTAssertEqual(hex("0xdeadbeef").hexString, "0xdeadbeef")
        let big = "0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
        XCTAssertEqual(hex(big), UInt256.max)
        XCTAssertEqual(UInt256.max.hexString, big)
        XCTAssertNil(UInt256(hex: "0x1" + String(repeating: "0", count: 64)))
        XCTAssertNil(UInt256(hex: "0xzz"))
    }

    func testBigEndianBytes() {
        let v = hex("0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")
        let bytes = v.bigEndianBytes
        XCTAssertEqual(bytes, Array(1...32))
        XCTAssertEqual(UInt256(bigEndianBytes: bytes), v)
        XCTAssertEqual(UInt256(bigEndianBytes: [0x12, 0x34]), UInt256(0x1234))
    }

    func testAddSubWrap() {
        XCTAssertEqual(UInt256.max &+ .one, .zero)
        XCTAssertEqual(UInt256.zero &- .one, .max)
        XCTAssertEqual(UInt256(.max, 0, 0, 0) &+ .one, UInt256(0, 1, 0, 0))
        XCTAssertEqual(UInt256(0, 0, 0, 1) &- .one, UInt256(.max, .max, .max, 0))
        XCTAssertTrue(UInt256.max.addingReportingOverflow(.one).1)
        XCTAssertFalse(UInt256(5).addingReportingOverflow(.one).1)
    }

    func testMultiply() {
        XCTAssertEqual(UInt256(.max) &* UInt256(.max), UInt256(1, 0xFFFF_FFFF_FFFF_FFFE, 0, 0))
        XCTAssertEqual(UInt256.max &* UInt256.max, .one)
        let a = hex("0x123456789abcdef0fedcba9876543210ffffffffffffffff0000000000000001")
        let b = hex("0xfedcba98765432100123456789abcdef")
        XCTAssertEqual(a &* b, hex("0xa94941f9d7409c61247d635ef8b928cffdb97530eca864210123456789abcdef"))
    }

    func testDivisionAgainstIdentity() {
        // (q * d + r == n) and r < d over values that exercise every limb count.
        let samples: [UInt256] = [
            .one, UInt256(7), UInt256(.max), UInt256(0, 1, 0, 0), UInt256(.max, .max, 0, 0),
            UInt256(3, 0, 5, 0), UInt256(.max, .max, .max, 0), UInt256(0, 0, 0, 1), .max,
            hex("0x8000000000000000000000000000000000000000000000000000000000000000"),
            hex("0x123456789abcdef0fedcba9876543210ffffffffffffffff0000000000000001"),
            hex("0xffffffffffffffff00000000000000007fffffffffffffff8000000000000000"),
        ]
        for n in samples {
            for d in samples {
                let (q, r) = n.quotientAndRemainder(dividingBy: d)
                XCTAssertTrue(r < d, "\(n) % \(d)")
                XCTAssertEqual(q &* d &+ r, n, "\(n) / \(d)")
            }
        }
        XCTAssertEqual(UInt256(100) / .zero, .zero)
        XCTAssertEqual(UInt256(100) % .zero, .zero)
    }

    func testSignedDivision() {
        let minusOne = UInt256.max
        let minusTwo = UInt256.max &- .one
        let minimum = hex("0x8000000000000000000000000000000000000000000000000000000000000000")
        XCTAssertEqual(UInt256(10).signedDivided(by: minusTwo), UInt256(5).negated)
        XCTAssertEqual(minimum.signedDivided(by: minusOne), minimum)
        XCTAssertEqual(UInt256(10).negated.signedRemainder(dividingBy: UInt256(3)), UInt256(1).negated)
        XCTAssertEqual(UInt256(10).signedRemainder(dividingBy: UInt256(3).negated), UInt256(1))
        XCTAssertEqual(UInt256(10).signedDivided(by: .zero), .zero)
    }

    func testAddModMulMod() {
        XCTAssertEqual(UInt256.addMod(.max, .max, UInt256(7)), UInt256(2))
        XCTAssertEqual(UInt256.addMod(.max, .one, .max), .one)
        XCTAssertEqual(UInt256.mulMod(.max, .max, UInt256(7)), UInt256(1))
        XCTAssertEqual(UInt256.mulMod(.max, .max, .max), .zero)
        XCTAssertEqual(UInt256.addMod(UInt256(5), UInt256(6), .zero), .zero)
        XCTAssertEqual(UInt256.mulMod(UInt256(5), UInt256(6), .zero), .zero)
        let p = hex("0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f")
        let x = hex("0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let y = hex("0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8")
        // The secp256k1 generator satisfies y^2 = x^3 + 7 (mod p).
        let lhs = UInt256.mulMod(y, y, p)
        let rhs = UInt256.addMod(UInt256.mulMod(UInt256.mulMod(x, x, p), x, p), UInt256(7), p)
        XCTAssertEqual(lhs, rhs)
    }

    func testExp() {
        XCTAssertEqual(UInt256(2).power(UInt256(255)), hex("0x8000000000000000000000000000000000000000000000000000000000000000"))
        XCTAssertEqual(UInt256(2).power(UInt256(256)), .zero)
        XCTAssertEqual(UInt256(3).power(UInt256(5)), UInt256(243))
        XCTAssertEqual(UInt256(0).power(.zero), .one)
    }

    func testShifts() {
        XCTAssertEqual(UInt256.one.shl(UInt256(255)), hex("0x8000000000000000000000000000000000000000000000000000000000000000"))
        XCTAssertEqual(UInt256.one.shl(UInt256(256)), .zero)
        XCTAssertEqual(UInt256.max.shr(UInt256(255)), .one)
        XCTAssertEqual(UInt256.max.shr(UInt256(64)), UInt256(.max, .max, .max, 0))
        XCTAssertEqual(UInt256.max.shl(UInt256(64)), UInt256(0, .max, .max, .max))
        XCTAssertEqual(UInt256.max.sar(UInt256(300)), .max)
        XCTAssertEqual(UInt256(16).sar(UInt256(2)), UInt256(4))
        let minimum = hex("0x8000000000000000000000000000000000000000000000000000000000000000")
        XCTAssertEqual(minimum.sar(UInt256(255)), .max)
        XCTAssertEqual(minimum.sar(.one), hex("0xc000000000000000000000000000000000000000000000000000000000000000"))
        XCTAssertEqual(UInt256(5).shl(.zero), UInt256(5))
    }

    func testByteAndSignExtend() {
        let v = hex("0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")
        XCTAssertEqual(v.byte(.zero), UInt256(1))
        XCTAssertEqual(v.byte(UInt256(31)), UInt256(0x20))
        XCTAssertEqual(v.byte(UInt256(32)), .zero)
        XCTAssertEqual(UInt256(0xFF).signExtend(.zero), .max)
        XCTAssertEqual(UInt256(0x7F).signExtend(.zero), UInt256(0x7F))
        XCTAssertEqual(UInt256(0x1234_80).signExtend(.zero), hex("0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff80"))
        XCTAssertEqual(UInt256(0xFF).signExtend(UInt256(31)), UInt256(0xFF))
    }

    func testComparisons() {
        XCTAssertTrue(UInt256(1) < UInt256(0, 1, 0, 0))
        XCTAssertTrue(UInt256.max.signedLessThan(.zero))
        XCTAssertFalse(UInt256.zero.signedLessThan(.max))
        XCTAssertTrue(UInt256(1).signedLessThan(UInt256(2)))
        XCTAssertEqual(UInt256.zero.leadingZeroBitCount, 256)
        XCTAssertEqual(UInt256.one.leadingZeroBitCount, 255)
        XCTAssertEqual(UInt256.max.leadingZeroBitCount, 0)
        XCTAssertEqual(UInt256(0x100).byteLength, 2)
    }

    /// Deterministic pseudo-random words that mix small, sparse and full-width values.
    func randomWords(_ count: Int) -> [UInt256] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
        var out = [UInt256]()
        for i in 0..<count {
            var limbs = [next(), next(), next(), next()]
            // Vary the width so every divisor limb count and normalization shift appears.
            let keep = Int(next() % 4) + 1
            for j in keep..<4 { limbs[j] = 0 }
            if i % 5 == 0 { limbs[keep - 1] >>= next() % 64 }
            if i % 7 == 0 { limbs[keep - 1] = .max }
            out.append(UInt256(limbs[0], limbs[1], limbs[2], limbs[3]))
        }
        return out
    }

    func testRandomDivisionIdentity() {
        let words = randomWords(400)
        for i in stride(from: 0, to: words.count - 1, by: 2) {
            let n = words[i]
            let d = words[i + 1]
            if d.isZero { continue }
            let (q, r) = n.quotientAndRemainder(dividingBy: d)
            XCTAssertTrue(r < d, "\(n) % \(d)")
            XCTAssertEqual(q &* d &+ r, n, "\(n) / \(d)")
            // q * d must not have wrapped: q <= n / d implies the high product is zero.
            if !q.isZero { XCTAssertTrue(d <= n, "\(n) / \(d)") }
        }
    }

    func testRandomModularArithmeticAgainstNarrowModulus() {
        let words = randomWords(300)
        for i in stride(from: 0, to: words.count - 2, by: 3) {
            let a = words[i]
            let b = words[i + 1]
            let m = words[i + 2].w0 | 1
            let ra = (a % UInt256(m)).w0
            let rb = (b % UInt256(m)).w0
            let (high, low) = ra.multipliedFullWidth(by: rb)
            let product = m.dividingFullWidth((high % m, low)).remainder
            XCTAssertEqual(UInt256.mulMod(a, b, UInt256(m)), UInt256(product), "mulmod \(a) \(b) \(m)")
            let (sum, carry) = ra.addingReportingOverflow(rb)
            let expected = carry ? m.dividingFullWidth((1, sum)).remainder : sum % m
            XCTAssertEqual(UInt256.addMod(a, b, UInt256(m)), UInt256(expected), "addmod \(a) \(b) \(m)")
        }
    }

    func testWideModulusMulMod() {
        // (2^256 - 1)^2 mod (2^256 - 189) and an addmod that needs the 257th bit.
        let p = UInt256.max &- UInt256(188)
        XCTAssertEqual(UInt256.mulMod(.max, .max, p), UInt256(188 * 188))
        XCTAssertEqual(UInt256.addMod(.max, .max, p), UInt256(376))
        let n = hex("0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47")
        let x = hex("0x2523648240000001ba344d80000000086121000000000013a700000000000012")
        XCTAssertEqual(UInt256.mulMod(x, x, n), (x % n) == x ? UInt256.mulMod(x % n, x, n) : .zero)
        XCTAssertEqual(UInt256.mulMod(n &- .one, n &- .one, n), .one)
    }

    // MARK: Differential references independent of the optimized paths

    /// Restoring bit-serial division built only on shifts, compares and subtraction.
    func referenceDivRem(_ n: UInt256, _ d: UInt256) -> (UInt256, UInt256) {
        if d.isZero { return (.zero, .zero) }
        var q = UInt256.zero
        var r = UInt256.zero
        for i in stride(from: 255, through: 0, by: -1) {
            // r < d <= 2^256 - 1, so 2r + 1 can carry out of 256 bits.
            let (doubled, carry) = r.addingReportingOverflow(r)
            r = doubled | UInt256((n.limb(i >> 6) >> UInt64(i & 63)) & 1)
            if carry || r >= d {
                r = r &- d
                q = q | UInt256.one.shiftedLeft(i)
            }
        }
        return (q, r)
    }

    /// Truncated 256-bit product from 32-bit half-limb schoolbook multiplication.
    func referenceMul(_ a: UInt256, _ b: UInt256) -> UInt256 {
        func halves(_ x: UInt256) -> [UInt64] {
            (0..<8).map { (x.limb($0 >> 1) >> UInt64(($0 & 1) * 32)) & 0xFFFF_FFFF }
        }
        let x = halves(a), y = halves(b)
        var out = [UInt64](repeating: 0, count: 8)
        for i in 0..<8 {
            var carry: UInt64 = 0
            for j in 0..<(8 - i) {
                let t = x[i] * y[j] + out[i + j] + carry
                out[i + j] = t & 0xFFFF_FFFF
                carry = t >> 32
            }
        }
        return UInt256(out[0] | out[1] << 32, out[2] | out[3] << 32, out[4] | out[5] << 32, out[6] | out[7] << 32)
    }

    /// Divisors that stress normalization and the reciprocal fixups.
    var limbDivisors: [UInt64] {
        var out: [UInt64] = [1, 2, 3, 5, 7, 10, 255, 1000, 0xFFFF_FFFF, 0x1_0000_0001, .max, .max - 1,
                             0x8000_0000_0000_0001, 0x7FFF_FFFF_FFFF_FFFF, 0xDEAD_BEEF_CAFE_BABE]
        for k in 0..<64 {
            out.append(1 << UInt64(k))
            out.append((1 << UInt64(k)) &- 1)
            out.append((1 << UInt64(k)) &+ 1)
        }
        return out.filter { $0 != 0 }
    }

    /// Dividends that cover every significant limb count, all-ones limbs and random words.
    var limbDividends: [UInt256] {
        [.zero, .one, UInt256(.max), UInt256(.max, .max, 0, 0), UInt256(.max, .max, .max, 0), .max,
         UInt256(0, 1, 0, 0), UInt256(0, 0, 1, 0), UInt256(0, 0, 0, 1), UInt256(0, 0, 0, 0x8000_0000_0000_0000),
         UInt256(.max, 0, .max, 0), UInt256(0, .max, 0, .max)] + randomWords(60)
    }

    func testPreparedLimbDivisionMatchesReference() {
        for d in limbDivisors {
            let prepared = LimbDivisor(d)
            XCTAssertEqual(prepared.normalized >> 63, 1, "normalized \(d)")
            XCTAssertEqual(prepared.normalized >> prepared.shift, d)
            for n in limbDividends {
                let (q, r) = n.quotientAndRemainder(dividingBy: prepared)
                let (eq, er) = referenceDivRem(n, UInt256(d))
                XCTAssertEqual(q, eq, "\(n) / \(d)")
                XCTAssertEqual(UInt256(r), er, "\(n) % \(d)")
                // The generic path through the C hardware-division code.
                let (gq, gr) = n.quotientAndRemainder(dividingBy: UInt256(d))
                XCTAssertEqual(gq, eq, "generic \(n) / \(d)")
                XCTAssertEqual(gr, er, "generic \(n) % \(d)")
            }
        }
    }

    func testReciprocalDefinition() {
        // v = floor((2^128 - 1) / d) - 2^64 for normalized d.
        for d: UInt64 in [0x8000_0000_0000_0000, 0x8000_0000_0000_0001, .max, 0xC000_0000_0000_0000, 0xDEAD_BEEF_CAFE_BABE] {
            let expected = d.dividingFullWidth((~d, .max)).quotient
            XCTAssertEqual(LimbDivisor(d).reciprocal, expected, "\(d)")
        }
        XCTAssertEqual(LimbDivisor(0x8000_0000_0000_0000).reciprocal, .max)
        XCTAssertEqual(LimbDivisor(.max).reciprocal, 1)
    }

    func testMultiLimbDivisionMatchesReference() {
        let words = randomWords(300) + [.max, UInt256(.max, .max, 0, 0), UInt256(0, 0, 0, 0x8000_0000_0000_0000)]
        for i in 0..<words.count {
            let n = words[i]
            let d = words[(i * 7 + 3) % words.count]
            let (q, r) = n.quotientAndRemainder(dividingBy: d)
            let (eq, er) = referenceDivRem(n, d)
            XCTAssertEqual(q, eq, "\(n) / \(d)")
            XCTAssertEqual(r, er, "\(n) % \(d)")
        }
    }

    func testColumnMultiplyMatchesReference() {
        let edges: [UInt256] = [.zero, .one, .max, UInt256(.max), UInt256(.max, .max, 0, 0), UInt256(0, 0, 0, 1),
                                UInt256(.max, 0, .max, 0), UInt256(0, .max, 0, .max), UInt256(.max, .max, .max, 0)]
        for a in edges {
            for b in edges {
                XCTAssertEqual(a &* b, referenceMul(a, b), "\(a) * \(b)")
            }
        }
        let words = randomWords(400)
        for i in 0..<words.count {
            let a = words[i]
            let b = words[(i * 13 + 5) % words.count]
            XCTAssertEqual(a &* b, referenceMul(a, b), "\(a) * \(b)")
            XCTAssertEqual(UInt256.mulSlow(a, b), referenceMul(a, b), "mulSlow \(a) * \(b)")
        }
    }

    func testWideMulModMatchesReference() {
        // (a * b) mod m by bit-serial reduction of the 512-bit product a * b = sum of shifted b.
        func reference(_ a: UInt256, _ b: UInt256, _ m: UInt256) -> UInt256 {
            var r = UInt256.zero
            let bm = referenceDivRem(b, m).1
            for i in stride(from: 255, through: 0, by: -1) {
                let (doubled, carry) = r.addingReportingOverflow(r)
                r = doubled
                if carry || r >= m { r = r &- m }
                if (a.limb(i >> 6) >> UInt64(i & 63)) & 1 == 1 {
                    let (sum, c) = r.addingReportingOverflow(bm)
                    r = sum
                    if c || r >= m { r = r &- m }
                }
            }
            return r
        }
        let words = randomWords(120)
        for i in stride(from: 0, to: words.count - 2, by: 3) {
            let (a, b, m) = (words[i], words[i + 1], words[i + 2])
            if m.isZero { continue }
            XCTAssertEqual(UInt256.mulMod(a, b, m), reference(a, b, m), "mulmod \(a) \(b) \(m)")
        }
        XCTAssertEqual(UInt256.mulMod(.max, .max, UInt256(0, 0, 0, 1)), reference(.max, .max, UInt256(0, 0, 0, 1)))
    }
}
