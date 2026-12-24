import Foundation
import PDFKit
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// A document that gives no text. The file name is for the person ("Kon notulen.key niet
/// lezen").
public enum DocumentTextError: Error, Equatable, Sendable {
    /// A kind it reads, but this file gave no text: damaged, empty, or a picture without words.
    case unreadable(fileName: String)
    /// A kind it doesn't read (Keynote, Pages, Numbers, anything else).
    case unsupported(fileName: String)
}

/// A meeting's document in, its text out, with a line per heading, bullet or agenda item
/// (ADR 0010 section 3). Everything is read on this Mac and nothing is kept: the text lives
/// in memory while its words are found.
public enum DocumentText {
    /// The kinds "Stukken toevoegen…" offers (pdf, images, docx, odt, rtf, html, pptx, txt, md, eml).
    public static let contentTypes: [UTType] = {
        var types: [UTType] = [.pdf, .png, .jpeg, .heic, .tiff, .gif, .rtf]
        #if os(macOS)
        types += [.rtfd]
        #endif
        types += [.html] + ["docx", "odt", "pptx"].compactMap { UTType(filenameExtension: $0) }
        types += [.plainText] + ["md", "markdown"].compactMap { UTType(filenameExtension: $0, conformingTo: .plainText) }
        types += [.emailMessage] + ["eml"].compactMap { UTType(filenameExtension: $0) }
        var seen = Set<UTType>()
        return types.filter { seen.insert($0).inserted }
    }()

    /// The file's text, with a line per heading, bullet or agenda item. Read on this Mac; nothing is kept.
    /// The caller holds any security-scoped access.
    @concurrent
    public static func read(_ url: URL, language: SpokenLanguage = .nl) async throws -> String {
        let fileName = url.lastPathComponent
        // Read on this Mac: a link dropped from a browser or a mail is not fetched.
        guard url.isFileURL, let kind = Kind(url) else { throw DocumentTextError.unsupported(fileName: fileName) }
        let text: String
        do {
            text = try await read(kind, url, language: language)
        } catch let error as DocumentTextError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DocumentTextError.unreadable(fileName: fileName)
        }
        let lines = capped(normalized(text))
        guard !lines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DocumentTextError.unreadable(fileName: fileName)
        }
        return lines
    }

    /// The most text a document gives, in UTF-8 bytes: far more than its 300 words need, and
    /// little enough for the rules and the language model (a crafted file can hold gigabytes).
    static let maxTextSize = 1 << 20

    /// The text cut at ``maxTextSize``, at the last line break before it.
    static func capped(_ text: String) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxTextSize else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maxTextSize)
        if let newline = utf8[..<end].lastIndex(of: UInt8(ascii: "\n")) { end = newline }
        return String(decoding: utf8[..<end], as: UTF8.self)
    }

    /// What a file is read as.
    enum Kind: Equatable {
        case pdf, image, attributed(NSAttributedString.DocumentType), html, word, openDocument, presentation, text, mail

        init?(_ url: URL) {
            switch url.pathExtension.lowercased() {
            case "pdf": self = .pdf
            case "png", "jpg", "jpeg", "heic", "tiff", "tif", "gif": self = .image
            case "rtf": self = .attributed(.rtf)
            #if os(macOS)
            case "rtfd": self = .attributed(.rtfd)
            #endif
            case "html", "htm": self = .html
            case "docx": self = .word
            case "odt": self = .openDocument
            case "pptx": self = .presentation
            case "txt", "md", "markdown", "text": self = .text
            case "eml": self = .mail
            case "key", "pages", "numbers": return nil
            default:
                // No extension, or one not listed (a picture's ".jpe", a ".log" or ".csv"
                // that the file panel offers as plain text): go by the file's type.
                guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                      let kind = Kind(type) else { return nil }
                self = kind
            }
        }

        private static let wordType = UTType(filenameExtension: "docx")
        private static let openDocumentType = UTType(filenameExtension: "odt")

        /// The kind for a file's type; nil for a type that isn't read.
        init?(_ type: UTType) {
            if type.conforms(to: .pdf) { self = .pdf }
            else if type.conforms(to: .emailMessage) { self = .mail }
            else if type.conforms(to: .html) { self = .html }
            else if type.conforms(to: .rtf) { self = .attributed(.rtf) }
            else if Self.wordType.map(type.conforms) == true { self = .word }
            else if Self.openDocumentType.map(type.conforms) == true { self = .openDocument }
            else if type.conforms(to: .image) { self = .image }
            else if type.conforms(to: .plainText) { self = .text }
            else { return nil }
        }
    }

    private static func read(_ kind: Kind, _ url: URL, language: SpokenLanguage) async throws -> String {
        let fileName = url.lastPathComponent
        switch kind {
        case .pdf:
            guard let document = PDFDocument(url: url) else { throw DocumentTextError.unreadable(fileName: fileName) }
            var pages: [String] = []
            for index in 0..<document.pageCount {
                try Task.checkCancellation()
                guard let page = document.page(at: index) else { continue }
                let text = page.string ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pages.append(text)
                } else if let image = TextRecognition.image(of: page),
                          let text = try? await TextRecognition.text(in: image, language: language) {
                    // A scanned page: no text layer, so read the picture. A page that can't be
                    // read leaves the others.
                    pages.append(text)
                }
            }
            return pages.joined(separator: "\n")
        case .image:
            guard let picture = TextRecognition.image(at: url) else {
                throw DocumentTextError.unreadable(fileName: fileName)
            }
            return try await TextRecognition.text(
                in: picture.image, orientation: picture.orientation, language: language)
        case .attributed(let type):
            return try NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil).string
        case .html:
            return HTMLText.plain(plainText(try Data(contentsOf: url)))
        case .word:
            return try WordText.plain(ZipArchive(data: Data(contentsOf: url)))
        case .openDocument:
            return try OpenDocumentText.plain(ZipArchive(data: Data(contentsOf: url)))
        case .presentation:
            return try PresentationText.plain(ZipArchive(data: Data(contentsOf: url)))
        case .text:
            return plainText(try Data(contentsOf: url))
        case .mail:
            return MailText.plain(try Data(contentsOf: url))
        }
    }

    /// UTF-8, else Windows Latin 1 (what a Windows editor writes: curly quotes, the euro sign),
    /// else ISO Latin 1; without a byte order mark.
    static func plainText(_ data: Data) -> String {
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1) ?? ""
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    /// Every kind of line break as "\n": CR LF, a lone CR, a page break (PDF), and the line and
    /// paragraph separators an RTF document's soft breaks become. Soft hyphens and the marks
    /// that stand for a picture in a document's text are dropped, so they don't cut a word.
    static func normalized(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var afterCR = false
        for scalar in text.unicodeScalars {
            defer { afterCR = scalar == "\r" }
            switch scalar {
            case "\n" where afterCR: continue
            case "\r", "\u{0C}", "\u{2028}", "\u{2029}", "\u{85}": out.append("\n")
            case "\u{AD}", "\u{FFFC}": continue
            default: out.append(scalar)
            }
        }
        return String(out)
    }
}

