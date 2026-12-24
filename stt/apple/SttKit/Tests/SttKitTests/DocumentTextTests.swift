#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Compression
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SttKit

/// Every input is made in the test, in a temporary folder of its own: there are no fixture
/// files. `DocumentText.read` writes nothing.
struct DocumentTextTests {
    let folder: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitDocuments-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    func file(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: - PDF and pictures

    @Test func aPdfGivesItsTextByLine() async throws {
        let url = try file("agenda.pdf", pdf { context in
            draw(["Agenda stuurgroep Zuidrand", "1. Opening", "2. Planning van de A27"], in: context,
                 size: 18, top: 760)
        })
        let text = try await DocumentText.read(url)
        let found = lines(text)
        for line in ["Agenda stuurgroep Zuidrand", "1. Opening", "2. Planning van de A27"] {
            #expect(found.contains(line), "\(line) in \(found)")
        }
        let folderAfter = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(folderAfter == ["agenda.pdf"])
    }

    @Test func aScannedPdfPageIsRead() async throws {
        // A page that is only a picture: no text layer, so it is recognized.
        let picture = try #require(image(["Stuurgroep Zuidrand"], width: 1700, height: 400, size: 110))
        let url = try file("scan.pdf", pdf { context in
            context.draw(picture, in: CGRect(x: 50, y: 500, width: 510, height: 120))
        })
        let text = try await DocumentText.read(url)
        #expect(text.lowercased().contains("stuurgroep"), "\(text)")
        #expect(text.lowercased().contains("zuidrand"), "\(text)")
    }

    @Test func anImageIsRead() async throws {
        let picture = try #require(image(["Bewonersavond Schonauwen", "Rijkswaterstaat"], width: 1800, height: 500, size: 90))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, picture, nil)
        #expect(CGImageDestinationFinalize(destination))
        let url = try file("bord.png", data as Data)

        let text = try await DocumentText.read(url, language: .nl)
        #expect(text.lowercased().contains("bewonersavond"), "\(text)")
        #expect(text.lowercased().contains("rijkswaterstaat"), "\(text)")
        // Top down: the first line drawn comes first.
        let first = try #require(text.lowercased().range(of: "bewonersavond"))
        let second = try #require(text.lowercased().range(of: "rijkswaterstaat"))
        #expect(first.lowerBound < second.lowerBound)
    }

    @Test func theFastRecognizerReadsDutch() async throws {
        // What a Mac without a Neural Engine falls back to (GitHub's runners use only this).
        let picture = try #require(image(["Bewonersavond Schonauwen", "Rijkswaterstaat"], width: 1800, height: 500, size: 90))
        let text = try await TextRecognition.text(in: picture, orientation: .up, language: .nl, level: .fast)
        #expect(lines(text.lowercased()) == ["bewonersavond schonauwen", "rijkswaterstaat"], "\(text)")
    }

    @Test func aPhotoOnItsSideIsReadTopDown() async throws {
        // A phone stores the picture turned and says how to show it: here the pixels are
        // turned a quarter clockwise, and orientation 8 turns them back.
        let upright = try #require(image(["Bewonersavond Schonauwen", "Rijkswaterstaat"], width: 1800, height: 500, size: 90))
        let context = try #require(CGContext(
            data: nil, width: upright.height, height: upright.width, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(upright.width))
        context.rotate(by: -.pi / 2)
        context.draw(upright, in: CGRect(x: 0, y: 0, width: upright.width, height: upright.height))
        let turned = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, turned, [kCGImagePropertyOrientation: 8] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let url = try file("foto.jpg", data as Data)

        let text = try await DocumentText.read(url).lowercased()
        let first = try #require(text.range(of: "bewonersavond"), "\(text)")
        let second = try #require(text.range(of: "rijkswaterstaat"), "\(text)")
        #expect(first.lowerBound < second.lowerBound, "\(text)")
    }

    // MARK: - Word, OpenDocument, RTF, HTML

    let document = "Overleg Zuidrand\nAanwezig: Marieke van der Steen\nDe AERIUS-berekening is klaar."

    func attributedFile(_ name: String, _ type: NSAttributedString.DocumentType) throws -> URL {
        let string = NSAttributedString(string: document)
        let data = try string.data(
            from: NSRange(location: 0, length: string.length), documentAttributes: [.documentType: type])
        return try file(name, data)
    }

