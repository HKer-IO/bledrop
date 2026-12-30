import Foundation

func plaintext(_ message: Message) -> Data {
    let type = quote(message.payload.type)
    return Data("{\"from\":\(quote(message.from)),\"type\":\(type),\(type):\(quote(message.payload.body))}".utf8)
}

private func quote(_ s: String) -> String {
    var out = "\""
    for c in s.unicodeScalars {
        switch c {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default: out.unicodeScalars.append(c)
        }
    }
    return out + "\""
}

struct JSONError: Error {}

/// Reads a plaintext as one RFC 8259 object. Unlike JSONSerialization, it rejects
/// a byte order mark, UTF-16 input, trailing commas, and repeated member names.
func readJSONObject(_ data: Data) throws -> [String: Any] {
    var scalars: [Unicode.Scalar] = []
    var bytes = data.makeIterator()
    var utf8 = UTF8()
    decoding: while true {
        switch utf8.decode(&bytes) {
        case .scalarValue(let c): scalars.append(c)
        case .emptyInput: break decoding
        case .error: throw JSONError()
        }
    }
    var reader = JSONReader(s: scalars)
    let object = try reader.object()
    reader.skipSpace()
    guard reader.i == scalars.count else { throw JSONError() }
    return object
}

private struct JSONReader {
    static let maxDepth = 64

    let s: [Unicode.Scalar]
    var i = 0
    var depth = 0

    mutating func skipSpace() {
        while i < s.count, [" ", "\t", "\n", "\r"].contains(s[i]) { i += 1 }
    }

    mutating func eat(_ c: Unicode.Scalar) -> Bool {
        guard i < s.count, s[i] == c else { return false }
        i += 1
        return true
    }

    mutating func take(_ c: Unicode.Scalar) -> Bool {
        skipSpace()
        return eat(c)
    }

    mutating func expect(_ c: Unicode.Scalar) throws {
        guard take(c) else { throw JSONError() }
    }

    mutating func open(_ c: Unicode.Scalar) throws {
        try expect(c)
        depth += 1
        guard depth <= JSONReader.maxDepth else { throw JSONError() }
    }

    mutating func value() throws -> Any {
        skipSpace()
        guard i < s.count else { throw JSONError() }
        switch s[i] {
        case "{": return try object()
        case "[": return try array()
        case "\"": return try string()
        case "t": try literal("true"); return true
        case "f": try literal("false"); return false
        case "n": try literal("null"); return NSNull()
        default: return try number()
        }
    }

    mutating func object() throws -> [String: Any] {
        try open("{")
        defer { depth -= 1 }
        var members: [String: Any] = [:]
        if take("}") { return members }
        repeat {
            let name = try string()
            try expect(":")
            guard members.updateValue(try value(), forKey: name) == nil else { throw JSONError() }
        } while take(",")
        try expect("}")
        return members
    }

    mutating func array() throws -> [Any] {
        try open("[")
        defer { depth -= 1 }
        var items: [Any] = []
        if take("]") { return items }
        repeat { items.append(try value()) } while take(",")
        try expect("]")
        return items
    }

    mutating func string() throws -> String {
        try expect("\"")
        var out = String.UnicodeScalarView()
        while i < s.count {
            let c = s[i]
            i += 1
            switch c {
            case "\"": return String(out)
            case "\\": out.append(try escape())
            case "\u{0}"..."\u{1F}": throw JSONError()
            default: out.append(c)
            }
        }
        throw JSONError()
    }

    mutating func escape() throws -> Unicode.Scalar {
        guard i < s.count else { throw JSONError() }
        let c = s[i]
        i += 1
        switch c {
        case "\"", "\\", "/": return c
        case "b": return "\u{08}"
        case "f": return "\u{0C}"
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "u":
            let unit = try hex4()
            guard (0xD800...0xDBFF).contains(unit) else {
                guard let scalar = Unicode.Scalar(unit) else { throw JSONError() }
                return scalar
            }
            guard eat("\\"), eat("u") else { throw JSONError() }
            let low = try hex4()
            guard (0xDC00...0xDFFF).contains(low) else { throw JSONError() }
            return Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))!
        default:
            throw JSONError()
        }
    }

    mutating func hex4() throws -> UInt32 {
        guard i + 4 <= s.count, s[i..<i + 4].allSatisfy(\.properties.isASCIIHexDigit) else { throw JSONError() }
        defer { i += 4 }
        return UInt32(String(String.UnicodeScalarView(s[i..<i + 4])), radix: 16)!
    }

    mutating func literal(_ word: String) throws {
        for c in word.unicodeScalars {
            guard eat(c) else { throw JSONError() }
        }
    }

    mutating func digits() -> Int {
        let start = i
        while i < s.count, ("0"..."9").contains(s[i]) { i += 1 }
        return i - start
    }

    mutating func number() throws -> Double {
        let start = i
        _ = eat("-")
        if !eat("0") {
            guard digits() > 0 else { throw JSONError() }
        }
        if eat(".") {
            guard digits() > 0 else { throw JSONError() }
        }
        if eat("e") || eat("E") {
            _ = eat("+") || eat("-")
            guard digits() > 0 else { throw JSONError() }
        }
        return Double(String(String.UnicodeScalarView(s[start..<i]))) ?? .infinity
    }
}
