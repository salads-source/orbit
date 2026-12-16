import CoreGraphics
import Foundation
import ImageIO
import OrbitCore
import Vision

/// Runs only on the local machine. The upper bounds apply before image decompression.
public actor LocalOCR {
    public init() {}

    public func recognize(encoded: String, width: Int, height: Int) -> OCRResult {
        guard encoded.utf8.count <= 3_000_000, let bytes = Data(base64Encoded: encoded),
            let source = CGImageSourceCreateWithData(bytes as CFData, nil),
            CGImageSourceGetCount(source) == 1,
            let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let pixelWidth = meta[kCGImagePropertyPixelWidth] as? Int,
            let pixelHeight = meta[kCGImagePropertyPixelHeight] as? Int,
            (1...8192).contains(pixelWidth), (1...8192).contains(pixelHeight),
            pixelWidth * pixelHeight <= 12_000_000,
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return .unavailable }
        return Self.recognize(image, width: width, height: height)
    }

    public static func recognize(_ image: CGImage, width: Int, height: Int) -> OCRResult {
        guard !Task.isCancelled, (1...65536).contains(width), (1...65536).contains(height),
            image.width > 0, image.height > 0,
            abs(Double(image.width) / Double(width) - Double(image.height) / Double(height))
                <= max(1 / Double(width), 1 / Double(height)) * 2
        else { return .unavailable }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.003
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return .unavailable }
        guard let results = request.results, !Task.isCancelled, results.count <= 1500 else {
            return .unavailable
        }
        var output = [Element]()
        var total = 0
        for result in results {
            guard let candidate = result.topCandidates(1).first else { return .unavailable }
            total += candidate.string.utf8.count
            guard total < 100_000, candidate.string.utf8.count < 8192 else { return .unavailable }
            let rect = viewport(result.boundingBox, width: width, height: height)
            guard rect.valid else { return .unavailable }
            output.append(
                Element(
                    id: "ocr_\(output.count)", role: "ocr", text: candidate.string,
                    bounds: rect, sensitive: candidate.confidence < 0.45))
        }
        return OCRResult(ocrComplete: true, ocr: output)
    }

    /// Vision uses a normalised bottom-left origin, the wire uses top-left viewport points.
    public static func viewport(_ region: CGRect, width: Int, height: Int) -> Rect {
        let w = Double(width), h = Double(height)
        let bounds = CGRect(
            x: region.minX * w, y: (1 - region.maxY) * h,
            width: region.width * w, height: region.height * h)
        return Rect(bounds.insetBy(dx: -2, dy: -2).intersection(CGRect(x: 0, y: 0, width: w, height: h)))
    }
}
