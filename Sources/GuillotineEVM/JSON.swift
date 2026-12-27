import CEvmDeps

/// A yyjson value that keeps its backing document alive.
public struct JSON {
    let owner: JSONDocument
    let value: OpaquePointer?

    public var exists: Bool { value != nil }
    public var isObject: Bool { cevm_json_is_obj(value) != 0 }
    public var isArray: Bool { cevm_json_is_arr(value) != 0 }
    public var count: Int { Int(cevm_json_len(value)) }

    public subscript(key: String) -> JSON {
        JSON(owner: owner, value: cevm_json_get(value, key))
    }

    public var string: String? {
        var length = 0
        guard let chars = cevm_json_str(value, &length) else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: chars, count: length), as: UTF8.self)
    }

    /// Only an unsigned integer literal that fits in UInt64 is accepted.
    public var uint64: UInt64? {
        cevm_json_is_uint(value) != 0 ? cevm_json_u64(value) : nil
    }

    public var bool: Bool? {
        cevm_json_is_bool(value) != 0 ? cevm_json_bool(value) != 0 : nil
    }

    /// Elements of an array (empty for anything else).
    public var array: [JSON] {
        guard isArray else { return [] }
        var out = [JSON]()
        out.reserveCapacity(count)
        var at = cevm_json_first(value)
        for _ in 0..<count {
            out.append(JSON(owner: owner, value: at))
            at = cevm_json_next(at)
        }
        return out
    }

    /// Members of an object in document order (empty for anything else).
    public var members: [(key: String, value: JSON)] {
        guard isObject else { return [] }
        var out = [(key: String, value: JSON)]()
        out.reserveCapacity(count)
        var key = cevm_json_first(value)
        for _ in 0..<count {
            let member = cevm_json_next(key)
            out.append((JSON(owner: owner, value: key).string ?? "", JSON(owner: owner, value: member)))
            key = cevm_json_next(member)
        }
        return out
    }
}

/// An owned, parsed JSON document.
public final class JSONDocument {
    let doc: OpaquePointer

    /// Parses `bytes`. Returns nil on a syntax error.
    public init?(_ bytes: [UInt8]) {
        let parsed = bytes.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { cevm_json_parse($0.baseAddress, $0.count) }
        }
        guard let parsed else { return nil }
        doc = parsed
    }

    deinit {
        cevm_json_free(doc)
    }

    public var root: JSON { JSON(owner: self, value: cevm_json_root(doc)) }
}
