import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// A recording's page on iOS (mockups-ios 3a–3d): the header's chips on more lines when they
/// don't fit, sharing a format as a file, following the sentence being played, and what its
/// "Meer" menu allows.
@MainActor
struct TranscriptPageTests {
    @Test func chipsGoOnTheNextLineWhenTheyDontFit() {
        let sizes = [CGSize(width: 80, height: 20), CGSize(width: 100, height: 20), CGSize(width: 90, height: 24)]
        // All on one line.
        #expect(FlowRow.places(of: sizes, width: 400, spacing: 6) == [
            CGPoint(x: 0, y: 0), CGPoint(x: 86, y: 0), CGPoint(x: 192, y: 0),
        ])
        // The third one doesn't fit after the second.
        #expect(FlowRow.places(of: sizes, width: 250, spacing: 6) == [
            CGPoint(x: 0, y: 0), CGPoint(x: 86, y: 0), CGPoint(x: 0, y: 26),
        ])
        // One wider than the line gets a line of its own, and nothing is lost.
        #expect(FlowRow.places(of: [CGSize(width: 300, height: 20), CGSize(width: 50, height: 20)], width: 200, spacing: 6)
            == [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 26)])
        #expect(FlowRow.places(of: [], width: 200, spacing: 6).isEmpty)
    }

    @Test func aSharedFileIsNamedAfterTheRecording() {
        #expect(ExportedFile.fileName("Stuurgroep 12 jan", extension: "txt") == "Stuurgroep 12 jan.txt")
        #expect(ExportedFile.fileName("Overleg 12/1: planning", extension: "srt") == "Overleg 12-1- planning.srt")
        #expect(ExportedFile.fileName(".verborgen", extension: "md") == "verborgen.md")
        #expect(ExportedFile.fileName("Twee\nregels", extension: "vtt") == "Twee-regels.vtt")
        #expect(ExportedFile.fileName("  ", extension: "json") == "\(String(localized: "Notulist", bundle: .module)).json")
    }

    @Test func aSharedFileIsWrittenWhenItIsShared() throws {
        let transcript = Transcript(schemaVersion: 2, duration: 0, segments: [], speakers: [])
        let first = try ExportedFile(transcript: transcript, format: .markdown, title: "Stuurgroep").write()
        #expect(first.lastPathComponent == "Stuurgroep.\(exportFileExtension(format: .markdown))")
        let expected = exportTranscript(
            transcript: transcript, format: .markdown, title: "Stuurgroep", speakerLabel: AppModel.speakerFallback)
        #expect(try String(contentsOf: first, encoding: .utf8) == expected)
        // Only the last one shared is kept.
        let second = try ExportedFile(transcript: transcript, format: .json, title: "Stuurgroep").write()
        #expect(FileManager.default.fileExists(atPath: second.path))
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(second.deletingLastPathComponent().deletingLastPathComponent() == ExportedFile.folder)
        try? FileManager.default.removeItem(at: ExportedFile.folder)
    }

    @Test func theMiddleOfASentenceIsFollowed() {
        let word = Word(text: "ja", start: 0, end: 1, confidence: 1)
        let paragraph = Paragraph(start: 0, end: 9, speaker: nil, sentences: [
            Sentence(start: 0, end: 1, text: "", words: Array(repeating: word, count: 4), speaker: nil),
            Sentence(start: 1, end: 2, text: "", words: Array(repeating: word, count: 6), speaker: nil),
        ])
        #expect(TranscriptView.middle(of: 0, in: paragraph) == 2)
        #expect(TranscriptView.middle(of: 1, in: paragraph) == 7)
        #expect(TranscriptView.middle(of: 2, in: paragraph) == nil)
    }

    #if os(iOS)
    @Test func aRecordingBeingMadeCantBeDeleted() async throws {
        let screen = RecordScreenTests()
        let model = await screen.model()
        let id = try #require(await model.startRecording())
        #expect(!RecordingActions.canDelete(try #require(model.recording(id)), in: model))
        await model.stopRecording()
        try await screen.fix.waitUntil { model.active == nil }
        #expect(RecordingActions.canDelete(try #require(model.recording(id)), in: model))
    }
    #endif
}
