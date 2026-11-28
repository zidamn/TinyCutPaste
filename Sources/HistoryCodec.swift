import Foundation
import ImageIO
import CoreGraphics

/// Runs in the disposable capture process. Original encodings are never rewritten.
enum HistoryCodec {
    static func prepare(_ payload: HistoryPayload, sourceApplication: String?) throws -> PreparedHistoryEntry {
        try payload.validate()
        guard sourceApplication.map({ $0.utf8.count <= 512 }) ?? true else { throw HistoryFailure.invalidContent }
        var text: [String] = []
        var textBytes = 0
        var pixels = 0
        var imageItems = 0
        var firstImageLabel: String?
        var preview: Data?
        for item in payload.items {
            var containsImage = false
            for representation in item.representations {
                if representation.type == .text {
                    guard representation.data.count <= HistoryLimits.textBytes - textBytes,
                          let value = String(data: representation.data, encoding: .utf8) else { throw HistoryFailure.tooLarge }
                    textBytes += representation.data.count
                    text.append(value)
                    continue
                }
                containsImage = true
                try autoreleasepool {
                    let options = [kCGImageSourceShouldCache: false] as CFDictionary
                    guard let source = CGImageSourceCreateWithData(representation.data as CFData, options),
                          CGImageSourceGetType(source) as String? == representation.type.rawValue,
                          CGImageSourceGetStatus(source) == .statusComplete else { throw HistoryFailure.invalidContent }
                    let frames = CGImageSourceGetCount(source)
                    guard (1...HistoryLimits.imageFrames).contains(frames) else { throw HistoryFailure.tooLarge }
                    for index in 0..<frames {
                        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any],
                              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { throw HistoryFailure.invalidContent }
                        let w = width.int64Value, h = height.int64Value
                        guard w > 0, h > 0, w <= HistoryLimits.imageDimension, h <= HistoryLimits.imageDimension,
                              w * h <= HistoryLimits.imagePixels - pixels else { throw HistoryFailure.tooLarge }
                        pixels += Int(w * h)
                        if firstImageLabel == nil { firstImageLabel = "\(w) × \(h) pixels" + (frames > 1 ? " · \(frames) frames/pages" : "") }
                    }
                    // Every image must support bounded first-frame decoding, even
                    // after the preview is chosen. This is not full-frame validation.
                    // Only the first image is PNG-encoded for the stored preview.
                    let firstFrame = try decodeFirstFrame(source, maximum: HistoryLimits.thumbnailPixels)
                    if preview == nil { preview = try encodePreview(source, firstFrame: firstFrame) }
                }
            }
            if containsImage { imageItems += 1 }
        }
        let combinedText = text.joined(separator: "\n")
        let kind: HistoryMetadata.Kind = imageItems == 0 ? .text : (text.isEmpty ? .image : .mixed)
        let title: String
        if imageItems > 0 {
            title = imageItems == 1 ? "Image · \(firstImageLabel ?? "")" : "\(imageItems) images"
        } else {
            let firstLine = combinedText.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Text"
            title = String(firstLine.prefix(80))
        }
        let metadata = HistoryMetadata(kind: kind, title: title, excerpt: String(combinedText.prefix(400)),
            searchText: combinedText, itemCount: payload.items.count, sourceApplication: sourceApplication, thumbnail: preview)
        return PreparedHistoryEntry(payload: payload, metadata: metadata)
    }

    private static func decodeFirstFrame(_ source: CGImageSource, maximum: Int) throws -> CGImage {
        // Materialize the bounded thumbnail now: later representations will
        // not be rendered by PNG encoding. The original source stays uncached.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maximum, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw HistoryFailure.invalidContent }
        return image
    }

    private static func encodePreview(_ source: CGImageSource, firstFrame: CGImage) throws -> Data {
        var maximum = HistoryLimits.thumbnailPixels
        while maximum >= 64 {
            let image = maximum == HistoryLimits.thumbnailPixels ? firstFrame : try decodeFirstFrame(source, maximum: maximum)
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, HistoryContentType.png.rawValue as CFString, 1, nil) else {
                throw HistoryFailure.invalidContent
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw HistoryFailure.invalidContent }
            if data.length <= HistoryLimits.thumbnailBytes { return data as Data }
            maximum /= 2
        }
        throw HistoryFailure.tooLarge
    }
}
