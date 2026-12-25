import Foundation
import Security
import Testing
@testable import Bookkeeping

struct TxSemanticsTests {
    private func tx(merchant: String, note: String, category: String = "餐饮·晚餐") -> Tx {
        Tx(type: .expense, amountCents: 1000, category: category,
           note: note, merchant: merchant, platform: "", date: Date(), source: "manual")
    }

    @Test func swappedManualRowFixed() {
        var t = tx(merchant: "猫粮", note: "拼多多", category: "宠物")
        #expect(TxSemantics.migrate(&t))
        #expect(t.note == "猫粮")
        #expect(t.merchant == "拼多多")
        #expect(t.displayTitle == "猫粮")
        #expect(t.displaySubtitle == "宠物 · 拼多多")
    }

    @Test func correctAIRowUntouched() {
        var t = tx(merchant: "牛呀鸭衢州鸭头", note: "鸭锁骨、鸭脖")
        #expect(!TxSemantics.migrate(&t))
        #expect(t.displayTitle == "鸭锁骨、鸭脖")
        #expect(t.displaySubtitle == "餐饮·晚餐 · 牛呀鸭衢州鸭头")
    }

    @Test func junkNoteFallsBackToMerchantPlaceholder() {
        let t = tx(merchant: "嘎嘎香", note: "京东订单 · 银行卡", category: "餐饮·午餐")
        #expect(t.displayTitle == "嘎嘎香")
        #expect(t.displaySubtitle == "餐饮·午餐") // 商户已占位大字，小字不重复
    }

    @Test func addressNoteFallsBack() {
        let t = tx(merchant: "胖哥俩", note: "示例路商业广场店")
        #expect(t.displayTitle == "胖哥俩")
        let a = TxSemantics.resolveProduct("示例路商业广场店", merchant: "胖哥俩", category: "餐饮·晚餐")
        #expect(a.product == "胖哥俩" && a.needsReview)
        let b = TxSemantics.resolveProduct("京东订单 · 银行卡", merchant: "嘎嘎香", category: "餐饮·午餐")
        #expect(b.product == "嘎嘎香" && b.needsReview)
        let c = TxSemantics.resolveProduct("肉蟹煲", merchant: "胖哥俩", category: "餐饮·晚餐")
        #expect(c.product == "肉蟹煲" && !c.needsReview)
        let d = TxSemantics.resolveProduct("", merchant: "", category: "餐饮·午餐")
        #expect(d.product == "午餐" && d.needsReview)
    }

    @Test func unknownRowUntouched() {
        var t = tx(merchant: "金饭碗（示例店）", note: "土豆丝、西红柿炒鸡", category: "餐饮·午餐")
        let before = t
        _ = TxSemantics.migrate(&t)
        #expect(t.merchant == before.merchant)
        #expect(t.note == before.note)
        #expect(t.displayTitle == "土豆丝、西红柿炒鸡")
    }

    @Test func paymentSuffixStripped() {
        var t = tx(merchant: "牛呀鸭衢州鸭头", note: "鸭锁骨 · 银行卡")
        #expect(TxSemantics.migrate(&t))
        #expect(t.note == "鸭锁骨")
    }

    @Test func productOnlyMerchantMovesToNote() {
        var t = tx(merchant: "猫粮", note: "", category: "宠物")
        #expect(TxSemantics.migrate(&t))
        #expect(t.note == "猫粮")
        #expect(t.merchant.isEmpty)
    }

    @Test func splitServerCommentBothOrders() {
        let a = TxSemantics.splitServerComment("猫粮 拼多多")
        #expect(a.note == "猫粮" && a.merchant == "拼多多")
        let b = TxSemantics.splitServerComment("拼多多 猫粮")
        #expect(b.note == "猫粮" && b.merchant == "拼多多")
        let c = TxSemantics.splitServerComment("鸭锁骨、鸭脖 牛呀鸭衢州鸭头")
        #expect(c.note == "鸭锁骨、鸭脖" && c.merchant == "牛呀鸭衢州鸭头")
        let d = TxSemantics.splitServerComment("随便写的备注")
        #expect(d.note == "随便写的备注" && d.merchant.isEmpty)
    }
}

