import SwiftUI

/// The app icon on the setup screen, moving: the sound wave as if someone speaks, and the quill
/// writing its line. The still icon with Reduce Motion. Decorative, so hidden from VoiceOver.
struct AnimatedAppIcon: View {
    var size: CGFloat = 88
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #endif
    @State private var clock = Clock()

    private var runs: Bool {
        #if os(macOS)
        Self.runs(reduceMotion: reduceMotion, phase: phase, appearsActive: appearsActive)
        #else
        Self.runs(reduceMotion: reduceMotion, phase: phase)
        #endif
    }

    /// Only in front. The Mac's scene stays active behind other apps, also when nothing of it can
    /// be seen: there the window has to look active too.
    static func runs(reduceMotion: Bool, phase: ScenePhase, appearsActive: Bool = true) -> Bool {
        !reduceMotion && phase == .active && appearsActive
    }

    var body: some View {
        // It runs during the whole download, so at most 30 frames a second, and none while the app
        // isn't in front.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !runs)) { context in
            AppIconPicture(
                moment: reduceMotion ? .still : AppIconMoment(at: clock.time(at: context.date)), size: size)
        }
        .background {
            AppIconDesign.shape(size: size)
                .fill(AppIconDesign.bottom)
                .shadow(color: .black.opacity(0.22), radius: size * 0.04, y: size * 0.02)
        }
        .onChange(of: runs, initial: true) {
            if reduceMotion { clock = Clock() } else { clock.set(running: runs, at: .now) }
        }
        .accessibilityHidden(true)
    }

    /// The seconds the icon has moved, without the pauses: after one it goes on where it was.
    struct Clock {
        private var elapsed: TimeInterval = 0
        private var since: Date?

        func time(at date: Date) -> TimeInterval {
            elapsed + (since.map { max(0, date.timeIntervalSince($0)) } ?? 0)
        }

        mutating func set(running: Bool, at date: Date) {
            elapsed = time(at: date)
            since = running ? date : nil
        }
    }
}

/// What moves in the icon, at one moment: a pure function of the time, in the design's units.
struct AppIconMoment: Equatable {
    var barHeights: [CGFloat]
    /// How much of the line is written, 0…1, and how strong its ink still is.
    var written: CGFloat
    var ink: CGFloat
    /// Where the quill's nib is, and how far the quill leans from the design's angle, in degrees.
    var nib: CGPoint
    var lean: CGFloat

    /// The design's icon: the line written, the nib at its end.
    static let still = AppIconMoment(
        barHeights: AppIconDesign.waveHeights, written: 1, ink: 1, nib: AppIconDesign.nib, lean: 0)

    // One line, in seconds: the finished icon, the quill back to the start while the ink fades, and
    // writing.
    static let rest = 1.3
    static let back = 1.2
    static let writing = 3.7
    static let period = rest + back + writing

    /// How far the bars go down and up, as a part of the design's height.
    static let barRange: ClosedRange<CGFloat> = 0.3...1.1
}

extension AppIconMoment {
    /// It starts as the still icon.
    init(at time: TimeInterval) {
        self = .still
        barHeights = AppIconDesign.waveHeights.enumerated().map { bar, height in
            height * (1 + (Self.level(bar: bar, at: time) - 1) * Self.ease(time / 0.8))
        }

        let t = time.truncatingRemainder(dividingBy: Self.period)
        if t < Self.rest {
            // The finished line.
        } else if t < Self.rest + Self.back {
            let u = (t - Self.rest) / Self.back
            let along = Self.ease(u), up = pow(sin(.pi * u), 2)
            let start = AppIconDesign.lineStart, end = AppIconDesign.nib
            nib = CGPoint(x: end.x + (start.x - end.x) * along, y: end.y + (start.y - end.y) * along - 64 * up)
            lean = 5 * up
            ink = 1 - Self.ease(u / 0.6)
        } else {
            let u = (t - Self.rest - Self.back) / Self.writing
            // A hand goes in strokes: faster and slower, never back, the feather rocking along.
            let even = (u + Self.ease(u)) / 2
            let strokes = 2 * .pi * 4 * even
            written = even - 0.7 * sin(strokes) / (2 * .pi * 4)
            nib = AppIconDesign.line(written: written).currentPoint ?? AppIconDesign.lineStart
            lean = 4 * sin(strokes) * sin(.pi * u)
            // The first dot comes up instead of popping in.
            ink = Self.ease(u / 0.06)
        }
    }

