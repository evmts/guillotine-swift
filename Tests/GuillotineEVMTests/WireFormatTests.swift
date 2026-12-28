import XCTest
@testable import GuillotineEVM

final class WireFormatTests: XCTestCase {
    func testForkNamesAndAliases() {
        let names = ["Frontier", "Homestead", "TangerineWhistle", "SpuriousDragon",
                     "Byzantium", "Constantinople", "Petersburg", "Istanbul", "Berlin",
                     "London", "Paris", "Shanghai", "Cancun", "Prague", "Osaka"]
        XCTAssertEqual(names.compactMap { Fork(name: $0.uppercased()) }, Fork.allCases)
        XCTAssertEqual(Fork(name: "EIP150"), .tangerineWhistle)
        XCTAssertEqual(Fork(name: "EIP158"), .spuriousDragon)
        XCTAssertEqual(Fork(name: "ConstantinopleFix"), .petersburg)
        XCTAssertEqual(Fork(name: "Merge"), .paris)
        XCTAssertNil(Fork(name: ""))
        XCTAssertNil(Fork(name: "prague "))
    }

    func testHexAndUnalignedAddressRoundTrips() throws {
        let bytes = Array(UInt8.min...UInt8.max)
        let text = bytes.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(bytesToHex(bytes), "0x" + text)
        for prefix in ["", "0x", "0X"] {
            XCTAssertEqual(hexToBytes(prefix + text.uppercased()), bytes)
            XCTAssertEqual(hexToBytes(prefix), [])
            for invalid in ["a", "1:", "/0", "0g", "G0", "  ", "00x0", "é"] {
                XCTAssertNil(hexToBytes(prefix + invalid))
            }
        }
        for i in 0...(bytes.count - 20) {
            let address = bytes.withUnsafeBytes { Address(bytes: $0.baseAddress!.advanced(by: i)) }
            let slice = Array(bytes[i..<(i + 20)])
            XCTAssertEqual(address.bytes, slice)
            XCTAssertEqual(address.description, bytesToHex(slice))
            XCTAssertEqual(try XCTUnwrap(Address(hex: address.description)), address)
            XCTAssertEqual(Address(word: address.word), address)
            XCTAssertEqual(Set([address, Address(word: address.word)]).count, 1)
        }
        XCTAssertEqual(Address(hex: "0x100")?.smallValue, 256)
        XCTAssertEqual(Address(hex: "0x101")?.smallValue, 0)
        XCTAssertNil(Address(hex: "0x1" + String(repeating: "0", count: 40)))
        XCTAssertNil(Address(hex: "bad hex"))
    }

    func testJSONValuesRetainDocumentAndExactTypes() throws {
        let text = #"{"s":"a\u0000π","v":[0,18446744073709551615,18446744073709551616,-1,1.0,true,false,null],"o":{},"a":[]}"#
        let root = try XCTUnwrap(JSONDocument(Array(text.utf8))?.root)
        XCTAssertTrue(root.isObject)
        XCTAssertTrue(root.array.isEmpty)
        XCTAssertEqual(root.members.map { $0.key }, ["s", "v", "o", "a"])
        XCTAssertEqual(root["s"].string, "a\u{0}π")
        XCTAssertTrue(root["o"].members.isEmpty)
        XCTAssertTrue(root["a"].array.isEmpty)
        XCTAssertFalse(root["missing"].exists)
        XCTAssertNil(root["missing"].string)
        let values = root["v"].array
        guard values.count == 8 else { return XCTFail("lost array elements") }
        XCTAssertTrue(root["v"].isArray)
        XCTAssertTrue(root["v"].members.isEmpty)
        XCTAssertEqual(values.compactMap { $0.uint64 }, [0, UInt64.max])
        XCTAssertEqual(values.compactMap { $0.bool }, [true, false])
        XCTAssertTrue(values[7].exists)
        XCTAssertNil(values[7].string)
        for invalid in ["", "{", "[1,]", "true false"] {
            XCTAssertNil(JSONDocument(Array(invalid.utf8)))
        }
    }
}
