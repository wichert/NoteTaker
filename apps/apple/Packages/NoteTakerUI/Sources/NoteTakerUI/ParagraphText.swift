#if os(macOS)
import AppKit
import SttKit
import SwiftUI

/// A paragraph's sentences as selectable text: a click plays a sentence, the sentence being
/// played and the suggestion being looked at are highlighted (`TextHighlight`), and selected
/// words can be fixed ("Verbeteren…" in the context menu) or given to another speaker
/// ("Spreker kiezen").
/// AppKit, because SwiftUI's selectable `Text` does not say what is selected.
///
/// Nothing can be dragged out of it (there is nowhere to drop words): a drag always selects. So
/// the sentences are not links, which AppKit drags (`SentenceTextView`).
///
/// The highlights are the layout manager's temporary attributes, not part of the text: they
/// change while a person selects words (playback goes on), and changing the text would change
/// the selection. The text itself is only set again when its words or underlines change.
struct ParagraphText: NSViewRepresentable {
    let paragraph: Paragraph
    /// The paragraph's first word, by place among all the transcript's words.
    let firstWord: Int
    /// Words with a suggestion (by place in the paragraph): underlined with dots.
    var suggested: Set<Int> = []
    /// The sentence being played.
    let active: Int?
    /// The words of the suggestion being looked at or listened to (by place in the paragraph).
    var focused: Range<Int>?
    var play: ((Int) -> Void)?
    var fix: FixActions?
    var speakers: SpeakerChoice?

    /// The speakers selected words can be given to.
    struct SpeakerChoice {
        /// Everyone, by number, with the name shown.
        let speakers: [(UInt32, String)]
        /// The paragraph's speaker.
        let current: UInt32?
        /// Gives words (first, count, by place among all words) to a speaker, or to a new one (`nil`).
        let give: @MainActor @Sendable (UInt32, UInt32, UInt32?) -> Void
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView {
        let view = SentenceTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isRichText = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.delegate = context.coordinator
        view.clicked = { [weak coordinator = context.coordinator] i in coordinator?.clicked(at: i) }
        // The word without punctuation around it: "Wils," selects "Wils".
        view.wordRange = { [weak view, weak coordinator = context.coordinator] i in
            guard let word = coordinator?.wordRanges.first(where: { NSLocationInRange(i, $0) }),
                let text = view?.string as NSString?
            else { return nil }
            let letters = text.substring(with: word).rangeOfCharacter(from: .alphanumerics)
            let last = text.substring(with: word).rangeOfCharacter(from: .alphanumerics, options: .backwards)
            guard let letters, let last else { return word }
            let s = text.substring(with: word)
            let start = s.utf16.distance(from: s.startIndex, to: letters.lowerBound)
            let end = s.utf16.distance(from: s.startIndex, to: last.upperBound)
            return NSRange(location: word.location + start, length: end - start)
        }
        context.coordinator.view = view
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        let c = context.coordinator
        c.parent = self
        let (text, ranges, sentences) = content()
        c.wordRanges = ranges
        c.sentenceRanges = sentences
        if view.textStorage?.isEqual(to: text) != true {
            // Underlines come and go with suggestions: keep the selection then, not when the
            // words changed.
            let selection = view.selectedRanges
            let sameWords = view.string == text.string
            view.textStorage?.setAttributedString(text)
            if sameWords { view.selectedRanges = selection }
            c.shown = nil
        }
        c.show(Self.marks(words: ranges, sentences: sentences, active: active, focused: focused), in: view)
    }

    /// A highlighted part of the text.
    struct Mark: Equatable {
        let range: NSRange
        let kind: TextHighlight
    }

