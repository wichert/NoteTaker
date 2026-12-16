import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Vision

/// Text in an image or a scanned page, recognized on this Mac with Vision.
enum TextRecognition {
    /// Vision's language for a recording's language.
    static func recognitionLanguage(_ language: SpokenLanguage) -> Locale.Language {
        Locale.Language(identifier: language == .nl ? "nl-NL" : "en-US")
    }

    /// The image's text, a line per recognized line, top down. `orientation` says how the
    /// image is shown (a photo's EXIF orientation), so "top" is the top as the person sees it.
    static func text(
        in image: CGImage, orientation: CGImagePropertyOrientation = .up, language: SpokenLanguage
    ) async throws -> String {
        var request = RecognizeTextRequest()
        request.recognitionLanguages = [recognitionLanguage(language)]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let observations = try await request.perform(on: image, orientation: orientation)
        // Normalized coordinates start at the bottom left: the top line has the highest y.
        let ordered = observations.sorted { a, b in
            let top = (a.boundingBox.origin.y + a.boundingBox.height, b.boundingBox.origin.y + b.boundingBox.height)
            if abs(top.0 - top.1) > 0.005 { return top.0 > top.1 }
            return a.boundingBox.origin.x < b.boundingBox.origin.x
        }
        return ordered.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    /// The first image in an image file, and how it is to be shown: a phone's photo is often
    /// stored on its side, with an EXIF orientation that turns it.
    static func image(at url: URL) -> (image: CGImage, orientation: CGImagePropertyOrientation)? {
        // Decoded at most `maxPixelSize` on its longest side: a picture of a few KB on disk can
        // claim 30000 by 30000 pixels. The orientation is applied by recognition, not here.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)
            .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
        return (image, orientation)
    }

    /// The longest side a picture is read at, in pixels.
    static let maxPixelSize = 8192

    /// The most pixels a PDF page is drawn with (160 MB at 4 bytes a pixel); a larger page is
    /// drawn smaller.
    static let maxPagePixels: CGFloat = 40_000_000

    /// A PDF page drawn at `scale` times its size on white, for recognition.
    static func image(of page: PDFPage, scale: CGFloat = 2) -> CGImage? {
        guard let ref = page.pageRef else { return nil }
        let box = ref.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = min(scale, (maxPagePixels / (box.width * box.height)).squareRoot())
        let width = Int((box.width * scale).rounded(.up))
        let height = Int((box.height * scale).rounded(.up))
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.origin.x, y: -box.origin.y)
        context.drawPDFPage(ref)
        return context.makeImage()
    }
}
