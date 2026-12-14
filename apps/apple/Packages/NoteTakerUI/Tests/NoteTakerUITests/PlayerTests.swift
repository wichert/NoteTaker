import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Listening to a suggestion's words (PlayerModel.listen): the button plays and stops them, and
/// only one snippet plays at a time.
@MainActor
struct PlayerTests {
    let fix = FixTests()

    func player() throws -> PlayerModel {
        PlayerModel(url: try fix.wav(), duration: 12)
    }

    let first = PlayerModel.Snippet(id: 1, words: 2..<4, start: 3, end: 4)
    let second = PlayerModel.Snippet(id: 2, words: 7..<8, start: 8, end: 8.5)

    @Test func aSnippetPlaysAndASecondClickStopsIt() throws {
        let player = try player()
        player.listen(to: first)
        #expect(player.snippet == first)
        #expect(player.isPlaying(1))
        #expect(!player.isPlaying(2))
        #expect(player.isPlaying)
        // With a second before it.
        #expect(player.time == 2)

        player.listen(to: first)
        #expect(player.snippet == nil)
        #expect(!player.isPlaying(1))
        #expect(!player.isPlaying)
    }

    @Test func anotherSnippetStopsTheFirst() throws {
        let player = try player()
        player.listen(to: first)
        player.listen(to: second)
        #expect(player.snippet == second)
        #expect(!player.isPlaying(1))
        #expect(player.isPlaying(2))
        #expect(player.isPlaying)
        #expect(player.time == 7)
    }

    @Test func aSnippetEndsByItself() throws {
        let player = try player()
        player.listen(to: first)
        player.snippetEnded()
        #expect(player.snippet == nil)
        #expect(!player.isPlaying)
        // Playing on after it is not a snippet.
        player.toggle()
        #expect(player.isPlaying)
        player.snippetEnded()
        #expect(player.isPlaying)
    }

    @Test func otherPlaybackEndsTheSnippet() throws {
        let player = try player()
        player.listen(to: first)
        player.toggle()
        #expect(player.snippet == nil)
        #expect(!player.isPlaying)

        player.listen(to: first)
        player.play(from: 9)
        #expect(player.snippet == nil)
        #expect(player.isPlaying)

        player.listen(to: second)
        player.seek(to: 0)
        #expect(player.snippet == nil)

        player.listen(to: second)
        player.pause()
        #expect(player.snippet == nil)
        #expect(!player.isPlaying)
    }

    @Test func aSnippetIsASuggestionsWords() {
        let suggestion = Suggestion(
            id: 5, first: 10, count: 3, oldText: "van de maar", newText: "van de maart", start: 4.5, end: 5.25,
            before: "", after: "", kind: .model)
        let snippet = PlayerModel.Snippet(suggestion)
        #expect(snippet == PlayerModel.Snippet(id: 5, words: 10..<13, start: 4.5, end: 5.25))
    }

    @Test func aParagraphHighlightsItsPartOfTheSnippet() {
        // Paragraph with words 10..<20.
        #expect(TranscriptView.part(of: 12..<14, first: 10, count: 10) == 2..<4)
        #expect(TranscriptView.part(of: 8..<12, first: 10, count: 10) == 0..<2)
        #expect(TranscriptView.part(of: 18..<25, first: 10, count: 10) == 8..<10)
        #expect(TranscriptView.part(of: 2..<4, first: 10, count: 10) == nil)
        #expect(TranscriptView.part(of: 20..<22, first: 10, count: 10) == nil)
        #expect(TranscriptView.part(of: 30..<32, first: 10, count: 10) == nil)
    }

    @Test func theSnippetsParagraphIsScrolledIntoView() {
        #expect(TranscriptView.anchor(3, of: 10) > 0.45 && TranscriptView.anchor(3, of: 10) < 0.5)
        #expect(TranscriptView.anchor(0, of: 300) == 0)
        #expect(TranscriptView.anchor(150, of: 300) == 0.5)
        #expect(TranscriptView.anchor(300, of: 300) == 1)
        #expect(TranscriptView.anchor(0, of: 0) == 0.5)
    }
}
