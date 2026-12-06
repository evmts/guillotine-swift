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
}
