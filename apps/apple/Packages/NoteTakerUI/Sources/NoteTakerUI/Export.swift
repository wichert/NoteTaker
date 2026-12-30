import AVFoundation
import SttKit
import SwiftUI
import UniformTypeIdentifiers

/// A recording's sound as it is on disk: `audio.m4a` for one made here, the file as it was
/// imported otherwise (which can be a video).
struct RecordingAudio: Equatable {
    let url: URL
    /// The file has a picture too, and the menu says so.
    let isVideo: Bool

    /// Nil when there is nothing to export: the sound of a recording still being made has no file
    /// yet, and a damaged recording's can be missing.
    init?(_ recording: Recording, at url: URL) async {
        guard recording.state != .recording, FileManager.default.fileExists(atPath: url.path) else { return nil }
        self.url = url
        if Self.contentType(url).conforms(to: .movie) {
            // Some recorders put only sound in an .mp4 or .3gp. A file that can't be looked into
            // goes by its type.
            let pictures = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            isVideo = pictures?.isEmpty != true
        } else {
            isVideo = false
        }
    }

    var contentType: UTType { Self.contentType(url) }

    private static func contentType(_ url: URL) -> UTType { UTType(filenameExtension: url.pathExtension) ?? .data }

    /// The file to read: an import can be a symbolic link, and the sound is what is exported.
    var source: URL { url.resolvingSymlinksInPath() }

    var label: some View {
        Label {
            if isVideo { Text("Video-opname", bundle: .module) } else { Text("Geluidsopname", bundle: .module) }
        } icon: {
            Image(systemName: isVideo ? "film" : "waveform")
        }
    }
}

#if os(macOS)
/// What the export menu offers.
enum ExportChoice: Equatable {
    case transcript(ExportFormat)
    case audio(RecordingAudio)

    /// The type the save panel is given. It must be one of ``ExportedDocument/writableContentTypes``
    /// exactly: for any other, the panel offers them all and saves as the first, `.txt`. Sound can
    /// be any type, so it is `.data`, and its name has the extension.
    var contentType: UTType {
        switch self {
        case .transcript(let format): Self.type(of: format)
        case .audio: .data
        }
    }

    static func type(of format: ExportFormat) -> UTType {
        UTType(filenameExtension: exportFileExtension(format: format)) ?? .plainText
    }

    /// The name the save panel proposes.
    func fileName(_ title: String) -> String {
        switch self {
        case .transcript: title
        case .audio(let audio): ExportedFile.fileName(title, extension: audio.url.pathExtension)
        }
    }
}

/// A transcript in one of the export formats, or a recording's sound, for `fileExporter` (the
/// Mac; iOS shares ``ExportedFile`` and ``ExportedAudio``).
struct ExportedDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    static let writableContentTypes: [UTType] =
        [ExportFormat.text, .markdown, .srt, .webVtt, .json].map(ExportChoice.type) + [.data]

    enum Content: Equatable {
        case text(String)
        case file(URL)
    }
    let content: Content

    /// Nil for a transcript that isn't there.
    init?(_ choice: ExportChoice, transcript: Transcript?, title: String) {
        switch choice {
        case .transcript(let format):
            guard let transcript else { return nil }
            content = .text(exportTranscript(
                transcript: transcript, format: format, title: title, speakerLabel: AppModel.speakerFallback))
        case .audio(let audio):
            content = .file(audio.source)
        }
    }

    init(configuration: ReadConfiguration) throws { content = .text("") }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { try fileWrapper() }

    func fileWrapper() throws -> FileWrapper {
        switch content {
        case .text(let text): FileWrapper(regularFileWithContents: Data(text.utf8))
        // Not read into memory: it can be hours of sound, or a video.
        case .file(let url): try FileWrapper(url: url)
        }
    }
}

struct ExportMenu: View {
    /// Whether the transcript is there to export.
    let hasTranscript: Bool
    let audio: RecordingAudio?
    let choose: (ExportChoice) -> Void

    var body: some View {
        Menu {
            formats.disabled(!hasTranscript)
            if let audio {
                Divider()
                Button { choose(.audio(audio)) } label: { audio.label.labelStyle(.titleOnly) }
            }
        } label: {
            Label { Text("Exporteren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.up") }
        }
        .disabled(!hasTranscript && audio == nil)
        .help(Text("Het verslag of de opname bewaren als bestand", bundle: .module))
    }

