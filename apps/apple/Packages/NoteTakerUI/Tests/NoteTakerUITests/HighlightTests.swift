import Foundation
import SttKit
import Testing
@testable import NoteTakerUI
#if os(macOS)
import AppKit
#else
import SwiftUI
import UIKit
#endif

/// The transcript's highlights (the sentence being played, the suggestion being looked at) are
/// drawn over the text and never change it or its selection; its words are never dragged. The
/// text and its places are the same on both platforms (``ParagraphText``'s shared part).
@MainActor
struct HighlightTests {
    // "Goedemorgen allemaal. We beginnen." as two sentences of 2 words each.
    let words = [NSRange(location: 0, length: 11), NSRange(location: 12, length: 9),
                 NSRange(location: 22, length: 2), NSRange(location: 25, length: 9)]
    let sentences = [NSRange(location: 0, length: 21), NSRange(location: 22, length: 12)]

    /// The same text as a paragraph of the transcript.
    var paragraph: Paragraph {
        func sentence(_ texts: [String], at start: Double) -> Sentence {
            let words = texts.enumerated().map { i, text in
                Word(text: text, start: start + Double(i), end: start + Double(i) + 1, confidence: 1)
            }
            return Sentence(
                start: start, end: start + Double(texts.count), text: texts.joined(separator: " "), words: words,
                speaker: nil)
        }
        return Paragraph(
            start: 0, end: 4, speaker: nil,
            sentences: [sentence(["Goedemorgen", "allemaal."], at: 0), sentence(["We", "beginnen."], at: 2)])
    }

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

    @Test func theTextSaysWhereEachWordAndSentenceIs() {
        let (text, ranges, places) = ParagraphText.content(of: paragraph, suggested: [3])
        #expect(text.string == "Goedemorgen allemaal. We beginnen.")
        #expect(ranges == words)
        #expect(places == sentences)
        // A suggestion's word is underlined, the others aren't.
        #expect(text.attribute(.underlineStyle, at: 28, effectiveRange: nil) != nil)
        #expect(text.attribute(.underlineStyle, at: 22, effectiveRange: nil) == nil)
        #expect(text.attribute(.font, at: 0, effectiveRange: nil) != nil)
    }

    @Test func aPlaceIsInASentenceOrBetweenTwo() {
        #expect(ParagraphText.sentence(at: 0, in: sentences) == 0)
        #expect(ParagraphText.sentence(at: 20, in: sentences) == 0)
        // The space between them.
        #expect(ParagraphText.sentence(at: 21, in: sentences) == nil)
        #expect(ParagraphText.sentence(at: 22, in: sentences) == 1)
        #expect(ParagraphText.sentence(at: 34, in: sentences) == nil)
    }

    @Test func aWordIsSelectedWithoutItsPunctuation() {
        let text = "Goedemorgen allemaal. We beginnen." as NSString
        #expect(ParagraphText.wordRange(at: 14, in: text, words: words) == NSRange(location: 12, length: 8))
        #expect(ParagraphText.wordRange(at: 22, in: text, words: words) == NSRange(location: 22, length: 2))
        #expect(ParagraphText.wordRange(at: 21, in: text, words: words) == nil)
    }

    @Test func aSelectionGivesTheWordsItTouches() {
        let text = "Goedemorgen allemaal. We beginnen." as NSString
        let request = ParagraphText.request(
            for: NSRange(location: 14, length: 10), text: text, words: words, firstWord: 10)
        #expect(request == FixRequest(first: 11, count: 2, prefix: "al", suffix: "", wrong: "lemaal. We"))
        // Nothing selected, or only a space.
        #expect(ParagraphText.request(for: NSRange(location: 14, length: 0), text: text, words: words, firstWord: 0) == nil)
        #expect(ParagraphText.request(for: NSRange(location: 21, length: 1), text: text, words: words, firstWord: 0) == nil)
    }

    #if os(macOS)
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
    #else
    /// The text view laid out, as it is on screen: in a window when the tests have a scene for one,
    /// else in a view of its own. The first of the three keeps the others.
    func shown(_ text: NSAttributedString, selectable: Bool = false) -> (UIView, UITextView, ParagraphText.Coordinator) {
        let view = ParagraphText.textView()
        view.isSelectable = selectable
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let controller = UIViewController()
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        controller.view.addSubview(view)
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
        if let window {
            window.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
            window.rootViewController = controller
            window.isHidden = false
        }
        let coordinator = ParagraphText.Coordinator()
        coordinator.view = view
        coordinator.set(text, in: view)
        view.layoutIfNeeded()
        return (window ?? controller.view, view, coordinator)
    }

