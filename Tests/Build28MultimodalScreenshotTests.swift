// Build 28 multimodal screenshot direct-image parsing tests:
// - OpenAI-compatible image_url base64 request construction
// - System prompt rule preservation with image input wording
// - Compression & tall screenshot scaling guarantees
// - Unsupported image / multimodal error detection (and non-false-positive guards)
// - OCR fallback triggers (saver / unsupported image / timeout / exhausted / bad JSON)
// - Valid results record directly; failed saves retain their image for recovery.
// Fictional data & placeholder keys only; zero network calls.
import Foundation
import Testing
import UIKit
@testable import Bookkeeping

struct Build28MultimodalScreenshotTests {
    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() {
            lock.lock(); defer { lock.unlock() }
            count += 1
        }
        var value: Int {
            lock.lock(); defer { lock.unlock() }
            return count
        }
    }

    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _request: URLRequest?
        func store(_ req: URLRequest) {
            lock.lock(); defer { lock.unlock() }
            _request = req
        }
        var value: URLRequest? {
            lock.lock(); defer { lock.unlock() }
            return _request
        }
    }

    private final class ImageResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var next: AIParseResult
        private var calls = 0
        init(next: AIParseResult) { self.next = next }
        func setNext(_ result: AIParseResult) {
            lock.lock(); defer { lock.unlock() }
            next = result
        }
        func call() -> AIParseResult {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            return next
        }
        var callCount: Int {
            lock.lock(); defer { lock.unlock() }
            return calls
        }
    }

    private func makeSolidImage(width: Int, height: Int, color: UIColor = .white) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.black.setFill()
            ctx.fill(CGRect(x: width / 6, y: height / 4, width: width / 3, height: max(20, height / 16)))
        }
    }

    private func makeTempEnv(defaultMaxAttempts: Int = 5) throws -> (ScreenshotQueueStore, ScreenshotImageStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiyibi-build28-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let queue = ScreenshotQueueStore(
            queueURL: dir.appendingPathComponent("pending-screenshots.json"),
            logURL: dir.appendingPathComponent("intent-log.txt"),
            defaultMaxAttempts: defaultMaxAttempts
        )
        let imgStore = ScreenshotImageStore(
            directory: dir.appendingPathComponent("PendingScreenshotImages", isDirectory: true)
        )
        return (queue, imgStore, dir)
    }

    private func httpResp(_ url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    // MARK: - 1. OpenAI-Compatible Multimodal Request Construction

    @Test func multimodalChatRequestEncodesImageURLBase64Array() throws {
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        #expect(ScreenshotImageStore.mimeType(for: jpegBytes) == "image/jpeg")
        #expect(ScreenshotImageStore.mimeType(for: pngBytes) == "image/png")

        let url = URL(string: "https://example.invalid/v1/chat/completions")!
        let req = try AITransport.chatRequest(
            url: url,
            apiKey: "placeholder-key",
            options: AIChatOptions(
                model: "qwen-vl-max",
                messages: [
                    .system("system rules"),
                    .userImage(text: "解析这张截图", data: jpegBytes, mimeType: "image/jpeg")
                ],
                temperature: 0,
                jsonObjectResponse: true,
                timeout: 60
            )
        )
        #expect(req.httpMethod == "POST")
        #expect(req.timeoutInterval == 60)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer placeholder-key")
        let reqBody = try #require(req.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
        #expect(body["model"] as? String == "qwen-vl-max")
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        let msgs = try #require(body["messages"] as? [[String: Any]])
        #expect(msgs.count == 2)
        #expect(msgs[0]["content"] as? String == "system rules")

        let userParts = try #require(msgs[1]["content"] as? [[String: Any]])
        #expect(userParts.count == 2)
        #expect(userParts[0]["type"] as? String == "text")
        #expect(userParts[0]["text"] as? String == "解析这张截图")
        #expect(userParts[1]["type"] as? String == "image_url")
        let imageURLObj = try #require(userParts[1]["image_url"] as? [String: Any])
        #expect(imageURLObj["url"] as? String == "data:image/jpeg;base64,\(jpegBytes.base64EncodedString())")

        // PNG mimeType matches actual bytes when explicitly passed.
        let pngReq = try AITransport.chatRequest(
            url: url,
            apiKey: "placeholder-key",
            options: AIChatOptions(
                model: "vision-model",
                messages: [.userImage(text: "png test", data: pngBytes, mimeType: "image/png")],
                timeout: 30
            )
        )
        let pngReqBody = try #require(pngReq.httpBody)
        let pngBody = try #require(JSONSerialization.jsonObject(with: pngReqBody) as? [String: Any])
        let pngMsgs = try #require(pngBody["messages"] as? [[String: Any]])
        let pngParts = try #require(pngMsgs[0]["content"] as? [[String: Any]])
        let pngURLObj = try #require(pngParts[1]["image_url"] as? [String: Any])
        #expect(pngURLObj["url"] as? String == "data:image/png;base64,\(pngBytes.base64EncodedString())")
    }

    // MARK: - 2. System Prompt Rule Preservation

    @Test func systemPromptSwitchesInputWordingAndPreservesAllRules() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let imgPrompt = AIParser.buildParseSystemPrompt(chat: false, referenceDate: now, hasImage: true)
        #expect(imgPrompt.contains("账单截图图片"))
        #expect(!imgPrompt.contains("账单截图的OCR文字"))

        let chatImgPrompt = AIParser.buildParseSystemPrompt(chat: true, referenceDate: now, hasImage: true)
        #expect(chatImgPrompt.contains("附带账单截图图片"))
        #expect(!chatImgPrompt.contains("可能附带照片OCR文字"))

        let textPrompt = AIParser.buildParseSystemPrompt(chat: false, referenceDate: now, hasImage: false)
        #expect(textPrompt.contains("账单截图的OCR文字"))

        // Verify critical business rules were NOT dropped or weakened.
        for requiredPhrase in [
            "实际支付金额",
            "划线原价/门市价",
            "流水大字=product 商品总结，小字=分类·merchant 商户名",
            "团购券详情页",
            "请在 YYYY.MM.DD 前使用",
            "有效期至",
            "券号",
            "适用门店",
            "待使用",
            "绝对不是收入信号",
            "多订单与备注",
            "19.62",
            "塔斯汀香辣鸡腿堡套餐",
            "categoryConfidence",
        ] {
            #expect(imgPrompt.contains(requiredPhrase), "Missing required rule phrase: \(requiredPhrase)")
        }
    }

    // MARK: - 3. Compression & Scaling

    @Test func screenshotCompressionScalesNormalAndTallImages() throws {
        // Normal high-res phone screenshot scaled to max long edge 1600.
        let normal = makeSolidImage(width: 2400, height: 3200, color: .systemTeal)
        let compressedNormal = try #require(ScreenshotImageStore.compress(image: normal))
        #expect(compressedNormal.mimeType == "image/jpeg")
        #expect(max(compressedNormal.width, compressedNormal.height) <= 1600)
        #expect(compressedNormal.data.count <= ScreenshotImageStore.maxEncodedBytes)
        #expect(compressedNormal.sha256.count == 64)

        // Tall scrolling screenshot preserves width legibility (allows long edge > 1600 up to 2560).
        let tall = makeSolidImage(width: 1179, height: 4800, color: .white)
        let compressedTall = try #require(ScreenshotImageStore.compress(image: tall))
        #expect(compressedTall.mimeType == "image/jpeg")
        #expect(compressedTall.height > 1600)
        #expect(compressedTall.height <= 2560)
        #expect(compressedTall.width >= 500)

        // Raw PNG data compresses cleanly to JPEG with matching magic bytes.
        let pngData = try #require(makeSolidImage(width: 1200, height: 2600, color: .systemGray6).pngData())
        let compressedPNG = try #require(ScreenshotImageStore.compress(data: pngData))
        #expect(compressedPNG.mimeType == "image/jpeg")
        #expect(ScreenshotImageStore.mimeType(for: compressedPNG.data) == "image/jpeg")
        #expect(compressedPNG.originalBytes == pngData.count)
    }

    // MARK: - 4. Unsupported Image Error Detection & Direct Image Request Flow

    @Test func imageUnsupportedErrorDetectionMatchesRealPatternsWithoutFalsePositives() async {
        let shouldMatch: [(Int, String)] = [
            (400, "Failed to deserialize the JSON body: unknown variant `image_url`, expected `text`"),
            (400, "invalid type: sequence, expected a string"),
            (400, "messages[1]: data did not match any variant of untagged enum"),
            (400, "This model does not support image inputs."),
            (400, "Model qwen-plus is not a multimodal model"),
            (400, "当前模型不支持图片理解，请切换视觉模型"),
            (400, "不支持多模态输入"),
            (422, "Only supports text content"),
            (415, "Unsupported content type 'image_url'"),
        ]
        for (status, msg) in shouldMatch {
            #expect(AIParser.isImageUnsupportedError(status: status, detail: msg), "Expected match for \(status): \(msg)")
        }

        let shouldNotMatch: [(Int, String)] = [
            (401, "Invalid API key provided for vision model"),
            (403, "Quota exceeded for multimodal endpoint"),
            (429, "Rate limit exceeded for image requests"),
            (500, "Internal server error while processing image"),
            (400, "Invalid base64 image data"),
            (400, "Image size exceeds limit of 10MB"),
            (400, "Corrupt image payload could not be decoded"),
        ]
        for (status, msg) in shouldNotMatch {
            #expect(!AIParser.isImageUnsupportedError(status: status, detail: msg), "Unexpected match for \(status): \(msg)")
        }

        // End-to-end AIParser.parseImageOutcome verifies exact request shape + error mapping.
        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let captured = RequestBox()
        let unsupportedRes = await AIParser.parseImageOutcome(
            imageData: sampleJPEG,
            mimeType: "image/jpeg",
            mode: .balanced,
            providerOverride: .deepseek,
            rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "DUMMY_KEY", status: errSecSuccess) },
            baseURLOverride: "https://example.invalid",
            modelOverride: "deepseek-chat",
            transportHandler: { req in
                captured.store(req)
                let body = Data(#"{"error":{"message":"unknown variant `image_url`, expected `text`"}}"#.utf8)
                return (body, httpResp(req.url!, status: 400))
            }
        )
        #expect(unsupportedRes.outcome == .aiConfigError)
        #expect(unsupportedRes.reasonCode == AIParser.imageUnsupportedReasonCode)
        #expect(unsupportedRes.warning == AIParser.imageUnsupportedMessage)

        if let bodyData = captured.value?.httpBody,
           let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
           let msgs = obj["messages"] as? [[String: Any]],
           let parts = msgs.last?["content"] as? [[String: Any]] {
            #expect(parts.count == 2)
            #expect(parts[1]["type"] as? String == "image_url")
        } else {
            Issue.record("Expected multimodal array payload in parseImageOutcome request")
        }
    }

    // MARK: - 5. OCR Fallback Triggers, Finalized Async Flow & Temp Cleanup

    @Test @MainActor func happyPathRecordsDirectlyAndDeletesImageAfterSaving() async throws {
        let (queue, imgStore, dir) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        let jobId = UUID()
        let fileName = try imgStore.save(data: imgData, for: jobId)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        _ = queue.enqueueImage(
            id: jobId,
            imageFileName: fileName,
            imageSha256: ScreenshotImageStore.sha256Hex(imgData),
            imageBytes: imgData.count,
            imageMimeType: "image/jpeg",
            mode: .balanced,
            requiresHumanConfirm: true,
            now: t0
        )

        let ocrCalls = CounterBox()
        var recordedTxCount = 0
        var confirmedBills: [ParsedBill] = []
        var notifications: [(String, String)] = []
        let okBill = ParsedBill(amountCents: 1808, merchant: "塔斯汀", category: "餐饮·午餐", type: .expense, date: t0, product: "汉堡套餐")
        let parser = ImageResultBox(next: AIParseResult(bill: okBill, outcome: .aiSuccess, warning: nil, reasonCode: "ai_ok", provider: .qwen, model: "qwen-vl-max"))

        let ok = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .intentAsync,
            deps: QueueProcessDependencies(
                queue: queue,
                mode: { .balanced },
                isIdleChargingAndWiFi: { false },
                hasDeepSeekKey: { false },
                parse: { _, _, _ in Issue.record("Text OCR parse must not run on happy path"); return parser.call() },
                recordTx: { _, txId, _ in
                    #expect(imgStore.fileExists(fileName: fileName))
                    #expect(txId == jobId)
                    recordedTxCount += 1
                    return .added(txId: txId, dialog: "ok")
                },
                enqueueManualReview: { job, _, _, _ in Issue.record("Manual failure must not run on happy path"); return "scr:\(job.id.uuidString)" },
                removeManualReview: { _ in },
                notify: { title, body, _ in notifications.append((title, body)) },
                now: { t0 },
                parseImage: { _, _, _, _, _ in parser.call() },
                loadImageData: { imgStore.load(fileName: $0) },
                deleteImage: { imgStore.delete(fileName: $0) },
                runOCRFallback: { _ in ocrCalls.increment(); return "should not run" },
                enqueueParsedConfirm: { job, bill, _ in confirmedBills.append(bill); return "scrok:\(job.id.uuidString)" }
            )
        )

        #expect(ok)
        #expect(ocrCalls.value == 0)
        #expect(recordedTxCount == 1)
        #expect(confirmedBills.isEmpty)
        #expect(!imgStore.fileExists(fileName: fileName))
        let finalJob = try #require(queue.job(id: jobId))
        #expect(finalJob.state == .succeeded)
        #expect(finalJob.imageFileName == nil)
        #expect(notifications.map(\.0) == ["已记账"])
    }

    @Test @MainActor func ocrFallbackTriggersForSaverUnsupportedJSONAndTimeoutExhaustion() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let imgData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x03, 0x04])

        // A) Saver mode -> zero AI call, OCR fallback, temp image deleted, manual queue with OCR kept
        do {
            let (queue, imgStore, dir) = try makeTempEnv()
            defer { try? FileManager.default.removeItem(at: dir) }
            let id = UUID()
            let fileName = try imgStore.save(data: imgData, for: id)
            _ = queue.enqueueImage(id: id, imageFileName: fileName, imageSha256: "saver-sha", imageBytes: imgData.count, imageMimeType: "image/jpeg", mode: .saver, now: t0)

            let aiCalls = CounterBox()
            let ocrCalls = CounterBox()
            var capturedReasons: [String] = []
            var capturedOCRs: [String] = []

            _ = await ScreenshotQueueProcessor.runQueueLoop(
                trigger: .foreground,
                deps: QueueProcessDependencies(
                    queue: queue,
                    mode: { .saver },
                    isIdleChargingAndWiFi: { true },
                    hasDeepSeekKey: { true },
                    parse: { _, _, _ in aiCalls.increment(); return AIParseResult(bill: ParsedBill(), outcome: .aiConfigError, warning: nil, reasonCode: "unexpected") },
                    recordTx: { _, txId, _ in Issue.record("Saver image job must not auto-record"); return .added(txId: txId, dialog: "") },
                    enqueueManualReview: { job, _, reason, _ in
                        capturedReasons.append(reason)
                        capturedOCRs.append(job.ocrText)
                        return "scr:\(job.id.uuidString)"
                    },
                    removeManualReview: { _ in },
                    notify: { _, _, _ in },
                    now: { t0 },
                    parseImage: { _, _, _, _, _ in aiCalls.increment(); return AIParseResult(bill: ParsedBill(), outcome: .localOnly, warning: nil, reasonCode: "saver_local") },
                    loadImageData: { imgStore.load(fileName: $0) },
                    deleteImage: { imgStore.delete(fileName: $0) },
                    runOCRFallback: { _ in ocrCalls.increment(); return "示例商户\n实付 ¥15.50" },
                    enqueueParsedConfirm: { job, _, _ in "scrok:\(job.id.uuidString)" }
                )
            )
            #expect(aiCalls.value == 0)
            #expect(ocrCalls.value == 1)
            #expect(!imgStore.fileExists(fileName: fileName))
            #expect(queue.job(id: id)?.state == .needsManual)
            #expect(capturedOCRs == ["示例商户\n实付 ¥15.50"])
            #expect(capturedReasons.first?.contains("省钱模式") == true)
        }

        // B) Unsupported image model -> explicit warning in review & notification, OCR fallback, temp deleted
        do {
            let (queue, imgStore, dir) = try makeTempEnv()
            defer { try? FileManager.default.removeItem(at: dir) }
            let id = UUID()
            let fileName = try imgStore.save(data: imgData, for: id)
            _ = queue.enqueueImage(id: id, imageFileName: fileName, imageSha256: "unsup-sha", imageBytes: imgData.count, imageMimeType: "image/jpeg", mode: .balanced, now: t0)

            var capturedReasons: [String] = []
            var notes: [(String, String)] = []
            let unsup = AIParseResult(bill: ParsedBill(), outcome: .aiConfigError, warning: AIParser.imageUnsupportedMessage, reasonCode: AIParser.imageUnsupportedReasonCode, httpStatus: 400)

            _ = await ScreenshotQueueProcessor.runQueueLoop(
                trigger: .intentAsync,
                deps: QueueProcessDependencies(
                    queue: queue,
                    mode: { .balanced },
                    isIdleChargingAndWiFi: { false },
                    hasDeepSeekKey: { false },
                    parse: { _, _, _ in unsup },
                    recordTx: { _, txId, _ in .added(txId: txId, dialog: "") },
                    enqueueManualReview: { job, _, reason, _ in capturedReasons.append(reason); return "scr:\(job.id.uuidString)" },
                    removeManualReview: { _ in },
                    notify: { title, body, _ in notes.append((title, body)) },
                    now: { t0 },
                    parseImage: { _, _, _, _, _ in unsup },
                    loadImageData: { imgStore.load(fileName: $0) },
                    deleteImage: { imgStore.delete(fileName: $0) },
                    runOCRFallback: { _ in "团购券 ¥9.81" },
                    enqueueParsedConfirm: { job, _, _ in "scrok:\(job.id.uuidString)" }
                )
            )
            #expect(!imgStore.fileExists(fileName: fileName))
            let job = try #require(queue.job(id: id))
            #expect(job.state == .needsManual)
            #expect(job.isImageUnsupported == true)
            #expect(job.usedOCRFallback == true)
            #expect(job.ocrText == "团购券 ¥9.81")
            #expect(capturedReasons.first?.contains(AIParser.imageUnsupportedMessage) == true)
            #expect(capturedReasons.first?.contains("OCR 兜底") == true)
            #expect(notes.first?.1.contains(AIParser.imageUnsupportedMessage) == true)
        }

        // C) JSON parse failure -> immediate OCR fallback + temp deleted
        do {
            let (queue, imgStore, dir) = try makeTempEnv()
            defer { try? FileManager.default.removeItem(at: dir) }
            let id = UUID()
            let fileName = try imgStore.save(data: imgData, for: id)
            _ = queue.enqueueImage(id: id, imageFileName: fileName, imageSha256: "json-sha", imageBytes: imgData.count, imageMimeType: "image/jpeg", mode: .balanced, now: t0)

            let ocrCalls = CounterBox()
            let badJSON = AIParseResult(bill: ParsedBill(), outcome: .aiInvalidOutput, warning: "返回 JSON 无法解析", reasonCode: "bad_json", httpStatus: 200)
            _ = await ScreenshotQueueProcessor.runQueueLoop(
                trigger: .intentAsync,
                deps: QueueProcessDependencies(
                    queue: queue,
                    mode: { .balanced },
                    isIdleChargingAndWiFi: { false },
                    hasDeepSeekKey: { false },
                    parse: { _, _, _ in badJSON },
                    recordTx: { _, txId, _ in .added(txId: txId, dialog: "") },
                    enqueueManualReview: { job, _, _, _ in "scr:\(job.id.uuidString)" },
                    removeManualReview: { _ in },
                    notify: { _, _, _ in },
                    now: { t0 },
                    parseImage: { _, _, _, _, _ in badJSON },
                    loadImageData: { imgStore.load(fileName: $0) },
                    deleteImage: { imgStore.delete(fileName: $0) },
                    runOCRFallback: { _ in ocrCalls.increment(); return "牛呀鸭 ¥19.62" },
                    enqueueParsedConfirm: { job, _, _ in "scrok:\(job.id.uuidString)" }
                )
            )
            #expect(ocrCalls.value == 1)
            #expect(!imgStore.fileExists(fileName: fileName))
            #expect(queue.job(id: id)?.state == .needsManual)
            #expect(queue.job(id: id)?.ocrText == "牛呀鸭 ¥19.62")
        }

        // D) Timeout keeps temp image while retries remain, then runs OCR fallback & deletes temp image when exhausted
        do {
            let (queue, imgStore, dir) = try makeTempEnv(defaultMaxAttempts: 2)
            defer { try? FileManager.default.removeItem(at: dir) }
            let id = UUID()
            let fileName = try imgStore.save(data: imgData, for: id)
            _ = queue.enqueueImage(id: id, imageFileName: fileName, imageSha256: "timeout-sha", imageBytes: imgData.count, imageMimeType: "image/jpeg", mode: .balanced, maxAttempts: 2, now: t0)

            let ocrCalls = CounterBox()
            let timeoutErr = AIParseResult(bill: ParsedBill(), outcome: .aiTransientError, warning: "timeout", reasonCode: "timeout")
            let makeDeps: (Date) -> QueueProcessDependencies = { now in
                QueueProcessDependencies(
                    queue: queue,
                    mode: { .balanced },
                    isIdleChargingAndWiFi: { false },
                    hasDeepSeekKey: { false },
                    parse: { _, _, _ in timeoutErr },
                    recordTx: { _, txId, _ in .added(txId: txId, dialog: "") },
                    enqueueManualReview: { job, _, _, _ in "scr:\(job.id.uuidString)" },
                    removeManualReview: { _ in },
                    notify: { _, _, _ in },
                    now: { now },
                    parseImage: { _, _, _, _, _ in timeoutErr },
                    loadImageData: { imgStore.load(fileName: $0) },
                    deleteImage: { imgStore.delete(fileName: $0) },
                    runOCRFallback: { _ in ocrCalls.increment(); return "超时兜底 ¥22.00" },
                    enqueueParsedConfirm: { job, _, _ in "scrok:\(job.id.uuidString)" }
                )
            }

            // Attempt 1: stays pending, temp image preserved for retry, NO OCR yet, NO premature review item.
            _ = await ScreenshotQueueProcessor.runQueueLoop(trigger: .intentAsync, deps: makeDeps(t0))
            #expect(queue.job(id: id)?.state == .pending)
            #expect(imgStore.fileExists(fileName: fileName))
            #expect(ocrCalls.value == 0)

            // Attempt 2 (exhausted): OCR fallback runs, temp image deleted, moves to needsManual.
            _ = await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, ignoreBackoff: true, deps: makeDeps(t0.addingTimeInterval(65)))
            #expect(queue.job(id: id)?.state == .needsManual)
            #expect(!imgStore.fileExists(fileName: fileName))
            #expect(ocrCalls.value == 1)
            #expect(queue.job(id: id)?.ocrText == "超时兜底 ¥22.00")
        }
    }

    @Test @MainActor func failedSaveRetainsOriginalImageAndReviewUntilRetrySucceeds() async throws {
        let (queue, images, dir) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let id = UUID()
        let data = Data([1, 2, 3, 4])
        let name = try images.save(data: data, for: id)
        _ = queue.enqueueImage(id: id, imageFileName: name, imageSha256: "save-failure", imageBytes: data.count, imageMimeType: "image/jpeg", requiresHumanConfirm: true, now: now)
        let parser = ImageResultBox(next: AIParseResult(bill: ParsedBill(amountCents: 200, merchant: "合成商户", date: now), outcome: .aiSuccess, warning: nil, reasonCode: "ai_ok"))
        var shouldFail = true
        var recordedIDs: [UUID] = []
        var removedReviews = 0
        let deps = QueueProcessDependencies(
            queue: queue, mode: { .balanced }, isIdleChargingAndWiFi: { false }, hasDeepSeekKey: { false },
            parse: { _, _, _ in parser.call() },
            recordTx: { _, txID, _ in
                #expect(images.fileExists(fileName: name))
                recordedIDs.append(txID)
                return shouldFail ? .persistenceFailed : .added(txId: txID, dialog: "saved")
            },
            enqueueManualReview: { job, bill, _, reason in
                #expect(reason == "ledger_save_failed")
                #expect(bill.amountCents == 200)
                return "review-\(job.id)"
            },
            removeManualReview: { _ in removedReviews += 1 }, notify: { _, _, _ in }, now: { now },
            parseImage: { _, _, _, _, _ in parser.call() }, loadImageData: { images.load(fileName: $0) },
            deleteImage: { images.delete(fileName: $0) },
            runOCRFallback: { _ in Issue.record("Valid parse must preserve its image on save failure"); return "" },
            enqueueParsedConfirm: { _, _, _ in Issue.record("Valid parse must not require confirmation"); return "unexpected" }
        )
        let first = await ScreenshotQueueProcessor.runQueueLoop(trigger: .intentAsync, deps: deps)
        #expect(!first)
        #expect(queue.job(id: id)?.state == .needsManual)
        #expect(queue.job(id: id)?.imageFileName == name)
        #expect(removedReviews == 0)
        let old = now.addingTimeInterval(-73 * 3600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: images.fileURL(for: name).path)
        _ = images.cleanupExpired(referencedActiveFileNames: try #require(queue.activeImageFileNames(now: now)), protectedFileNames: queue.protectedImageFileNames(), now: now)
        #expect(images.fileExists(fileName: name))
        shouldFail = false
        let requeued = queue.requeueForManualRetry(id: id, now: now)
        #expect(requeued)
        let second = await ScreenshotQueueProcessor.runQueueLoop(trigger: .manualRetryAll, deps: deps)
        #expect(second)
        #expect(recordedIDs == [id, id])
        #expect(removedReviews == 1)
        #expect(queue.job(id: id)?.state == .succeeded)
        #expect(!images.fileExists(fileName: name))
    }

    @Test @MainActor func legacyTextSuccessUsesStableIDWithoutConfirmationOnReplay() async throws {
        let (queue, _, dir) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let id = UUID()
        _ = queue.enqueueImage(id: id, imageFileName: nil, imageSha256: "legacy-text", imageBytes: 0, imageMimeType: "image/jpeg", ocrText: "用户规则识别原文", requiresHumanConfirm: true, now: now)
        var bill = ParsedBill(amountCents: 300, merchant: "新商户", date: now, product: "")
        bill.needsPendingReview = true
        bill.productNeedsReview = true
        bill.matchedUserRule = true
        let parser = ImageResultBox(next: AIParseResult(bill: bill, outcome: .userRuleHit, warning: nil, reasonCode: "rule"))
        var stored: Set<UUID> = []
        var attempts = 0
        let deps = QueueProcessDependencies(
            queue: queue, mode: { .balanced }, isIdleChargingAndWiFi: { false }, hasDeepSeekKey: { false },
            parse: { _, _, _ in parser.call() },
            recordTx: { _, txID, _ in
                attempts += 1
                if stored.contains(txID) { return .duplicateSameTxId(txId: txID, dialog: "exists") }
                stored.insert(txID)
                return .added(txId: txID, dialog: "saved")
            },
            enqueueManualReview: { _, _, _, _ in Issue.record("Valid rule result must record directly"); return "unexpected" },
            removeManualReview: { _ in }, notify: { _, _, _ in }, now: { now },
            enqueueParsedConfirm: { _, _, _ in Issue.record("Legacy true flag must not force confirmation"); return "unexpected" }
        )
        _ = await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, deps: deps)
        #expect(queue.job(id: id)?.state == .succeeded)
        queue.markNeedsManual(id: id, outcome: "replay", now: now)
        let requeued = queue.requeueForManualRetry(id: id, now: now)
        #expect(requeued)
        _ = await ScreenshotQueueProcessor.runQueueLoop(trigger: .manualRetryAll, deps: deps)
        #expect(attempts == 2)
        #expect(stored == [id])
        #expect(queue.job(id: id)?.linkedTxId == id)
        #expect(queue.job(id: id)?.state == .succeeded)
    }

    @Test @MainActor func invalidImageAmountsStayManualWithOCRSource() async throws {
        let amounts: [Int?] = [nil, 0, -100]
        for amount in amounts {
            let (queue, images, dir) = try makeTempEnv()
            defer { try? FileManager.default.removeItem(at: dir) }
            let id = UUID()
            let now = Date()
            let name = try images.save(data: Data([1, 2, 3]), for: id)
            _ = queue.enqueueImage(id: id, imageFileName: name, imageSha256: "invalid-amount", imageBytes: 3, imageMimeType: "image/jpeg", now: now)
            let parser = ImageResultBox(next: AIParseResult(bill: ParsedBill(amountCents: amount, date: now), outcome: .aiSuccess, warning: nil, reasonCode: "ai_ok"))
            var manualSource = ""
            _ = await ScreenshotQueueProcessor.runQueueLoop(trigger: .intentAsync, deps: QueueProcessDependencies(
                queue: queue, mode: { .balanced }, isIdleChargingAndWiFi: { false }, hasDeepSeekKey: { false },
                parse: { _, _, _ in parser.call() },
                recordTx: { _, _, _ in Issue.record("Invalid amount cannot record"); return .missingAmount },
                enqueueManualReview: { job, _, _, reason in manualSource = job.ocrText; #expect(reason == "no_amount"); return "review" },
                removeManualReview: { _ in Issue.record("Manual recovery must remain") }, notify: { _, _, _ in }, now: { now },
                parseImage: { _, _, _, _, _ in parser.call() }, loadImageData: { images.load(fileName: $0) }, deleteImage: { images.delete(fileName: $0) },
                runOCRFallback: { _ in "保留的原始账单文字" }
            ))
            #expect(queue.job(id: id)?.state == .needsManual)
            #expect(manualSource == "保留的原始账单文字")
        }
    }

    @Test @MainActor func validRecordIgnoresOptionalReviewHintsAndNotifiesSaved() {
        var bill = ParsedBill(amountCents: 100, date: Date())
        bill.needsPendingReview = true
        bill.productNeedsReview = true
        bill.pendingReason = "分类置信度低"
        var saved = 0
        var synced = 0
        var titles: [String] = []
        let outcome = ScreenshotQueueProcessor.record(parsed: bill, addTx: { _ in saved += 1; return .added }, synchronize: { synced += 1 }, notify: { title, _, _ in titles.append(title) })
        if case .added = outcome {} else { Issue.record("Valid optional fields must not block recording") }
        #expect(saved == 1)
        #expect(synced == 1)
        #expect(titles == ["已记账"])
    }

    // MARK: - 6. Temp Image Orphan / Expiry Cleanup & Legacy Schema Decode

    @Test func tempImageCleanupRemovesOrphansAndExpiredFilesOnly() throws {
        let (queue, imgStore, dir) = try makeTempEnv()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date()
        let activeId = UUID()
        let expiredId = UUID()
        let orphanId = UUID()
        let activeFile = try imgStore.save(data: Data([1, 2, 3]), for: activeId)
        let expiredFile = try imgStore.save(data: Data([4, 5, 6]), for: expiredId)
        let orphanFile = try imgStore.save(data: Data([7, 8, 9]), for: orphanId)

        let oldDate = now.addingTimeInterval(-(73 * 3600))
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: imgStore.fileURL(for: expiredFile).path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: imgStore.fileURL(for: orphanFile).path)

        _ = queue.enqueueImage(id: activeId, imageFileName: activeFile, imageSha256: "a", imageBytes: 3, imageMimeType: "image/jpeg", now: now)
        _ = queue.enqueueImage(id: expiredId, imageFileName: expiredFile, imageSha256: "b", imageBytes: 3, imageMimeType: "image/jpeg", now: oldDate)

        let activeNames = try #require(queue.activeImageFileNames(now: now))
        let cleanup = imgStore.cleanupExpired(referencedActiveFileNames: activeNames, maxAgeSeconds: 72 * 3600, now: now)
        #expect(cleanup.deletedOrphans == 1)
        #expect(cleanup.expiredFileNames == [expiredFile])
        #expect(imgStore.fileExists(fileName: activeFile))
        #expect(!imgStore.fileExists(fileName: expiredFile))
        #expect(!imgStore.fileExists(fileName: orphanFile))

        let expiredJobs = queue.expireMissingOrOldImages(expiredFileNames: cleanup.expiredFileNames, now: now)
        #expect(expiredJobs.map(\.id) == [expiredId])
        #expect(queue.job(id: expiredId)?.state == .needsManual)
        #expect(queue.job(id: expiredId)?.imageFileName == expiredFile)
        #expect(queue.job(id: expiredId)?.lastOutcome == "temp_image_expired")
    }
}

