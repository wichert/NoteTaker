#if os(iOS)
import SttKit
import SwiftUI
import UIKit

/// A paragraph's sentences on iOS (mockups-ios 3a): a tap plays a sentence, and the sentence
/// being played is highlighted (`TextHighlight`). Read-only in version 1: selecting words, and so
/// fixing them and "Spreker kiezen", come later (ADR 0011).
///
/// UIKit with TextKit 2, as the Mac's is AppKit: the highlights are the layout manager's
/// rendering attributes, the counterpart of the Mac's temporary attributes, so they never change
/// the text (nor, once there is one, the selection). Nothing touches the view's `layoutManager`:
/// that would turn it into a TextKit 1 view. Nothing can be dragged out of it either.
struct ParagraphText: UIViewRepresentable {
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
    /// The font is part of the text: it is made again for another size, or for Bold Text.
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.legibilityWeight) private var weight

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = Self.textView()
        view.addGestureRecognizer(UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.tapped(_:))))
        context.coordinator.view = view
        return view
    }

    /// A text view that only shows: not editable, not selectable (yet), not scrolling, not dragged.
    static func textView() -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.textDragInteraction?.isEnabled = false
        view.adjustsFontForContentSizeCategory = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let c = context.coordinator
        c.parent = self
        let font = Self.font(size: typeSize, weight: weight)
        let (text, words, sentences) = Self.content(of: paragraph, suggested: suggested, font: font)
        c.sentenceRanges = sentences
        c.set(text, in: view)
        c.show(Self.marks(words: words, sentences: sentences, active: active, focused: focused), in: view)
        // VoiceOver reads the paragraph as one text: it plays from its start.
        view.accessibilityCustomActions = play == nil || sentences.isEmpty ? nil : [
            UIAccessibilityCustomAction(name: String(localized: "Beluisteren", bundle: .module)) {
                [weak c] _ in
                c?.parent?.play?(0)
                return true
            }
        ]
    }

    /// The body font at a size, and bold when Bold Text is on, as SwiftUI's own text is: a trait
    /// collection with only the size would give the regular weight.
    static func font(size: DynamicTypeSize, weight: LegibilityWeight?) -> UIFont {
        let traits = UITraitCollection { traits in
            traits.preferredContentSizeCategory = UIContentSizeCategory(size)
            traits.legibilityWeight = weight == .bold ? .bold : .regular
        }
        return UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 375
        let size = view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    /// The character at a point in the view, if the point is on it (not the empty end of a line,
    /// nor the space between lines).
    static func character(at point: CGPoint, in view: UITextView) -> Int? {
        guard let position = view.closestPosition(to: point) else { return nil }
        // The place between two characters nearest the point: it is on one of them, or neither.
        let place = view.offset(from: view.beginningOfDocument, to: position)
        for i in [place - 1, place] where i >= 0 {
            guard let start = view.position(from: view.beginningOfDocument, offset: i),
                let end = view.position(from: start, offset: 1),
                let range = view.textRange(from: start, to: end)
            else { continue }
            if view.firstRect(for: range).insetBy(dx: 0, dy: -2).contains(point) { return i }
        }
        return nil
    }

    /// A range of the text as TextKit 2 has it.
    static func textRange(_ range: NSRange, in layout: NSTextLayoutManager) -> NSTextRange? {
        let document = layout.documentRange.location
        guard let start = layout.location(document, offsetBy: range.location),
            let end = layout.location(start, offsetBy: range.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: ParagraphText?
        weak var view: UITextView?
        var sentenceRanges: [NSRange] = []
        /// The text shown, as it was made (the view's own copy may differ in its attributes).
        private(set) var text: NSAttributedString?
        /// The highlights drawn now; `nil` after the text was set.
        private(set) var shown: [Mark]?

        /// Shows the text, when it changed (its words, underlines or size).
        func set(_ text: NSAttributedString, in view: UITextView) {
            guard self.text?.isEqual(to: text) != true else { return }
            view.attributedText = text
            self.text = text
            shown = nil
            view.invalidateIntrinsicContentSize()
        }

        /// Draws the highlights over the whole text, leaving the text (and a selection) alone.
        func show(_ marks: [Mark], in view: UITextView) {
            guard marks != shown, let layout = view.textLayoutManager else { return }
            let length = text?.length ?? 0
            layout.removeRenderingAttribute(.backgroundColor, for: layout.documentRange)
            for mark in marks where NSMaxRange(mark.range) <= length {
                if let range = ParagraphText.textRange(mark.range, in: layout) {
                    layout.addRenderingAttribute(.backgroundColor, value: mark.kind.color, for: range)
                }
            }
            // Rendering attributes are drawn at the next layout, or when asked to.
            view.setNeedsDisplay()
            shown = marks
        }

        /// Plays the sentence a tap was on.
        @objc func tapped(_ tap: UITapGestureRecognizer) {
            guard let view, tap.state == .ended,
                let i = ParagraphText.character(at: tap.location(in: view), in: view),
                let sentence = ParagraphText.sentence(at: i, in: sentenceRanges)
            else { return }
            parent?.play?(sentence)
        }
    }
}
#endif
