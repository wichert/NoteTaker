import SttKit
import SwiftUI

/// What a transcript view can do with speakers: show their names, and (for a finished
/// recording) name them and give a paragraph to someone else.
struct SpeakerActions {
    var transcript: Transcript
    /// Ask for a name for this speaker.
    var rename: ((UInt32) -> Void)?
    /// Give the paragraph to this speaker, or to a new one (`nil`).
    var move: ((Paragraph, UInt32?) -> Void)?
    /// Give selected words (first, count, by place among all words) to this speaker, or to a new
    /// one (`nil`).
    var give: (@MainActor @Sendable (UInt32, UInt32, UInt32?) -> Void)?

    func name(_ id: UInt32) -> String { AppModel.speakerName(id, in: transcript) }
    func isNamed(_ id: UInt32) -> Bool { transcript.speakers.first { $0.id == id }?.name != nil }
}

/// Why words in a transcript have a background, from bottom to top (mockups 1 and 4). The
/// selection is the text view's own, drawn over all of them, and none of them ever changes it.
enum TextHighlight: Int, Comparable {
    /// The sentence being played: a light tint of the accent colour, lighter than the selection.
    case playing
    /// The suggestion being looked at (its card clicked) or listened to: amber.
    case suggestion

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// Amber, the mockups' `--bg-highlight`.
    static let suggestionColor = Color(.sRGB, red: 0.98, green: 0.78, blue: 0.46, opacity: 0.4)
    /// The same amber, solid: the outline of the suggestion's card.
    static let suggestionOutline = Color(.sRGB, red: 0.96, green: 0.68, blue: 0.27)
}

/// The transcript as paragraphs; clicking a sentence plays the recording from there, and the
/// sentence being played is highlighted, as are the words of the suggestion being looked at.
/// With `fix` (a finished recording, macOS), selected words can be fixed.
struct TranscriptView: View {
    let paragraphs: [Paragraph]
    let player: PlayerModel?
    var speakers: SpeakerActions?
    var fix: FixActions?
    /// Words with a suggestion (by place among all words), underlined.
    var suggested: Set<Int> = []
    /// The words of the suggestion being looked at (by place among all words), highlighted.
    var looking: Range<Int>?
    /// Scrolls these words into view.
    var reveal: Reveal?

    struct Reveal: Equatable {
        /// By place among all words.
        let words: Range<Int>
        let id = UUID()
    }

    /// Each paragraph's first word, by place among all words.
    private var firstWords: [Int] {
        var at = 0
        return paragraphs.map { p in
            defer { at += p.sentences.reduce(0) { $0 + $1.words.count } }
            return at
        }
    }

    #if os(iOS)
    /// The transcript follows the sentence being played (mockups-ios 3a), until the person
    /// scrolls; playing (again) from a sentence or the button makes it follow again.
    @State private var following = true
    #endif

    /// Start times of every sentence, in order, with their (paragraph, sentence) position.
    private var starts: [(Double, Int, Int)] {
        paragraphs.enumerated().flatMap { p, para in
            para.sentences.enumerated().map { s, sentence in (sentence.start, p, s) }
        }
    }

