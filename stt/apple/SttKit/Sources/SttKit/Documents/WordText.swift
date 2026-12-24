import Foundation

/// A Word file's text: a line per paragraph (`w:p`), table cells and text boxes included.
/// Headers, footers, notes and comments are other parts of the file and are left out.
enum WordText {
    static func plain(_ archive: ZipArchive) throws -> String {
        let relations = archive.entries.filter { $0.name == "_rels/.rels" }.prefix(1)
        let name = try relations.first.flatMap { try mainPart(archive.data(for: $0)) } ?? "word/document.xml"
        guard let document = archive.entries.first(where: { $0.name == name }) else {
            throw ZipArchive.Failure.damaged
        }
        _ = try ZipArchive.totalSize(relations + [document])
        return try ParagraphReader.lines(archive.data(for: document), element: element).joined(separator: "\n")
    }

    /// Word's namespace, as it writes it and as "Strict Open XML" has it.
    private static let namespaces: Set = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
        "http://purl.oclc.org/ooxml/wordprocessingml/main",
    ]

    private static func element(
        _ name: String, _ namespace: String?, _ attributes: [String: String]
    ) -> ParagraphReader.Element {
        // A text box is in the file twice: as a drawing, and for older versions of Word.
        if name == "Fallback", namespace == "http://schemas.openxmlformats.org/markup-compatibility/2006" {
            return .leftOut
        }
        guard let namespace, namespaces.contains(namespace) else { return .other }
        switch name {
        case "p": return .paragraph(takesText: false)
        // Deleted text (`w:delText`) and field codes (`w:instrText`) are elements of their own.
        case "t": return .text
        case "tab", "ptab": return .insert("\t")
        case "br", "cr": return .insert("\n")
        case "noBreakHyphen": return .insert("-")
        // A paragraph's settings have tabs (the stops) and marks for deleted and moved text too.
        case "pPr", "del", "moveFrom", "rt": return .leftOut
        default: return .other
        }
    }

    /// The main part's name, from the package's relations: some programs call it
    /// "word/document2.xml".
    private static func mainPart(_ xml: Data) throws -> String? {
        let reader = RelationReader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        guard parser.parse() else { throw ZipArchive.Failure.damaged }
        return reader.target.map { $0.hasPrefix("/") ? String($0.dropFirst()) : $0 }
    }

    private final class RelationReader: NSObject, XMLParserDelegate {
        var target: String?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            if target == nil, attributes["Type"]?.hasSuffix("/officeDocument") == true { target = attributes["Target"] }
        }
    }
}

/// An OpenDocument text's text: a line per paragraph (`text:p`) and heading (`text:h`), table
/// cells, lists and text boxes included. Headers and footers are in another part of the file;
/// they, notes, comments and deleted text are left out.
enum OpenDocumentText {
    static func plain(_ archive: ZipArchive) throws -> String {
        guard let content = archive.entries.first(where: { $0.name == "content.xml" }) else {
            throw ZipArchive.Failure.damaged
        }
        _ = try ZipArchive.totalSize([content])
        return try ParagraphReader.lines(archive.data(for: content), element: element).joined(separator: "\n")
    }

    private static func element(
        _ name: String, _ namespace: String?, _ attributes: [String: String]
    ) -> ParagraphReader.Element {
        switch namespace {
        case "urn:oasis:names:tc:opendocument:xmlns:text:1.0":
            switch name {
            case "p", "h": return .paragraph(takesText: true)
            case "s":
                let count = attributes.first { $0.key.hasSuffix(":c") }.flatMap { Int($0.value) } ?? 1
                return .insert(String(repeating: " ", count: min(max(count, 1), 100)))
            case "tab": return .insert("\t")
            case "line-break": return .insert("\n")
            // `number` repeats a heading's or list item's number, stuck to its first word.
            case "tracked-changes", "note", "number", "ruby-text", "script": return .leftOut
            // They hold paragraphs. In a text box, the white space between those isn't the text of
            // the paragraph around the box.
            case "list", "list-item", "list-header", "section": return .other
            // Spans, links and fields.
            default: return .text
            }
        case "urn:oasis:names:tc:opendocument:xmlns:office:1.0" where name == "annotation":
            return .leftOut
        // Not text: a picture's title and description, a formula, a picture's own bytes.
        default: return .other
        }
    }
}

/// Collects a line per paragraph from a document's XML, in the order the paragraphs start: a
/// text box's come after the one it hangs on. White space counts as one space, and empty
/// paragraphs are dropped.
final class ParagraphReader: NSObject, XMLParserDelegate {
    /// What an element means for the text.
    enum Element {
        /// A line of its own; `takesText` when its characters are directly in it.
        case paragraph(takesText: Bool)
        /// Its characters are the paragraph's.
        case text
        /// Stands for these characters.
        case insert(String)
        /// Nothing in it is read.
        case leftOut
        /// Its characters are not text, but the elements in it can be.
        case other
    }

    /// - Parameter element: what the element with this name (without prefix), namespace and
    ///   attributes means.
    static func lines(
        _ xml: Data, element: @escaping (String, String?, [String: String]) -> Element
    ) throws -> [String] {
        let reader = ParagraphReader(element: element)
        let parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse() else { throw ZipArchive.Failure.damaged }
        return reader.lines.filter { !$0.allSatisfy(\.isWhitespace) }
    }

    private let element: (String, String?, [String: String]) -> Element
    private var lines: [String] = []
    /// The elements around the reader, except those left out.
    private var open: [(isParagraph: Bool, takesText: Bool)] = []
    /// The lines of the paragraphs around the reader: more than one inside a text box.
    private var paragraphs: [Int] = []
    private var leftOutDepth = 0

    private init(element: @escaping (String, String?, [String: String]) -> Element) {
        self.element = element
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        guard leftOutDepth == 0 else { leftOutDepth += 1; return }
        switch element(name, namespaceURI, attributes) {
        case .paragraph(let takesText):
            paragraphs.append(lines.count)
            lines.append("")
            open.append((true, takesText))
        case .text:
            open.append((false, true))
        case .insert(let text):
            if let line = paragraphs.last { lines[line] += text }
            open.append((false, false))
        case .leftOut:
            leftOutDepth = 1
        case .other:
            open.append((false, false))
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName: String?) {
        guard leftOutDepth == 0 else { leftOutDepth -= 1; return }
        if open.popLast()?.isParagraph == true { paragraphs.removeLast() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard leftOutDepth == 0, open.last?.takesText == true, let line = paragraphs.last else { return }
        for scalar in string.unicodeScalars {
            if !scalar.properties.isWhitespace {
                lines[line].unicodeScalars.append(scalar)
            } else if lines[line].unicodeScalars.last?.properties.isWhitespace == false {
                lines[line].unicodeScalars.append(" ")
            }
        }
    }
}
