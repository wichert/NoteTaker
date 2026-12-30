import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import NoteTakerUI

/// The moving icon on the setup screen (issue 29): it starts as the design's icon, the quill
/// writes at the end of its line, and nothing jumps, also where the line begins again.
struct AppIconTests {
    /// Moments a frame apart, over a few lines.
    static let frame = 1.0 / 30
    static let times = (0..<Int(4 * AppIconMoment.period * 30)).map { Double($0) * frame }

    @Test func itStartsAsTheDesignsIcon() {
        #expect(AppIconMoment(at: 0) == .still)
        #expect(AppIconMoment.still.barHeights == [120, 260, 420, 300, 560, 420, 640, 380, 520, 300, 400, 200, 260, 120])
        #expect(AppIconMoment.still.nib == CGPoint(x: 380, y: 770))
        #expect(AppIconDesign.line(written: 1).currentPoint == AppIconMoment.still.nib)
    }

    @Test func theNibIsAtTheEndOfTheLineItWrites() throws {
        let writing = Self.times.map { AppIconMoment(at: $0) }.filter { $0.written < 1 }
        #expect(writing.count > 300)
        for moment in writing where moment.written > 0.001 {
            #expect(AppIconDesign.line(written: moment.written).currentPoint == moment.nib)
        }
        // On the design's line: between its ends, and never back while it writes.
        for (a, b) in zip(writing, writing.dropFirst()) where b.written > 0.01 {
            #expect(b.written >= a.written)
            #expect(b.nib.x >= a.nib.x)
            #expect((AppIconDesign.lineStart.x...AppIconDesign.nib.x).contains(b.nib.x))
        }
    }

    @Test func theBarsMoveWithinTheirRange() {
        for bar in AppIconDesign.waveHeights.indices {
            let design = AppIconDesign.waveHeights[bar]
            let heights = Self.times.map { AppIconMoment(at: $0).barHeights[bar] }
            #expect(heights.allSatisfy { $0 >= design * 0.3 - 0.001 && $0 <= design * 1.1 + 0.001 })
            // It really moves: quiet moments and loud ones.
            #expect(heights.min()! < design * 0.45)
            #expect(heights.max()! > design * 0.8)
        }
    }

    @Test func nothingJumps() {
        for (a, b) in zip(Self.times, Self.times.dropFirst()) {
            let (a, b) = (AppIconMoment(at: a), AppIconMoment(at: b))
            #expect(hypot(b.nib.x - a.nib.x, b.nib.y - a.nib.y) < 20) // of 1024: under 2 points
            #expect(abs(b.lean - a.lean) < 1.5)
            #expect(abs(b.ink - a.ink) < 0.25)
            #expect(zip(a.barHeights, b.barHeights).allSatisfy { abs($0 - $1) < 80 })
            // The line goes from written to not only once its ink is gone.
            if b.written < a.written { #expect(a.ink < 0.01 && b.ink < 0.25) }
        }
    }

    @Test func aPauseIsNotPartOfTheMotion() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var clock = AnimatedAppIcon.Clock()
        #expect(clock.time(at: start) == 0)
        clock.set(running: true, at: start)
        #expect(clock.time(at: start + 2) == 2)
        clock.set(running: false, at: start + 2)
        #expect(clock.time(at: start + 60) == 2)
        clock.set(running: true, at: start + 60)
        #expect(clock.time(at: start + 61) == 3)
    }

    @MainActor @Test func itMovesOnlyInFront() {
        #expect(AnimatedAppIcon.runs(reduceMotion: false, phase: .active))
        #expect(!AnimatedAppIcon.runs(reduceMotion: true, phase: .active))
        #expect(!AnimatedAppIcon.runs(reduceMotion: false, phase: .inactive))
        // A Mac window behind another app, whose scene is still active.
        #expect(!AnimatedAppIcon.runs(reduceMotion: false, phase: .active, appearsActive: false))
    }

    #if os(macOS)
    /// The shapes are drawn twice: here, and by the script the app's icon comes from.
    @MainActor @Test func theStillIconIsTheDesigns() throws {
        let design = URL(filePath: #filePath).appending(path: "../../../../../../../docs/design/icon").standardized
        let source = try #require(CGImageSourceCreateWithURL(design.appending(path: "preview.png") as CFURL, nil))
        let preview = try pixels(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let drawn = try pixels(drawn(AppIconPicture(moment: .still, size: 1024), side: 1024))
        func different(by step: Int) -> Int { zip(preview, drawn).count { abs(Int($0) - Int($1)) > step } }
        #expect(different(by: 10) < 300)
        // Another color or opacity is a small difference, but over a large part of the icon.
        #expect(different(by: 3) < 2000)

        // A bar that is a little longer is too few of them.
        let script = try String(contentsOf: design.appending(path: "make_icon.py"), encoding: .utf8)
        let heights = AppIconDesign.waveHeights.map { "\(Int($0))" }.joined(separator: ", ")
        #expect(script.contains("WAVE_HEIGHTS = [\(heights)]"))
    }

    /// Without the GPU. `ImageRenderer.cgImage` leaves the drawing to it, and gives an empty picture
    /// when that takes more than 2 seconds, as it can on CI.
    @MainActor private func drawn(_ view: some View, side: Int) throws -> CGImage? {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ImageRenderer(content: view).render { _, draw in draw(context) }
        return context.makeImage()
    }

    /// Scaled down to 256 by 256 pixels, 4 bytes each: how the edges are drawn matters less then.
    private func pixels(_ image: CGImage?) throws -> [UInt8] {
        let image = try #require(image)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let side = 256
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return bytes
    }
    #endif
}
