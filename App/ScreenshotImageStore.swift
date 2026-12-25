import Foundation
import UIKit
import ImageIO
import CryptoKit

// MARK: - Compressed Screenshot Payload & Sandbox Temporary Image Store

struct CompressedScreenshotImage: Sendable {
    var data: Data
    var mimeType: String
    var width: Int
    var height: Int
    var sha256: String
    var originalBytes: Int
}

/// Manages screenshot compression (keeping bill large amounts & merchant names crisp
/// without uploading unbounded originals) and sandbox-only temporary storage while
/// jobs await background retry.
///
/// Privacy rules:
/// - Files live only in `Application Support/PendingScreenshotImages/`, excluded from iCloud backup.
/// - Files use `.completeUntilFirstUserAuthentication` so background tasks can read them
///   after first unlock while staying encrypted on disk.
/// - Deleted immediately when a job finishes (success, non-retryable failure/OCR fallback,
///   exhausted retries, duplicate, or abandoned). Expired/orphan leftovers are purged on launch.
/// - Never logs image bytes, base64, or OCR content.
final class ScreenshotImageStore: @unchecked Sendable {
    static let shared = ScreenshotImageStore()

    /// Default compression parameters balanced for bill screenshot legibility and payload size.
    static let defaultMaxLongEdge: CGFloat = 1600
    /// For tall scrolling screenshots (aspect ratio > 2.6), allow longer edge up to 2560px
    /// so horizontal width and font legibility are not crushed.
    static let tallAspectRatioThreshold: CGFloat = 2.6
    static let tallMaxLongEdge: CGFloat = 2560
    static let tallMaxShortEdge: CGFloat = 1080
    static let defaultJPEGQuality: CGFloat = 0.78
    static let maxEncodedBytes: Int = 1_500_000
    static let defaultMaxAgeSeconds: TimeInterval = 72 * 3600