struct QueueDurabilityTests {
    private final class DiskFault: @unchecked Sendable {
        var failReads = false
        var failWrites = false
        var writes = 0
        var failOnWrite: Int?

        func read(_ url: URL) throws -> Data {
            if failReads { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        }

        func write(_ data: Data, _ url: URL) throws {
            writes += 1
            if failWrites || failOnWrite == writes { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: .atomic)
        }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queue-durability-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func queue(_ dir: URL, _ fault: DiskFault) -> ScreenshotQueueStore {
        ScreenshotQueueStore(queueURL: dir.appendingPathComponent("queue.json"), logURL: dir.appendingPathComponent("log.txt"),
                             reader: { try fault.read($0) }, writer: { try fault.write($0, $1) })
    }

    @Test func corruptQueueBlocksOverwriteAndImageCleanup() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let store = queue(dir, fault)
        let corrupt = Data("{broken queue".utf8)
        try corrupt.write(to: store.queueURL)
        let images = ScreenshotImageStore(directory: dir.appendingPathComponent("images"))
        let name = try images.save(data: Data([1, 2, 3]), for: UUID())
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: images.fileURL(for: name).path)
        #expect(store.enqueue(ocrText: "合成账单 ¥1") == .storageFailure)
        #expect(store.claimNext().item == nil)
        #expect(store.activeImageFileNames() == nil)
        if let refs = store.imageReferencesForCleanup() {
            _ = images.cleanupExpired(referencedActiveFileNames: refs.active, protectedFileNames: refs.protected)
            Issue.record("Corrupt queue must prevent cleanup")
        }
        #expect(try Data(contentsOf: store.queueURL) == corrupt)
        #expect(images.fileExists(fileName: name))
        #expect(fault.writes == 0)
    }