    /// A Word file's main part with this body. The names are the ones Word writes.
    func word(_ body: String, namespace: String = "http://schemas.openxmlformats.org/wordprocessingml/2006/main") -> Data {
        Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <w:document xmlns:w="\(namespace)" xmlns:v="urn:schemas-microsoft-com:vml" \
            xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006" \
            xmlns:wps="http://schemas.microsoft.com/office/word/2010/wordprocessingShape">\
            <w:body>\(body)</w:body></w:document>
            """.utf8)
    }

    func run(_ text: String) -> String { "<w:r><w:t xml:space=\"preserve\">\(text)</w:t></w:r>" }

    /// What a Word file has besides its text, around `body`.
    func docx(_ body: String, deflate: Bool = true) throws -> Data {
        let other = { (tag: String, text: String) in
            Data("""
                <w:\(tag) xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
                <w:p>\(run(text))</w:p></w:\(tag)>
                """.utf8)
        }
        return try zip([
            ("[Content_Types].xml", Data("<Types/>".utf8)),
            ("_rels/.rels", relations(to: "word/document.xml")),
            ("word/header1.xml", other("hdr", "Koptekst")),
            ("word/footnotes.xml", other("footnotes", "Voetnoot")),
            ("word/comments.xml", other("comments", "Opmerking")),
            ("word/document.xml", word(body)),
        ], deflate: deflate)
    }

    func relations(to target: String) -> Data {
        let types = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        return Data("""
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
            <Relationship Id="rId2" Type="\(types)/extended-properties" Target="docProps/app.xml"/>\
            <Relationship Id="rId1" Type="\(types)/officeDocument" Target="\(target)"/></Relationships>
            """.utf8)
    }

    @Test(arguments: [false, true])
    func aWordFileGivesALinePerParagraph(deflated: Bool) async throws {
        let body = """
            <w:p><w:pPr><w:pStyle w:val="Kop1"/><w:tabs><w:tab w:val="left" w:pos="720"/></w:tabs></w:pPr>\
            \(run("Overleg Zuid"))\(run("rand"))</w:p><w:p/>
            <w:p>\(run("Aanwezig:"))<w:r><w:tab/></w:r>\(run("Marieke van der Steen"))<w:r><w:br/></w:r>\(run("Jan &amp; Piet"))</w:p>
            <w:p>\(run("De AERIUS"))<w:r><w:noBreakHyphen/></w:r>\(run("bereke"))<w:r><w:softHyphen/></w:r>\(run("ning is klaar."))</w:p>
            <w:p>
              <w:r><w:t>Zie </w:t></w:r>
              <w:hyperlink w:anchor="a">\(run("de offerte"))</w:hyperlink>
            </w:p>
            <w:tbl><w:tr><w:tc><w:p>\(run("Bakker"))</w:p></w:tc><w:tc><w:p>\(run("RIVM"))</w:p></w:tc></w:tr></w:tbl>
            """
        let url = try file("notulen.docx", docx(body, deflate: deflated))
        #expect(lines(try await DocumentText.read(url)) == [
            "Overleg Zuidrand", "Aanwezig:\tMarieke van der Steen", "Jan & Piet", "De AERIUS-berekening is klaar.",
            "Zie de offerte", "Bakker", "RIVM",
        ])
    }

    @Test func aWordFileLeavesOutWhatIsNotItsText() async throws {
        // Deleted and moved text and field codes; what a field shows stays.
        let body = """
            <w:p><w:pPr><w:rPr><w:del w:id="1"/></w:rPr></w:pPr>\(run("Besluit "))\
            <w:del w:id="2"><w:r><w:delText>vervallen</w:delText><w:tab/><w:t>ook weg</w:t></w:r></w:del>\
            <w:ins w:id="3">\(run("akkoord"))</w:ins><w:moveFrom w:id="4">\(run("verplaatst"))</w:moveFrom></w:p>
            <w:p>\(run("Pagina "))<w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText> PAGE </w:instrText></w:r>\
            <w:r><w:fldChar w:fldCharType="separate"/></w:r>\(run("7"))<w:r><w:fldChar w:fldCharType="end"/></w:r></w:p>
            """
        let url = try file("wijzigingen.docx", docx(body))
        #expect(lines(try await DocumentText.read(url)) == ["Besluit akkoord", "Pagina 7"])
    }

    @Test func aTextBoxInAWordFileIsReadOnce() async throws {
        // In the file twice, inside the paragraph it hangs on, here in the middle of a word.
        let box = "<w:txbxContent><w:p>\(run("Bewonersavond"))</w:p><w:p>\(run("Schonauwen"))</w:p></w:txbxContent>"
        let body = """
            <w:p>\(run("Zuid"))<w:r><mc:AlternateContent>\
            <mc:Choice Requires="wps"><w:drawing><wps:txbx>\(box)</wps:txbx></w:drawing></mc:Choice>\
            <mc:Fallback><w:pict><v:textbox>\(box)</v:textbox></w:pict></mc:Fallback>\
            </mc:AlternateContent></w:r>\(run("rand"))</w:p><w:p>\(run("Rondvraag"))</w:p>
            """
        let url = try file("tekstvak.docx", docx(body))
        #expect(lines(try await DocumentText.read(url)) == ["Zuidrand", "Bewonersavond", "Schonauwen", "Rondvraag"])
    }

    @Test func aWordFileWithItsTextElsewhereIsRead() async throws {
        // Another name for the main part, another prefix, and Word's "Strict Open XML".
        let strict = word("<w:p>\(run("Overleg Zuidrand"))</w:p>", namespace: "http://purl.oclc.org/ooxml/wordprocessingml/main")
        let renamed = String(decoding: strict, as: UTF8.self)
            .replacingOccurrences(of: "<w:", with: "<x:").replacingOccurrences(of: "</w:", with: "</x:")
            .replacingOccurrences(of: "xmlns:w=", with: "xmlns:x=")
        for target in ["word/document2.xml", "/word/document2.xml"] {
            let url = try file("online.docx", zip(
                [("_rels/.rels", relations(to: target)), ("word/document2.xml", Data(renamed.utf8))], deflate: true))
            #expect(try await DocumentText.read(url) == "Overleg Zuidrand", "\(target)")
        }
        let bare = try file("kaal.docx", zip([("word/document.xml", strict)], deflate: true))
        #expect(try await DocumentText.read(bare) == "Overleg Zuidrand")
    }

    func odt(_ body: String, deflate: Bool = true) throws -> Data {
        let namespaces = ["office", "text", "table", "drawing", "svg-compatible"].map {
            "xmlns:\($0)=\"urn:oasis:names:tc:opendocument:xmlns:\($0):1.0\""
        }.joined(separator: " ")
        let part = { (tag: String, content: String) in
            Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><office:\(tag) \(namespaces) xmlns:dc=\"http://purl.org/dc/elements/1.1/\">\(content)</office:\(tag)>".utf8)
        }
        return try zip([
            ("mimetype", Data("application/vnd.oasis.opendocument.text".utf8)),
            ("styles.xml", part("document-styles", "<text:p>Koptekst</text:p>")),
            ("content.xml", part("document-content", "<office:body><office:text>\(body)</office:text></office:body>")),
        ], deflate: deflate)
    }

    @Test(arguments: [false, true])
    func anOpenDocumentFileGivesALinePerParagraph(deflated: Bool) async throws {
        let body = """
            <text:h text:outline-level="1"><text:number>1.</text:number>Overleg Zuidrand</text:h><text:p/>
            <text:p>Aanwezig:<text:tab/>Marieke<text:s text:c="2"/>van<text:s/>der
              Steen<text:line-break/>Jan &amp; Piet</text:p>
            <text:p>De <text:span>AERIUS<text:span>-bereke\u{AD}ning</text:span></text:span> in <text:a>de offerte</text:a></text:p>
            <text:list><text:list-item><text:p>Opening</text:p>
            <text:list><text:list-item><text:p>Mededelingen</text:p></text:list-item></text:list></text:list-item></text:list>
            <table:table><table:table-row><table:table-cell><text:p>Bakker</text:p></table:table-cell>\
            <table:table-cell><text:p>RIVM</text:p></table:table-cell></table:table-row></table:table>
            """
        let url = try file("notulen.odt", odt(body, deflate: deflated))
        #expect(lines(try await DocumentText.read(url)) == [
            "Overleg Zuidrand", "Aanwezig:\tMarieke  van der Steen", "Jan & Piet", "De AERIUS-berekening in de offerte",
            "Opening", "Mededelingen", "Bakker", "RIVM",
        ])
    }

    @Test func anOpenDocumentFileLeavesOutWhatIsNotItsText() async throws {
        let body = """
            <text:tracked-changes><text:changed-region><text:deletion><office:change-info><dc:creator>Piet</dc:creator>\
            </office:change-info><text:p>vervallen</text:p></text:deletion></text:changed-region></text:tracked-changes>\
            <text:p>Besluit<office:annotation><dc:creator>Piet</dc:creator><text:p>Opmerking</text:p></office:annotation>\
            <text:note><text:note-citation>1</text:note-citation><text:note-body><text:p>Voetnoot</text:p></text:note-body></text:note>\
             akkoord</text:p>\
            <text:p>Zuid<drawing:frame><drawing:text-box><text:p>Bewonersavond</text:p></drawing:text-box>\
            <svg-compatible:title>Logo</svg-compatible:title></drawing:frame>rand</text:p>
            """
        let url = try file("wijzigingen.odt", odt(body))
        #expect(lines(try await DocumentText.read(url)) == ["Besluit akkoord", "Zuidrand", "Bewonersavond"])
    }

    @Test func aListInATextBoxDoesNotSplitTheWordAroundIt() async throws {
        // The lines between the list's elements, in a file written with indentation.
        let body = """
            <text:p>Zuid<drawing:frame><drawing:text-box><text:section>
              <text:list>
                <text:list-header>
                  <text:p>Agenda</text:p>
                </text:list-header>
                <text:list-item>
                  <text:p>Opening</text:p>
                </text:list-item>
              </text:list>
            </text:section></drawing:text-box></drawing:frame>rand</text:p>
            """
        let url = try file("lijst.odt", odt(body))
        #expect(lines(try await DocumentText.read(url)) == ["Zuidrand", "Agenda", "Opening"])
    }

    #if os(macOS)
    /// Files another program wrote, and its own reading of them.
    @Test(arguments: [
        ("notulen.docx", NSAttributedString.DocumentType.officeOpenXML), ("notulen.odt", .openDocument),
    ])
    func aFileFromAppKitIsReadAsAppKitReadsIt(name: String, type: NSAttributedString.DocumentType) async throws {
        let url = try attributedFile(name, type)
        let appKit = try NSAttributedString(url: url, options: [.documentType: type], documentAttributes: nil).string
        let found = lines(try await DocumentText.read(url))
        #expect(found == document.components(separatedBy: "\n"))
        #expect(found == lines(appKit).filter { !$0.isEmpty })
    }
    #endif

    @Test func rtfAndHtmlAreRead() async throws {
        let rtf = try attributedFile("notulen.rtf", .rtf)
        #expect(lines(try await DocumentText.read(rtf)).contains("Aanwezig: Marieke van der Steen"))

        let html = """
            <!DOCTYPE html><html><head><title>Niet dit</title><style>p { color: red }</style></head>
            <body><h1>Agenda   stuurgroep
              Zuidrand</h1><!-- <p>ook niet dit</p> -->
            <script>var x = "<p>en dit niet</p>";</script>
            <ul><li>Opening &amp; mededelingen</li><li>Ernst&nbsp;&amp;&nbsp;Young &#8211; offerte</li>
            <li>Caf&eacute; &lt;Het Hoekje&gt; &#x2192; &quot;borrel&quot; &#39;s avonds</li></ul>
            <p>Bijlage:<br>tekening<b>en</b></p><table><tr><td>Jan</td><td>Bakker</td></tr></table>
            Vooraf<blockquote>Financi&euml;le paragraaf &ndash; 3 < 5</blockquote>Na&shy;afloop
            </body></html>
            """
        let url = try file("agenda.html", Data(html.utf8))
        let found = lines(try await DocumentText.read(url))
        #expect(found == [
            "Agenda stuurgroep Zuidrand",
            "Opening & mededelingen",
            "Ernst & Young – offerte",
            "Café <Het Hoekje> → \"borrel\" 's avonds",
            "Bijlage:",
            "tekeningen",
            "Jan Bakker",
            "Vooraf",
            "Financiële paragraaf – 3 < 5",
            "Naafloop",
        ])
        #expect(HTMLText.named["iexcl"] == "\u{A1}")
        #expect(HTMLText.named["yuml"] == "\u{FF}")
        #expect(HTMLText.plain("&onbekend; a <b") == "&onbekend; a <b")
    }

    // MARK: - PowerPoint

    func slide(_ paragraphs: [String], number: Int? = nil) -> Data {
        let body = paragraphs.map { p in
            "<a:p><a:r><a:rPr lang=\"nl-NL\"/><a:t>\(p)</a:t></a:r></a:p>"
        }.joined()
        let field = number.map { "<a:p><a:fld id=\"{1}\" type=\"slidenum\"><a:t>\($0)</a:t></a:fld></a:p>" } ?? ""
        return Data("""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
            xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">\
            <p:cSld><p:spTree><p:sp><p:txBody>\(body)\(field)</p:txBody></p:sp></p:spTree></p:cSld></p:sld>
            """.utf8)
    }

    var presentation: [(String, Data)] {
        [
            ("[Content_Types].xml", Data("<Types/>".utf8)),
            ("ppt/slides/slide10.xml", slide(["Vervolg", "Planning 2026"])),
            ("ppt/slides/slide1.xml", slide(["Stuurgroep Zuidrand", "Aansluiting A27"])),
            ("ppt/slides/slide2.xml", slide(["Stikstof", "AERIUS-berekening door het RIVM"], number: 2)),
            ("ppt/notesSlides/notesSlide1.xml", slide(["Marieke van der Steen opent"], number: 1)),
            ("ppt/slides/_rels/slide1.xml.rels", Data("<Relationships/>".utf8)),
        ]
    }

    @Test(arguments: [false, true])
    func aPresentationGivesItsSlidesAndNotes(deflated: Bool) async throws {
        let url = try file("stuurgroep.pptx", zip(presentation, deflate: deflated))
        let text = try await DocumentText.read(url)
        #expect(lines(text) == [
            "Stuurgroep Zuidrand", "Aansluiting A27", "",
            "Stikstof", "AERIUS-berekening door het RIVM", "",
            "Vervolg", "Planning 2026", "",
            "Marieke van der Steen opent", "",
        ])
    }

    // MARK: - E-mail

    @Test func anEmailGivesItsSubjectNamesAndBody() async throws {
        let mail = """
            Received: from mail.example.nl
            From: =?ISO-8859-1?Q?Ren=E9e_de_Vries?= <renee@example.nl>
            To: "Steen, Marieke van der" <m.vandersteen@example.nl>,
             jan.bakker@example.nl
            Cc: Pieter de Wit <pieter@example.nl>
            Subject: =?UTF-8?Q?Stuurgroep_Zuidrand_=E2=80=93?=
             =?UTF-8?B?IGFnZW5kYQ==?=
            MIME-Version: 1.0
            Content-Type: multipart/mixed; boundary="buiten"

            Dit is een bericht in MIME.
            --buiten
            Content-Type: multipart/alternative; boundary=binnen

            --binnen
            Content-Type: text/plain; charset="utf-8"
            Content-Transfer-Encoding: quoted-printable

            Beste allen,

            De AERIUS-bereken=
            ing is klaar. Caf=C3=A9 om 17 uur.
            --binnen
            Content-Type: text/html; charset=utf-8

            <p>Niet deze</p>
            --binnen--
            --buiten
            Content-Type: text/plain; name="bijlage.txt"
            Content-Disposition: attachment; filename="bijlage.txt"

            Een bijlage.
            --buiten--
            """.replacingOccurrences(of: "\n", with: "\r\n")
        let url = try file("uitnodiging.eml", Data(mail.utf8))
        let found = lines(try await DocumentText.read(url))
        #expect(found == [
            "Stuurgroep Zuidrand – agenda",
            "Renée de Vries",
            "Steen, Marieke van der",
            "jan.bakker",
            "Pieter de Wit",
            "Beste allen,",
            "",
            "De AERIUS-berekening is klaar. Café om 17 uur.",
        ])
    }

    @Test func anEmailWithOnlyHtmlGivesItsText() async throws {
        let mail = """
            From: info@example.nl
            Subject: Bewonersavond
            Content-Type: text/html; charset=iso-8859-1
            Content-Transfer-Encoding: base64

            \(Data("<p>Bewonersavond in Schonauwen</p><p>Caf\u{E9}</p>".data(using: .isoLatin1)!).base64EncodedString())
            """
        let url = try file("avond.eml", Data(mail.utf8))
        #expect(lines(try await DocumentText.read(url)) == ["Bewonersavond", "info", "Bewonersavond in Schonauwen", "Café"])
    }

    @Test func mailNestedTooDeepIsNotRead() async throws {
        func nested(_ depth: Int) -> String {
            var mail = "From: info@example.nl\nSubject: Diep\n"
            for level in 0..<depth {
                mail += "Content-Type: multipart/mixed; boundary=b\(level)\n\n--b\(level)\n"
            }
            return mail + "Content-Type: text/plain\n\nBewonersavond in Schonauwen\n"
        }
        let shallow = try file("ondiep.eml", Data(nested(3).utf8))
        #expect(lines(try await DocumentText.read(shallow)).contains("Bewonersavond in Schonauwen"))
        // Thousands of levels: no body, and no crash.
        let deep = try file("diep.eml", Data(nested(10_000).utf8))
        #expect(!lines(try await DocumentText.read(deep)).contains("Bewonersavond in Schonauwen"))
    }

    @Test func mailLabelledLatin1IsReadAsWindowsLatin1() {
        // Windows mail programs write curly quotes (0x92) and call it ISO Latin 1.
        #expect(MailText.string([0x92, 0x73, 0x20, 0x80, 5], charset: "iso-8859-1") == "\u{2019}s \u{20AC}\u{05}")
        #expect(MailText.string([0x41, 0x81], charset: "iso-8859-1") == "A\u{81}")
        #expect(MailText.string(Array("Café".utf8), charset: "us-ascii") == "Café")
    }

    // MARK: - Text, and what is not read

    @Test func plainTextIsReadAsUtf8OrLatin1() async throws {
        let utf8 = try file("notities.md", Data("\u{FEFF}# Overleg\r\n- Café Zuidrand\r\n".utf8))
        #expect(lines(try await DocumentText.read(utf8)) == ["# Overleg", "- Café Zuidrand", ""])
        let latin1 = try file("notities.txt", "Caf\u{E9}".data(using: .isoLatin1)!)
        #expect(try await DocumentText.read(latin1) == "Café")
        // What a Windows editor writes: a curly apostrophe is 0x92, not a control character.
        let windows = try file("brief.txt", Data([0x92, 0x73, 0x2D, 0x48, 0x65, 0x72, 0x74, 0x6F, 0x67, 0x65, 0x6E, 0x62, 0x6F, 0x73, 0x63, 0x68]))
        #expect(try await DocumentText.read(windows) == "\u{2019}s-Hertogenbosch")
        // 0x81 has no Windows character: ISO Latin 1 still reads it.
        let odd = try file("vreemd.txt", Data([0x41, 0x81]))
        #expect(try await DocumentText.read(odd) == "A\u{81}")
        // Soft hyphens and picture marks don't cut a word.
        let marks = try file("tekens.txt", Data("Zuid\u{AD}rand\u{FFFC}\n".utf8))
        #expect(try await DocumentText.read(marks) == "Zuidrand\n")
    }

    @Test func aFileIsReadByItsTypeWhenItsExtensionIsNotListed() async throws {
        // The file panel offers these as plain text or as a picture.
        let log = try file("verslag.log", Data("Stuurgroep Zuidrand".utf8))
        #expect(try await DocumentText.read(log) == "Stuurgroep Zuidrand")
        let csv = try file("deelnemers.csv", Data("Naam;Organisatie\nJan Bakker;RIVM".utf8))
        #expect(lines(try await DocumentText.read(csv)) == ["Naam;Organisatie", "Jan Bakker;RIVM"])
        for ext in ["log", "csv", "swift"] {
            let type = try #require(UTType(filenameExtension: ext))
            #expect(DocumentText.Kind(type) == .text, "\(ext)")
        }
        #expect(DocumentText.Kind(try #require(UTType(filenameExtension: "jpe"))) == .image)
        #expect(DocumentText.Kind(try #require(UTType(filenameExtension: "docx"))) == .word)
        #expect(DocumentText.Kind(try #require(UTType(filenameExtension: "odt"))) == .openDocument)
        #expect(DocumentText.Kind(.zip) == nil)
        #expect(DocumentText.Kind(.json) == nil)
    }

    @Test func aKeynoteFileIsNamedAsUnsupported() async throws {
        for name in ["notulen.key", "begroting.numbers", "brief.pages", "archief.zip"] {
            let url = try file(name, Data("PK".utf8))
            await #expect(throws: DocumentTextError.unsupported(fileName: name)) {
                try await DocumentText.read(url)
            }
        }
        let keynote = try #require(UTType(filenameExtension: "key"))
        #expect(!DocumentText.contentTypes.contains { keynote.conforms(to: $0) })
        for ext in ["pdf", "png", "jpg", "heic", "rtf", "html", "docx", "odt", "pptx", "txt", "md", "eml"] {
            let type = try #require(UTType(filenameExtension: ext))
            #expect(DocumentText.contentTypes.contains { type.conforms(to: $0) }, "\(ext)")
        }
    }

    @Test func aBrokenFileIsNamedAsUnreadable() async throws {
        var encrypted = try zip(presentation, deflate: false)
        // Set the "encrypted" flag of the first central directory entry.
        let central = try #require(encrypted.range(of: Data([0x50, 0x4b, 0x01, 0x02])))
        encrypted[central.lowerBound + 8] |= 1
        let cases: [(String, Data)] = [
            ("kapot.pdf", Data("%PDF-1.7 niet echt".utf8)),
            ("kapot.pptx", Data("geen zip".utf8)),
            ("versleuteld.pptx", encrypted),
            ("leeg.pptx", try zip([("[Content_Types].xml", Data("<Types/>".utf8))], deflate: false)),
            ("kapot.docx", Data("geen zip".utf8)),
            ("halverwege.docx", try zip([("word/document.xml", word("<w:p>\(run("Zuidrand"))").dropLast(9))], deflate: true)),
            ("zonder.docx", try zip([("_rels/.rels", relations(to: "word/weg.xml"))], deflate: true)),
            ("leeg.docx", try docx("<w:p/>")),
            ("kapot.odt", Data("geen zip".utf8)),
            ("zonder.odt", try zip([("mimetype", Data("application/vnd.oasis.opendocument.text".utf8))], deflate: false)),
            // With a password, LibreOffice encrypts each part by itself.
            ("versleuteld.odt", try zip([("content.xml", Data([0x9C, 0x01, 0xFE, 0x3C, 0x00]))], deflate: false)),
            ("leeg.odt", try odt("<text:p/>")),
            ("kapot.png", Data("geen plaatje".utf8)),
            ("leeg.txt", Data(" \n\n ".utf8)),
            ("leeg.html", Data("<html><script>x</script></html>".utf8)),
        ]
        for (name, data) in cases {
            let url = try file(name, data)
            await #expect(throws: DocumentTextError.unreadable(fileName: name)) {
                try await DocumentText.read(url)
            }
        }
        await #expect(throws: DocumentTextError.unreadable(fileName: "weg.txt")) {
            try await DocumentText.read(folder.appendingPathComponent("weg.txt"))
        }
    }

    @Test func aLinkIsNotFetched() async throws {
        for link in ["https://example.invalid/agenda.pdf", "https://example.invalid/notulen.txt"] {
            let url = try #require(URL(string: link))
            await #expect(throws: DocumentTextError.unsupported(fileName: url.lastPathComponent)) {
                try await DocumentText.read(url)
            }
        }
    }

    @Test func aDocumentGivesAtMostSoMuchText() {
        let line = String(repeating: "Zuidrand ", count: 99) + "Zuidrand\n"
        let text = String(repeating: line, count: DocumentText.maxTextSize / line.utf8.count + 10)
        let capped = DocumentText.capped(text)
        #expect(capped.utf8.count <= DocumentText.maxTextSize)
        #expect(capped.hasPrefix(line) && capped.hasSuffix("Zuidrand"))
        #expect(DocumentText.capped("Zuidrand\nA27") == "Zuidrand\nA27")
    }

    @Test func aZipThatInflatesTooMuchIsRefused() throws {
        let slide = { (n: Int, size: Int) in
            ZipArchive.Entry(
                name: "ppt/slides/slide\(n).xml", method: 8, compressedSize: 1000, uncompressedSize: size,
                localHeaderOffset: 0)
        }
        #expect(try ZipArchive.totalSize([slide(1, 1 << 20), slide(2, 1 << 20)]) == 2 << 20)
        let many = (1...5).map { slide($0, ZipArchive.maxEntrySize) }
        #expect(throws: ZipArchive.Failure.tooLarge) { try ZipArchive.totalSize(many) }
    }

    @Test func aZipWithZip64IsRefused() throws {
        var data = try zip(presentation, deflate: true)
        // The entry count in the end of central directory record: 0xFFFF means zip64.
        let end = try #require(data.range(of: Data([0x50, 0x4b, 0x05, 0x06]), options: .backwards))
        data[end.lowerBound + 10] = 0xFF
        data[end.lowerBound + 11] = 0xFF
        #expect(throws: ZipArchive.Failure.zip64) { try ZipArchive(data: data) }
    }

    // MARK: - Making inputs

    /// One A4 page, drawn by `content`.
    func pdf(_ content: (CGContext) -> Void) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        content(context)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    func draw(_ lines: [String], in context: CGContext, size: CGFloat, top: CGFloat, left: CGFloat = 50) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        for (i, text) in lines.enumerated() {
            let string = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(string)
            context.textPosition = CGPoint(x: left, y: top - CGFloat(i) * size * 1.8)
            CTLineDraw(line, context)
        }
    }

    /// Black text on white, a line each.
    func image(_ lines: [String], width: Int, height: Int, size: CGFloat) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw(lines, in: context, size: size, top: CGFloat(height) - size * 1.4, left: size / 2)
        return context.makeImage()
    }

    /// A zip file with these entries, stored or deflated (raw DEFLATE, as zip has it). The CRCs
    /// are left 0: the reader doesn't check them.
    func zip(_ entries: [(String, Data)], deflate: Bool) throws -> Data {
        var out = Data()
        var central = Data()
        func u16(_ v: Int, _ d: inout Data) { d.append(contentsOf: [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)]) }
        func u32(_ v: Int, _ d: inout Data) { u16(v & 0xFFFF, &d); u16(v >> 16 & 0xFFFF, &d) }
        for (name, raw) in entries {
            var stored = raw
            var method = 0
            if deflate, !raw.isEmpty {
                let capacity = raw.count + 1024
                var buffer = [UInt8](repeating: 0, count: capacity)
                let n = raw.withUnsafeBytes { src in
                    compression_encode_buffer(&buffer, capacity, src.bindMemory(to: UInt8.self).baseAddress!,
                                              raw.count, nil, COMPRESSION_ZLIB)
                }
                try #require(n > 0)
                stored = Data(buffer[..<n])
                method = 8
            }
            let offset = out.count
            let nameBytes = Data(name.utf8)
            u32(0x0403_4b50, &out); u16(20, &out); u16(0x800, &out); u16(method, &out); u16(0, &out); u16(0, &out)
            u32(0, &out); u32(stored.count, &out); u32(raw.count, &out); u16(nameBytes.count, &out)
            // An extra field, so the reader has to skip it.
            u16(4, &out); out.append(nameBytes); out.append(contentsOf: [0xCA, 0xFE, 0, 0]); out.append(stored)

            u32(0x0201_4b50, &central); u16(20, &central); u16(20, &central); u16(0x800, &central)
            u16(method, &central); u16(0, &central); u16(0, &central); u32(0, &central)
            u32(stored.count, &central); u32(raw.count, &central); u16(nameBytes.count, &central)
            u16(0, &central); u16(0, &central); u16(0, &central); u16(0, &central); u32(0, &central)
            u32(offset, &central); central.append(nameBytes)
        }
        let centralOffset = out.count
        out.append(central)
        u32(0x0605_4b50, &out); u16(0, &out); u16(0, &out); u16(entries.count, &out); u16(entries.count, &out)
        u32(central.count, &out); u32(centralOffset, &out); u16(0, &out)
        return out
    }
}
