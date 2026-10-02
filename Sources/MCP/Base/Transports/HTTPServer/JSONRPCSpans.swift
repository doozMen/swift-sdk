import Foundation

/// Where the client-chosen values sit in one JSON-RPC message, as byte ranges.
///
/// The HTTP transport replaces a client's request id and progress token with ids it
/// mints itself, and puts the client's values back on the way out. It does that by
/// SPLICING bytes at these ranges, never by re-serializing: everything outside the
/// spliced values reaches the Server, and later the client, exactly as it was written,
/// so no wire byte moves except the ones that have to.
///
/// The scan is structural, not textual. An `"id":` inside a string or inside
/// `params.arguments` is never touched, and a key written with escapes (`"id"`)
/// is the key it decodes to. A key repeated in the top-level object, in `params` or in
/// `params._meta` is refused: Foundation keeps the first copy and other parsers keep
/// the last, and the transport and the Server must never read two different ids out
/// of one body.
struct JSONRPCSpans {
    struct Malformed: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    typealias Member = (key: String, value: Range<Int>)

    let bytes: [UInt8]
    let top: [Member]

    init(_ data: Data) throws {
        bytes = [UInt8](data)
        let start = Self.skipWhitespace(bytes, 0)
        let (members, end) = try Self.members(bytes, start, depth: 1, checkDuplicates: true)
        guard Self.skipWhitespace(bytes, end) == bytes.count else {
            throw Malformed("trailing bytes after the JSON-RPC object")
        }
        top = members
    }

    // MARK: - The values the transport rewrites

    /// The top-level `id`.
    var id: Range<Int>? { member("id", in: top) }

    /// `params._meta.progressToken`: where a client asks for progress.
    func requestProgressToken() throws -> Range<Int>? {
        try object("_meta", in: object("params", in: top)).flatMap { member("progressToken", in: $0) }
    }

    /// `params.progressToken`: where a progress notification carries it back.
    func notificationProgressToken() throws -> Range<Int>? {
        try object("params", in: top).flatMap { member("progressToken", in: $0) }
    }

    /// `params._meta[subscriptionId]`: the listen acknowledgement and every notification
    /// delivered on a listen stream.
    func notificationSubscriptionID() throws -> Range<Int>? {
        member(MCP20.MetaKey.subscriptionID, in: try object("_meta", in: object("params", in: top)))
    }

    /// `result._meta[subscriptionId]`: the listen result, which the schema says "equals
    /// this response's id".
    func resultSubscriptionID() throws -> Range<Int>? {
        member(MCP20.MetaKey.subscriptionID, in: try object("_meta", in: object("result", in: top)))
    }

    /// `params.requestId`: what a `notifications/cancelled` names.
    func cancelledRequestID() throws -> Range<Int>? {
        try object("params", in: top).flatMap { member("requestId", in: $0) }
    }

    /// The value at `range` as a request id or progress token: a JSON string, or an
    /// integer literal that fits `Int`. Anything else — `null`, `true`, `1.0`, `1e2`,
    /// `-0`, an overflowing integer — is refused, because the transport and the Server
    /// would not agree on what it is.
    func wireID(at range: Range<Int>) throws -> ID {
        let slice = bytes[range]
        guard let first = slice.first else { throw Malformed("empty id") }
        if first == UInt8(ascii: "\"") {
            return .string(try decodeString(range))
        }
        guard slice.allSatisfy({ Self.isDigit($0) || $0 == UInt8(ascii: "-") }),
            let text = String(bytes: slice, encoding: .utf8),
            !text.hasPrefix("-0"), !(text.hasPrefix("0") && text.count > 1),
            let number = Int(text)
        else {
            throw Malformed(
                "a request id or progress token must be a string or an integer, not \(String(decoding: slice, as: UTF8.self))"
            )
        }
        return .number(number)
    }

    /// The text of the JSON string at `range`, escapes resolved.
    func decodeString(_ range: Range<Int>) throws -> String {
        guard
            let string = try JSONSerialization.jsonObject(
                with: Data(bytes[range]), options: .fragmentsAllowed) as? String
        else { throw Malformed("expected a string") }
        return string
    }