/// A PowerPoint file's text: its slides in number order, then its notes. A line per
/// paragraph (`a:p`), the text of its runs (`a:t`); each slide ends with an empty line.
enum PresentationText {
    static func plain(_ archive: ZipArchive) throws -> String {
        func numbered(_ prefix: String) -> [ZipArchive.Entry] {
            archive.entries.compactMap { entry -> (Int, ZipArchive.Entry)? in
                guard entry.name.hasPrefix(prefix), entry.name.hasSuffix(".xml"),
                      let n = Int(entry.name.dropFirst(prefix.count).dropLast(4)) else { return nil }
                return (n, entry)
            }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
        }
        let slides = numbered("ppt/slides/slide") + numbered("ppt/notesSlides/notesSlide")
        guard !slides.isEmpty else { throw ZipArchive.Failure.damaged }
        _ = try ZipArchive.totalSize(slides)
        var lines: [String] = []
        for slide in slides {
            lines += try paragraphs(archive.data(for: slide))
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func paragraphs(_ xml: Data) throws -> [String] {
        let reader = DrawingTextReader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        guard parser.parse() else { throw ZipArchive.Failure.damaged }
        return reader.lines
    }

    /// Collects DrawingML text. Fields (`a:fld`, such as a slide number) are left out.
    private final class DrawingTextReader: NSObject, XMLParserDelegate {
        var lines: [String] = []
        private var paragraph = ""
        private var inText = false
        private var fieldDepth = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            switch name {
            case "a:t": inText = true
            case "a:fld": fieldDepth += 1
            case "a:br": paragraph += " "
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            switch name {
            case "a:t": inText = false
            case "a:fld": fieldDepth = max(0, fieldDepth - 1)
            case "a:p":
                let line = paragraph.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !line.isEmpty { lines.append(line) }
                paragraph = ""
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inText, fieldDepth == 0 { paragraph += string }
        }
    }
}
