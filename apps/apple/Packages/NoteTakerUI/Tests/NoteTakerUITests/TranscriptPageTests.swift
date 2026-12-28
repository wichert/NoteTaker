import Foundation
import SttKit
import Testing
import UniformTypeIdentifiers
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

    /// An imported recording in state `state` in a library of its own, and its sound.
    private func recording(_ state: Recording.State, sound ext: String) async throws -> (Recording, URL) {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "geluid.\(ext)")
        try Data("geluid".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = RecordingStore(baseDirectory: folder)
        var recording = try await store.add(copying: file)
        recording.state = state
        recording.title = "Overleg 12/1"
        return (recording, store.audioURL(for: recording))
    }

    @Test func theSoundCanBeExportedOnceItHasAFile() async throws {
        for state in [Recording.State.ready, .importing, .failed] {
            let (recording, url) = try await recording(state, sound: "m4a")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            #expect(await RecordingAudio(recording, at: url)?.url == url)
            // A damaged recording's can be missing.
            #expect(await RecordingAudio(recording, at: url.appendingPathExtension("weg")) == nil)
        }
        // Still being made, or interrupted: whatever is there is not finished.
        let (recording, url) = try await recording(.recording, sound: "m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(await RecordingAudio(recording, at: url) == nil)
    }

    @Test(arguments: [
        ("m4a", UTType.mpeg4Audio, false), ("mp3", .mp3, false), ("wav", .wav, false), ("mp4", .mpeg4Movie, true),
        ("mov", .quickTimeMovie, true), ("caf", .audio, false), ("aiff", .audio, false),
        ("3gp", .movie, true), ("audio", .data, false),
    ])
    func theSoundIsSharedAsItsOwnKindOfFile(ext: String, type: UTType, isVideo: Bool) async throws {
        let (recording, url) = try await recording(.ready, sound: ext)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let audio = try #require(await RecordingAudio(recording, at: url))
        #expect(audio.isVideo == isVideo)
        #expect(ExportedAudio(audio: audio, title: recording.title).sharedType == type)
    }

    @Test func theSharedSoundIsACopyNamedAfterTheRecording() async throws {
        let (recording, url) = try await recording(.ready, sound: "m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let audio = try #require(await RecordingAudio(recording, at: url))
        let shared = try ExportedAudio(audio: audio, title: recording.title).write()
        #expect(shared.lastPathComponent == "Overleg 12-1.m4a")
        #expect(try Data(contentsOf: shared) == Data("geluid".utf8))
        // The recording keeps its own.
        #expect(FileManager.default.fileExists(atPath: url.path))
        try? FileManager.default.removeItem(at: ExportedFile.folder)
    }

    @Test func aLinkedSoundIsSharedAsTheSound() async throws {
        let (recording, url) = try await recording(.ready, sound: "m4a")
        let link = url.deletingLastPathComponent().appending(path: "link.m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let audio = try #require(await RecordingAudio(recording, at: link))
        let shared = try ExportedAudio(audio: audio, title: "Overleg").write()
        #expect(try shared.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
        ExportedFile.removeShared()
    }

    /// Some phones save a voice recording as .mp4: it has no picture, so it isn't called a video.
    @Test func anMP4WithOnlySoundIsNoVideo() async throws {
        let (recording, url) = try await recording(.ready, sound: "mp4")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let m4a = url.deletingLastPathComponent().appending(path: "geluid.m4a")
        try AudioEncoder.encodeAAC(InMemoryAudio([Float](repeating: 0, count: 16_000)), to: m4a)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: m4a)
        #expect(await RecordingAudio(recording, at: url)?.isVideo == false)
    }

    @Test func nothingSharedStaysBehindWhenARecordingIsDeleted() async throws {
        let base = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: base) }
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        let shared = try ExportedFile.newFile("Overleg", extension: "m4a")
        try Data("geluid".utf8).write(to: shared)
        await model.delete(UUID())
        #expect(!FileManager.default.fileExists(atPath: shared.path))
    }

    #if os(macOS)
    /// The save panel only uses a type that is in the list exactly; else it saves as .txt.
    @Test func theSavePanelGetsATypeItKnows() async throws {
        for format in [ExportFormat.text, .markdown, .srt, .webVtt, .json] {
            #expect(ExportedDocument.writableContentTypes.contains(ExportChoice.transcript(format).contentType))
        }
        for ext in ["m4a", "opus", "mov", "audio"] {
            let (recording, url) = try await recording(.ready, sound: ext)
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let choice = ExportChoice.audio(try #require(await RecordingAudio(recording, at: url)))
            #expect(ExportedDocument.writableContentTypes.contains(choice.contentType))
            #expect(choice.fileName("Versie 1.5") == "Versie 1.5.\(ext)")
        }
    }

    @Test func theMacSavesTheSoundAsItIs() async throws {
        let (recording, url) = try await recording(.ready, sound: "m4a")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let choice = ExportChoice.audio(try #require(await RecordingAudio(recording, at: url)))
        // No transcript needed.
        let document = try #require(ExportedDocument(choice, transcript: nil, title: recording.title))
        let saved = url.deletingLastPathComponent().appending(path: "Bewaard.m4a")
        try document.fileWrapper().write(to: saved, originalContentsURL: nil)
        #expect(try Data(contentsOf: saved) == Data("geluid".utf8))
        #expect(ExportedDocument(.transcript(.text), transcript: nil, title: "") == nil)
    }

    @Test func aFailedExportIsSaidButACancelledOneIsNot() {
        let model = AppModel(store: RecordingStore(baseDirectory: .temporaryDirectory.appending(path: UUID().uuidString)), models: .fake)
        model.exportFailed(CocoaError(.userCancelled))
        #expect(model.saveError == nil)
        model.exportFailed(CocoaError(.fileWriteOutOfSpace))
        #expect(model.saveError != nil)
    }
    #endif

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
