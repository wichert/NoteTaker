import SttKit
import SwiftUI

/// The transcript as paragraphs; clicking a sentence plays the recording from there, and the
/// sentence being played is highlighted.
struct TranscriptView: View {
    let paragraphs: [Paragraph]
    let player: PlayerModel?

    /// Start times of every sentence, in order, with their (paragraph, sentence) position.
    private var starts: [(Double, Int, Int)] {
        paragraphs.enumerated().flatMap { p, para in
            para.sentences.enumerated().map { s, sentence in (sentence.start, p, s) }
        }
    }

    var body: some View {
        let active = activeSentence()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, paragraph in
                    ParagraphView(
                        paragraph: paragraph, index: index,
                        active: active?.0 == index ? active?.1 : nil
                    )
                    .equatable()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .environment(\.openURL, OpenURLAction { url in
            guard let (p, s) = ParagraphView.position(url), p < paragraphs.count, s < paragraphs[p].sentences.count
            else { return .discarded }
            player?.play(from: paragraphs[p].sentences[s].start)
            return .handled
        })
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
    let paragraph: Paragraph
    let index: Int
    let active: Int?

    static let scheme = "notulist-sentence"

    static func position(_ url: URL) -> (Int, Int)? {
        guard url.scheme == scheme, let host = url.host(), let s = Int(url.lastPathComponent), let p = Int(host)
        else { return nil }
        return (p, s)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: Formatting.clock(paragraph.start))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            Text(attributed)
                .font(.body)
                .lineSpacing(3)
                .textSelection(.enabled)
                .tint(.primary)
        }
    }

    private var attributed: AttributedString {
        var out = AttributedString()
        for (i, sentence) in paragraph.sentences.enumerated() {
            var s = AttributedString(sentence.text)
            s.link = URL(string: "\(Self.scheme)://\(index)/\(i)")
            if i == active { s.backgroundColor = Color.accentColor.opacity(0.18) }
            out += s
            if i < paragraph.sentences.count - 1 { out += AttributedString(" ") }
        }
        return out
    }
}
