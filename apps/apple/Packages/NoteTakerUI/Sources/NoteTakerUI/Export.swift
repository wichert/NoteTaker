import SttKit
import SwiftUI
import UniformTypeIdentifiers

/// A transcript in one of the export formats, for `fileExporter`.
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
            Button { choose(.markdown) } label: { Text("Tekst met tijden (Markdown)", bundle: .module) }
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