    let directory: URL
    private let lock = NSLock()

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = appSupport.appendingPathComponent("PendingScreenshotImages", isDirectory: true)
        }
    }

    private func ensureDirectoryUnlocked() {
        var dirURL = directory
        if !FileManager.default.fileExists(atPath: dirURL.path) {
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        }
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: dirURL.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
    }

    static func sanitizedFileName(_ raw: String) -> String {
        URL(fileURLWithPath: raw).lastPathComponent
    }

    func fileURL(for fileName: String) -> URL {
        directory.appendingPathComponent(Self.sanitizedFileName(fileName))
    }

    // MARK: - Compression & Scaling

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Detects MIME type strictly from actual encoded image bytes.
    static func mimeType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(8))
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 8 &&
            bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 &&
            bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A {
            return "image/png"
        }
        return "image/jpeg"
    }

    /// Computes target max pixel dimension (long edge) preserving legibility for both normal
    /// phone screenshots and tall scrolling bill screenshots.
    static func targetMaxPixelSize(width: CGFloat, height: CGFloat) -> CGFloat {
        let w = max(1, width)
        let h = max(1, height)
        let longEdge = max(w, h)
        let shortEdge = min(w, h)
        let ratio = longEdge / shortEdge
        if ratio > tallAspectRatioThreshold {
            // Cap short edge to tallMaxShortEdge while keeping long edge <= tallMaxLongEdge.
            let scaleForShort = shortEdge > tallMaxShortEdge ? (tallMaxShortEdge / shortEdge) : 1.0
            let candidateLong = longEdge * scaleForShort
            return min(longEdge, min(candidateLong, tallMaxLongEdge))
        }
        return min(longEdge, defaultMaxLongEdge)
    }

    /// Compresses raw image data (HEIC/PNG/JPEG) via ImageIO downsampling without decoding
    /// full-resolution originals unnecessarily. Always outputs opaque JPEG bytes matching `mimeType`.
    static func compress(data: Data) -> CompressedScreenshotImage? {
        guard !data.isEmpty else { return nil }
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let targetMax = (rawW > 0 && rawH > 0)
                ? targetMaxPixelSize(width: CGFloat(rawW), height: CGFloat(rawH))
                : defaultMaxLongEdge

            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(targetMax.rounded()))
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) {
                let ui = UIImage(cgImage: cg)
                if let encoded = encodeBoundedJPEG(from: ui, originalBytes: data.count) {
                    return encoded
                }
            }
        }
        guard let fallback = UIImage(data: data) else { return nil }
        return compress(image: fallback, originalBytes: data.count)
    }

    /// Compresses a `UIImage` (e.g. pasteboard or picked photo) into opaque JPEG bytes.
    static func compress(image: UIImage, originalBytes: Int = 0) -> CompressedScreenshotImage? {
        let pxW = image.size.width * image.scale
        let pxH = image.size.height * image.scale
        guard pxW > 0, pxH > 0 else { return nil }
        let targetMax = targetMaxPixelSize(width: pxW, height: pxH)
        let longEdge = max(pxW, pxH)
        let scaleFactor = longEdge > targetMax ? (targetMax / longEdge) : 1.0
        let targetSize = CGSize(
            width: max(1, (pxW * scaleFactor).rounded()),
            height: max(1, (pxH * scaleFactor).rounded())
        )
        let rendered = renderOpaque(image: image, size: targetSize)
        return encodeBoundedJPEG(from: rendered, originalBytes: originalBytes)
    }

    private static func renderOpaque(image: UIImage, size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private static func encodeBoundedJPEG(from image: UIImage, originalBytes: Int) -> CompressedScreenshotImage? {
        let qualitySteps: [CGFloat] = [defaultJPEGQuality, 0.68, 0.58]
        for q in qualitySteps {
            if let jpeg = renderOpaque(image: image, size: CGSize(width: max(1, image.size.width.rounded()), height: max(1, image.size.height.rounded())))
                .jpegData(compressionQuality: q),
               !jpeg.isEmpty,
               jpeg.count <= maxEncodedBytes {
                let w = Int((image.size.width * image.scale).rounded())
                let h = Int((image.size.height * image.scale).rounded())
                return CompressedScreenshotImage(
                    data: jpeg,
                    mimeType: mimeType(for: jpeg),
                    width: max(1, w),
                    height: max(1, h),
                    sha256: sha256Hex(jpeg),
                    originalBytes: originalBytes > 0 ? originalBytes : jpeg.count
                )
            }
        }
        // Final size step-down for unusually dense high-entropy screenshots.
        let longEdge = max(image.size.width, image.size.height)
        let shrink = longEdge > 1280 ? (1280 / longEdge) : 0.85
        let smallerSize = CGSize(
            width: max(1, (image.size.width * shrink).rounded()),
            height: max(1, (image.size.height * shrink).rounded())
        )
        let smaller = renderOpaque(image: image, size: smallerSize)
        guard let jpeg = smaller.jpegData(compressionQuality: 0.60), !jpeg.isEmpty else { return nil }
        return CompressedScreenshotImage(
            data: jpeg,
            mimeType: mimeType(for: jpeg),
            width: Int(smallerSize.width.rounded()),
            height: Int(smallerSize.height.rounded()),
            sha256: sha256Hex(jpeg),
            originalBytes: originalBytes > 0 ? originalBytes : jpeg.count
        )
    }

    // MARK: - Temp File Lifecycle

    @discardableResult
    func save(data: Data, for jobId: UUID, fileExtension: String = "jpg", awaitingQueueCommit: Bool = false) throws -> String {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let fileName = "\(jobId.uuidString.lowercased()).\(ext.isEmpty ? "jpg" : ext)"
        lock.lock()
        defer { lock.unlock() }
        ensureDirectoryUnlocked()
        let url = directory.appendingPathComponent(fileName)
        if awaitingQueueCommit {
            try Data().write(to: directory.appendingPathComponent("." + fileName + ".recovery"), options: .atomic)
        }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
        return fileName
    }

    func load(fileName: String?) -> Data? {
        guard let fileName else { return nil }
        let clean = Self.sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let url = directory.appendingPathComponent(clean)
        return try? Data(contentsOf: url)
    }

    func fileExists(fileName: String?) -> Bool {
        guard let fileName else { return false }
        let clean = Self.sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return false }
        lock.lock()
        defer { lock.unlock() }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(clean).path)
    }

    /// The capture path creates this protection before writing the image and releases it after queue commit.
    func releaseQueueCommitProtection(fileName: String) {
        lock.lock()
        defer { lock.unlock() }
        let clean = Self.sanitizedFileName(fileName)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("." + clean + ".recovery"))
    }

    func delete(fileName: String?) {
        guard let fileName else { return }
        let clean = Self.sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return }
        lock.lock()
        defer { lock.unlock() }
        let url = directory.appendingPathComponent(clean)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("." + clean + ".recovery"))
    }

    /// Removes unreferenced orphan files and files older than `maxAgeSeconds`.
    /// Returns counts plus filenames expired by age so the queue can mark affected jobs manual.
    @discardableResult
    func cleanupExpired(
        referencedActiveFileNames: Set<String>,
        protectedFileNames: Set<String> = [],
        maxAgeSeconds: TimeInterval = defaultMaxAgeSeconds,
        now: Date = Date(),
        deleteExpiredReferencedFiles: Bool = true
    ) -> (deletedOrphans: Int, expiredFileNames: Set<String>) {
        let normalizedRefs = Set(referencedActiveFileNames.map { Self.sanitizedFileName($0) })
        let protected = Set(protectedFileNames.map { Self.sanitizedFileName($0) })
        lock.lock()
        defer { lock.unlock() }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, [])
        }
        var deletedOrphans = 0
        var expiredFileNames: Set<String> = []
        for url in urls {
            let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey])
            if rv?.isRegularFile == false { continue }
            let name = url.lastPathComponent
            if protected.contains(name) || FileManager.default.fileExists(atPath: directory.appendingPathComponent("." + name + ".recovery").path) { continue }
            if !normalizedRefs.contains(name) {
                let modified = rv?.contentModificationDate ?? rv?.creationDate ?? now
                guard now.timeIntervalSince(modified) > 60 else { continue }
                if (try? FileManager.default.removeItem(at: url)) != nil {
                    deletedOrphans += 1
                }
                continue
            }
            let modified = rv?.contentModificationDate ?? rv?.creationDate ?? now
            if now.timeIntervalSince(modified) > maxAgeSeconds {
                if deleteExpiredReferencedFiles { try? FileManager.default.removeItem(at: url) }
                expiredFileNames.insert(name)
            }
        }
        return (deletedOrphans, expiredFileNames)
    }
}