    var body: some View {
        // Listening to a suggestion: its words are highlighted, not the sentence being played.
        let snippet = player?.snippet?.words
        let active = snippet == nil ? activeSentence() : nil
        let focused = snippet ?? looking
        let firstWords = firstWords
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, paragraph in
                    let first = firstWords[index]
                    let count = paragraph.sentences.reduce(0) { $0 + $1.words.count }
                    ParagraphView(
                        paragraph: paragraph, index: index, firstWord: first,
                        suggested: Set(suggested.filter { $0 >= first && $0 < first + count }.map { $0 - first }),
                        active: active?.0 == index ? active?.1 : nil,
                        focused: focused.flatMap { Self.part(of: $0, first: first, count: count) },
                        speaker: speakers == nil ? nil : paragraph.speaker.map { id in
                            ParagraphView.SpeakerInfo(
                                id: id, name: speakers?.name(id) ?? "", named: speakers?.isNamed(id) ?? false)
                        },
                        others: (speakers?.transcript.speakers ?? []).filter { $0.id != paragraph.speaker }
                            .map { ($0.id, speakers?.name($0.id) ?? "") },
                        rename: speakers?.rename,
                        move: speakers?.move.map { move in { move(paragraph, $0) } },
                        play: player.map { player in
                            { sentence in
                                #if os(iOS)
                                following = true
                                #endif
                                player.play(from: paragraph.sentences[sentence].start)
                            }
                        },
                        fix: fix,
                        give: speakers?.give
                    )
                    .equatable()
                    .id(index)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .onChange(of: reveal) { _, reveal in
            guard let word = reveal?.words.lowerBound, let p = firstWords.lastIndex(where: { $0 <= word })
            else { return }
            let count = paragraphs[p].sentences.reduce(0) { $0 + $1.words.count }
            withAnimation {
                proxy.scrollTo(p, anchor: UnitPoint(x: 0.5, y: Self.anchor(word - firstWords[p], of: count)))
            }
        }
        #if os(iOS)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { following = false }
        }
        .onChange(of: active.map { [$0.0, $0.1] }) { follow(active, proxy) }
        .onChange(of: player?.isPlaying) { _, playing in
            guard playing == true else { return }
            following = true
            follow(active, proxy)
        }
        #endif
        }
    }

    #if os(iOS)
    /// Scrolls the sentence being played into view, while playing and following.
    private func follow(_ active: (Int, Int)?, _ proxy: ScrollViewProxy) {
        guard following, player?.isPlaying == true, let (p, s) = active, p < paragraphs.count else { return }
        let paragraph = paragraphs[p]
        guard let word = Self.middle(of: s, in: paragraph) else { return }
        let count = paragraph.sentences.reduce(0) { $0 + $1.words.count }
        withAnimation {
            proxy.scrollTo(p, anchor: UnitPoint(x: 0.5, y: Self.anchor(word, of: count)))
        }
    }
    #endif

    /// The word in the middle of a paragraph's sentence, by place in the paragraph.
    static func middle(of sentence: Int, in paragraph: Paragraph) -> Int? {
        guard paragraph.sentences.indices.contains(sentence) else { return nil }
        let before = paragraph.sentences[..<sentence].reduce(0) { $0 + $1.words.count }
        return before + paragraph.sentences[sentence].words.count / 2
    }

    /// Where to put a paragraph so that its word `word` (of `count`) is in view: a short one in
    /// the middle, a long one as far down as the word is in it.
    static func anchor(_ word: Int, of count: Int) -> Double {
        guard count > 0 else { return 0.5 }
        let at = Double(word) / Double(count)
        return 0.5 + (at - 0.5) * min(1, Double(count) / 120)
    }

    /// The part of `words` (by place among all words) in the paragraph with words
    /// `first..<first + count`, by place in that paragraph.
    static func part(of words: Range<Int>, first: Int, count: Int) -> Range<Int>? {
        let lo = max(words.lowerBound, first), hi = min(words.upperBound, first + count)
        return lo < hi ? (lo - first)..<(hi - first) : nil
    }

    /// The last sentence that started at or before the play position.
    private func activeSentence() -> (Int, Int)? {
        guard let player, player.hasStarted else { return nil }
        let t = player.time + 0.05
        let all = starts
        var lo = 0, hi = all.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if all[mid].0 <= t { lo = mid + 1 } else { hi = mid }
        }
        guard lo > 0 else { return nil }
        return (all[lo - 1].1, all[lo - 1].2)
    }
}

struct ParagraphView: View, Equatable {
    struct SpeakerInfo: Equatable {
        let id: UInt32
        let name: String
        let named: Bool
    }

    let paragraph: Paragraph
    let index: Int
    let firstWord: Int
    /// Words with a suggestion, by place in the paragraph.
    var suggested: Set<Int> = []
    let active: Int?
    /// The words of the suggestion being looked at or listened to, by place in the paragraph.
    var focused: Range<Int>?
    var speaker: SpeakerInfo?
    /// The other speakers, to give this paragraph to.
    var others: [(UInt32, String)] = []
    var rename: ((UInt32) -> Void)?
    var move: ((UInt32?) -> Void)?
    var play: (@MainActor @Sendable (Int) -> Void)?
    var fix: FixActions?
    var give: (@MainActor @Sendable (UInt32, UInt32, UInt32?) -> Void)?

