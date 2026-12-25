import Foundation
import UIKit
import ImageIO
import CryptoKit

enum DiaryPhotoError: LocalizedError {
    case unreadableImage
    case encodeFailed
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            return "无法读取这张照片，换一张试试"
        case .encodeFailed:
            return "照片压缩失败"
        case .saveFailed(let msg):
            return "照片保存失败：\(msg)"
        }
    }
}

/// Manages local compressed diary photos in Application Support/Diary/photos/
/// with NSFileProtectionComplete and memory-safe thumbnail caching.
enum DiaryPhotoStore {
    static let maxLongEdge: CGFloat = 2048
    static let jpegQuality: CGFloat = 0.8
    static let slimmedLongEdge: CGFloat = 400
    static let slimmedJPEGQuality: CGFloat = 0.78

    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 40 * 1024 * 1024
        return cache
    }()

    static func photosDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport
            .appendingPathComponent("Diary", isDirectory: true)
            .appendingPathComponent("photos", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dir.path)
        return dir
    }

    static func sanitizedFileName(_ raw: String) -> String {
        URL(fileURLWithPath: raw).lastPathComponent
    }

    static func fileURL(for fileName: String) -> URL {
        photosDirectory().appendingPathComponent(sanitizedFileName(fileName))
    }

    static func fileExists(_ fileName: String) -> Bool {
        let clean = sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != "." , clean != ".." else { return false }
        return FileManager.default.fileExists(atPath: fileURL(for: clean).path)
    }

    /// Compresses raw image data off the main actor (long edge <= 2048, JPEG ~0.8)
    /// and writes it atomically into Application Support/Diary/photos/.
    static func saveCompressed(data: Data, initialState: DiaryPhotoUploadState = .localOnly) async throws -> DiaryPhoto {
        let jpegData = try await Task.detached(priority: .userInitiated) {
            try compressToJPEG(data: data)
        }.value
        return try writeJPEG(jpegData, initialState: initialState)
    }

    /// Compresses a camera UIImage off the main actor (long edge <= 2048, JPEG ~0.8).
    static func saveCompressed(image: UIImage, initialState: DiaryPhotoUploadState = .localOnly) async throws -> DiaryPhoto {
        let jpegData = try await Task.detached(priority: .userInitiated) {
            try compressToJPEG(image: image)
        }.value
        return try writeJPEG(jpegData, initialState: initialState)
    }

    private static func writeJPEG(_ data: Data, initialState: DiaryPhotoUploadState) throws -> DiaryPhoto {
        let id = UUID()
        let fileName = "\(id.uuidString.lowercased()).jpg"
        let url = fileURL(for: fileName)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        } catch {
            throw DiaryPhotoError.saveFailed(error.localizedDescription)
        }
        return DiaryPhoto(
            id: id,
            localFileName: fileName,
            createdAt: Date(),
            ossKey: nil,
            ossURL: nil,
            uploadState: initialState,
            lastUploadError: nil
        )
    }

    static func deleteLocalFile(fileName: String) {
        let clean = sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return }
        let url = fileURL(for: clean)
        try? FileManager.default.removeItem(at: url)
        thumbnailCache.removeObject(forKey: clean as NSString)
    }

    static func readData(fileName: String) -> Data? {
        let clean = sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return nil }
        return try? Data(contentsOf: fileURL(for: clean))
    }

    static func loadFullImage(fileName: String) -> UIImage? {
        let clean = sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return nil }
        return UIImage(contentsOfFile: fileURL(for: clean).path)
    }

    static func loadThumbnail(fileName: String, maxPixelSize: CGFloat = 480) -> UIImage? {
        let clean = sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return nil }
        let cacheKey = clean as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }
        let url = fileURL(for: clean)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }

        let image: UIImage?
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(120, Int(maxPixelSize.rounded()))
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                image = UIImage(cgImage: cg)
            } else {
                image = UIImage(contentsOfFile: url.path)
            }
        } else {
            image = UIImage(contentsOfFile: url.path)
        }

        if let image {
            let cost = Int(image.size.width * image.size.height * 4)
            thumbnailCache.setObject(image, forKey: cacheKey, cost: cost)
        }
        return image
    }

    static func totalStorageBytes() -> Int64 {
        let dir = photosDirectory()
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for u in urls {
            if let values = try? u.resourceValues(forKeys: [.fileSizeKey]),
               let sz = values.fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    static func formattedSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    // MARK: - Local Slimming (after confirmed OSS upload) & Full-Size OSS Cache

    /// Replaces a local original photo with a ~400px-long-edge thumbnail atomically.
    /// ONLY call this after the OSS upload is confirmed persisted in SQLite.
    static func slimLocalFileToThumbnail(fileName: String) async -> Bool {
        let clean = sanitizedFileName(fileName)
        guard !clean.isEmpty, clean != ".", clean != ".." else { return false }
        let targetURL = fileURL(for: clean)
        guard FileManager.default.fileExists(atPath: targetURL.path) else { return false }
        let ok = await Task.detached(priority: .utility) { () -> Bool in
            guard let originalData = try? Data(contentsOf: targetURL), !originalData.isEmpty else { return false }
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithData(originalData as CFData, srcOpts as CFDictionary) else {
                return false
            }
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
            let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
            let naturalMax = max(w, h)
            let targetMax = naturalMax > 0 ? min(naturalMax, Double(slimmedLongEdge)) : Double(slimmedLongEdge)

            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(targetMax.rounded()))
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary),
                  let thumbJPEG = UIImage(cgImage: cg).jpegData(compressionQuality: slimmedJPEGQuality),
                  !thumbJPEG.isEmpty else {
                return false
            }
            // Write thumbnail only if it actually shrinks the file or original exceeds slimmedLongEdge
            guard thumbJPEG.count < originalData.count || naturalMax > Double(slimmedLongEdge) else {
                return true
            }
            do {
                try thumbJPEG.write(to: targetURL, options: .atomic)
                try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: targetURL.path)
                return true
            } catch {
                return false
            }
        }.value
        if ok {
            thumbnailCache.removeObject(forKey: clean as NSString)
        }
        return ok
    }

    static func ossFullCacheDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("DiaryOSSFull", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func ossCacheURL(for ossKey: String) -> URL {
        let digest = SHA256.hash(data: Data(ossKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return ossFullCacheDirectory().appendingPathComponent("\(hex).jpg")
    }

    static func loadCachedOSSImage(for ossKey: String) -> UIImage? {
        let url = ossCacheURL(for: ossKey)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }

    static func saveCachedOSSImage(data: Data, for ossKey: String) {
        guard !data.isEmpty else { return }
        let url = ossCacheURL(for: ossKey)
        try? data.write(to: url, options: .atomic)
    }

    static func ossCacheStorageBytes() -> Int64 {
        let dir = ossFullCacheDirectory()
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for u in urls {
            if let values = try? u.resourceValues(forKeys: [.fileSizeKey]),
               let sz = values.fileSize {
                total += Int64(sz)
            }
        }
        return total
    }

    static func clearOSSFullCache() {
        let dir = ossFullCacheDirectory()
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Compression Helpers

    private static func compressToJPEG(data: Data) throws -> Data {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            guard let fallback = UIImage(data: data) else {
                throw DiaryPhotoError.unreadableImage
            }
            return try compressToJPEG(image: fallback)
        }

        // Read pixel dimensions to avoid upscaling images already <= maxLongEdge.
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let naturalMax = max(width, height)
        let targetMax = naturalMax > 0 ? min(naturalMax, Double(maxLongEdge)) : Double(maxLongEdge)

        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(targetMax.rounded()))
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary) {
            let rendered = UIImage(cgImage: cg)
            if let jpeg = rendered.jpegData(compressionQuality: jpegQuality), !jpeg.isEmpty {
                return jpeg
            }
        }

        guard let fallback = UIImage(data: data) else {
            throw DiaryPhotoError.unreadableImage
        }
        return try compressToJPEG(image: fallback)
    }

    static func compressToJPEG(image: UIImage) throws -> Data {
        let size = image.size
        guard size.width > 0, size.height > 0 else {
            throw DiaryPhotoError.unreadableImage
        }
        let maxDim = max(size.width, size.height)
        let scaleFactor = maxDim > maxLongEdge ? (maxLongEdge / maxDim) : 1.0
        let targetSize = CGSize(
            width: max(1, (size.width * scaleFactor).rounded()),
            height: max(1, (size.height * scaleFactor).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let normalized = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let jpeg = normalized.jpegData(compressionQuality: jpegQuality), !jpeg.isEmpty else {
            throw DiaryPhotoError.encodeFailed
        }
        return jpeg
    }
}
