import Foundation
import SttKit
import SwiftUI
#if os(macOS)
import AppKit

typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
#else
import UIKit

typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
#endif

/// What ``ParagraphText`` shows on both platforms (the Mac's `NSTextView`, the `UITextView` on
/// iOS): the paragraph's text with where each word and sentence is, its highlights, and which
/// sentence or words a place in it is.
extension ParagraphText {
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

    /// The text, and where each word and sentence is in it. Words with a suggestion (by place in
    /// the paragraph) are underlined with dots.
    static func content(
        of paragraph: Paragraph, suggested: Set<Int>, font: PlatformFont = .preferredFont(forTextStyle: .body)
    ) -> (NSAttributedString, [NSRange], [NSRange]) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        #if os(macOS)
        let label = NSColor.labelColor
        let accent = NSColor.controlAccentColor
        #else
        let label = UIColor.label
        let accent = UIColor.tintColor
        #endif
        let base: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: label,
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
                            .underlineColor: accent,
                        ], range: ranges[ranges.count - 1])
                }
            }
            let range = NSRange(location: start, length: out.length - start)
            sentences.append(range)
            #if os(macOS)
            out.addAttributes(
                [.cursor: NSCursor.pointingHand, .toolTip: String(localized: "Beluisteren", bundle: .module)],
                range: range)
            #endif
        }
        return (out, ranges, sentences)
    }

    /// The sentence a character is in, if any (not the space between two).
    static func sentence(at i: Int, in sentences: [NSRange]) -> Int? {
        sentences.firstIndex { NSLocationInRange(i, $0) }
    }

    /// The word a character is in, without punctuation around it: "Wils," gives "Wils".
    static func wordRange(at i: Int, in text: NSString, words: [NSRange]) -> NSRange? {
        guard let word = words.first(where: { NSLocationInRange(i, $0) }) else { return nil }
        let letters = text.substring(with: word).rangeOfCharacter(from: .alphanumerics)
        let last = text.substring(with: word).rangeOfCharacter(from: .alphanumerics, options: .backwards)
        guard let letters, let last else { return word }
        let s = text.substring(with: word)
        let start = s.utf16.distance(from: s.startIndex, to: letters.lowerBound)
        let end = s.utf16.distance(from: s.startIndex, to: last.upperBound)
        return NSRange(location: word.location + start, length: end - start)
    }

    /// The words a selection touches; `firstWord` is the paragraph's first word, by place among
    /// all the transcript's words.
    static func request(for selection: NSRange, text: NSString, words: [NSRange], firstWord: Int) -> FixRequest? {
        guard selection.length > 0 else { return nil }
        let touched = words.indices.filter { NSIntersectionRange(words[$0], selection).length > 0 }
        guard let first = touched.first, let last = touched.last else { return nil }
        let firstRange = words[first], lastRange = words[last]
        let start = max(selection.location, firstRange.location)
        let end = min(NSMaxRange(selection), NSMaxRange(lastRange))
        let wrong = text.substring(with: NSRange(location: start, length: end - start))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty else { return nil }
        return FixRequest(
            first: UInt32(firstWord + first), count: UInt32(last - first + 1),
            prefix: text.substring(with: NSRange(location: firstRange.location, length: start - firstRange.location)),
            suffix: text.substring(with: NSRange(location: end, length: NSMaxRange(lastRange) - end)),
            wrong: wrong)
    }
}

extension TextHighlight {
    /// Both follow the appearance (and the accent colour) when drawn.
    #if os(macOS)
    private static let playingColor = NSColor.controlAccentColor.withAlphaComponent(0.12)
    #else
    private static let playingColor = UIColor.tintColor.withAlphaComponent(0.12)
    #endif
    private static let suggestionPlatformColor = PlatformColor(suggestionColor)

    var color: PlatformColor {
        switch self {
        case .playing: Self.playingColor
        case .suggestion: Self.suggestionPlatformColor
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