struct ScreenshotQueueTests {
    private func makeTempQueue(
        defaultMaxAttempts: Int = 5,
        staleClaimSeconds: TimeInterval = 180,
        dedupeWindowSeconds: TimeInterval = 600
    ) throws -> (ScreenshotQueueStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jiyibi-queue-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ScreenshotQueueStore(
            queueURL: dir.appendingPathComponent("pending-screenshots.json"),
            logURL: dir.appendingPathComponent("intent-log.txt"),
            defaultMaxAttempts: defaultMaxAttempts,
            staleClaimSeconds: staleClaimSeconds,
            dedupeWindowSeconds: dedupeWindowSeconds
        )
        return (store, dir)
    }

    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        var value = false
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class ProviderBox: @unchecked Sendable {
        private let lock = NSLock()
        var calls: [(AIMode, AIProvider?)] = []
        var nextResult: AIParseResult

        init(nextResult: AIParseResult) {
            self.nextResult = nextResult
        }

        func record(mode: AIMode, override: AIProvider?) -> AIParseResult {
            lock.lock()
            calls.append((mode, override))
            let r = nextResult
            lock.unlock()
            return r
        }

        func snapshot() -> [(AIMode, AIProvider?)] {
            lock.lock(); defer { lock.unlock() }
            return calls
        }

        func setNext(_ r: AIParseResult) {
            lock.lock(); nextResult = r; lock.unlock()
        }
    }

    @Test func enqueueDedupeStatusBarAndClaim() throws {
        let (q, dir) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dir) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        // Re-capture 1 minute later with changed status bar time/signal/battery -> deduped within 10 minutes
        let shot1 = "01:30 5G 86%\n牛呀鸭 ¥9.81\n支付时间 2026-12-23 01:28:11"
        let shot2 = "01:31 4G 85%\n牛呀鸭 ¥9.81\n支付时间 2026-12-23 01:28:11"
        let shotOther = "01:32\n塔斯汀 ¥18.08"

        let r1 = q.enqueue(ocrText: shot1, source: "intent", mode: .balanced, now: base)
        guard case .enqueued(let j1) = r1 else {
            Issue.record("Expected shot1 enqueued")
            return
        }
        let r2 = q.enqueue(ocrText: shot2, source: "intent", mode: .balanced, now: base.addingTimeInterval(60))
        #expect(r2 == .duplicate(existingId: j1.id))

        // Different order/bill is allowed
        let r3 = q.enqueue(ocrText: shotOther, source: "intent", mode: .balanced, now: base.addingTimeInterval(120))
        guard case .enqueued(let j3) = r3 else {
            Issue.record("Expected shotOther enqueued")
            return
        }

        // First claim marks running + claimedAt + attempts=1
        let c1 = q.claimNext(now: base.addingTimeInterval(120))
        #expect(c1.item?.id == j1.id)
        #expect(c1.item?.state == .running)
        #expect(c1.item?.claimedAt == base.addingTimeInterval(120))
        #expect(c1.item?.attempts == 1)
        #expect(c1.exhausted.isEmpty)

        // Second claim skips running item j1 and gets j3 (no double-claim)
        let c2 = q.claimNext(now: base.addingTimeInterval(121))
        #expect(c2.item?.id == j3.id)

        // Completing j1 marks succeeded (does not drop hash immediately)
        q.markSucceeded(id: j1.id, txId: j1.id, outcome: "ai_ok", now: base.addingTimeInterval(125))
        #expect(q.counts(now: base.addingTimeInterval(125)).pending == 0)
        #expect(q.counts(now: base.addingTimeInterval(125)).running == 1)
        #expect(q.counts(now: base.addingTimeInterval(125)).succeeded == 1)