    @Test func unreadableQueuePreservesBytesUntilReadRecovers() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let store = queue(dir, fault)
        guard case .enqueued(let job) = store.enqueue(ocrText: "合成账单 ¥2") else { Issue.record("Fixture enqueue failed"); return }
        let original = try Data(contentsOf: store.queueURL)
        fault.failReads = true
        #expect(store.enqueue(ocrText: "不能覆盖 ¥3") == .storageFailure)
        #expect(store.imageReferencesForCleanup() == nil)
        #expect(try Data(contentsOf: store.queueURL) == original)
        fault.failReads = false
        #expect(store.loadAll().map(\.id) == [job.id])
    }

    @Test func failedEnqueueRetryCreatesOneDurableJob() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let store = queue(dir, fault)
        fault.failWrites = true
        #expect(store.enqueue(ocrText: "合成账单 ¥4") == .storageFailure)
        #expect(!FileManager.default.fileExists(atPath: store.queueURL.path))
        fault.failWrites = false
        guard case .enqueued(let job) = store.enqueue(ocrText: "合成账单 ¥4") else { Issue.record("Retry failed"); return }
        #expect(store.enqueue(ocrText: "合成账单 ¥4") == .duplicate(existingId: job.id))
        #expect(queue(dir, DiskFault()).loadAll().map(\.id) == [job.id])
    }

    @Test @MainActor func failedClaimNeverCallsAIOrRecordsAndRetryRecordsOnce() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let store = queue(dir, fault)
        _ = store.enqueue(ocrText: "合成账单 ¥5")
        var parses = 0
        var records = 0
        var notifications = 0
        let result = AIParseResult(bill: ParsedBill(amountCents: 500, merchant: "合成商户"), outcome: .aiSuccess, warning: nil, reasonCode: "ok")
        let deps = QueueProcessDependencies(
            queue: store, mode: { .balanced }, isIdleChargingAndWiFi: { false }, hasDeepSeekKey: { false },
            parse: { _, _, _ in result },
            recordTx: { _, id, _ in records += 1; return .added(txId: id, dialog: "saved") },
            enqueueManualReview: { _, _, _, _ in "review" }, removeManualReview: { _ in },
            notify: { _, _, _ in notifications += 1 }, now: { Date() })
        fault.failWrites = true
        let first = await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, deps: deps, onClaimed: { _ in parses += 1 })
        #expect(!first)
        #expect(parses == 0 && records == 0 && notifications == 0)
        fault.failWrites = false
        let second = await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, deps: deps, onClaimed: { _ in parses += 1 })
        #expect(second)
        #expect(parses == 1 && records == 1 && notifications == 1)
        #expect(await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, deps: deps))
        #expect(records == 1)
    }

    @Test @MainActor func failedCompletionKeepsImageAndStableRecordIdentityOnRetry() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let store = queue(dir, fault)
        let images = ScreenshotImageStore(directory: dir.appendingPathComponent("images"))
        let id = UUID()
        let name = try images.save(data: Data([1, 2]), for: id)
        let now = Date()
        _ = store.enqueueImage(id: id, imageFileName: name, imageSha256: "completion-failure", imageBytes: 2, imageMimeType: "image/jpeg", now: now)
        var stored: Set<UUID> = []
        var notifications = 0
        var clock = now
        let result = AIParseResult(bill: ParsedBill(amountCents: 600, merchant: "合成商户"), outcome: .aiSuccess, warning: nil, reasonCode: "ok")
        let deps = QueueProcessDependencies(
            queue: store, mode: { .balanced }, isIdleChargingAndWiFi: { false }, hasDeepSeekKey: { false }, parse: { _, _, _ in result },
            recordTx: { _, txID, shouldNotify in
                #expect(!shouldNotify)
                return stored.insert(txID).inserted ? .added(txId: txID, dialog: "saved") : .duplicateSameTxId(txId: txID, dialog: "saved")
            }, enqueueManualReview: { _, _, _, _ in "review" }, removeManualReview: { _ in },
            notify: { _, _, _ in notifications += 1 }, now: { clock },
            parseImage: { _, _, _, _, _ in result }, loadImageData: { images.load(fileName: $0) }, deleteImage: { images.delete(fileName: $0) })
        fault.failOnWrite = fault.writes + 3 // claim, stable ID, completion
        #expect(!(await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, deps: deps)))
        #expect(stored == [id])
        #expect(notifications == 0)
        #expect(images.fileExists(fileName: name))
        #expect(store.job(id: id)?.linkedTxId == id)
        clock = now.addingTimeInterval(181)
        fault.failOnWrite = nil
        #expect(await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, ignoreBackoff: true, deps: deps))
        #expect(stored == [id])
        #expect(notifications == 0)
        #expect(store.job(id: id)?.state == .succeeded)
        #expect(!images.fileExists(fileName: name))
    }

    @Test @MainActor func reviewAndTemplateFailedWritesPreservePublishedAndRestartedData() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let reviewURL = dir.appendingPathComponent("reviews.json")
        let review = PendingReviewStore(storageURL: reviewURL, writer: { try fault.write($0, $1) })
        let jobID = UUID()
        let draft = ParsedBill(amountCents: 700, merchant: "合成商户")
        let itemID = review.enqueueScreenshotFailure(jobId: jobID, ocrText: "保留原文", draft: draft, reason: "合成原因", lastOutcome: "test")
        #expect(!itemID.isEmpty)
        let templateURL = dir.appendingPathComponent("templates.json")
        let templates = TemplatesStore(storageURL: templateURL, writer: { try fault.write($0, $1) })
        #expect(templates.addManual(name: "原模板", amountCents: 700, type: .expense, category: "餐饮", merchant: "", note: ""))
        fault.failWrites = true
        #expect(!review.remove(id: itemID))
        #expect(review.items.map(\.id) == [itemID])
        #expect(review.enqueueScreenshotFailure(jobId: jobID, ocrText: "失败的新原文", draft: draft, reason: "新原因", lastOutcome: "test").isEmpty)
        #expect(review.items.first?.ocrText == "保留原文")
        #expect(!templates.addManual(name: "失败模板", amountCents: 800, type: .expense, category: "餐饮", merchant: "", note: ""))
        #expect(templates.savedTemplates.map(\.name) == ["原模板"])
        #expect(PendingReviewStore(storageURL: reviewURL).items.map(\.id) == [itemID])
        #expect(TemplatesStore(storageURL: templateURL).savedTemplates.map(\.name) == ["原模板"])
        fault.failWrites = false
        #expect(review.remove(id: itemID))
        let template = try #require(templates.savedTemplates.first)
        #expect(templates.remove(id: template.id))
        #expect(PendingReviewStore(storageURL: reviewURL).items.isEmpty)
        #expect(TemplatesStore(storageURL: templateURL).savedTemplates.isEmpty)
    }

    @Test @MainActor func corruptReviewAndTemplateFilesCannotBeOverwritten() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let corrupt = Data("not json".utf8)
        let reviewURL = dir.appendingPathComponent("reviews.json")
        let templateURL = dir.appendingPathComponent("templates.json")
        try corrupt.write(to: reviewURL)
        try corrupt.write(to: templateURL)
        let review = PendingReviewStore(storageURL: reviewURL)
        let templates = TemplatesStore(storageURL: templateURL)
        #expect(!review.remove(id: "missing"))
        #expect(!templates.addManual(name: "不能覆盖", amountCents: 100, type: .expense, category: "餐饮", merchant: "", note: ""))
        #expect(try Data(contentsOf: reviewURL) == corrupt)
        #expect(try Data(contentsOf: templateURL) == corrupt)
    }

    @Test func legacyQueueReadAndFailedMigrationCommitPreserveOriginalIdentity() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fault = DiskFault()
        let store = queue(dir, fault)
        let legacy = PendingScreenshot(ocrText: "旧版合成账单 ¥9")
        let original = try JSONEncoder().encode([legacy])
        try original.write(to: store.queueURL)
        #expect(store.loadAll().map(\.id) == [legacy.id])
        #expect(try Data(contentsOf: store.queueURL) == original)
        fault.failWrites = true
        #expect(store.claimNext().item == nil)
        #expect(try Data(contentsOf: store.queueURL) == original)
        fault.failWrites = false
        #expect(store.claimNext().item?.id == legacy.id)
        #expect(try JSONDecoder().decode([ScreenshotJob].self, from: Data(contentsOf: store.queueURL)).first?.id == legacy.id)
    }

    @Test @MainActor func failedReviewCommitKeepsFallbackImageAndReportsFailure() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = queue(dir, DiskFault())
        let images = ScreenshotImageStore(directory: dir.appendingPathComponent("images"))
        let id = UUID()
        let name = try images.save(data: Data([1, 2, 3]), for: id)
        _ = store.enqueueImage(id: id, imageFileName: name, imageSha256: "review-failure", imageBytes: 3, imageMimeType: "image/jpeg")
        var notifications = 0
        let deps = QueueProcessDependencies(
            queue: store, mode: { .saver }, isIdleChargingAndWiFi: { false }, hasDeepSeekKey: { false },
            parse: { _, _, _ in Issue.record("Saver must not call AI"); return AIParseResult(bill: ParsedBill(), outcome: .localOnly, warning: nil, reasonCode: "test") },
            recordTx: { _, _, _ in Issue.record("Fallback must not record"); return .missingAmount },
            enqueueManualReview: { _, _, _, _ in "" }, removeManualReview: { _ in }, notify: { _, _, _ in notifications += 1 }, now: { Date() },
            loadImageData: { images.load(fileName: $0) }, deleteImage: { images.delete(fileName: $0) }, runOCRFallback: { _ in "合成账单 ¥10" })
        #expect(!(await ScreenshotQueueProcessor.runQueueLoop(trigger: .foreground, deps: deps)))
        #expect(images.fileExists(fileName: name))
        #expect(store.job(id: id)?.imageFileName == name)
        #expect(notifications == 0)
    }

    @Test func imageAwaitingQueueCommitSurvivesOrphanCleanup() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let images = ScreenshotImageStore(directory: dir.appendingPathComponent("images"))
        let name = try images.save(data: Data([1, 2, 3]), for: UUID(), awaitingQueueCommit: true)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: images.fileURL(for: name).path)
        _ = images.cleanupExpired(referencedActiveFileNames: [])
        #expect(images.fileExists(fileName: name))
        images.releaseQueueCommitProtection(fileName: name)
        _ = images.cleanupExpired(referencedActiveFileNames: [])
        #expect(!images.fileExists(fileName: name))
    }
}