    /// The actions are left out: a view keeps the same ones.
    nonisolated static func == (a: ParagraphView, b: ParagraphView) -> Bool {
        a.paragraph == b.paragraph && a.index == b.index && a.firstWord == b.firstWord && a.active == b.active
            && a.suggested == b.suggested && a.focused == b.focused
            && a.speaker == b.speaker && (a.play == nil) == (b.play == nil)
            && (a.fix == nil) == (b.fix == nil) && (a.give == nil) == (b.give == nil)
            && a.others.map(\.0) == b.others.map(\.0) && a.others.map(\.1) == b.others.map(\.1)
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let speaker {
                    SpeakerName(speaker: speaker, rename: rename) { speakerMenu }
                }
                Text(verbatim: Formatting.clock(paragraph.start))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            ParagraphText(
                paragraph: paragraph, firstWord: firstWord, suggested: suggested, active: active,
                focused: focused, play: play, fix: fix,
                speakers: give.map { give in
                    ParagraphText.SpeakerChoice(
                        speakers: ((speaker.map { [($0.id, $0.name)] } ?? []) + others).sorted { $0.0 < $1.0 },
                        current: speaker?.id, give: give)
                })
        }
        // Selectable text has its own menu (Copy…), so this one shows on the speaker line; the
        // speaker's name opens the same menu.
        .contextMenu { speakerMenu }
        #else
        // The menu is on the speaker's line only (mockups-ios 3b): a long press on the text is
        // kept for selecting, later.
        VStack(alignment: .leading, spacing: 0) {
            SpeakerLine(speaker: speaker, start: paragraph.start, rename: rename) { speakerMenu }
            ParagraphText(
                paragraph: paragraph, firstWord: firstWord, suggested: suggested, active: active,
                focused: focused, play: play)
        }
        #endif
    }

    /// "Naam geven…" and "Andere spreker ▸ Anna / Spreker 2 / Nieuwe spreker"; on iOS the other
    /// speakers are a section of the menu, not a menu of their own (mockups-ios 3b).
    @ViewBuilder private var speakerMenu: some View {
        #if os(iOS)
        if let speaker, let rename {
            Button { rename(speaker.id) } label: {
                Label { Text("Naam geven…", bundle: .module) } icon: { Image(systemName: "pencil") }
            }
        }
        if let move, speaker != nil {
            Section {
                ForEach(others, id: \.0) { other in
                    Button { move(other.0) } label: { Text(verbatim: other.1) }
                }
                Button { move(nil) } label: {
                    Label { Text("Nieuwe spreker", bundle: .module) } icon: { Image(systemName: "person.badge.plus") }
                }
            } header: {
                Text("Andere spreker", bundle: .module)
            }
        }
        #else
        if let speaker, let rename {
            Button { rename(speaker.id) } label: { Text("Naam geven…", bundle: .module) }
        }
        if let move, speaker != nil {
            Menu {
                ForEach(others, id: \.0) { other in
                    Button { move(other.0) } label: { Text(verbatim: other.1) }
                }
                if !others.isEmpty { Divider() }
                Button { move(nil) } label: { Text("Nieuwe spreker", bundle: .module) }
            } label: {
                Text("Andere spreker", bundle: .module)
            }
        }
        #endif
    }
}

#if os(iOS)
/// A paragraph's line above its text (mockups-ios 3a): "Anna 00:12", or "Spreker 3 00:41 ·
/// Naam geven". A tap anywhere on it opens `menu` (naming, another speaker), also on "Naam
/// geven"; the Mac names at once there.
private struct SpeakerLine<MenuContent: View>: View {
    let speaker: ParagraphView.SpeakerInfo?
    let start: Double
    let rename: ((UInt32) -> Void)?
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        if let speaker, rename != nil {
            Menu { menu() } label: {
                line(speaker)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            // As wide as its text, but no wider than the screen: at large sizes the line wraps.
            .fixedSize(horizontal: false, vertical: true)
        } else {
            line(speaker)
                .padding(.vertical, 6)
        }
    }

    /// One text, not a row of them: at large sizes it wraps instead of running past the edge.
    private func line(_ speaker: ParagraphView.SpeakerInfo?) -> Text {
        Text(Self.line(speaker.map { ($0.name, !$0.named && rename != nil) }, start: start))
    }

    /// "Anna  00:12", or "Spreker 3  00:41 · Naam geven" when `naming`.
    static func line(_ speaker: (name: String, naming: Bool)?, start: Double) -> AttributedString {
        func part(_ text: AttributedString, _ font: Font, _ color: Color) -> AttributedString {
            var text = text
            text.font = font
            text.foregroundColor = color
            return text
        }
        let quiet = Color(uiColor: .tertiaryLabel)
        let clock = part(AttributedString(Formatting.clock(start)), .caption.monospacedDigit(), quiet)
        guard let speaker else { return clock }
        var line = part(AttributedString(speaker.name), .footnote.weight(.semibold), .secondary)
        line += part(AttributedString("  "), .footnote, quiet)
        line += clock
        if speaker.naming {
            line += part(AttributedString(" · "), .footnote, quiet)
            line += part(AttributedString(localized: "Naam geven", bundle: .module), .footnote, .accentColor)
        }
        return line
    }
}
#endif

#if os(macOS)
/// A paragraph's speaker: "Anna", or "Spreker 3 · Naam geven". Clicking the name opens `menu`
/// (naming, another speaker); "Naam geven" names them at once.
private struct SpeakerName<MenuContent: View>: View {
    let speaker: ParagraphView.SpeakerInfo
    let rename: ((UInt32) -> Void)?
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let rename {
                Menu { menu() } label: { Text(verbatim: speaker.name) }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                if !speaker.named {
                    Button { rename(speaker.id) } label: { Text("Naam geven", bundle: .module) }
                        .linkButtonStyle()
                        .font(.caption)
                }
            } else {
                Text(verbatim: speaker.name)
            }
        }
        .font(.callout.weight(.semibold))
        .foregroundStyle(.secondary)
    }
}
#endif
