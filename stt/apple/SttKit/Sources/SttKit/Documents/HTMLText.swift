import Foundation

/// The text of an HTML page or an e-mail's HTML part, a line per block (D28). A small tag
/// stripper: `NSAttributedString`'s HTML import needs WebKit on the main thread.
enum HTMLText {
    /// Tags that start or end a line.
    static let blockTags: Set<String> = [
        "br", "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section",
        // Blocks that hold text directly, so it doesn't run into the line before or after.
        "blockquote", "pre", "hr", "dt", "dd", "caption", "figcaption", "address",
        "article", "aside", "header", "footer", "main", "nav", "table", "ul", "ol", "dl",
    ]
    /// Tags whose content is not text.
    static let skippedTags: Set<String> = ["script", "style", "head"]
    /// Table cells: kept apart by a space, so their words don't run together.
    static let cellTags: Set<String> = ["td", "th"]

    static func plain(_ html: String) -> String {
        var out = ""
        var i = html.startIndex
        while i < html.endIndex {
            guard html[i] == "<" else {
                let next = html[i...].firstIndex(of: "<") ?? html.endIndex
                out += decodeEntities(String(html[i..<next]).replacing(/\s/, with: " "))
                i = next
                continue
            }
            if html[i...].hasPrefix("<!--") {
                i = html[i...].range(of: "-->")?.upperBound ?? html.endIndex
                continue
            }
            // A tag starts with a letter, "/", "!" or "?"; any other "<" ("3 < 5") is text.
            let after = html.index(after: i)
            guard after < html.endIndex, html[after].isLetter || "/!?".contains(html[after]),
                  let close = html[i...].firstIndex(of: ">") else {
                // A "<" that opens no tag is text.
                out += "<"
                i = html.index(after: i)
                continue
            }
            let inner = html[html.index(after: i)..<close]
            let closing = inner.hasPrefix("/")
            let name = inner.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }.lowercased()
            i = html.index(after: close)
            if skippedTags.contains(name), !closing {
                if !inner.hasSuffix("/"),
                   let end = html[i...].range(of: "</\(name)", options: .caseInsensitive) {
                    i = html[end.upperBound...].firstIndex(of: ">").map(html.index(after:)) ?? html.endIndex
                } else if !inner.hasSuffix("/") {
                    i = html.endIndex
                }
            } else if blockTags.contains(name) {
                out += "\n"
            } else if cellTags.contains(name) {
                out += " "
            }
        }
        return out.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.split(separator: " ").joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// `&amp; &lt; &gt; &quot; &#39; &apos; &nbsp;`, numeric references, the named letters and
    /// signs of Latin 1 (`&eacute;`, `&euml;`) and a few typographic ones (`&euro;`, `&ndash;`,
    /// curly quotes); anything else is left as written.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            guard c == "&", let semi = text[i...].prefix(12).firstIndex(of: ";") else {
                out.append(c)
                i = text.index(after: i)
                continue
            }
            let name = text[text.index(after: i)..<semi]
            if let decoded = entity(String(name)) {
                out += decoded
                i = text.index(after: semi)
            } else {
                out.append(c)
                i = text.index(after: i)
            }
        }
        return out
    }

    private static func entity(_ name: String) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "shy": return ""
        default: break
        }
        if let scalar = named[name] { return String(Character(scalar)) }
        guard name.hasPrefix("#") else { return nil }
        let digits = name.dropFirst()
        let value: UInt32?
        if digits.first == "x" || digits.first == "X" {
            value = UInt32(digits.dropFirst(), radix: 16)
        } else {
            value = UInt32(digits)
        }
        guard let value, let scalar = Unicode.Scalar(value) else { return nil }
        // A non-breaking space is a space here, and a soft hyphen is nothing.
        if scalar == "\u{00A0}" { return " " }
        return scalar == "\u{00AD}" ? "" : String(Character(scalar))
    }

    /// Latin 1's names, U+00A1 to U+00FF in order (`nbsp` and `shy` are handled above), plus a
    /// few typographic ones.
    static let named: [String: Unicode.Scalar] = {
        let latin1 = """
            iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn \
            sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest \
            Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute \
            Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc \
            Uuml Yacute THORN szlig agrave aacute acirc atilde auml aring aelig ccedil egrave eacute \
            ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide \
            oslash ugrave uacute ucirc uuml yacute thorn yuml
            """.split(separator: " ")
        var table: [String: Unicode.Scalar] = [:]
        for (offset, name) in latin1.enumerated() {
            table[String(name)] = Unicode.Scalar(UInt8(0xA1 + offset))
        }
        let typographic: [String: UInt32] = [
            "euro": 0x20AC, "ndash": 0x2013, "mdash": 0x2014, "lsquo": 0x2018, "rsquo": 0x2019,
            "sbquo": 0x201A, "ldquo": 0x201C, "rdquo": 0x201D, "bdquo": 0x201E, "hellip": 0x2026,
            "bull": 0x2022, "trade": 0x2122, "OElig": 0x0152, "oelig": 0x0153,
        ]
        for (name, value) in typographic { table[name] = Unicode.Scalar(value) }
        return table
    }()
}