    /// These bytes with each range replaced. Ranges must not overlap.
    func splicing(_ edits: [(Range<Int>, Data)]) -> Data {
        var out = bytes
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            out.replaceSubrange(range, with: replacement)
        }
        return Data(out)
    }

    // MARK: - Navigation

    private func member(_ key: String, in members: [Member]?) -> Range<Int>? {
        members?.first(where: { $0.key == key })?.value
    }

    /// The members of the object stored under `key`, duplicate-checked; `nil` when the
    /// key is absent or its value is not an object.
    private func object(_ key: String, in members: [Member]?) throws -> [Member]? {
        guard let range = member(key, in: members), bytes[range.lowerBound] == UInt8(ascii: "{")
        else { return nil }
        return try Self.members(bytes, range.lowerBound, depth: 2, checkDuplicates: true).members
    }

    // MARK: - Scanner

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    private static func skipWhitespace(_ b: [UInt8], _ i: Int) -> Int {
        var i = i
        while i < b.count, b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0A || b[i] == 0x0D { i += 1 }
        return i
    }

    private static func skipString(_ b: [UInt8], _ i: Int) throws -> Int {
        guard i < b.count, b[i] == UInt8(ascii: "\"") else { throw Malformed("expected a string") }
        var j = i + 1
        while j < b.count {
            let c = b[j]
            if c == UInt8(ascii: "\"") { return j + 1 }
            if c == UInt8(ascii: "\\") {
                guard j + 1 < b.count else { throw Malformed("dangling escape") }
                if b[j + 1] == UInt8(ascii: "u") {
                    guard j + 5 < b.count, b[(j + 2)...(j + 5)].allSatisfy(isHex) else {
                        throw Malformed("bad \\u escape")
                    }
                    j += 6
                    continue
                }
                guard "\"\\/bfnrt".utf8.contains(b[j + 1]) else { throw Malformed("bad escape") }
                j += 2
                continue
            }
            if c < 0x20 { throw Malformed("control character in a string") }
            j += 1
        }
        throw Malformed("unterminated string")
    }

    private static func skipNumber(_ b: [UInt8], _ i: Int) throws -> Int {
        var j = i
        if j < b.count, b[j] == UInt8(ascii: "-") { j += 1 }
        guard j < b.count, isDigit(b[j]) else { throw Malformed("bad number") }
        if b[j] == UInt8(ascii: "0") {
            j += 1
        } else {
            while j < b.count, isDigit(b[j]) { j += 1 }
        }
        if j < b.count, b[j] == UInt8(ascii: ".") {
            j += 1
            let digits = j
            while j < b.count, isDigit(b[j]) { j += 1 }
            guard j > digits else { throw Malformed("bad fraction") }
        }
        if j < b.count, b[j] == UInt8(ascii: "e") || b[j] == UInt8(ascii: "E") {
            j += 1
            if j < b.count, b[j] == UInt8(ascii: "+") || b[j] == UInt8(ascii: "-") { j += 1 }
            let digits = j
            while j < b.count, isDigit(b[j]) { j += 1 }
            guard j > digits else { throw Malformed("bad exponent") }
        }
        return j
    }

    private static func skipLiteral(_ b: [UInt8], _ i: Int, _ word: String) throws -> Int {
        let w = Array(word.utf8)
        guard i + w.count <= b.count, Array(b[i..<(i + w.count)]) == w else {
            throw Malformed("bad literal")
        }
        return i + w.count
    }

    private static func skipValue(_ b: [UInt8], _ i: Int, depth: Int) throws -> Int {
        guard depth < 128 else { throw Malformed("nested too deeply") }
        guard i < b.count else { throw Malformed("unexpected end") }
        switch b[i] {
        case UInt8(ascii: "\""):
            return try skipString(b, i)
        case UInt8(ascii: "{"):
            return try members(b, i, depth: depth + 1, checkDuplicates: false).end
        case UInt8(ascii: "["):
            var j = skipWhitespace(b, i + 1)
            if j < b.count, b[j] == UInt8(ascii: "]") { return j + 1 }
            while true {
                j = skipWhitespace(b, try skipValue(b, j, depth: depth + 1))
                guard j < b.count else { throw Malformed("unterminated array") }
                if b[j] == UInt8(ascii: ",") {
                    j = skipWhitespace(b, j + 1)
                    continue
                }
                if b[j] == UInt8(ascii: "]") { return j + 1 }
                throw Malformed("bad array")
            }
        case UInt8(ascii: "t"):
            return try skipLiteral(b, i, "true")
        case UInt8(ascii: "f"):
            return try skipLiteral(b, i, "false")
        case UInt8(ascii: "n"):
            return try skipLiteral(b, i, "null")
        default:
            return try skipNumber(b, i)
        }
    }

    /// The members of the object at `i`. With `checkDuplicates`, keys are decoded and a
    /// repeated key is refused.
    private static func members(_ b: [UInt8], _ i: Int, depth: Int, checkDuplicates: Bool) throws
        -> (members: [Member], end: Int)
    {
        guard i < b.count, b[i] == UInt8(ascii: "{") else { throw Malformed("expected an object") }
        var out: [Member] = []
        var seen = Set<String>()
        var j = skipWhitespace(b, i + 1)
        if j < b.count, b[j] == UInt8(ascii: "}") { return ([], j + 1) }
        while true {
            let keyStart = j
            let keyEnd = try skipString(b, j)
            j = skipWhitespace(b, keyEnd)
            guard j < b.count, b[j] == UInt8(ascii: ":") else { throw Malformed("expected ':'") }
            let valueStart = skipWhitespace(b, j + 1)
            let valueEnd = try skipValue(b, valueStart, depth: depth)
            if checkDuplicates {
                guard
                    let key = try JSONSerialization.jsonObject(
                        with: Data(b[keyStart..<keyEnd]), options: .fragmentsAllowed) as? String
                else { throw Malformed("bad key") }
                guard seen.insert(key).inserted else { throw Malformed("duplicate key \"\(key)\"") }
                out.append((key, valueStart..<valueEnd))
            }
            j = skipWhitespace(b, valueEnd)
            guard j < b.count else { throw Malformed("unterminated object") }
            if b[j] == UInt8(ascii: ",") {
                j = skipWhitespace(b, j + 1)
                continue
            }
            if b[j] == UInt8(ascii: "}") { return (out, j + 1) }
            throw Malformed("bad object")
        }
    }
}