        // Outside 10-minute window, same OCR may enqueue again
        let rAfterWindow = q.enqueue(ocrText: shot2, source: "intent", mode: .balanced, now: base.addingTimeInterval(601))
        if case .duplicate = rAfterWindow {
            Issue.record("Expected shot after 10-minute window to enqueue")
        }
    }

    @Test func claimedAtStaleRecoveryDoesNotStealActiveOldJob() throws {
        let (q, dir) = try makeTempQueue(staleClaimSeconds: 180)
        defer { try? FileManager.default.removeItem(at: dir) }

        let created = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .enqueued(let job) = q.enqueue(ocrText: "长时排队订单 ¥25.00", now: created) else {
            Issue.record("Expected enqueue")
            return
        }
        // Claimed 15 minutes after creation
        let claimedTime = created.addingTimeInterval(900)
        let c = q.claimNext(now: claimedTime)
        #expect(c.item?.id == job.id)

        // 30s after claim (createdAt is 15.5m ago!): MUST NOT recover/steal
        let stillRunning = q.claimNext(now: claimedTime.addingTimeInterval(30))
        #expect(stillRunning.item == nil)
        #expect(q.job(id: job.id)?.state == .running)

        // 181s after claim: MUST recover to pending, clear claimedAt, and set backoff nextRetryAt
        let recoveredTime = claimedTime.addingTimeInterval(181)
        _ = q.counts(now: recoveredTime)
        let recovered = try #require(q.job(id: job.id))
        #expect(recovered.state == .pending)
        #expect(recovered.claimedAt == nil)
        #expect(recovered.nextRetryAt == recoveredTime.addingTimeInterval(60))
        #expect(recovered.lastOutcome == "stale_recovered")
    }

    @Test func backoffScheduleExhaustionAndCancellationRelease() throws {
        let (q, dir) = try makeTempQueue(defaultMaxAttempts: 5)
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        guard case .enqueued(let job) = q.enqueue(ocrText: "无网重试订单 ¥15.00", now: t0) else {
            Issue.record("Expected enqueue")
            return
        }

        // Cancellation release does NOT consume attempts
        let cCancel = q.claimNext(now: t0)
        #expect(cCancel.item?.attempts == 1)
        q.releaseOnCancellation(id: job.id, now: t0.addingTimeInterval(5))
        let afterCancel = try #require(q.job(id: job.id))
        #expect(afterCancel.state == .pending)
        #expect(afterCancel.claimedAt == nil)
        #expect(afterCancel.attempts == 0)
        #expect(afterCancel.lastOutcome == "cancelled")

        // Backoff schedule: 1m -> 5m -> 30m -> 30m -> 5th failure moves to needsManual
        let expectedBackoffs: [TimeInterval] = [60, 300, 1800, 1800]
        var cursor = t0.addingTimeInterval(10)
        for attempt in 1...4 {
            let claimed = q.claimNext(now: cursor)
            #expect(claimed.item?.attempts == attempt)
            let updated = try #require(q.markRetryableFailure(id: job.id, outcome: "timeout", now: cursor))
            #expect(updated.state == .pending)
            #expect(updated.claimedAt == nil)
            #expect(updated.nextRetryAt == cursor.addingTimeInterval(expectedBackoffs[attempt - 1]))
            // Before nextRetryAt, claimNext must skip
            #expect(q.claimNext(now: cursor.addingTimeInterval(expectedBackoffs[attempt - 1] - 1)).item == nil)
            cursor = updated.nextRetryAt
        }
        let finalClaim = q.claimNext(now: cursor)
        #expect(finalClaim.item?.attempts == 5)
        let finalUpdated = try #require(q.markRetryableFailure(id: job.id, outcome: "timeout", now: cursor))
        #expect(finalUpdated.state == .needsManual)
        #expect(finalUpdated.ocrText == "无网重试订单 ¥15.00")
    }

    @Test func legacyPendingScreenshotMigrationPreservesItems() throws {
        let (q, dir) = try makeTempQueue(defaultMaxAttempts: 5)
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldDate = Date(timeIntervalSince1970: 1_799_000_000)
        let legacy: [PendingScreenshot] = [
            PendingScreenshot(ocrText: "旧待处理 ¥12.00", createdAt: oldDate, attempts: 1, processing: false),
            PendingScreenshot(ocrText: "旧卡死 ¥22.00", createdAt: oldDate, attempts: 2, processing: true),
            PendingScreenshot(ocrText: "旧超限 ¥32.00", createdAt: oldDate, attempts: 5, processing: false),
        ]
        try JSONEncoder().encode(legacy).write(to: q.queueURL, options: .atomic)

        let migrated = q.loadAll()
        #expect(migrated.count == 3)
        #expect(migrated[0].state == .pending)
        #expect(migrated[0].attempts == 1)
        #expect(!migrated[0].ocrNormalizedHash.isEmpty)
        #expect(migrated[1].state == .running)
        #expect(migrated[1].claimedAt == oldDate)
        #expect(migrated[2].state == .needsManual)
    }

    @Test func syncAIBudgetAndLogCap() throws {
        #expect(ScreenshotCapturePipeline.computeSyncAIBudget(elapsedSeconds: 3, userCapSeconds: 20) == 16)
        #expect(ScreenshotCapturePipeline.computeSyncAIBudget(elapsedSeconds: 3, userCapSeconds: 12) == 12)
        #expect(ScreenshotCapturePipeline.computeSyncAIBudget(elapsedSeconds: 18, userCapSeconds: 20) == nil)
        #expect(ScreenshotCapturePipeline.computeSyncAIBudget(elapsedSeconds: 17, userCapSeconds: 20) == 2)

        let (q, dir) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<400 {
            q.logEvent(runId: "abcd1234", stage: "test.step", fields: "idx=\(i) tMs=12 memMB=50 outcome=timeout")
        }
        let logData = try Data(contentsOf: q.logURL)
        #expect(logData.count <= q.logMaxBytes)
        let text = q.recentLog()
        #expect(text.contains("[abcd1234]"))
        #expect(text.contains("idx=399"))
    }

    @Test func pendingReviewItemLegacyDecode() throws {
        let json = """
        [{
          "id": "cls:test-1",
          "kind": "classification",
          "dayKey": "2026-12-23",
          "eventTime": 0,
          "txType": "支出",
          "amountCents": 1800,
          "merchant": "示例店",
          "note": "示例商品",
          "suggestedCategory": "餐饮·午餐",
          "suggestedNote": "",
          "reason": "新商户",
          "sourceType": "",
          "attributionVerified": true,
          "attributionWarning": "",
          "evidenceSnippet": "",
          "blocksRuleLearning": false,
          "createdAt": 0
        }]
        """
        let decoded = try JSONDecoder().decode([PendingReviewItem].self, from: Data(json.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].queueJobId == nil)
        #expect(decoded[0].ocrText == nil)
        #expect(decoded[0].lastOutcome == nil)
    }

    @Test func wallClockDeadlineCancelsHangingHandler() async {
        let cancelled = FlagBox()
        let start = ContinuousClock.now
        do {
            _ = try await AITransport.sendChatDetailed(
                url: URL(string: "https://example.invalid/chat/completions")!,
                apiKey: "dummy-key",
                options: AIChatOptions(model: "m", messages: [.user("hi")], timeout: 30),
                wallClockDeadline: 0.25,
                handler: { _ in
                    do {
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    } catch {
                        cancelled.set(true)
                        throw error
                    }
                    return (Data(), HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
            )
            Issue.record("Expected timeout error")
        } catch let err as AITransportCallError {
            #expect(err.errorDomain == NSURLErrorDomain)
            #expect(err.errorCode == NSURLErrorTimedOut)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        let elapsed = start.duration(to: ContinuousClock.now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        #expect(seconds < 1.5)
        #expect(cancelled.get())
    }

    @Test func parseOutcomeDistinguishesErrorsAndSaverDeepSeekOverride() async {
        let sampleOCR = "示例餐厅\n¥28.00\n交易成功"
        let okJSON = #"{"choices":[{"message":{"content":"{\"amount\":28,\"merchant\":\"示例餐厅\",\"product\":\"套餐\",\"category\":\"餐饮·午餐\",\"type\":\"支出\"}"}}]}"#

        // 1) Saver mode without override: ZERO AI calls
        let callsZero = FlagBox()
        let saverLocal = await AIParser.parseOutcome(
            ocrText: sampleOCR,
            mode: .saver,
            providerOverride: nil,
            rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "DUMMY", status: errSecSuccess) },
            transportHandler: { _ in
                callsZero.set(true)
                return (Data(okJSON.utf8), HTTPURLResponse(url: URL(string: "https://api.deepseek.com")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(saverLocal.outcome == .localOnly)
        #expect(!callsZero.get())

        // 2) Saver mode WITH DeepSeek override: hits DeepSeek endpoint/key explicitly
        let hitDS = FlagBox()
        let saverDS = await AIParser.parseOutcome(
            ocrText: sampleOCR,
            mode: .saver,
            providerOverride: .deepseek,
            rulesSnapshot: [],
            keychainRead: { account in
                #expect(account == AIProvider.deepseek.keychainAccount)
                return Keychain.ReadResult(value: "DUMMY_DS", status: errSecSuccess)
            },
            baseURLOverride: "https://api.deepseek.com",
            modelOverride: "deepseek-chat",
            transportHandler: { req in
                if req.url?.host == "api.deepseek.com" { hitDS.set(true) }
                return (Data(okJSON.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(saverDS.outcome == .aiSuccess)
        #expect(hitDS.get())

        // 3) Keychain locked (-25308) -> retryable transient error; missing (-25300) -> config error
        let locked = await AIParser.parseOutcome(
            ocrText: sampleOCR, mode: .balanced, providerOverride: .deepseek, rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "", status: errSecInteractionNotAllowed) }
        )
        #expect(locked.outcome == .aiTransientError)
        #expect(locked.reasonCode == "keychain_locked")
        #expect(locked.keychainStatus == errSecInteractionNotAllowed)

        let missing = await AIParser.parseOutcome(
            ocrText: sampleOCR, mode: .balanced, providerOverride: .deepseek, rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "", status: errSecItemNotFound) }
        )
        #expect(missing.outcome == .aiConfigError)
        #expect(missing.reasonCode == "no_key")
        #expect(missing.keychainStatus == errSecItemNotFound)

        // 4) HTTP 401 -> config error; 429/502 -> transient; bad JSON / no amount -> invalidOutput
        let res401 = await AIParser.parseOutcome(
            ocrText: sampleOCR, mode: .balanced, providerOverride: .deepseek, rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "DUMMY", status: errSecSuccess) },
            baseURLOverride: "https://example.invalid", modelOverride: "m",
            transportHandler: { req in (Data("{}".utf8), HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!) }
        )
        #expect(res401.outcome == .aiConfigError)
        #expect(res401.httpStatus == 401)

        let res502 = await AIParser.parseOutcome(
            ocrText: sampleOCR, mode: .balanced, providerOverride: .deepseek, rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "DUMMY", status: errSecSuccess) },
            baseURLOverride: "https://example.invalid", modelOverride: "m",
            transportHandler: { req in (Data("{}".utf8), HTTPURLResponse(url: req.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!) }
        )
        #expect(res502.outcome == .aiTransientError)
        #expect(res502.httpStatus == 502)

        let resBadJSON = await AIParser.parseOutcome(
            ocrText: sampleOCR, mode: .balanced, providerOverride: .deepseek, rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "DUMMY", status: errSecSuccess) },
            baseURLOverride: "https://example.invalid", modelOverride: "m",
            transportHandler: { req in
                let d = Data(#"{"choices":[{"message":{"content":"not-json"}}]}"#.utf8)
                return (d, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(resBadJSON.outcome == .aiInvalidOutput)
        #expect(resBadJSON.reasonCode == "bad_json")

        let resNoAmount = await AIParser.parseOutcome(
            ocrText: sampleOCR, mode: .balanced, providerOverride: .deepseek, rulesSnapshot: [],
            keychainRead: { _ in Keychain.ReadResult(value: "DUMMY", status: errSecSuccess) },
            baseURLOverride: "https://example.invalid", modelOverride: "m",
            transportHandler: { req in
                let d = Data(#"{"choices":[{"message":{"content":"{\"merchant\":\"示例\",\"category\":\"其他\"}"}}]}"#.utf8)
                return (d, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        #expect(resNoAmount.outcome == .aiInvalidOutput)
        #expect(resNoAmount.reasonCode == "no_amount")
    }

    @Test @MainActor func threeTierModeMonotonicityAndQueueTransitions() async throws {
        // Monotonic capability invariants
        #expect(!AIMode.saver.allowsSyncShortcutAI)
        #expect(AIMode.saver.queueBGRequiresExternalPower)
        #expect(AIMode.saver.allowsIdleDeepSeekBackfill)

        #expect(AIMode.balanced.allowsSyncShortcutAI)
        #expect(!AIMode.balanced.queueBGRequiresExternalPower)
        #expect(AIMode.balanced.allowsImmediateQueueRetry)

        #expect(AIMode.ai.allowsSyncShortcutAI)
        #expect(!AIMode.ai.queueBGRequiresExternalPower)
        #expect(AIMode.ai.allowsImmediateQueueRetry)
        #expect(AIMode.ai.allowsManualQueueRetryAll)

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // A) Saver without DeepSeek Key -> straight to needsManual, parser never called
        let (qA, dirA) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dirA) }
        guard case .enqueued(let jobA) = qA.enqueue(ocrText: "未知小店 ¥19.00", mode: .saver, now: t0) else {
            Issue.record("Expected enqueue A")
            return
        }
        var reviewIDsA: [UUID] = []
        let okBill = ParsedBill(amountCents: 1900, merchant: "未知小店", category: "餐饮·午餐", type: .expense, date: t0, product: "午餐")
        let parserA = ProviderBox(nextResult: AIParseResult(bill: okBill, outcome: .aiSuccess, warning: nil, reasonCode: "ai_ok"))
        _ = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .foreground,
            deps: QueueProcessDependencies(
                queue: qA,
                mode: { .saver },
                isIdleChargingAndWiFi: { true },
                hasDeepSeekKey: { false },
                parse: { _, m, ov in parserA.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in .added(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in reviewIDsA.append(job.id); return "scr:\(job.id.uuidString)" },
                removeManualReview: { _ in },
                notify: { _, _, _ in },
                now: { t0 }
            )
        )
        #expect(parserA.snapshot().isEmpty)
        #expect(reviewIDsA == [jobA.id])
        #expect(qA.job(id: jobA.id)?.state == .needsManual)

        // B) Saver with DeepSeek Key: non-idle waits; idle calls DeepSeek override explicitly
        let (qB, dirB) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dirB) }
        guard case .enqueued(let jobB) = qB.enqueue(ocrText: "待闲时解析 ¥21.00", mode: .saver, now: t0) else {
            Issue.record("Expected enqueue B")
            return
        }
        let parserB = ProviderBox(nextResult: AIParseResult(bill: okBill, outcome: .aiSuccess, warning: nil, reasonCode: "ai_ok"))
        var recordedTxIdsB: [UUID] = []
        _ = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .bgTask,
            deps: QueueProcessDependencies(
                queue: qB,
                mode: { .saver },
                isIdleChargingAndWiFi: { false },
                hasDeepSeekKey: { true },
                parse: { _, m, ov in parserB.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in recordedTxIdsB.append(txId); return .added(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in "scr:\(job.id.uuidString)" },
                removeManualReview: { _ in },
                notify: { _, _, _ in },
                now: { t0 }
            )
        )
        #expect(parserB.snapshot().isEmpty)
        #expect(qB.job(id: jobB.id)?.state == .pending)

        // Now idle (charging + Wi-Fi): must pass .deepseek override!
        _ = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .bgTask,
            deps: QueueProcessDependencies(
                queue: qB,
                mode: { .saver },
                isIdleChargingAndWiFi: { true },
                hasDeepSeekKey: { true },
                parse: { _, m, ov in parserB.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in recordedTxIdsB.append(txId); return .added(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in "scr:\(job.id.uuidString)" },
                removeManualReview: { _ in },
                notify: { _, _, _ in },
                now: { t0.addingTimeInterval(60) }
            )
        )
        #expect(parserB.snapshot().count == 1)
        #expect(parserB.snapshot()[0].1 == .deepseek)
        #expect(recordedTxIdsB == [jobB.id])
        #expect(qB.job(id: jobB.id)?.state == .succeeded)
        #expect(qB.job(id: jobB.id)?.linkedTxId == jobB.id)

        // Saver mode idle wait > 48h moves pending to needsManual instead of hanging forever
        let (qBExp, dirBExp) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dirBExp) }
        guard case .enqueued(let jobBExp) = qBExp.enqueue(ocrText: "超时未闲时 ¥11.00", mode: .saver, now: t0) else {
            Issue.record("Expected enqueue BExp")
            return
        }
        var expReviews: [UUID] = []
        _ = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .foreground,
            deps: QueueProcessDependencies(
                queue: qBExp,
                mode: { .saver },
                isIdleChargingAndWiFi: { false },
                hasDeepSeekKey: { true },
                parse: { _, m, ov in parserB.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in .added(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in expReviews.append(job.id); return "scr:\(job.id.uuidString)" },
                removeManualReview: { _ in },
                notify: { _, _, _ in },
                now: { t0.addingTimeInterval(49 * 3600) }
            )
        )
        #expect(qBExp.job(id: jobBExp.id)?.state == .needsManual)
        #expect(expReviews == [jobBExp.id])

        // C) Balanced: transient error NEVER mis-records local draft; keeps pending with backoff
        let (qC, dirC) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dirC) }
        guard case .enqueued(let jobC) = qC.enqueue(ocrText: "团购券 ¥18.08", mode: .balanced, now: t0) else {
            Issue.record("Expected enqueue C")
            return
        }
        var recordedC = 0
        let localDraft = ParsedBill(amountCents: 3200, merchant: "", category: "其他", type: .expense, date: t0)
        let parserC = ProviderBox(nextResult: AIParseResult(bill: localDraft, outcome: .aiTransientError, warning: "timeout", reasonCode: "timeout"))
        let okC = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .foreground,
            deps: QueueProcessDependencies(
                queue: qC,
                mode: { .balanced },
                isIdleChargingAndWiFi: { false },
                hasDeepSeekKey: { false },
                parse: { _, m, ov in parserC.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in recordedC += 1; return .added(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in "scr:\(job.id.uuidString)" },
                removeManualReview: { _ in },
                notify: { _, _, _ in },
                now: { t0 }
            )
        )
        #expect(!okC)
        #expect(recordedC == 0)
        #expect(qC.job(id: jobC.id)?.state == .pending)
        #expect(parserC.snapshot()[0].1 == nil)

        // D) AI mode: config error -> needsManual, then manual retryAll succeeds and clears review
        let (qD, dirD) = try makeTempQueue()
        defer { try? FileManager.default.removeItem(at: dirD) }
        guard case .enqueued(let jobD) = qD.enqueue(ocrText: "重试项 ¥39.90", mode: .ai, now: t0) else {
            Issue.record("Expected enqueue D")
            return
        }
        var manualReviewsD: Set<UUID> = []
        let parserD = ProviderBox(nextResult: AIParseResult(bill: localDraft, outcome: .aiConfigError, warning: "HTTP 401", reasonCode: "http_401", httpStatus: 401))
        _ = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .foreground,
            deps: QueueProcessDependencies(
                queue: qD,
                mode: { .ai },
                isIdleChargingAndWiFi: { false },
                hasDeepSeekKey: { false },
                parse: { _, m, ov in parserD.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in .duplicateSameTxId(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in manualReviewsD.insert(job.id); return "scr:\(job.id.uuidString)" },
                removeManualReview: { manualReviewsD.remove($0) },
                notify: { _, _, _ in },
                now: { t0 }
            )
        )
        #expect(qD.job(id: jobD.id)?.state == .needsManual)
        #expect(manualReviewsD.contains(jobD.id))

        parserD.setNext(AIParseResult(bill: okBill, outcome: .aiSuccess, warning: nil, reasonCode: "ai_ok"))
        #expect(qD.requeueForManualRetry(id: jobD.id, now: t0.addingTimeInterval(5)))
        let retryOK = await ScreenshotQueueProcessor.runQueueLoop(
            trigger: .manualRetryAll,
            ignoreBackoff: true,
            deps: QueueProcessDependencies(
                queue: qD,
                mode: { .ai },
                isIdleChargingAndWiFi: { false },
                hasDeepSeekKey: { false },
                parse: { _, m, ov in parserD.record(mode: m, override: ov) },
                recordTx: { _, txId, _ in .duplicateSameTxId(txId: txId, dialog: "ok") },
                enqueueManualReview: { job, _, _, _ in manualReviewsD.insert(job.id); return "scr:\(job.id.uuidString)" },
                removeManualReview: { manualReviewsD.remove($0) },
                notify: { _, _, _ in },
                now: { t0.addingTimeInterval(10) }
            )
        )
        #expect(retryOK)
        #expect(qD.job(id: jobD.id)?.state == .succeeded)
        #expect(!manualReviewsD.contains(jobD.id))
    }
}