    /// The highlights, from bottom to top: a suggestion's words over the sentence being played.
    static func marks(words: [NSRange], sentences: [NSRange], active: Int?, focused: Range<Int>?) -> [Mark] {
        var out: [Mark] = []
        if let active, let range = sentences[safe: active] { out.append(Mark(range: range, kind: .playing)) }
        if let focused, let first = words[safe: focused.lowerBound], let last = words[safe: focused.upperBound - 1] {
            out.append(Mark(
                range: NSRange(location: first.location, length: NSMaxRange(last) - first.location), kind: .suggestion))
        }
        return out.sorted { $0.kind < $1.kind }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 600
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        let shown = container.containerSize
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let height = ceil(layout.usedRect(for: container).height)
        // SwiftUI asks about other widths too (an inspector opening, the ideal size): the text
        // stays laid out for the width the view has.
        if view.bounds.width > 0 {
            container.containerSize = NSSize(width: view.bounds.width, height: shown.height)
        }
        return CGSize(width: width, height: height)
    }

    /// The text, and where each word and sentence is in it.
    private func content() -> (NSAttributedString, [NSRange], [NSRange]) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.preferredFont(forTextStyle: .body),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let out = NSMutableAttributedString()
        var ranges: [NSRange] = []
        var sentences: [NSRange] = []
        for (i, sentence) in paragraph.sentences.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: " ", attributes: base)) }
            let start = out.length
            for (k, word) in sentence.words.enumerated() {
                if k > 0 { out.append(NSAttributedString(string: " ", attributes: base)) }
                let at = out.length
                out.append(NSAttributedString(string: word.text, attributes: base))
                ranges.append(NSRange(location: at, length: out.length - at))
                if suggested.contains(ranges.count - 1) {
                    out.addAttributes(
                        [
                            .underlineStyle: NSUnderlineStyle([.single, .patternDot]).rawValue,
                            .underlineColor: NSColor.controlAccentColor,
                        ], range: ranges[ranges.count - 1])
                }
            }
            let range = NSRange(location: start, length: out.length - start)
            sentences.append(range)
            out.addAttributes(
                [.cursor: NSCursor.pointingHand, .toolTip: String(localized: "Beluisteren", bundle: .module)],
                range: range)
        }
        return (out, ranges, sentences)
    }

    /// A click plays the sentence under the pointer; a drag selects, also one that starts in the
    /// selection (AppKit would drag the words). A right-click selects the word under the pointer,
    /// unless it is inside the selection: AppKit would select the whole sentence.
    final class SentenceTextView: NSTextView {
        var wordRange: (Int) -> NSRange? = { _ in nil }
        /// A plain click that selected nothing, on this character.
        var clicked: (Int) -> Void = { _ in }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let plain = event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty
            if plain && event.clickCount == 1 {
                let i = characterIndexForInsertion(at: point)
                if selectedRanges.contains(where: { NSLocationInRange(i, $0.rangeValue) }) {
                    setSelectedRange(NSRange(location: i, length: 0))
                }
            }
            // Tracks the mouse until it is released.
            super.mouseDown(with: event)
            if plain && event.clickCount == 1 && selectedRange().length == 0, let i = character(at: point) {
                clicked(i)
            }
        }

        /// Words are never dragged.
        override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool {
            false
        }

        /// The character under a point, if there is one (not the empty end of a line).
        private func character(at point: NSPoint) -> Int? {
            guard let layout = layoutManager, let container = textContainer else { return nil }
            let at = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = layout.glyphIndex(for: at, in: container)
            guard glyph < layout.numberOfGlyphs,
                layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(at)
            else { return nil }
            return layout.characterIndexForGlyph(at: glyph)
        }

        override func rightMouseDown(with event: NSEvent) {
            let i = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            let selection = selectedRange()
            if selection.length == 0 || !NSLocationInRange(i, selection) {
                setSelectedRange(wordRange(i) ?? NSRange(location: i, length: 0))
            }
            window?.makeFirstResponder(self)
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ParagraphText?
        weak var view: NSTextView?
        var wordRanges: [NSRange] = []
        var sentenceRanges: [NSRange] = []
        /// The highlights drawn now; `nil` after the text was set.
        var shown: [Mark]?
        private var popover: NSPopover?

        /// Draws the highlights over the whole text, leaving the text and its selection alone.
        func show(_ marks: [Mark], in view: NSTextView) {
            guard marks != shown, let layout = view.layoutManager else { return }
            let length = (view.string as NSString).length
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
            for mark in marks where NSMaxRange(mark.range) <= length {
                layout.addTemporaryAttribute(.backgroundColor, value: mark.kind.color, forCharacterRange: mark.range)
            }
            shown = marks
        }

        /// Plays the sentence a click was on.
        func clicked(at i: Int) {
            guard let sentence = sentenceRanges.firstIndex(where: { NSLocationInRange(i, $0) }) else { return }
            parent?.play?(sentence)
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard request(for: view.selectedRange()) != nil else { return menu }
            var at = 0
            if parent?.fix != nil {
                let item = NSMenuItem(
                    title: String(localized: "Verbeteren…", bundle: .module), action: #selector(fixSelection),
                    keyEquivalent: "")
                item.target = self
                menu.insertItem(item, at: at)
                at += 1
            }
            if let choice = parent?.speakers {
                menu.insertItem(speakerItem(choice), at: at)
                at += 1
            }
            if at > 0 { menu.insertItem(.separator(), at: at) }
            return menu
        }

        /// "Spreker kiezen ▸ Anna ✓ / Spreker 2 / Nieuwe spreker".
        private func speakerItem(_ choice: SpeakerChoice) -> NSMenuItem {
            let submenu = NSMenu()
            for (id, name) in choice.speakers {
                let item = NSMenuItem(title: name, action: #selector(giveSelection(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = id
                item.state = id == choice.current ? .on : .off
                submenu.addItem(item)
            }
            if !choice.speakers.isEmpty { submenu.addItem(.separator()) }
            let new = NSMenuItem(
                title: String(localized: "Nieuwe spreker", bundle: .module), action: #selector(giveSelection(_:)),
                keyEquivalent: "")
            new.target = self
            submenu.addItem(new)
            let item = NSMenuItem(title: String(localized: "Spreker kiezen", bundle: .module), action: nil, keyEquivalent: "")
            item.submenu = submenu
            return item
        }

        @objc func giveSelection(_ sender: NSMenuItem) {
            guard let view, let choice = parent?.speakers, let request = request(for: view.selectedRange()) else { return }
            let speaker = sender.representedObject as? UInt32
            if let speaker, speaker == choice.current { return }
            choice.give(request.first, request.count, speaker)
        }

        /// The words a selection touches.
        func request(for selection: NSRange) -> FixRequest? {
            guard selection.length > 0, let parent, let text = view?.string as NSString? else { return nil }
            let touched = wordRanges.indices.filter { NSIntersectionRange(wordRanges[$0], selection).length > 0 }
            guard let first = touched.first, let last = touched.last else { return nil }
            let firstRange = wordRanges[first], lastRange = wordRanges[last]
            let start = max(selection.location, firstRange.location)
            let end = min(NSMaxRange(selection), NSMaxRange(lastRange))
            let wrong = text.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !wrong.isEmpty else { return nil }
            return FixRequest(
                first: UInt32(parent.firstWord + first), count: UInt32(last - first + 1),
                prefix: text.substring(with: NSRange(location: firstRange.location, length: start - firstRange.location)),
                suffix: text.substring(with: NSRange(location: end, length: NSMaxRange(lastRange) - end)),
                wrong: wrong)
        }

        @objc func fixSelection() {
            guard let view, let actions = parent?.fix, let request = request(for: view.selectedRange()),
                let layout = view.layoutManager, let container = view.textContainer
            else { return }
            let glyphs = layout.glyphRange(forCharacterRange: view.selectedRange(), actualCharacterRange: nil)
            var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x += view.textContainerOrigin.x
            rect.origin.y += view.textContainerOrigin.y
            let popover = NSPopover()
            popover.behavior = .transient
            popover.contentViewController = NSHostingController(
                rootView: FixView(actions: actions, request: request) { [weak popover] in popover?.performClose(nil) })
            popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
            self.popover = popover
        }
    }
}
extension TextHighlight {
    /// Both follow the appearance (and the accent colour) when drawn.
    private static let playingColor = NSColor.controlAccentColor.withAlphaComponent(0.12)
    private static let suggestionNSColor = NSColor(suggestionColor)

    var color: NSColor {
        switch self {
        case .playing: Self.playingColor
        case .suggestion: Self.suggestionNSColor
        }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
#endif
