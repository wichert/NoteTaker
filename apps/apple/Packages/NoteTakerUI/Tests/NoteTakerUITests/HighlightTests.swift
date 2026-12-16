#if os(macOS)
import AppKit
import Testing
@testable import NoteTakerUI

/// The transcript's highlights (the sentence being played, the suggestion being looked at) are
/// drawn over the text and never change it or its selection; its words are never dragged.
@MainActor
struct HighlightTests {
    // "Goedemorgen allemaal. We beginnen." as two sentences of 2 words each.
    let words = [NSRange(location: 0, length: 11), NSRange(location: 12, length: 9),
                 NSRange(location: 22, length: 2), NSRange(location: 25, length: 9)]
    let sentences = [NSRange(location: 0, length: 21), NSRange(location: 22, length: 12)]

    @Test func aSuggestionIsDrawnOverTheSentenceBeingPlayed() {
        let marks = ParagraphText.marks(words: words, sentences: sentences, active: 1, focused: 2..<4)
        #expect(marks == [
            .init(range: NSRange(location: 22, length: 12), kind: .playing),
            .init(range: NSRange(location: 22, length: 12), kind: .suggestion),
        ])
        #expect(ParagraphText.marks(words: words, sentences: sentences, active: nil, focused: nil).isEmpty)
        // Words across sentences, from the first one's start to the last one's end.
        #expect(ParagraphText.marks(words: words, sentences: sentences, active: nil, focused: 1..<3) == [
            .init(range: NSRange(location: 12, length: 12), kind: .suggestion)
        ])
        // Out of range: nothing, rather than a crash.
        #expect(ParagraphText.marks(words: words, sentences: sentences, active: 5, focused: 3..<9).isEmpty)
    }

    @Test func highlightsLeaveTheTextAndTheSelectionAlone() throws {
        let view = NSTextView(usingTextLayoutManager: false)
        view.string = "Goedemorgen allemaal. We beginnen."
        view.isEditable = false
        let selection = NSRange(location: 12, length: 14)
        view.setSelectedRange(selection)
        let text = try #require(view.textStorage?.copy() as? NSAttributedString)
        let coordinator = ParagraphText.Coordinator()
        let layout = try #require(view.layoutManager)

        for (active, focused) in [(0, nil), (1, 2..<4), (nil, 1..<2), (nil, nil)] as [(Int?, Range<Int>?)] {
            let marks = ParagraphText.marks(words: words, sentences: sentences, active: active, focused: focused)
            coordinator.show(marks, in: view)
            #expect(view.selectedRange() == selection)
            #expect(view.textStorage?.isEqual(to: text) == true)
        }

        coordinator.show(ParagraphText.marks(words: words, sentences: sentences, active: 1, focused: 3..<4), in: view)
        let background = { (i: Int) in
            layout.temporaryAttribute(.backgroundColor, atCharacterIndex: i, effectiveRange: nil) as? NSColor
        }
        #expect(background(5) == nil)
        #expect(background(22) == TextHighlight.playing.color)
        #expect(background(28) == TextHighlight.suggestion.color)
        // Gone again.
        coordinator.show([], in: view)
        #expect(background(22) == nil && background(28) == nil)
    }

    @Test func wordsAreNeverDragged() throws {
        let view = ParagraphText.SentenceTextView(usingTextLayoutManager: false)
        view.string = "Goedemorgen allemaal. We beginnen."
        view.setSelectedRange(NSRange(location: 12, length: 14))
        let event = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(!view.dragSelection(with: event, offset: .zero, slideBack: true))
    }
}
#endif
