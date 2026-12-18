import SttKit
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
/// A transcript in one of the export formats, for `fileExporter` (the Mac; iOS shares
/// ``ExportedFile``).
struct ExportedText: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let text: String

    init(transcript: Transcript, format: ExportFormat, title: String) {
        text = exportTranscript(
            transcript: transcript, format: format, title: title, speakerLabel: AppModel.speakerFallback)
    }

    init(configuration: ReadConfiguration) throws { text = "" }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }

    static func contentType(_ format: ExportFormat) -> UTType {
        UTType(filenameExtension: exportFileExtension(format: format)) ?? .plainText
    }
}

struct ExportMenu: View {
    let enabled: Bool
    let choose: (ExportFormat) -> Void

    var body: some View {
        Menu {
            Button { choose(.text) } label: { Text("Tekst", bundle: .module) }
            Button { choose(.markdown) } label: { Text("Tekst (Markdown)", bundle: .module) }
            Divider()
            Button { choose(.srt) } label: { Text("Ondertitels (SRT)", bundle: .module) }
            Button { choose(.webVtt) } label: { Text("Ondertitels (WebVTT)", bundle: .module) }
            Divider()
            Button { choose(.json) } label: { Text("Alle gegevens (JSON)", bundle: .module) }
        } label: {
            Label { Text("Exporteren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.up") }
        }
        .disabled(!enabled)
        .help(Text("Het verslag bewaren als bestand", bundle: .module))
    }
}
#endif

/// A transcript in one of the export formats as a file to share (iOS, mockups-ios 3c): written
/// only when it is shared, as `<title>.<extension>` in a folder of its own among the temporary
/// files. The one shared before is removed then: only one is ever left there.
struct ExportedFile: Transferable {
    let transcript: Transcript
    let format: ExportFormat
    let title: String

    static var transferRepresentation: some TransferRepresentation {
        // Plain text for the text formats: Markdown, SRT and WebVTT have no type the system
        // knows without the app declaring it. The file name keeps the extension.
        FileRepresentation(exportedContentType: .json) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.format == .json }
        FileRepresentation(exportedContentType: .plainText) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.format != .json }
    }

    /// Where the shared files are written.
    static var folder: URL {
        FileManager.default.temporaryDirectory.appending(path: "Delen", directoryHint: .isDirectory)
    }

    /// Writes the file, and returns where.
    func write() throws -> URL {
        let text = exportTranscript(
            transcript: transcript, format: format, title: title, speakerLabel: AppModel.speakerFallback)
        try? FileManager.default.removeItem(at: Self.folder)
        let folder = Self.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: Self.fileName(title, extension: exportFileExtension(format: format)))
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    /// The title as a file name: no slashes, colons or line breaks, not hidden (a leading dot).
    static func fileName(_ title: String, extension ext: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:").union(.newlines).union(.controlCharacters)
        var name = title.components(separatedBy: unsafe).joined(separator: "-")
        name = name.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        if name.isEmpty { name = String(localized: "Notulist", bundle: .module) }
        return "\(name).\(ext)"
    }
}

#if os(iOS)
/// Delen (mockups-ios 3c): the format first, then the system's share sheet says where to (Berichten,
/// Mail, Bewaar in Bestanden…). The transcript only leaves when the person chooses so.
struct ShareMenu: View {
    let transcript: Transcript?
    let title: String

    var body: some View {
        Menu {
            if let transcript {
                Section {
                    link(transcript, .text) {
                        Label { Text("Tekst", bundle: .module) } icon: { Image(systemName: "doc.text") }
                    }
                    link(transcript, .markdown) {
                        Label { Text("Tekst (Markdown)", bundle: .module) } icon: { Image(systemName: "doc.richtext") }
                    }
                } header: {
                    Text("Delen als", bundle: .module)
                }
                Section {
                    link(transcript, .srt) {
                        Label { Text("Ondertitels (SRT)", bundle: .module) } icon: {
                            Image(systemName: "captions.bubble")
                        }
                    }
                    link(transcript, .webVtt) {
                        Label { Text("Ondertitels (WebVTT)", bundle: .module) } icon: {
                            Image(systemName: "captions.bubble")
                        }
                    }
                }
                Section {
                    link(transcript, .json) {
                        Label { Text("Alle gegevens (JSON)", bundle: .module) } icon: { Image(systemName: "curlybraces") }
                    }
                }
            }
        } label: {
            Label { Text("Exporteren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.up") }
        }
        .disabled(transcript == nil)
        .accessibilityHint(Text("Het verslag bewaren als bestand", bundle: .module))
    }

    private func link(
        _ transcript: Transcript, _ format: ExportFormat, @ViewBuilder label: () -> some View
    ) -> some View {
        ShareLink(
            item: ExportedFile(transcript: transcript, format: format, title: title),
            preview: SharePreview(title), label: label)
    }
}
#endif
