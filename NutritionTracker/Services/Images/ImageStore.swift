import Foundation
import CoreVideo
import CoreGraphics
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

/// Stores retained food photos in the app container (spec section 17).
///
/// Only a *relative* path is persisted in SwiftData: the container URL changes
/// between installs and re-signs, so an absolute path would dangle after a
/// Sideloadly reinstall.
enum ImageStore {

    static let directoryName = "FoodPhotos"

    static func directoryURL() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask,
                                                  appropriateFor: nil,
                                                  create: true)
        let directory = support.appendingPathComponent(directoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true)
            // Food photos are personal data and should not go to iCloud backups
            // without the user asking, nor be indexed.
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var mutableDirectory = directory
            try? mutableDirectory.setResourceValues(excluded)
        }
        return directory
    }

    static func url(forRelativePath path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let safeName = (trimmed as NSString).lastPathComponent
        guard !safeName.isEmpty, safeName != ".", safeName != "..", safeName != "/" else {
            return nil
        }
        guard let directory = try? directoryURL() else { return nil }
        return directory.appendingPathComponent(safeName)
    }

    /// Writes JPEG data and returns the relative path to persist.
    @discardableResult
    static func save(jpegData: Data, id: UUID = UUID()) throws -> String {
        let directory = try directoryURL()
        let filename = "\(id.uuidString).jpg"
        let url = directory.appendingPathComponent(filename)
        try jpegData.write(to: url, options: [.atomic, .completeFileProtection])
        return filename
    }

    static func load(relativePath: String) -> Data? {
        guard let url = url(forRelativePath: relativePath) else { return nil }
        return try? Data(contentsOf: url)
    }

    static func delete(relativePath: String) {
        guard let url = url(forRelativePath: relativePath) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes every retained photo. Used by "delete all data" and by turning
    /// the retain-images setting off.
    static func deleteAll() {
        guard let directory = try? directoryURL() else { return }
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in contents {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Deletes any file not referenced by a surviving entry, so turning retention
    /// off or deleting entries does not leak images.
    static func pruneOrphans(referencedPaths: Set<String>) {
        guard let directory = try? directoryURL() else { return }
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in contents where !referencedPaths.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Reads capture date/time metadata from raw image data (JPEG, HEIC, PNG, etc.)
/// before resizing strips EXIF tags.
enum ImageMetadata {

    /// Earliest believable food-photo timestamp (2000-01-01 UTC), filtering out
    /// zeroed EXIF clocks like "0000:00:00 00:00:00" or 1970 epoch defaults.
    private static let minimumPlausibleDate = Date(timeIntervalSince1970: 946_684_800)

    /// Returns when the photo was taken, from its EXIF or TIFF metadata, or nil
    /// when the image has no usable timestamp (e.g. a screenshot).
    static func captureDate(from data: Data,
                            now: Date = .now,
                            timeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        else { return nil }

        var candidate: Date?
        if let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            if let raw = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String {
                let offset = exif[kCGImagePropertyExifOffsetTimeOriginal as String] as? String
                candidate = parseExifDate(raw, offset: offset, timeZone: timeZone)
            }
            if candidate == nil,
               let raw = exif[kCGImagePropertyExifDateTimeDigitized as String] as? String {
                let offset = exif[kCGImagePropertyExifOffsetTimeDigitized as String] as? String
                candidate = parseExifDate(raw, offset: offset, timeZone: timeZone)
            }
        }
        if candidate == nil,
           let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any],
           let raw = tiff[kCGImagePropertyTIFFDateTime as String] as? String {
            candidate = parseExifDate(raw, offset: nil, timeZone: timeZone)
        }

        guard let date = candidate,
              date >= minimumPlausibleDate,
              date.timeIntervalSince(now) <= 15 * 60 else { return nil }
        return date
    }

    /// Parses EXIF timestamps (`"yyyy:MM:dd HH:mm:ss"`) with an optional EXIF
    /// offset (`"+08:00"`, `"-05:00"`, `"+0800"`, `"Z"`). Falls back to
    /// `timeZone` when no offset tag is present.
    static func parseExifDate(_ raw: String,
                              offset: String? = nil,
                              timeZone: TimeZone = .autoupdatingCurrent) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("0000:") else { return nil }

        let resolvedTimeZone = offset.flatMap(parseOffset) ?? timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = resolvedTimeZone
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: trimmed)
    }

    private static func parseOffset(_ raw: String) -> TimeZone? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "Z" || trimmed == "z" { return TimeZone(secondsFromGMT: 0) }
        let cleaned = trimmed.replacingOccurrences(of: ":", with: "")
        guard cleaned.count == 5,
              let signChar = cleaned.first,
              signChar == "+" || signChar == "-",
              let hours = Int(cleaned.dropFirst().prefix(2)),
              let minutes = Int(cleaned.dropFirst(3).prefix(2)),
              hours <= 14, minutes < 60 else { return nil }
        let sign = signChar == "-" ? -1 : 1
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }
}