    /// How loud a bar is, within ``barRange``: phrases with short pauses between them, in them
    /// syllables that spread from the middle outwards, and a little of each bar's own.
    static func level(bar: Int, at time: TimeInterval) -> CGFloat {
        let middle = Double(AppIconDesign.waveHeights.count - 1) / 2
        let t = time - abs(Double(bar) - middle) * 0.045
        let phrase = ease(noise(t * 0.8, seed: 1) * 1.6)
        let syllable = noise(t * 3.2, seed: 2)
        let own = noise(t * 2.1, seed: 10 + bar)
        let loud = (0.15 + 0.85 * phrase) * (0.4 * syllable + 0.6 * own)
        // Two random numbers together are seldom near 1: spread them.
        return barRange.lowerBound + (barRange.upperBound - barRange.lowerBound) * ease(loud * 1.2)
    }

    /// 0…1, slow at both ends; outside it, the nearest end.
    private static func ease(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// Random numbers 0…1, one per whole `x`, and smoothly from each to the next: the same for the
    /// same `x` and seed.
    private static func noise(_ x: Double, seed: Int) -> Double {
        func value(_ i: Int) -> Double {
            var h = UInt64(bitPattern: Int64(i &* 7919 &+ seed)) &* 0x9E37_79B9_7F4A_7C15
            h = (h ^ (h >> 30)) &* 0xBF58_476D_1CE4_E5B9
            h = (h ^ (h >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((h ^ (h >> 31)) >> 11) / Double(1 << 53)
        }
        let i = x.rounded(.down)
        return value(Int(i)) + (value(Int(i) + 1) - value(Int(i))) * ease(x - i)
    }
}

/// The icon at one moment; `.still` is the design's preview.
struct AppIconPicture: View {
    let moment: AppIconMoment
    let size: CGFloat

    var body: some View {
        let scale = size / AppIconDesign.side
        ZStack {
            AppIconDesign.shape(size: size)
                .fill(LinearGradient(colors: [AppIconDesign.top, AppIconDesign.bottom], startPoint: .top, endPoint: .bottom))
            Canvas { context, _ in
                context.scaleBy(x: scale, y: scale)
                for (bar, height) in moment.barHeights.enumerated() {
                    context.stroke(
                        AppIconDesign.bar(bar, height: height),
                        with: .color(AppIconDesign.paper.opacity(AppIconDesign.waveOpacity)),
                        style: StrokeStyle(lineWidth: 30, lineCap: .round))
                }
                context.stroke(
                    AppIconDesign.line(written: moment.written),
                    with: .color(AppIconDesign.paper.opacity(0.95 * moment.ink)),
                    style: StrokeStyle(lineWidth: 22, lineCap: .round, lineJoin: .round))
            }
            // Drawn once, then only moved.
            Quill()
                .rotationEffect(
                    .degrees(moment.lean),
                    anchor: UnitPoint(
                        x: AppIconDesign.nib.x / AppIconDesign.side, y: AppIconDesign.nib.y / AppIconDesign.side))
                .offset(
                    x: (moment.nib.x - AppIconDesign.nib.x) * scale, y: (moment.nib.y - AppIconDesign.nib.y) * scale)
        }
        .frame(width: size, height: size)
    }

    /// The quill where the design has it, with its shadow.
    private struct Quill: View {
        var body: some View {
            Canvas { context, size in
                let scale = size.width / AppIconDesign.side
                context.scaleBy(x: scale, y: scale)
                context.addFilter(.shadow(
                    color: AppIconDesign.color(0x0b2547).opacity(0.35), radius: 16 * scale, y: 14 * scale))
                context.drawLayer { AppIconDesign.drawQuill(in: &$0) }
            }
        }
    }
}

/// The icon's shapes and colors, those of `docs/design/icon/make_icon.py` with its names and
/// units (1024 a side): change them there too. `AppIconTests` compares the still icon with the
/// script's `preview.png`.
enum AppIconDesign {
    static let side: CGFloat = 1024
    static let paper = color(0xfffdf8)
    static let top = color(0x4b95e0)
    static let bottom = color(0x1b57a3)

    static let waveHeights: [CGFloat] = [120, 260, 420, 300, 560, 420, 640, 380, 520, 300, 400, 200, 260, 120]
    static let waveOpacity = 0.18

    /// Where the line starts, and where it ends in the design: at the quill's nib.
    static let lineStart = CGPoint(x: 170, y: 790)
    static let nib = CGPoint(x: 380, y: 770)

    static func shape(size: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: size * 226 / side, style: .circular)
    }

    static func bar(_ index: Int, height: CGFloat) -> Path {
        let x = side / 2 + 54 * (CGFloat(index) - CGFloat(waveHeights.count - 1) / 2)
        return Path {
            $0.move(to: CGPoint(x: x, y: (side - height) / 2))
            $0.addLine(to: CGPoint(x: x, y: (side + height) / 2))
        }
    }

    /// The line, as far as it is written (0…1 of its length).
    static func line(written: CGFloat) -> Path {
        written >= 1 ? wholeLine : wholeLine.trimmedPath(from: 0, to: max(0, written))
    }

    private static let wholeLine = Path {
        $0.move(to: lineStart)
        $0.addCurve(
            to: CGPoint(x: 275, y: 790), control1: CGPoint(x: 207.8, y: 762), control2: CGPoint(x: 237.2, y: 812.4))
        $0.addCurve(to: nib, control1: CGPoint(x: 312.8, y: 767.6), control2: CGPoint(x: 342.2, y: 776))
    }

    static func drawQuill(in context: inout GraphicsContext) {
        /// Pointing up from the nib at (0, 0), `y` up: rotated into place by the context.
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: -y) }
        let l: CGFloat = 560, v: CGFloat = 150, w: CGFloat = 1.45

        context.translateBy(x: nib.x, y: nib.y)
        context.rotate(by: .degrees(36))
        context.scaleBy(x: 1.16, y: 1.16)

        let rightVane = Path {
            $0.move(to: p(3, v + 10))
            $0.addCurve(to: p(52 * w, v + 190), control1: p(26 * w, v + 60), control2: p(50 * w, v + 120))
            $0.addLine(to: p(40 * w, v + 206))
            $0.addCurve(to: p(3, l + 6), control1: p(50 * w, v + 280), control2: p(40 * w, l - 70))
            $0.closeSubpath()
        }
        fill(rightVane, from: 0xe3ebf4, to: 0xc9d7e7, in: context)
        let leftVane = Path {
            $0.move(to: p(0, v))
            $0.addCurve(to: p(-76 * w, v + 250), control1: p(-34 * w, v + 50), control2: p(-74 * w, v + 150))
            $0.addLine(to: p(-58 * w, v + 262))
            $0.addCurve(to: p(-26 * w, l - 30), control1: p(-62 * w, v + 320), control2: p(-50 * w, l - 80))
            $0.addCurve(to: p(3, l + 6), control1: p(-14 * w, l - 8), control2: p(-4 * w, l))
            $0.addLine(to: p(3, v))
            $0.closeSubpath()
        }
        fill(leftVane, from: 0xeef3f9, to: 0xffffff, in: context)
        for y in [240, 300, 360] as [CGFloat] {
            let barb = Path {
                $0.move(to: p(1, y))
                $0.addCurve(to: p(-44 * w, y + 34), control1: p(-14 * w, y + 8), control2: p(-30 * w, y + 20))
            }
            context.stroke(barb, with: .color(color(0xc9d7e7)), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        }
        let shaft = Path { $0.addLines([p(-6, 40), p(6, 40), p(8, v + 10), p(-8, v + 10)]) }
        context.fill(shaft, with: .color(color(0xf4efe2)))
        let rachis = Path {
            $0.move(to: p(0, v - 4))
            $0.addCurve(to: p(3, l + 2), control1: p(1, v + 150), control2: p(2, l - 120))
        }
        context.stroke(rachis, with: .color(color(0xb8c8dc)), style: StrokeStyle(lineWidth: 5, lineCap: .round))
        context.fill(Path { $0.addLines([p(0, 0), p(-10, 44), p(10, 44)]) }, with: .color(color(0x17365e)))
        context.stroke(
            Path { $0.addLines([p(0, 6), p(0, 30)]) }, with: .color(color(0xf4efe2)),
            style: StrokeStyle(lineWidth: 3, lineCap: .round))
    }

    /// A shape shaded from its left side to its right.
    private static func fill(_ path: Path, from left: UInt32, to right: UInt32, in context: GraphicsContext) {
        let box = path.cgPath.boundingBoxOfPath
        context.fill(path, with: .linearGradient(
            Gradient(colors: [color(left), color(right)]),
            startPoint: CGPoint(x: box.minX, y: 0), endPoint: CGPoint(x: box.maxX, y: 0)))
    }

    static func color(_ hex: UInt32) -> Color {
        Color(
            .sRGB, red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255,
            blue: Double(hex & 0xff) / 255)
    }
}

#Preview {
    AnimatedAppIcon().padding(40)
}