    /// The highlight drawn at a character: TextKit 2's rendering attribute there.
    func background(_ i: Int, in view: UITextView) -> UIColor? {
        guard let layout = view.textLayoutManager else { return nil }
        let start = layout.documentRange.location
        var found: UIColor?
        layout.enumerateRenderingAttributes(from: start, reverse: false) { layout, attributes, range in
            let from = layout.offset(from: start, to: range.location)
            let to = layout.offset(from: start, to: range.endLocation)
            guard from <= i && i < to else { return true }
            found = attributes[.backgroundColor] as? UIColor
            return false
        }
        return found
    }

    @Test func highlightsLeaveTheTextAndTheSelectionAlone() throws {
        // Selectable here only, to see that a selection would stay.
        let (window, view, coordinator) = shown(
            NSAttributedString(string: "Goedemorgen allemaal. We beginnen."), selectable: true)
        let selection = NSRange(location: 12, length: 14)
        view.selectedRange = selection
        let text = try #require(view.attributedText.copy() as? NSAttributedString)

        for (active, focused) in [(0, nil), (1, 2..<4), (nil, 1..<2), (nil, nil)] as [(Int?, Range<Int>?)] {
            let marks = ParagraphText.marks(words: words, sentences: sentences, active: active, focused: focused)
            coordinator.show(marks, in: view)
            #expect(view.selectedRange == selection)
            #expect(view.attributedText.isEqual(to: text))
        }

        coordinator.show(ParagraphText.marks(words: words, sentences: sentences, active: 1, focused: 3..<4), in: view)
        #expect(background(5, in: view) == nil)
        #expect(background(22, in: view) == TextHighlight.playing.color)
        #expect(background(28, in: view) == TextHighlight.suggestion.color)
        // Gone again.
        coordinator.show([], in: view)
        #expect(background(22, in: view) == nil && background(28, in: view) == nil)
        // Still TextKit 2, and nothing is dragged out of it.
        #expect(view.textLayoutManager != nil)
        #expect(view.textDragInteraction?.isEnabled != true)
        _ = window
    }

    @Test func aTapIsOnTheCharacterUnderIt() throws {
        let (text, _, places) = ParagraphText.content(of: paragraph, suggested: [])
        let (window, view, _) = shown(text)
        func rect(_ i: Int) throws -> CGRect {
            let start = try #require(view.position(from: view.beginningOfDocument, offset: i))
            let end = try #require(view.position(from: start, offset: 1))
            return view.firstRect(for: try #require(view.textRange(from: start, to: end)))
        }
        let we = try rect(22)
        let i = try #require(ParagraphText.character(at: CGPoint(x: we.midX, y: we.midY), in: view))
        #expect(i == 22)
        #expect(ParagraphText.sentence(at: i, in: places) == 1)
        let first = try rect(3)
        #expect(ParagraphText.character(at: CGPoint(x: first.midX, y: first.midY), in: view) == 3)
        // The empty rest of the line, and below the text: nothing.
        let last = try rect(33)
        #expect(last.maxX + 40 < view.bounds.width)
        #expect(ParagraphText.character(at: CGPoint(x: last.maxX + 40, y: last.midY), in: view) == nil)
        #expect(ParagraphText.character(at: CGPoint(x: 5, y: last.maxY + 60), in: view) == nil)
        #expect(view.textLayoutManager != nil)
        _ = window
    }

    /// With Bold Text on, the paragraphs are as bold as the rest of the page's text.
    @Test func theTextFollowsBoldText() {
        let regular = ParagraphText.font(size: .large, weight: .regular)
        let bold = ParagraphText.font(size: .large, weight: .bold)
        // The system's body font for Bold Text: a heavier face than the regular one.
        let system = UIFont.preferredFont(
            forTextStyle: .body, compatibleWith: UITraitCollection(legibilityWeight: .bold))
        #expect(bold.fontName == system.fontName)
        #expect(bold.fontName != regular.fontName)
        #expect(ParagraphText.font(size: .large, weight: nil) == regular)
        #expect(ParagraphText.font(size: .accessibility5, weight: .regular).pointSize > regular.pointSize)
    }

    /// At the largest text sizes the speaker's line wraps on a phone's width; it doesn't run past
    /// the edge, taking "Naam geven" with it.
    @Test func theSpeakerLineFitsAtLargeSizes() {
        let view = ParagraphView(
            paragraph: paragraph, index: 0, firstWord: 0, active: nil,
            speaker: .init(id: 3, name: "Marieke van der Steen", named: false), rename: { _ in })
        for size in [DynamicTypeSize.large, .accessibility3, .accessibility5] {
            let host = UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
            let fits = host.sizeThatFits(in: CGSize(width: 375, height: CGFloat.greatestFiniteMagnitude))
            #expect(fits.width <= 375, "\(size)")
        }
    }
    #endif
}