    @ViewBuilder private var formats: some View {
        Button { choose(.transcript(.text)) } label: { Text("Tekst", bundle: .module) }
        Button { choose(.transcript(.markdown)) } label: { Text("Tekst (Markdown)", bundle: .module) }
        Divider()
        Button { choose(.transcript(.srt)) } label: { Text("Ondertitels (SRT)", bundle: .module) }
        Button { choose(.transcript(.webVtt)) } label: { Text("Ondertitels (WebVTT)", bundle: .module) }
        Divider()
        Button { choose(.transcript(.json)) } label: { Text("Alle gegevens (JSON)", bundle: .module) }
    }
}
#endif

/// A transcript in one of the export formats as a file to share (iOS, mockups-ios 3c): written
/// only when it is shared (see ``newFile(_:extension:)``).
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

    /// Where the shared files are written. On the Mac, where only the tests do, a folder for each
    /// process: they share the temporary folder, and each empties this one.
    static var folder: URL {
        #if os(macOS)
        let name = "Delen-\(ProcessInfo.processInfo.processIdentifier)"
        #else
        let name = "Delen"
        #endif
        return FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
    }

    /// Writes the file, and returns where.
    func write() throws -> URL {
        let text = exportTranscript(
            transcript: transcript, format: format, title: title, speakerLabel: AppModel.speakerFallback)
        let url = try Self.newFile(title, extension: exportFileExtension(format: format))
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    /// Where to write the next shared file: `<title>.<extension>` in a folder of its own among the
    /// temporary files. The one shared before is removed: only one is ever left there.
    static func newFile(_ title: String, extension ext: String) throws -> URL {
        removeShared()
        let folder = Self.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: fileName(title, extension: ext))
    }

    /// Removes the file shared last. Whoever got it has a copy of their own. Also when a recording
    /// is deleted: its sound must not stay behind.
    static func removeShared() { try? FileManager.default.removeItem(at: folder) }

    /// The title as a file name: no slashes, colons or line breaks, not hidden (a leading dot).
    static func fileName(_ title: String, extension ext: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:").union(.newlines).union(.controlCharacters)
        var name = title.components(separatedBy: unsafe).joined(separator: "-")
        name = name.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        if name.isEmpty { name = String(localized: "Notulist", bundle: .module) }
        return "\(name).\(ext)"
    }
}

/// A recording's sound as a file to share (iOS), named after the recording like ``ExportedFile``.
struct ExportedAudio: Transferable {
    let audio: RecordingAudio
    let title: String

    static var transferRepresentation: some TransferRepresentation {
        // As sound or video, so that an app that takes only those is offered too; the usual types
        // by their own name. The file name keeps the extension.
        FileRepresentation(exportedContentType: .mpeg4Audio) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .mpeg4Audio }
        FileRepresentation(exportedContentType: .mp3) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .mp3 }
        FileRepresentation(exportedContentType: .wav) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .wav }
        FileRepresentation(exportedContentType: .mpeg4Movie) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .mpeg4Movie }
        FileRepresentation(exportedContentType: .quickTimeMovie) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .quickTimeMovie }
        FileRepresentation(exportedContentType: .audio) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .audio }
        FileRepresentation(exportedContentType: .movie) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .movie }
        FileRepresentation(exportedContentType: .data) { file in SentTransferredFile(try file.write()) }
            .exportingCondition { $0.sharedType == .data }
    }

    /// The type it is shared as. `.m4a` is a type of its own (`com.apple.m4a-audio`), a kind of
    /// MPEG-4 audio.
    var sharedType: UTType {
        [.mpeg4Audio, .mp3, .wav, .mpeg4Movie, .quickTimeMovie, .audio, .movie].first { audio.contentType.conforms(to: $0) } ?? .data
    }

    /// Copies the file under the recording's name, and returns where. On the same volume the copy
    /// shares the original's blocks, so it takes no time or space.
    func write() throws -> URL {
        let url = try ExportedFile.newFile(title, extension: audio.url.pathExtension)
        try FileManager.default.copyItem(at: audio.source, to: url)
        return url
    }
}

#if os(iOS)
/// Delen (mockups-ios 3c): the format first, then the system's share sheet says where to (Berichten,
/// Mail, Bewaar in Bestanden…). Nothing leaves unless the person chooses so.
struct ShareMenu: View {
    let transcript: Transcript?
    let audio: RecordingAudio?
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
            if let audio {
                Section {
                    ShareLink(item: ExportedAudio(audio: audio, title: title), preview: SharePreview(title)) {
                        audio.label
                    }
                }
            }
        } label: {
            Label { Text("Exporteren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.up") }
        }
        .disabled(transcript == nil && audio == nil)
        .accessibilityHint(Text("Het verslag of de opname bewaren als bestand", bundle: .module))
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
