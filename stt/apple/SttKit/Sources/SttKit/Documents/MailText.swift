import Foundation

/// The text of an e-mail (`.eml`, RFC 5322 with MIME): the subject, the names of the people it
/// went between, and the body.
enum MailText {
    /// The Subject (RFC 2047 decoded) on the first line; then the display names of From, To and
    /// Cc, a line each (an address without a name gives its local part); then the first
    /// `text/plain` part, or else the first `text/html` part as text.
    static func plain(_ data: Data) -> String {
        let message = Part(bytes: normalizedLineEnds([UInt8](data)))
        var lines: [String] = []
        if let subject = message.header("subject").map(decodeWords) {
            lines.append(subject.trimmingCharacters(in: .whitespaces))
        }
        for field in ["from", "to", "cc"] {
            for value in message.headers(field) { lines += names(in: value) }
        }
        if let body = body(of: message) { lines.append(body) }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: - Parts

    /// A message or a MIME part: its headers, unfolded, and its body's bytes.
    struct Part {
        var fields: [(name: String, value: String)] = []
        var body: [UInt8] = []

        init(bytes: [UInt8]) {
            // The headers end at the first empty line.
            var end = bytes.count
            var bodyStart = bytes.count
            if bytes.first == 0x0A {
                end = 0
                bodyStart = 1
            } else if let blank = (0..<max(bytes.count - 1, 0)).first(where: { bytes[$0] == 0x0A && bytes[$0 + 1] == 0x0A }) {
                end = blank
                bodyStart = blank + 2
            }
            body = Array(bytes[bodyStart...])
            var current: (String, String)?
            for line in bytes[..<end].split(separator: 0x0A, omittingEmptySubsequences: false) {
                let text = headerText(line)
                if let first = text.first, first == " " || first == "\t" {
                    current?.1 += " " + text.trimmingCharacters(in: .whitespaces)
                    continue
                }
                if let current { fields.append((current.0, current.1)) }
                current = nil
                guard let colon = text.firstIndex(of: ":") else { continue }
                current = (
                    text[..<colon].trimmingCharacters(in: .whitespaces).lowercased(),
                    text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                )
            }
            if let current { fields.append((current.0, current.1)) }
        }

        func header(_ name: String) -> String? { fields.first { $0.name == name }?.value }
        func headers(_ name: String) -> [String] { fields.filter { $0.name == name }.map(\.value) }

        /// `type/subtype` (lowercased; `text/plain` when missing) and its parameters.
        var contentType: (type: String, parameters: [String: String]) {
            guard let value = header("content-type") else { return ("text/plain", [:]) }
            let pieces = splitParameters(value)
            let type = pieces.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            var parameters: [String: String] = [:]
            for piece in pieces.dropFirst() {
                guard let eq = piece.firstIndex(of: "=") else { continue }
                let key = piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                var v = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") { v = String(v.dropFirst().dropLast()) }
                parameters[key] = v
            }
            return (type.isEmpty ? "text/plain" : type, parameters)
        }

        var isAttachment: Bool {
            header("content-disposition")?.lowercased().hasPrefix("attachment") ?? false
        }

        /// The body as text: transfer encoding undone, in the part's charset.
        var text: String {
            let encoding = header("content-transfer-encoding")?.lowercased() ?? ""
            let decoded: [UInt8]
            if encoding.contains("quoted-printable") {
                decoded = quotedPrintable(body, underscoreIsSpace: false)
            } else if encoding.contains("base64") {
                decoded = Data(base64Encoded: Data(body), options: .ignoreUnknownCharacters).map { [UInt8]($0) } ?? []
            } else {
                decoded = body
            }
            return string(decoded, charset: contentType.parameters["charset"])
        }

        /// Its parts, for a `multipart/*` part with a boundary.
        var parts: [Part]? {
            let type = contentType
            guard type.type.hasPrefix("multipart/"), let boundary = type.parameters["boundary"],
                  !boundary.isEmpty else { return nil }
            let delimiter = Array("--\(boundary)".utf8)
            var parts: [Part] = []
            var start: Int?
            var lineStart = 0
            while lineStart <= body.count {
                let lineEnd = body[lineStart...].firstIndex(of: 0x0A) ?? body.count
                let line = body[lineStart..<lineEnd]
                if line.starts(with: delimiter) {
                    if let start, start <= lineStart {
                        // The newline before a delimiter belongs to the delimiter.
                        parts.append(Part(bytes: Array(body[start..<max(start, lineStart - 1)])))
                    }
                    if line.dropFirst(delimiter.count).starts(with: Array("--".utf8)) { return parts }
                    start = lineEnd + 1
                }
                lineStart = lineEnd + 1
            }
            if let start, start < body.count { parts.append(Part(bytes: Array(body[start...]))) }
            return parts
        }
    }

    /// Real mail nests parts a handful of levels deep; deeper ones are not read (a crafted
    /// message nested thousands deep would use up the stack and memory).
    static let maxDepth = 16

    /// The first `text/plain` part's text, else the first `text/html` part's.
    static func body(of message: Part) -> String? {
        var html: String?
        func walk(_ part: Part, depth: Int) -> String? {
            if part.contentType.type.hasPrefix("multipart/") {
                guard depth < maxDepth, let parts = part.parts else { return nil }
                for p in parts { if let found = walk(p, depth: depth + 1) { return found } }
                return nil
            }
            guard !part.isAttachment else { return nil }
            switch part.contentType.type {
            case "text/plain": return part.text
            case "text/html": if html == nil { html = part.text }
            default: break
            }
            return nil
        }
        if let plain = walk(message, depth: 0) { return plain.trimmingCharacters(in: .whitespacesAndNewlines) }
        return html.map(HTMLText.plain)
    }

    // MARK: - Addresses

    /// The names in an address list: a display name, or the address's local part.
    static func names(in value: String) -> [String] {
        splitAddresses(value).compactMap { address in
            var address = address.trimmingCharacters(in: .whitespaces)
            guard !address.isEmpty else { return nil }
            // A group ("Team: a@x, b@y;") names its members.
            if let colon = address.firstIndex(of: ":"), !address[..<colon].contains("\""),
               !address[..<colon].contains("<") {
                address = String(address[address.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
            var name = ""
            var mailbox = address
            if let open = address.lastIndex(of: "<") {
                name = String(address[..<open])
                mailbox = String(address[address.index(after: open)...].prefix { $0 != ">" })
            } else if let open = address.firstIndex(of: "("), let close = address.lastIndex(of: ")"), open < close {
                // The old form: "m@x.nl (Marieke van der Steen)".
                name = String(address[address.index(after: open)..<close])
                mailbox = String(address[..<open])
            }
            name = decodeWords(name.trimmingCharacters(in: .whitespaces))
            if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
                name = String(name.dropFirst().dropLast()).replacing("\\\"", with: "\"")
            }
            name = name.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ";")))
            if !name.isEmpty { return name }
            let local = mailbox.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ";")))
                .prefix { $0 != "@" }
            return local.isEmpty ? nil : String(local)
        }
    }

    /// Split at commas outside quotes and angle brackets.
    private static func splitAddresses(_ value: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false
        var angle = 0
        var previous: Character = " "
        for c in value {
            if c == "\"", previous != "\\" { quoted.toggle() }
            if !quoted {
                if c == "<" { angle += 1 }
                if c == ">" { angle = max(0, angle - 1) }
            }
            if c == ",", !quoted, angle == 0 {
                out.append(current)
                current = ""
            } else {
                current.append(c)
            }
            previous = c
        }
        out.append(current)
        return out
    }

    // MARK: - Decoding

    /// RFC 2047 encoded words (`=?charset?B?…?=`, `=?charset?Q?…?=`). Whitespace between two
    /// encoded words is dropped.
    static func decodeWords(_ text: String) -> String {
        let pattern = /=\?([^?\s]+)\?([BbQq])\?([^?\s]*)\?=/
        var out = ""
        var rest = text[...]
        var afterWord = false
        while let match = rest.firstMatch(of: pattern) {
            let gap = rest[..<match.range.lowerBound]
            if !(afterWord && gap.allSatisfy(\.isWhitespace)) { out += gap }
            // A charset may carry a language: "utf-8*nl".
            let charset = String(match.output.1.prefix { $0 != "*" })
            let payload = Array(String(match.output.3).utf8)
            let bytes: [UInt8]? = match.output.2.lowercased() == "b"
                ? Data(base64Encoded: Data(payload), options: .ignoreUnknownCharacters).map { [UInt8]($0) }
                : quotedPrintable(payload, underscoreIsSpace: true)
            if let bytes {
                out += string(bytes, charset: charset)
                afterWord = true
            } else {
                out += rest[match.range]
                afterWord = false
            }
            rest = rest[match.range.upperBound...]
        }
        out += rest
        return out
    }

    /// `=XX` bytes, soft line breaks (`=` at a line end) removed; in an encoded word, `_` is a
    /// space.
    static func quotedPrintable(_ bytes: [UInt8], underscoreIsSpace: Bool) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: b - 0x30
            case 0x41...0x46: b - 0x41 + 10
            case 0x61...0x66: b - 0x61 + 10
            default: nil
            }
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x3D {  // "="
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A {
                    i += 2
                    continue
                }
                // "=" then spaces at a line end is a soft break too.
                var j = i + 1
                while j < bytes.count, bytes[j] == 0x20 || bytes[j] == 0x09 { j += 1 }
                if j > i + 1, j == bytes.count || bytes[j] == 0x0A {
                    i = min(j + 1, bytes.count)
                    continue
                }
                if i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                    out.append(high << 4 | low)
                    i += 3
                    continue
                }
                out.append(b)
            } else if b == 0x5F, underscoreIsSpace {
                out.append(0x20)
            } else {
                out.append(b)
            }
            i += 1
        }
        return out
    }

    /// The bytes as text in `charset` (an IANA name); else UTF-8; else Windows Latin 1; else
    /// ISO Latin 1. Mail labelled ISO Latin 1 is read as Windows Latin 1 first, as browsers
    /// do: Windows mail programs label it so and put curly quotes in it.
    static func string(_ bytes: [UInt8], charset: String?) -> String {
        if let charset {
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cf != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if encoding == .isoLatin1,
                   let s = String(bytes: bytes, encoding: .windowsCP1252) { return s }
                if let s = String(bytes: bytes, encoding: encoding) { return s }
            }
        }
        return fallback(bytes[...])
    }

    /// UTF-8, else Windows Latin 1, else ISO Latin 1 (which reads any bytes).
    private static func fallback(_ bytes: ArraySlice<UInt8>) -> String {
        String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .windowsCP1252)
            ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    /// A header line: 7-bit by the standard, but raw UTF-8 is common.
    private static func headerText(_ line: ArraySlice<UInt8>) -> String { fallback(line) }

    /// "a; b=c; d=\"e;f\"" → ["a", " b=c", " d=\"e;f\""].
    private static func splitParameters(_ value: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false
        for c in value {
            if c == "\"" { quoted.toggle() }
            if c == ";", !quoted {
                out.append(current)
                current = ""
            } else {
                current.append(c)
            }
        }
        out.append(current)
        return out
    }

    /// CRLF and lone CR become LF, so lines split on one byte.
    private static func normalizedLineEnds(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0D {
                out.append(0x0A)
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 1 }
            } else {
                out.append(bytes[i])
            }
            i += 1
        }
        return out
    }
}
