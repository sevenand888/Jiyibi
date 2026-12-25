// Build 29 image paste support tests:
// - Pure text paste is never swallowed (including rich text + image)
// - Image-only & browser image+URL paste route to the image preview pipeline
// - Single item with multiple image UTIs counts as 1 image and prefers compressed format
// - Multi-image pasteboards truncate cleanly to Chat (1) and Diary (9) limits with explicit notices
// - NSItemProvider async loading handles truncation and unreadable/empty inputs safely
// - Pasted bytes round-trip through DiaryPhotoStore.saveCompressed(data:) (same path as manual upload)
import Foundation
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Bookkeeping

struct Build29ImagePasteTests {
    private func makePNGData(width: Int = 24, height: Int = 24, color: UIColor = .systemTeal) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try #require(img.pngData())
    }

    private func makeJPEGData(width: Int = 24, height: Int = 24, color: UIColor = .systemOrange) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try #require(img.jpegData(compressionQuality: 0.8))
    }

    private func makeUniquePasteboard() -> UIPasteboard {
        UIPasteboard.withUniqueName()
    }

    // MARK: - 1. Text vs Image Classification

    @Test func pasteActionClassifierPreservesPureTextAndMixedRichText() {
        #expect(ImagePasteSupport.decidePasteAction(hasImages: false, hasStrings: true, plainString: "午饭 35", urlStrings: []) == .text)
        #expect(ImagePasteSupport.decidePasteAction(hasImages: false, hasStrings: false, plainString: nil, urlStrings: []) == .none)
        #expect(ImagePasteSupport.decidePasteAction(hasImages: true, hasStrings: false, plainString: nil, urlStrings: []) == .image)
        #expect(ImagePasteSupport.decidePasteAction(hasImages: true, hasStrings: true, plainString: "   \n ", urlStrings: []) == .image)
        #expect(
            ImagePasteSupport.decidePasteAction(
                hasImages: true,
                hasStrings: true,
                plainString: "https://example.com/receipt.png",
                urlStrings: ["https://example.com/receipt.png"]
            ) == .image
        )
        #expect(
            ImagePasteSupport.decidePasteAction(
                hasImages: true,
                hasStrings: true,
                plainString: "咖啡 28 元",
                urlStrings: []
            ) == .text
        )
    }

    @Test func preferredImageTypePrefersEncodedFormatsOverGenericImageOrTIFF() {
        let listA = [UTType.image.identifier, UTType.tiff.identifier, UTType.png.identifier]
        #expect(ImagePasteSupport.preferredImageTypeIdentifier(in: listA) == UTType.png.identifier)

        let listB = [UTType.tiff.identifier, UTType.jpeg.identifier, UTType.heic.identifier]
        #expect(ImagePasteSupport.preferredImageTypeIdentifier(in: listB) == UTType.heic.identifier)

        let listC = [UTType.plainText.identifier, UTType.utf8PlainText.identifier]
        #expect(ImagePasteSupport.preferredImageTypeIdentifier(in: listC) == nil)
    }

    // MARK: - 2. PasteableUITextView Routing

    @Test @MainActor func textViewRoutesImagePasteToCallbackAndTextPasteToFallback() throws {
        let png = try makePNGData()
        let pb = makeUniquePasteboard()
        defer { pb.items = [] }

        let tv = PasteableUITextView()
        tv.pasteLimit = ImagePasteLimits.chatMaxImages
        tv.pasteLimitLabel = "对话记账"

        var capturedBatch: ImagePasteBatch?
        var fallbackCalls = 0
        tv.onPasteBatch = { batch in capturedBatch = batch }

        // 1) Pure text -> fallback called, image callback NOT called
        pb.items = [[UTType.utf8PlainText.identifier: "早餐豆浆油条 8 元"]]
        tv.handlePaste(from: pb) { fallbackCalls += 1 }
        #expect(fallbackCalls == 1)
        #expect(capturedBatch == nil)

        // 2) Rich text + image -> fallback called, text is NOT swallowed
        fallbackCalls = 0
        pb.items = [[
            UTType.utf8PlainText.identifier: "奶茶 18 元",
            UTType.png.identifier: png
        ]]
        tv.handlePaste(from: pb) { fallbackCalls += 1 }
        #expect(fallbackCalls == 1)
        #expect(capturedBatch == nil)

        // 3) Image-only -> image callback receives valid PNG bytes, fallback NOT called
        fallbackCalls = 0
        pb.items = [[UTType.png.identifier: png]]
        tv.handlePaste(from: pb) { fallbackCalls += 1 }
        #expect(fallbackCalls == 0)
        let batch = try #require(capturedBatch)
        #expect(batch.images.count == 1)
        #expect(batch.totalFound == 1)
        #expect(batch.truncatedCount == 0)
        #expect(batch.notice == nil)
        #expect(UIImage(data: batch.images[0]) != nil)
    }

    // MARK: - 3. Multi-Image Limits & Truncation Notices

    @Test func multiImageItemWithMultipleUTIsCountsAsSingleImage() throws {
        let png = try makePNGData()
        let jpeg = try makeJPEGData()
        let pb = makeUniquePasteboard()
        defer { pb.items = [] }

        pb.items = [[
            UTType.png.identifier: png,
            UTType.jpeg.identifier: jpeg
        ]]

        let batch = ImagePasteSupport.readImageData(from: pb, maxCount: ImagePasteLimits.diaryBatchMaxImages, limitLabel: "日记")
        #expect(batch.totalFound == 1)
        #expect(batch.images.count == 1)
        #expect(batch.truncatedCount == 0)
        #expect(batch.notice == nil)
        #expect(batch.images[0] == png)
    }

    @Test func multiImagePasteTruncatesToChatAndDiaryLimitsWithNotice() throws {
        let png = try makePNGData()
        let pb = makeUniquePasteboard()
        defer { pb.items = [] }

        // 3 images -> Chat limit 1
        pb.items = (0..<3).map { _ in [UTType.png.identifier: png] }
        let chatBatch = ImagePasteSupport.readImageData(from: pb, maxCount: ImagePasteLimits.chatMaxImages, limitLabel: "对话记账")
        #expect(chatBatch.totalFound == 3)
        #expect(chatBatch.images.count == 1)
        #expect(chatBatch.truncatedCount == 2)
        #expect(chatBatch.notice?.contains("3 张") == true)
        #expect(chatBatch.notice?.contains("1 张") == true)

        // 12 images -> Diary limit 9
        pb.items = (0..<12).map { _ in [UTType.png.identifier: png] }
        let diaryBatch = ImagePasteSupport.readImageData(from: pb, maxCount: ImagePasteLimits.diaryBatchMaxImages, limitLabel: "日记")
        #expect(diaryBatch.totalFound == 12)
        #expect(diaryBatch.images.count == 9)
        #expect(diaryBatch.truncatedCount == 3)
        #expect(diaryBatch.notice?.contains("12 张") == true)
        #expect(diaryBatch.notice?.contains("9 张") == true)
    }

    // MARK: - 4. NSItemProvider Async Loading & Empty/Error Handling

    @Test func itemProviderBatchLoadingHandlesTruncationAndEmptyData() async throws {
        let png = try makePNGData()
        let providers: [NSItemProvider] = (0..<4).map { _ in
            NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        }
        let loaded = await ImagePasteSupport.loadImageData(from: providers, maxCount: 2, limitLabel: "日记")
        #expect(loaded.totalFound == 4)
        #expect(loaded.images.count == 2)
        #expect(loaded.truncatedCount == 2)
        #expect(loaded.failedCount == 0)
        #expect(loaded.notice?.contains("4 张") == true)

        let badProvider = NSItemProvider(item: Data() as NSData, typeIdentifier: UTType.png.identifier)
        let mixedLoaded = await ImagePasteSupport.loadImageData(
            from: [badProvider, NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier), NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)],
            maxCount: 2,
            limitLabel: "日记"
        )
        #expect(mixedLoaded.totalFound == 3)
        #expect(mixedLoaded.images.count == 1)
        #expect(mixedLoaded.truncatedCount == 1)
        #expect(mixedLoaded.failedCount == 1)
        #expect(mixedLoaded.notice?.contains("读取失败") == true)

        let allEmpty = await ImagePasteSupport.loadImageData(
            from: [badProvider],
            maxCount: 1,
            limitLabel: "对话记账"
        )
        #expect(allEmpty.images.isEmpty)
        #expect(allEmpty.failedCount == 1)
        #expect(allEmpty.notice == "未能读取剪贴板中的图片，请重试")
    }

    @Test func buildNoticeHandlesPureTextFallbackAndNoFalseWarnings() {
        let single = ImagePasteSupport.buildNotice(
            totalFound: 1,
            acceptedCount: 1,
            limit: 1,
            failedCount: 0,
            limitLabel: "对话记账"
        )
        #expect(single == nil)
        let mixedFailure = ImagePasteSupport.buildNotice(
            totalFound: 12,
            acceptedCount: 8,
            limit: 9,
            failedCount: 1,
            limitLabel: "日记"
        )
        #expect(mixedFailure?.contains("12 张") == true)
        #expect(mixedFailure?.contains("9 张") == true)
        #expect(mixedFailure?.contains("1 张读取失败") == true)
    }

    // MARK: - 5. Shared Preview Storage Pipeline Compatibility

    @Test func pastedImageBytesRoundTripThroughDiaryPhotoStore() async throws {
        let jpeg = try makeJPEGData(width: 64, height: 48)
        let pb = makeUniquePasteboard()
        defer { pb.items = [] }

        pb.items = [[UTType.jpeg.identifier: jpeg]]
        let batch = ImagePasteSupport.readImageData(from: pb, maxCount: ImagePasteLimits.diaryBatchMaxImages, limitLabel: "日记")
        let pastedData = try #require(batch.images.first)

        let photo = try await DiaryPhotoStore.saveCompressed(data: pastedData, initialState: .localOnly)
        defer { DiaryPhotoStore.deleteLocalFile(fileName: photo.localFileName) }

        #expect(DiaryPhotoStore.fileExists(photo.localFileName))
        let thumb = DiaryPhotoStore.loadThumbnail(fileName: photo.localFileName)
        #expect(thumb != nil)
    }
}