#if canImport(UIKit)

/// Decodes, downsizes and normalises an image exactly once before inference
/// (spec section 40).
enum ImagePreparer {

    /// Resizes so the longest edge is `targetEdge`, then produces both a
    /// pixel buffer for Core ML and JPEG bytes for storage.
    static func prepare(image: UIImage,
                        targetEdge: CGFloat = PreparedImage.targetEdge,
                        jpegQuality: CGFloat = 0.8) throws -> PreparedImage {
        let normalised = image.normalisedOrientation()
        let resized = normalised.resized(longestEdge: targetEdge)

        guard let jpegData = resized.jpegData(compressionQuality: jpegQuality) else {
            throw AIServiceError.invalidImage
        }
        guard let pixelBuffer = resized.pixelBuffer() else {
            throw AIServiceError.invalidImage
        }

        return PreparedImage(pixelBuffer: pixelBuffer,
                             pixelSize: resized.size,
                             jpegData: jpegData)
    }

    /// Long edge for photos sent to the assistant. Far larger than the food
    /// model's input: at 640 px a menu's small print and tick marks blur, and
    /// the model guesses selections that aren't there. 1600 px keeps menu text
    /// and labels readable while staying a few hundred KB.
    static let assistantEdge: CGFloat = 1600

    /// JPEG for the assistant only - no pixel buffer, which only Core ML needs.
    static func assistantJPEG(from image: UIImage) -> Data? {
        image.normalisedOrientation()
            .resized(longestEdge: assistantEdge)
            .jpegData(compressionQuality: 0.8)
    }

    /// Single-pass ImageIO downsample-and-orient directly from raw file bytes,
    /// avoiding a full-resolution uncompressed bitmap allocation for 12-48 MP
    /// library photos.
    static func assistantJPEG(from data: Data) -> Data? {
        if let downsampled = downsampledImage(from: data, maxPixelSize: assistantEdge),
           let jpeg = downsampled.jpegData(compressionQuality: 0.8) {
            return jpeg
        }
        guard let image = UIImage(data: data) else { return nil }
        return assistantJPEG(from: image)
    }

    /// Downsamples image bytes with ImageIO while applying EXIF orientation.
    static func downsampledImage(from data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize.rounded())
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func prepare(data: Data,
                        targetEdge: CGFloat = PreparedImage.targetEdge) throws -> PreparedImage {
        guard let image = UIImage(data: data) else { throw AIServiceError.invalidImage }
        return try prepare(image: image, targetEdge: targetEdge)
    }
}

extension UIImage {

    /// Bakes the EXIF orientation into the pixels. Without this, a photo taken
    /// in portrait is fed to the model rotated.
    func normalisedOrientation() -> UIImage {
        guard imageOrientation != .up else { return self }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func resized(longestEdge: CGFloat) -> UIImage {
        let maxDimension = max(size.width, size.height)
        guard maxDimension > longestEdge, maxDimension > 0 else { return self }
        let scale = longestEdge / maxDimension
        let newSize = CGSize(width: (size.width * scale).rounded(),
                             height: (size.height * scale).rounded())

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    /// 32-bit BGRA pixel buffer, which is what Vision and Core ML image inputs
    /// expect.
    func pixelBuffer() -> CVPixelBuffer? {
        guard let cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]

        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let colourSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: colourSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }
}

#endif
