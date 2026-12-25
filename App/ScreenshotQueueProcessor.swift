import Foundation
import BackgroundTasks
import CryptoKit
import Darwin
import Network
import UIKit

// MARK: - Queue Processor & Capture Pipeline

enum QueueRunTrigger: String, Sendable {
    case intentAsync = "intent_async"
    case foreground
    case bgTask = "bg_task"
    case urlScheme = "url_scheme"
    case manualRetryAll = "manual_retry"
    case pullToRefresh = "pull_refresh"
}

enum RecordTxOutcome: Equatable, Sendable {
    case added(txId: UUID, dialog: String)
    case duplicateSameTxId(txId: UUID, dialog: String)
    case duplicateOtherTx(dialog: String)
    case missingAmount
    case persistenceFailed
}

struct QueueProcessDependencies {
    var queue: ScreenshotQueueStore
    var mode: () -> AIMode
    var isIdleChargingAndWiFi: () async -> Bool
    var hasDeepSeekKey: () -> Bool
    var parse: @Sendable (ScreenshotJob, AIMode, AIProvider?) async -> AIParseResult
    var recordTx: @MainActor (ParsedBill, UUID, Bool) -> RecordTxOutcome
    var enqueueManualReview: @MainActor (ScreenshotJob, ParsedBill, String, String) -> String
    var removeManualReview: @MainActor (UUID) -> Void
    var notify: (String, String, UUID?) -> Void
    var now: () -> Date
    var saverPendingExpirySeconds: TimeInterval = 48 * 3600
    // Build 28 multimodal image-first hooks (optional defaults keep legacy OCR tests intact).
    var parseImage: (@Sendable (ScreenshotJob, Data, String, AIMode, AIProvider?) async -> AIParseResult)? = nil
    var loadImageData: ((String) -> Data?)? = nil
    var deleteImage: ((String?) -> Void)? = nil
    var runOCRFallback: (@Sendable (Data) async -> String)? = nil
    var enqueueParsedConfirm: (@MainActor (ScreenshotJob, ParsedBill, String) -> String)? = nil
    var removeManualReviewDurably: (@MainActor (UUID) -> Bool)? = nil
}

@MainActor
enum ScreenshotQueueProcessor {
    private static var running = false

    /// Dynamic Bundle ID prefix matches Info.plist `org.jiyibi.app.screenshot-queue`
    /// under the fixed Bundle ID and also adapts if both plist entries are rewritten on resign.
    static var bgTaskIdentifier: String {
        let bundleId = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prefix = bundleId.isEmpty ? "org.jiyibi.app" : bundleId
        return "\(prefix).screenshot-queue"
    }

    static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgTaskIdentifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let runId = ScreenshotQueue.shortRunId()
            let once = OnceFlag()
            let currentJobBox = CurrentJobBox()

            let work = Task { @MainActor in
                let ok = await processAll(
                    trigger: .bgTask,
                    runId: runId,
                    onClaimed: { currentJobBox.set($0) },
                    onFinishedJob: { currentJobBox.clear($0) }
                )
                if once.tryFire() {
                    processing.setTaskCompleted(success: ok)
                }
                scheduleBackgroundTask(runId: runId)
            }
            processing.expirationHandler = {
                work.cancel()
                if let runningId = currentJobBox.take() {
                    ScreenshotQueue.releaseOnCancellation(id: runningId)
                    ScreenshotQueue.logEvent(
                        runId: runId,
                        stage: "bg.expire",
                        fields: "job=\(runningId.uuidString.prefix(8).lowercased()) action=requeue_no_penalty"
                    )
                } else {
                    ScreenshotQueue.logEvent(runId: runId, stage: "bg.expire", fields: "job=none")
                }
                if once.tryFire() {
                    processing.setTaskCompleted(success: false)
                }
            }
        }
    }

    static func scheduleBackgroundTask(runId: String = ScreenshotQueue.shortRunId()) {
        let counts = ScreenshotQueue.counts()
        guard counts.pending > 0 else { return }
        let mode = AIModeStore.current
        if mode == .saver && !AIParser.hasDeepSeekAPIKey {
            ScreenshotQueue.logEvent(runId: runId, stage: "bg.skip", fields: "reason=saver_no_ds_key pending=\(counts.pending)")
            return
        }
        let request = BGProcessingTaskRequest(identifier: bgTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = mode.queueBGRequiresExternalPower
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            ScreenshotQueue.logEvent(
                runId: runId,
                stage: "bg.submit",
                fields: "ok=1 mode=\(mode.rawValue) extPower=\(request.requiresExternalPower ? 1 : 0) pending=\(counts.pending)"
            )
        } catch {
            let ns = error as NSError
            ScreenshotQueue.logEvent(
                runId: runId,
                stage: "bg.submit",
                fields: "ok=0 errDomain=\(ns.domain) errCode=\(ns.code) mode=\(mode.rawValue)"
            )
        }
    }

    /// Fire-and-forget protected foreground execution (survives user locking/switching right after launch).
    static func runProtected(trigger: QueueRunTrigger, ignoreBackoff: Bool = false) {
        Task { @MainActor in
            _ = await processAllProtected(trigger: trigger, ignoreBackoff: ignoreBackoff)
        }
    }

    /// Awaitable protected execution wrapping `beginBackgroundTask` / `endBackgroundTask` cleanly.
    @discardableResult
    static func processAllProtected(trigger: QueueRunTrigger, ignoreBackoff: Bool = false) async -> Bool {
        let runId = ScreenshotQueue.shortRunId()
        let bgHolder = BackgroundTaskHolder()
        let cancelBox = CancelTaskBox()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "screenshot-queue-\(trigger.rawValue)") {
            cancelBox.cancel()
            ScreenshotQueue.logEvent(runId: runId, stage: "fg.bg_expire", fields: "trigger=\(trigger.rawValue)")
            bgHolder.endOnce()
        }
        bgHolder.store(taskId)
        let work = Task { @MainActor in
            await processAll(trigger: trigger, runId: runId, ignoreBackoff: ignoreBackoff)
        }
        cancelBox.store(work)
        let ok = await work.value
        cancelBox.clear()
        bgHolder.endOnce()
        return ok
    }

    /// Immediately acquires a background task assertion on MainActor and dispatches
    /// queued multimodal image requests asynchronously without blocking `perform()`.
    static func dispatchImmediately(runId: String = ScreenshotQueue.shortRunId()) {
        let bgHolder = BackgroundTaskHolder()
        let cancelBox = CancelTaskBox()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "screenshot-queue-intent-async") {
            cancelBox.cancel()
            ScreenshotQueue.logEvent(runId: runId, stage: "intent.bg_expire", fields: "trigger=intent_async")
            bgHolder.endOnce()
        }
        bgHolder.store(taskId)
        let work = Task { @MainActor in
            await processAll(trigger: .intentAsync, runId: runId, ignoreBackoff: true)
        }
        cancelBox.store(work)
        Task { @MainActor in
            _ = await work.value
            cancelBox.clear()
            bgHolder.endOnce()
        }
    }

    /// Keeps manual recovery images until the job succeeds or is abandoned.
    static func cleanupExpiredTempImages(now: Date = Date()) {
        guard let references = ScreenshotQueue.shared.imageReferencesForCleanup() else { return }
        let result = ScreenshotImageStore.shared.cleanupExpired(
            referencedActiveFileNames: references.active,
            protectedFileNames: references.protected,
            maxAgeSeconds: ScreenshotImageStore.defaultMaxAgeSeconds,
            now: now,
            deleteExpiredReferencedFiles: false
        )
        let expiredJobs = ScreenshotQueue.shared.expireMissingOrOldImages(
            expiredFileNames: result.expiredFileNames,
            now: now
        )
        for job in expiredJobs {
            let reason = "临时图片已过期清理，请重新截图或手动记账"
            let reviewId = PendingReviewStore.shared.enqueueScreenshotFailure(
                jobId: job.id,
                ocrText: job.ocrText,
                draft: ParsedBill(date: job.createdAt),
                reason: reason,
                lastOutcome: "temp_image_expired",
                isOCRFallback: false,
                isImageUnsupported: false
            )
            if ScreenshotQueue.shared.setReviewId(id: job.id, reviewId: reviewId, now: now) {
                ScreenshotImageStore.shared.delete(fileName: job.imageFileName)
            }
        }
        if result.deletedOrphans > 0 || !result.expiredFileNames.isEmpty {
            ScreenshotQueue.logEvent(
                runId: "cleanup",
                stage: "img.cleanup",
                fields: "orphans=\(result.deletedOrphans) expired=\(result.expiredFileNames.count)"
            )
            ScreenshotQueue.notifyDidChange()
        }
    }

    static func liveDependencies() -> QueueProcessDependencies {
        QueueProcessDependencies(
            queue: ScreenshotQueue.shared,
            mode: { AIModeStore.current },
            isIdleChargingAndWiFi: {
                await currentIdleChargingAndWiFi()
            },
            hasDeepSeekKey: {
                AIParser.hasDeepSeekAPIKey
            },
            parse: { job, mode, providerOverride in
                let fullTimeout = AIParser.timeoutInterval
                return await AIParser.parseOutcome(
                    ocrText: job.ocrText,
                    mode: mode,
                    providerOverride: providerOverride,
                    timeoutCap: fullTimeout,
                    wallClockDeadline: fullTimeout
                )
            },
            recordTx: { parsed, txId, shouldNotify in
                record(parsed: parsed, txId: txId, shouldNotify: shouldNotify)
            },
            enqueueManualReview: { job, draft, reason, lastOutcome in
                PendingReviewStore.shared.enqueueScreenshotFailure(
                    jobId: job.id,
                    ocrText: job.ocrText,
                    draft: draft,
                    reason: reason,
                    lastOutcome: lastOutcome,
                    isOCRFallback: job.usedOCRFallback ?? !job.ocrText.isEmpty,
                    isImageUnsupported: job.isImageUnsupported ?? (lastOutcome == AIParser.imageUnsupportedReasonCode)
                )
            },
            removeManualReview: { jobId in
                PendingReviewStore.shared.removeScreenshotFailure(jobId: jobId)
            },
            notify: { title, body, txId in
                Notifier.send(title: title, body: body, txId: txId)
            },
            now: { Date() },
            parseImage: { job, data, mimeType, mode, providerOverride in
                let fullTimeout = AIParser.timeoutInterval
                return await AIParser.parseImageOutcome(
                    imageData: data,
                    mimeType: mimeType,
                    userText: "",
                    chat: false,
                    mode: mode,
                    providerOverride: providerOverride,
                    timeoutCap: fullTimeout,
                    wallClockDeadline: fullTimeout
                )
            },
            loadImageData: { fileName in
                ScreenshotImageStore.shared.load(fileName: fileName)
            },
            deleteImage: { fileName in
                ScreenshotImageStore.shared.delete(fileName: fileName)
            },
            runOCRFallback: { data in
                guard let ui = UIImage(data: data) else { return "" }
                return await OCR.recognize(ui)
            },
            enqueueParsedConfirm: { job, bill, outcome in
                PendingReviewStore.shared.enqueueScreenshotPendingConfirm(
                    jobId: job.id,
                    bill: bill,
                    lastOutcome: outcome
                )
            },
            removeManualReviewDurably: { jobID in
                PendingReviewStore.shared.removeScreenshotFailure(jobId: jobID)
            }
        )
    }

    /// Checks charging + Wi-Fi accurately even when cold-launched by BGProcessingTask before DiaryStore UI loads.
    private static func currentIdleChargingAndWiFi() async -> Bool {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        let charging = (state == .charging || state == .full)
        guard charging else { return false }
        if DiaryStore.shared.isOnWiFi { return true }
        return await probeWiFiPath()
    }

    private static func probeWiFiPath() async -> Bool {
        await withCheckedContinuation { continuation in
            let once = OnceFlag()
            let monitor = NWPathMonitor()
            let q = DispatchQueue(label: "jiyibi.queue.wifi-probe")
            monitor.pathUpdateHandler = { path in
                let onWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
                monitor.cancel()
                if once.tryFire() { continuation.resume(returning: onWiFi) }
            }
            monitor.start(queue: q)
            q.asyncAfter(deadline: .now() + 1.0) {
                monitor.cancel()
                if once.tryFire() { continuation.resume(returning: false) }
            }
        }
    }

    @discardableResult
    static func processAll(
        trigger: QueueRunTrigger = .foreground,
        runId: String = ScreenshotQueue.shortRunId(),
        ignoreBackoff: Bool = false,
        deps: QueueProcessDependencies? = nil,
        onClaimed: ((UUID) -> Void)? = nil,
        onFinishedJob: ((UUID) -> Void)? = nil
    ) async -> Bool {
        guard !running else { return true }
        running = true
        defer { running = false }
        let resolvedDeps = deps ?? liveDependencies()
        return await runQueueLoop(
            trigger: trigger,
            runId: runId,
            ignoreBackoff: ignoreBackoff,
            deps: resolvedDeps,
            onClaimed: onClaimed,
            onFinishedJob: onFinishedJob
        )
    }

    /// Injectable core loop so unit tests can verify all 3 AI modes and queue state transitions with fake clock/parser.
    @discardableResult
    static func runQueueLoop(
        trigger: QueueRunTrigger,
        runId: String = ScreenshotQueue.shortRunId(),
        ignoreBackoff: Bool = false,
        deps: QueueProcessDependencies,
        onClaimed: ((UUID) -> Void)? = nil,
        onFinishedJob: ((UUID) -> Void)? = nil
    ) async -> Bool {
        let mode = deps.mode()
        let nowStart = deps.now()
        let startCounts = deps.queue.counts(now: nowStart)
        guard deps.queue.persistenceError == nil else { return false }
        guard startCounts.pending > 0 || startCounts.running > 0 else {
            return true
        }
        deps.queue.logEvent(
            runId: runId,
            stage: "queue.start",
            fields: "trigger=\(trigger.rawValue) mode=\(mode.rawValue) pending=\(startCounts.pending) running=\(startCounts.running) manual=\(startCounts.needsManual)"
        )

        // Saver mode policy:
        // - Image-backed jobs (build 28): ZERO AI calls; immediately run local OCR fallback,
        //   delete temp image, push into PendingReviewStore for human confirmation (never auto-record).
        // - Legacy OCR-only jobs: preserve existing idle (charging + Wi-Fi) DeepSeek backfill policy.
        var providerOverride: AIProvider? = nil
        if mode == .saver {
            while let imgJob = deps.queue.claimNextPendingImageJob(now: deps.now()) {
                onClaimed?(imgJob.id)
                let fallbackNow = deps.now()
                guard await finalizeImageWithOCRFallback(
                    job: imgJob,
                    reasonCode: "saver_local_fallback",
                    reason: "省钱模式未调用 AI，已用本地 OCR 兜底，请人工确认",
                    notificationTitle: "截图待确认（OCR 兜底）",
                    notificationBody: "省钱模式未调用 AI，已用本地 OCR 兜底，打开待确认队列核对",
                    isImageUnsupported: false,
                    deps: deps,
                    runId: runId,
                    now: fallbackNow
                ) else { return false }
                onFinishedJob?(imgJob.id)
                ScreenshotQueue.notifyDidChange()
            }
            guard deps.queue.persistenceError == nil else { return false }
            let afterImageCounts = deps.queue.counts(now: deps.now())
            guard afterImageCounts.pending > 0 else {
                deps.queue.logEvent(runId: runId, stage: "queue.saver_img_done", fields: deps.queue.countSummary(now: deps.now()))
                return true
            }
            guard deps.hasDeepSeekKey() else {
                let moved = deps.queue.moveAllPendingToNeedsManual(outcome: "saver_no_ds_key", now: nowStart)
                guard deps.queue.persistenceError == nil else { return false }
                for job in moved {
                    let draft = BillParser.parse(job.ocrText, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                    let reviewId = deps.enqueueManualReview(job, draft, "省钱模式未配置 DeepSeek Key，请人工核对或补充 Key", "saver_no_ds_key")
                    guard !reviewId.isEmpty else { return false }
                    deps.queue.setReviewId(id: job.id, reviewId: reviewId, now: nowStart)
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图待确认", "省钱模式未配置 DeepSeek Key，打开待确认队列查看原文", nil)
                }
                deps.queue.logEvent(runId: runId, stage: "queue.saver_no_ds", fields: "moved=\(moved.count)")
                ScreenshotQueue.notifyDidChange()
                return true
            }
            let expired = deps.queue.expireStalePending(olderThan: deps.saverPendingExpirySeconds, outcome: "saver_idle_timeout", now: nowStart)
            guard deps.queue.persistenceError == nil else { return false }
            for job in expired {
                let draft = BillParser.parse(job.ocrText, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                let reviewId = deps.enqueueManualReview(job, draft, "长期未满足充电+Wi-Fi 闲时条件，请人工核对", "saver_idle_timeout")
                guard !reviewId.isEmpty else { return false }
                deps.queue.setReviewId(id: job.id, reviewId: reviewId, now: nowStart)
                guard deps.queue.persistenceError == nil else { return false }
                deps.notify("截图待确认", "截图长期未在充电+Wi-Fi 闲时解析，打开待确认队列查看", nil)
            }
            let idle = await deps.isIdleChargingAndWiFi()
            guard idle else {
                deps.queue.logEvent(runId: runId, stage: "queue.saver_wait_idle", fields: "trigger=\(trigger.rawValue) expired=\(expired.count)")
                return true
            }
            providerOverride = .deepseek
        }

        var hadTransientFailure = false
        while true {
            if Task.isCancelled {
                deps.queue.logEvent(runId: runId, stage: "queue.cancelled", fields: "before_claim=1")
                return false
            }
            let now = deps.now()
            let (claimed, exhausted) = deps.queue.claimNext(ignoreBackoff: ignoreBackoff, now: now)
            guard deps.queue.persistenceError == nil else { return false }
            for job in exhausted {
                if let imgName = job.imageFileName, !imgName.isEmpty {
                    guard await finalizeImageWithOCRFallback(
                        job: job,
                        reasonCode: job.lastOutcome ?? "max_attempts",
                        reason: "多次自动解析未成功（\(friendlyReason(for: job.lastOutcome))），已用本地 OCR 兜底，请人工核对",
                        notificationTitle: "截图记账待确认",
                        notificationBody: "多次解析未成功，已用本地 OCR 兜底，打开待确认队列查看原文",
                        isImageUnsupported: job.isImageUnsupported ?? false,
                        deps: deps,
                        runId: runId,
                        now: now
                    ) else { return false }
                } else {
                    let draft = BillParser.parse(job.ocrText, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                    let reason = "多次自动解析未成功（\(friendlyReason(for: job.lastOutcome))），请人工核对"
                    let reviewId = deps.enqueueManualReview(job, draft, reason, job.lastOutcome ?? "max_attempts")
                    guard !reviewId.isEmpty else { return false }
                    deps.queue.setReviewId(id: job.id, reviewId: reviewId, now: now)
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图记账待确认", "多次解析未成功，打开待确认队列查看原文", nil)
                }
                deps.queue.logEvent(runId: runId, stage: "queue.exhausted", fields: "job=\(shortId(job.id)) attempts=\(job.attempts) outcome=\(job.lastOutcome ?? "none")")
            }
            guard let item = claimed else { break }
            onClaimed?(item.id)
            defer { onFinishedJob?(item.id) }

            deps.queue.logEvent(
                runId: runId,
                stage: "queue.claim",
                fields: "job=\(shortId(item.id)) attempt=\(item.attempts)/\(item.maxAttempts) mode=\(mode.rawValue) hasImg=\(item.imageFileName != nil ? 1 : 0) override=\(providerOverride?.rawValue ?? "none")"
            )

            // Branch 1: Multimodal image-first job (build 28)
            if let imageFileName = item.imageFileName, !imageFileName.isEmpty,
               let parseImage = deps.parseImage,
               let loadImageData = deps.loadImageData {
                guard let imageData = loadImageData(imageFileName), !imageData.isEmpty else {
                    var missingJob = item
                    missingJob.usedOCRFallback = false
                    let reason = "临时图片已清理或丢失，请重新截图或手动记账"
                    let reviewId = deps.enqueueManualReview(missingJob, ParsedBill(date: item.createdAt), reason, "temp_image_missing")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(
                        id: item.id,
                        outcome: "temp_image_missing",
                        reviewId: reviewId,
                        clearImageFileName: false,
                        usedOCRFallback: false,
                        now: deps.now()
                    ) != nil else { return false }
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图记账待确认", reason, nil)
                    deps.queue.logEvent(runId: runId, stage: "img.missing", fields: "job=\(shortId(item.id))")
                    continue
                }

                let mimeType = item.imageMimeType ?? ScreenshotImageStore.mimeType(for: imageData)
                let result = await parseImage(item, imageData, mimeType, mode, providerOverride)
                let doneNow = deps.now()

                if Task.isCancelled {
                    deps.queue.releaseOnCancellation(id: item.id, now: doneNow)
                    deps.queue.logEvent(runId: runId, stage: "queue.cancelled", fields: "job=\(shortId(item.id)) action=requeue_keep_img")
                    return false
                }

                let kcField = result.keychainStatus.map(String.init) ?? "ok"
                deps.queue.logEvent(
                    runId: runId,
                    stage: "ai.img.done",
                    fields: "job=\(shortId(item.id)) outcome=\(result.outcome.rawValue) reason=\(result.reasonCode) http=\(result.httpStatus ?? 0) errDomain=\(result.errorDomain ?? "none") errCode=\(result.errorCode ?? 0) kc=\(kcField) tMs=\(result.aiDurationMs)"
                )

                switch result.outcome {
                case .userRuleHit, .aiSuccess:
                    guard let cents = result.bill.amountCents, cents > 0 else {
                        guard await finalizeImageWithOCRFallback(
                            job: item,
                            imageData: imageData,
                            reasonCode: "no_amount",
                            reason: "AI 未解析出金额，已用本地 OCR 兜底，请人工核对",
                            notificationTitle: "截图记账待确认",
                            notificationBody: "AI 未解析出金额，已用本地 OCR 兜底，打开待确认队列查看原文",
                            isImageUnsupported: false,
                            deps: deps,
                            runId: runId,
                            httpStatus: result.httpStatus,
                            providerSnapshot: result.provider?.rawValue,
                            modelSnapshot: result.model,
                            now: doneNow
                        ) else { return false }
                        continue
                    }
                    let txId = item.linkedTxId ?? item.id
                    guard deps.queue.setLinkedTxId(id: item.id, txId: txId, now: doneNow) else { return false }
                    let rec = deps.recordTx(result.bill, txId, false)
                    switch rec {
                    case .added(let savedId, _), .duplicateSameTxId(let savedId, _):
                        guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                        guard deps.queue.markSucceeded(id: item.id, txId: savedId, outcome: result.outcome.rawValue, now: doneNow) else { return false }
                        if case .added(_, let dialog) = rec { deps.notify("已记账", dialog, savedId) }
                        deps.deleteImage?(imageFileName)
                    case .duplicateOtherTx:
                        guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                        guard deps.queue.markSkippedDuplicate(id: item.id, txId: nil, outcome: "dup_ledger", now: doneNow) else { return false }
                        guard deps.queue.persistenceError == nil else { return false }
                        deps.notify("已跳过重复账单", "3 分钟内已有相同账单，已跳过", nil)
                        deps.deleteImage?(imageFileName)
                    case .persistenceFailed:
                        hadTransientFailure = true
                        let reviewId = deps.enqueueManualReview(item, result.bill, "账本保存失败，请重试", "ledger_save_failed")
                        guard !reviewId.isEmpty else { return false }
                        guard deps.queue.markNeedsManual(id: item.id, outcome: "ledger_save_failed", reviewId: reviewId, now: doneNow) != nil else { return false }
                    case .missingAmount:
                        let reviewId = deps.enqueueManualReview(item, result.bill, "未解析出有效金额，请人工核对", "no_amount")
                        guard !reviewId.isEmpty else { return false }
                        guard deps.queue.markNeedsManual(id: item.id, outcome: "no_amount", reviewId: reviewId, now: doneNow) != nil else { return false }
                    }

                case .aiTransientError:
                    // Keep temp image intact while retries remain; fall back to OCR once exhausted.
                    hadTransientFailure = true
                    let updated = deps.queue.markRetryableFailure(
                        id: item.id,
                        outcome: result.reasonCode,
                        httpStatus: result.httpStatus,
                        errorDomain: result.errorDomain,
                        errorCode: result.errorCode,
                        providerSnapshot: result.provider?.rawValue,
                        modelSnapshot: result.model,
                        now: doneNow
                    )
                    if let updated, updated.state == .needsManual {
                        guard await finalizeImageWithOCRFallback(
                            job: updated,
                            imageData: imageData,
                            reasonCode: result.reasonCode,
                            reason: "多次自动解析未成功（\(friendlyReason(for: result.reasonCode))），已用本地 OCR 兜底，请人工核对",
                            notificationTitle: "截图记账待确认",
                            notificationBody: "多次解析未成功，已用本地 OCR 兜底，打开待确认队列查看原文",
                            isImageUnsupported: false,
                            deps: deps,
                            runId: runId,
                            httpStatus: result.httpStatus,
                            errorDomain: result.errorDomain,
                            errorCode: result.errorCode,
                            providerSnapshot: result.provider?.rawValue,
                            modelSnapshot: result.model,
                            now: doneNow
                        ) else { return false }
                        continue
                    }
                    deps.queue.logEvent(runId: runId, stage: "queue.retry_later", fields: "job=\(shortId(item.id)) attempt=\(item.attempts) reason=\(result.reasonCode) keepImg=1")
                    break

                case .aiConfigError, .aiInvalidOutput:
                    let unsupported = (result.reasonCode == AIParser.imageUnsupportedReasonCode)
                    let reason: String
                    let notifyTitle: String
                    let notifyBody: String
                    if unsupported {
                        reason = "\(AIParser.imageUnsupportedMessage)（本次已用本地 OCR 兜底，请核对）"
                        notifyTitle = "模型不支持图片解析"
                        notifyBody = "\(AIParser.imageUnsupportedMessage)（本次已用本地 OCR 兜底，存入待确认队列）"
                    } else {
                        let friendly = friendlyReason(for: result.reasonCode, warning: result.warning)
                        reason = "\(friendly)，已用本地 OCR 兜底，请人工核对"
                        notifyTitle = "截图记账待确认"
                        notifyBody = "\(friendly)，已用本地 OCR 兜底，打开待确认队列查看原文"
                    }
                    guard await finalizeImageWithOCRFallback(
                        job: item,
                        imageData: imageData,
                        reasonCode: result.reasonCode,
                        reason: reason,
                        notificationTitle: notifyTitle,
                        notificationBody: notifyBody,
                        isImageUnsupported: unsupported,
                        deps: deps,
                        runId: runId,
                        httpStatus: result.httpStatus,
                        errorDomain: result.errorDomain,
                        errorCode: result.errorCode,
                        providerSnapshot: result.provider?.rawValue,
                        modelSnapshot: result.model,
                        now: doneNow
                    ) else { return false }

                case .localOnly:
                    guard await finalizeImageWithOCRFallback(
                        job: item,
                        imageData: imageData,
                        reasonCode: "saver_local_fallback",
                        reason: "省钱模式未调用 AI，已用本地 OCR 兜底，请人工确认",
                        notificationTitle: "截图待确认（OCR 兜底）",
                        notificationBody: "省钱模式未调用 AI，已用本地 OCR 兜底，打开待确认队列核对",
                        isImageUnsupported: false,
                        deps: deps,
                        runId: runId,
                        now: doneNow
                    ) else { return false }
                }
                if hadTransientFailure { break }
                continue
            }

            // Branch 2: Legacy OCR-text job (existing retry & manual review semantics)
            let result = await deps.parse(item, mode, providerOverride)
            let doneNow = deps.now()

            if Task.isCancelled {
                deps.queue.releaseOnCancellation(id: item.id, now: doneNow)
                deps.queue.logEvent(runId: runId, stage: "queue.cancelled", fields: "job=\(shortId(item.id)) action=requeue_no_penalty")
                return false
            }

            let kcField = result.keychainStatus.map(String.init) ?? "ok"
            deps.queue.logEvent(
                runId: runId,
                stage: "ai.done",
                fields: "job=\(shortId(item.id)) outcome=\(result.outcome.rawValue) reason=\(result.reasonCode) http=\(result.httpStatus ?? 0) errDomain=\(result.errorDomain ?? "none") errCode=\(result.errorCode ?? 0) kc=\(kcField) tMs=\(result.aiDurationMs)"
            )

            switch result.outcome {
            case .userRuleHit, .aiSuccess:
                guard let cents = result.bill.amountCents, cents > 0 else {
                    let reviewId = deps.enqueueManualReview(item, result.bill, "AI 未解析出金额，请人工核对", "no_amount")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(
                        id: item.id,
                        outcome: "no_amount",
                        httpStatus: result.httpStatus,
                        providerSnapshot: result.provider?.rawValue,
                        modelSnapshot: result.model,
                        reviewId: reviewId,
                        now: doneNow
                    ) != nil else { return false }
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图待确认", "没识别出金额，打开待确认队列查看原文", nil)
                    continue
                }
                let txId = item.linkedTxId ?? item.id
                guard deps.queue.setLinkedTxId(id: item.id, txId: txId, now: doneNow) else { return false }
                let rec = deps.recordTx(result.bill, txId, false)
                switch rec {
                case .added(let savedId, _), .duplicateSameTxId(let savedId, _):
                    guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                    guard deps.queue.markSucceeded(id: item.id, txId: savedId, outcome: result.outcome.rawValue, now: doneNow) else { return false }
                    if case .added(_, let dialog) = rec { deps.notify("已记账", dialog, savedId) }
                case .duplicateOtherTx:
                    guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                    guard deps.queue.markSkippedDuplicate(id: item.id, txId: nil, outcome: "dup_ledger", now: doneNow) else { return false }
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("已跳过重复账单", "3 分钟内已有相同账单，已跳过", nil)
                case .persistenceFailed:
                    hadTransientFailure = true
                    let reviewId = deps.enqueueManualReview(item, result.bill, "账本保存失败，请重试", "ledger_save_failed")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(id: item.id, outcome: "ledger_save_failed", reviewId: reviewId, now: doneNow) != nil else { return false }
                case .missingAmount:
                    let reviewId = deps.enqueueManualReview(item, result.bill, "未解析出金额，请人工核对", "no_amount")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(id: item.id, outcome: "no_amount", reviewId: reviewId, now: doneNow) != nil else { return false }
                }

            case .aiTransientError:
                // Never record unreliable local regex output into the formal ledger on transient errors!
                hadTransientFailure = true
                let updated = deps.queue.markRetryableFailure(
                    id: item.id,
                    outcome: result.reasonCode,
                    httpStatus: result.httpStatus,
                    errorDomain: result.errorDomain,
                    errorCode: result.errorCode,
                    providerSnapshot: result.provider?.rawValue,
                    modelSnapshot: result.model,
                    now: doneNow
                )
                if let updated, updated.state == .needsManual {
                    let reason = "多次自动解析未成功（\(friendlyReason(for: result.reasonCode))），请人工核对"
                    let reviewId = deps.enqueueManualReview(updated, result.bill, reason, result.reasonCode)
                    guard !reviewId.isEmpty else { return false }
                    deps.queue.setReviewId(id: updated.id, reviewId: reviewId, now: doneNow)
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图记账待确认", "多次解析未成功，打开待确认队列查看原文", nil)
                    deps.queue.logEvent(runId: runId, stage: "queue.needs_manual", fields: "job=\(shortId(item.id)) reason=\(result.reasonCode)")
                    continue
                }
                deps.queue.logEvent(runId: runId, stage: "queue.retry_later", fields: "job=\(shortId(item.id)) attempt=\(item.attempts) reason=\(result.reasonCode)")
                break // Wait for backoff / next trigger instead of hammering failing network

            case .aiConfigError, .aiInvalidOutput:
                // Non-retryable error: keep OCR in PendingReviewStore, never discard or mis-record.
                let reason = friendlyReason(for: result.reasonCode, warning: result.warning)
                let reviewId = deps.enqueueManualReview(item, result.bill, reason, result.reasonCode)
                guard !reviewId.isEmpty else { return false }
                guard deps.queue.markNeedsManual(
                    id: item.id,
                    outcome: result.reasonCode,
                    httpStatus: result.httpStatus,
                    errorDomain: result.errorDomain,
                    errorCode: result.errorCode,
                    providerSnapshot: result.provider?.rawValue,
                    modelSnapshot: result.model,
                    reviewId: reviewId,
                    now: doneNow
                ) != nil else { return false }
                guard deps.queue.persistenceError == nil else { return false }
                deps.notify("截图记账待确认", "\(reason)，打开待确认队列核对", nil)
                deps.queue.logEvent(runId: runId, stage: "queue.needs_manual", fields: "job=\(shortId(item.id)) reason=\(result.reasonCode)")

            case .localOnly:
                // Mode switched mid-flight to saver without override; release without consuming attempt.
                guard deps.queue.releaseOnCancellation(id: item.id, now: doneNow) else { return false }
                deps.queue.logEvent(runId: runId, stage: "queue.defer_saver", fields: "job=\(shortId(item.id))")
                return true
            }
            if hadTransientFailure { break }
        }

        let endCounts = deps.queue.counts(now: deps.now())
        deps.queue.logEvent(
            runId: runId,
            stage: "queue.done",
            fields: "ok=\(!hadTransientFailure ? 1 : 0) pending=\(endCounts.pending) running=\(endCounts.running) confirm=\(endCounts.awaitingConfirmation) manual=\(endCounts.needsManual)"
        )
        ScreenshotQueue.notifyDidChange()
        return !hadTransientFailure && deps.queue.persistenceError == nil
    }

    private static func removeManualReview(jobID: UUID, deps: QueueProcessDependencies) -> Bool {
        if let remove = deps.removeManualReviewDurably { return remove(jobID) }
        deps.removeManualReview(jobID)
        return true
    }

    /// Runs local OCR fallback on an image-backed job, deletes its temp image,
    /// preserves OCR text in `PendingReviewStore`, and notifies the user explicitly.
    private static func finalizeImageWithOCRFallback(
        job: ScreenshotJob,
        imageData preloadedData: Data? = nil,
        reasonCode: String,
        reason: String,
        notificationTitle: String,
        notificationBody: String,
        isImageUnsupported: Bool,
        deps: QueueProcessDependencies,
        runId: String,
        httpStatus: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        now: Date
    ) async -> Bool {
        let imageData = preloadedData ?? job.imageFileName.flatMap { deps.loadImageData?($0) }
        let fallbackOCR: String
        if let imageData, !imageData.isEmpty, let runOCR = deps.runOCRFallback {
            fallbackOCR = await runOCR(imageData)
        } else {
            fallbackOCR = job.ocrText
        }
        let draft = fallbackOCR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ParsedBill(date: job.createdAt)
            : BillParser.parse(fallbackOCR, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())

        var jobWithOCR = job
        jobWithOCR.ocrText = fallbackOCR
        jobWithOCR.imageFileName = nil
        jobWithOCR.usedOCRFallback = true
        jobWithOCR.isImageUnsupported = isImageUnsupported

        let reviewId = deps.enqueueManualReview(jobWithOCR, draft, reason, reasonCode)
        guard !reviewId.isEmpty else { return false }
        guard deps.queue.markNeedsManual(
            id: job.id,
            outcome: reasonCode,
            httpStatus: httpStatus,
            errorDomain: errorDomain,
            errorCode: errorCode,
            providerSnapshot: providerSnapshot,
            modelSnapshot: modelSnapshot,
            reviewId: reviewId,
            ocrText: fallbackOCR,
            clearImageFileName: true,
            usedOCRFallback: true,
            isImageUnsupported: isImageUnsupported,
            now: now
        ) != nil else { return false }
        deps.deleteImage?(job.imageFileName)
        deps.notify(notificationTitle, notificationBody, nil)
        deps.queue.logEvent(
            runId: runId,
            stage: "ocr.fallback",
            fields: "job=\(shortId(job.id)) reason=\(reasonCode) unsupported=\(isImageUnsupported ? 1 : 0) ocrChars=\(fallbackOCR.count) imgDeleted=1"
        )
        return true
    }

    @discardableResult
    static func retrySingle(jobId: UUID) async -> (ok: Bool, deferredForIdle: Bool) {
        let mode = AIModeStore.current
        if mode == .saver {
            if !AIParser.hasDeepSeekAPIKey { return (false, false) }
            let idle = await currentIdleChargingAndWiFi()
            if !idle { return (false, true) }
        }
        guard ScreenshotQueue.requeueForManualRetry(id: jobId) else { return (false, false) }
        let ok = await processAllProtected(trigger: .manualRetryAll, ignoreBackoff: true)
        return (ok, false)
    }

    @discardableResult
    static func retryAllNow() async -> (requeued: Int, succeededAll: Bool, remainingPending: Int, deferredForIdle: Bool) {
        let mode = AIModeStore.current
        if mode == .saver {
            if !AIParser.hasDeepSeekAPIKey {
                let c = ScreenshotQueue.counts()
                return (0, false, c.pending, false)
            }
            let idle = await currentIdleChargingAndWiFi()
            if !idle {
                let c = ScreenshotQueue.counts()
                return (0, false, c.pending, true)
            }
        }
        let requeued = ScreenshotQueue.requeueAllForManualRetry()
        guard ScreenshotQueue.shared.persistenceError == nil else { return (0, false, 0, false) }
        guard requeued > 0 else { return (0, true, 0, false) }
        let ok = await processAllProtected(trigger: .manualRetryAll, ignoreBackoff: true)
        let after = ScreenshotQueue.counts()
        return (requeued, ok, after.pending, false)
    }

    /// Idempotent record into LedgerStore. Uses explicit txId (tied to ScreenshotJob.id) so retries never duplicate.
    @discardableResult
    static func record(
        parsed: ParsedBill, txId: UUID? = nil, shouldNotify: Bool = true,
        addTx: ((Tx) -> LedgerStore.AddTxResult)? = nil,
        synchronize: (() -> Void)? = nil,
        notify: ((String, String, UUID?) -> Void)? = nil
    ) -> RecordTxOutcome {
        guard let cents = parsed.amountCents, cents > 0 else { return .missingAmount }
        let finalId = txId ?? UUID()
        let tx = Tx(
            id: finalId,
            type: parsed.type,
            amountCents: cents,
            category: parsed.category,
            note: parsed.product,
            merchant: parsed.merchant,
            platform: parsed.platform,
            date: parsed.date,
            source: "screenshot"
        )
        let addResult = addTx?(tx) ?? LedgerStore.shared.addWithResult(tx)
        let send = notify ?? { title, body, id in Notifier.send(title: title, body: body, txId: id) }
        let msg = "\(parsed.type.rawValue) \(yuan(tx.amount)) · \(parsed.merchant.isEmpty ? parsed.category : parsed.merchant) · \(parsed.category)"
        switch addResult {
        case .added:
            if let synchronize { synchronize() } else { ServerSync.sync(store: LedgerStore.shared) }
            if shouldNotify {
                send("已记账", msg, tx.id)
            }
            return .added(txId: tx.id, dialog: "已记账 \(msg)")

        case .persistenceFailed:
            return .persistenceFailed
        case .duplicateSameId:
            return .duplicateSameTxId(txId: tx.id, dialog: "已记账 \(msg)")

        case .duplicateContent:
            if shouldNotify {
                send("已跳过重复账单", msg, nil)
            }
            return .duplicateOtherTx(dialog: "3 分钟内已有相同账单，已跳过")
        }
    }

    nonisolated static func friendlyReason(for code: String?, warning: String? = nil) -> String {
        switch code {
        case AIParser.imageUnsupportedReasonCode: return AIParser.imageUnsupportedMessage
        case "timeout": return "请求超时"
        case "cancelled": return "任务被中断"
        case "no_key": return "未配置 API Key"
        case "saver_local_fallback": return "省钱模式未调用 AI"
        case "temp_image_expired": return "临时图片已过期清理"
        case "temp_image_missing": return "临时图片已丢失"
        case "saver_no_ds_key": return "省钱模式未配置 DeepSeek Key"
        case "saver_idle_timeout": return "长期未满足充电+Wi-Fi 闲时条件"
        case "keychain_locked": return "设备未首次解锁，无法读取 Key"
        case "http_401", "http_403": return "API Key 无效或无权限"
        case "http_429": return "接口触发限流"
        case "bad_url": return "AI 接口地址格式不对"
        case "no_model": return "未填写模型名"
        case "no_custom_profile": return "未配置自定义 AI"
        case "empty_content", "invalid_response": return "AI 返回内容为空或异常"
        case "bad_json": return "AI 返回 JSON 无法解析"
        case "no_amount": return "AI 未解析出金额"
        default:
            if let code, code.hasPrefix("http_") {
                return "服务器返回 \(code.replacingOccurrences(of: "http_", with: "HTTP "))"
            }
            if let warning, !warning.isEmpty {
                return warning
            }
            return "解析失败"
        }
    }

    private static func shortId(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }
}

// MARK: - Unified Screenshot Capture Pipeline (shared by AppIntent & jiyibi://screenshot)

struct ScreenshotCaptureResult: Sendable {
    var dialogMessage: String
    var outcome: String
}

enum ScreenshotCapturePipeline {
    static let totalBudgetSeconds: TimeInterval = 22.0
    static let minRemainingForAI: TimeInterval = 5.0
    static let finishReserveSeconds: TimeInterval = 3.0

    /// Computes hard wall-clock AI deadline from elapsed monotonic time.
    /// Returns nil when remaining budget < 5s (caller must enqueue immediately without calling AI).
    static func computeSyncAIBudget(
        elapsedSeconds: TimeInterval,
        userCapSeconds: Int,
        totalBudgetSeconds: TimeInterval = totalBudgetSeconds,
        minRemainingForAI: TimeInterval = minRemainingForAI,
        finishReserveSeconds: TimeInterval = finishReserveSeconds
    ) -> TimeInterval? {
        let remaining = totalBudgetSeconds - max(0, elapsedSeconds)
        guard remaining >= minRemainingForAI else { return nil }
        let cappedUser = TimeInterval(min(max(userCapSeconds, AIParser.minShortcutTimeoutSeconds), AIParser.maxShortcutTimeoutSeconds))
        let available = remaining - finishReserveSeconds
        guard available >= 1.0 else { return nil }
        return min(cappedUser, available)
    }

    private static func elapsedSeconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let d = start.duration(to: ContinuousClock.now)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        Int((elapsedSeconds(since: start) * 1000.0).rounded())
    }

    /// Unified entry point for `RecordScreenshotIntent` and `jiyibi://screenshot` (build 28 finalized flow).
    /// - Balanced / AI mode: compresses image, saves temp file in App sandbox, enqueues job,
    ///   fires background async multimodal request and returns immediately WITHOUT waiting for AI
    ///   and WITHOUT running OCR or inserting any placeholder bill.
    ///   Accurate results land in PendingReviewStore for human confirmation; OCR runs only as fallback.
    /// - Saver mode: zero AI calls, zero temp image kept; runs local OCR + local parse into PendingReviewStore.
    static func handle(
        image: UIImage?,
        imageData: Data? = nil,
        imageBytes: Int,
        source: String,
        emitDialogMode: Bool,
        syncBudgetEnabled: Bool,
        startedAt: ContinuousClock.Instant = ContinuousClock.now
    ) async -> ScreenshotCaptureResult {
        let runId = ScreenshotQueue.shortRunId()
        let mode = AIModeStore.current
        let provider = AIParser.currentProvider
        ScreenshotQueue.logEvent(
            runId: runId,
            stage: "intent.start",
            fields: "src=\(source) bytes=\(imageBytes) memMB=\(ScreenshotQueue.physFootprintMB()) mode=\(mode.rawValue) provider=\(provider.rawValue)"
        )

        let compressed: CompressedScreenshotImage?
        if let imageData, !imageData.isEmpty {
            compressed = ScreenshotImageStore.compress(data: imageData)
        } else if let image {
            compressed = ScreenshotImageStore.compress(image: image, originalBytes: imageBytes)
        } else {
            compressed = nil
        }

        guard let payload = compressed else {
            ScreenshotQueue.logEvent(runId: runId, stage: "img.fail", fields: "reason=nil_or_decode")
            let msg = source == "url_scheme" ? "剪贴板里没有截图" : "截图读取失败，请重新截屏再试"
            if !emitDialogMode {
                Notifier.send(title: "记账失败", body: msg)
            }
            return ScreenshotCaptureResult(dialogMessage: msg, outcome: "img_fail")
        }

        ScreenshotQueue.logEvent(
            runId: runId,
            stage: "img.compressed",
            fields: "origBytes=\(payload.originalBytes) outBytes=\(payload.data.count) px=\(payload.width)x\(payload.height) mime=\(payload.mimeType) tMs=\(elapsedMs(since: startedAt)) memMB=\(ScreenshotQueue.physFootprintMB())"
        )

        let now = Date()
        if ScreenshotQueue.findRecentDuplicate(imageSha256: payload.sha256, now: now) != nil {
            let msg = "这张截图刚提交过，已跳过"
            if !emitDialogMode {
                Notifier.send(title: "已跳过重复截图", body: msg)
            }
            ScreenshotQueue.logEvent(runId: runId, stage: "queue.dup", fields: "totalMs=\(elapsedMs(since: startedAt))")
            return ScreenshotCaptureResult(dialogMessage: msg, outcome: "duplicate")
        }

        // Saver mode: ZERO AI calls, ZERO temp image persisted -> immediate local OCR fallback into PendingReviewStore.
        if mode == .saver {
            let uiForOCR = image ?? UIImage(data: payload.data)
            let ocrText: String
            if let uiForOCR {
                ocrText = await OCR.recognize(uiForOCR)
            } else {
                ocrText = ""
            }
            if ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let msg = "截图里没识别到文字，换账单详情页再试"
                if !emitDialogMode { Notifier.send(title: "记账失败", body: msg) }
                ScreenshotQueue.logEvent(runId: runId, stage: "intent.return", fields: "result=saver_ocr_empty totalMs=\(elapsedMs(since: startedAt))")
                return ScreenshotCaptureResult(dialogMessage: msg, outcome: "ocr_empty")
            }
            let draft = BillParser.parse(ocrText, referenceDate: now, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
            let enq = ScreenshotQueue.shared.enqueueImage(
                imageFileName: nil,
                imageSha256: payload.sha256,
                imageBytes: payload.data.count,
                imageMimeType: payload.mimeType,
                ocrText: ocrText,
                source: source,
                initialState: .needsManual,
                mode: mode,
                providerSnapshot: nil,
                modelSnapshot: nil,
                lastOutcome: "saver_local_fallback",
                usedOCRFallback: true,
                requiresHumanConfirm: true,
                now: now
            )
            switch enq {
            case .storageFailure:
                return ScreenshotCaptureResult(dialogMessage: "截图队列保存失败，请重试", outcome: "queue_save_failed")
            case .duplicate:
                return ScreenshotCaptureResult(dialogMessage: "这张截图刚提交过，已跳过", outcome: "duplicate")
            case .enqueued(let job):
                let reviewSaved = await MainActor.run {
                    LedgerStore.shared.lastOCRText = ocrText
                    let reason = "省钱模式未调用 AI，已用本地 OCR 兜底，请人工确认"
                    let reviewId = PendingReviewStore.shared.enqueueScreenshotFailure(
                        jobId: job.id,
                        ocrText: ocrText,
                        draft: draft,
                        reason: reason,
                        lastOutcome: "saver_local_fallback",
                        isOCRFallback: true,
                        isImageUnsupported: false
                    )
                    guard !reviewId.isEmpty,
                          ScreenshotQueue.shared.setReviewId(id: job.id, reviewId: reviewId, now: now) else { return false }
                    if !emitDialogMode {
                        Notifier.send(title: "截图待确认（OCR 兜底）", body: "省钱模式未调用 AI，已用本地 OCR 兜底，打开待确认队列核对")
                    }
                    ScreenshotQueue.notifyDidChange()
                    return true
                }
                guard reviewSaved else {
                    return ScreenshotCaptureResult(dialogMessage: "待确认队列保存失败，截图文字已保留在任务中，请重试", outcome: "review_save_failed")
                }
                ScreenshotQueue.logEvent(runId: runId, stage: "intent.return", fields: "result=saver_ocr_fallback totalMs=\(elapsedMs(since: startedAt))")
                return ScreenshotCaptureResult(dialogMessage: "省钱模式未调用 AI，已用本地 OCR 兜底并存入待确认队列", outcome: "saver_ocr_fallback")
            }
        }

        // Balanced / AI mode (21:18 finalized async flow):
        // Save compressed temp image in sandbox, enqueue job, kick off background async dispatch, return immediately!
        let jobId = UUID()
        let savedFileName: String
        do {
            savedFileName = try ScreenshotImageStore.shared.save(data: payload.data, for: jobId, fileExtension: "jpg", awaitingQueueCommit: true)
        } catch {
            // Disk write failure fallback: run local OCR directly into PendingReviewStore without losing the bill.
            let uiForOCR = image ?? UIImage(data: payload.data)
            let ocrText: String
            if let uiForOCR {
                ocrText = await OCR.recognize(uiForOCR)
            } else {
                ocrText = ""
            }
            let draft = ocrText.isEmpty ? ParsedBill(date: now) : BillParser.parse(ocrText, referenceDate: now, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
            let reviewSaved = await MainActor.run {
                let reason = "临时图片保存失败，已用本地 OCR 兜底，请人工确认"
                let reviewID = PendingReviewStore.shared.enqueueScreenshotFailure(
                    jobId: jobId,
                    ocrText: ocrText,
                    draft: draft,
                    reason: reason,
                    lastOutcome: "temp_save_failed",
                    isOCRFallback: true,
                    isImageUnsupported: false
                )
                guard !reviewID.isEmpty else { return false }
                if !emitDialogMode { Notifier.send(title: "截图待确认（OCR 兜底）", body: reason) }
                return true
            }
            guard reviewSaved else {
                return ScreenshotCaptureResult(dialogMessage: "截图与待确认队列保存失败，请保留系统截图并重试", outcome: "review_save_failed")
            }
            ScreenshotQueue.logEvent(runId: runId, stage: "img.save_fail", fields: "errDomain=\(AppLog.domain(of: error)) errCode=\(AppLog.code(of: error))")
            return ScreenshotCaptureResult(dialogMessage: "临时图片保存失败，已用本地 OCR 兜底并存入待确认队列", outcome: "temp_save_failed")
        }

        let modelName = AIParser.effectiveModel(for: provider)
        let enq = ScreenshotQueue.shared.enqueueImage(
            id: jobId,
            imageFileName: savedFileName,
            imageSha256: payload.sha256,
            imageBytes: payload.data.count,
            imageMimeType: payload.mimeType,
            ocrText: "",
            source: source,
            initialState: .pending,
            mode: mode,
            providerSnapshot: provider.rawValue,
            modelSnapshot: modelName.isEmpty ? nil : modelName,
            lastOutcome: "queued_async",
            usedOCRFallback: false,
            requiresHumanConfirm: false,
            now: now
        )
        switch enq {
        case .storageFailure:
            return ScreenshotCaptureResult(dialogMessage: "截图队列保存失败，原图已保留，请重试", outcome: "queue_save_failed")
        case .duplicate:
            ScreenshotImageStore.shared.delete(fileName: savedFileName)
            ScreenshotQueue.logEvent(runId: runId, stage: "queue.dup", fields: "totalMs=\(elapsedMs(since: startedAt))")
            return ScreenshotCaptureResult(dialogMessage: "这张截图刚提交过，已跳过", outcome: "duplicate")
        case .enqueued(let job):
            ScreenshotImageStore.shared.releaseQueueCommitProtection(fileName: savedFileName)
            await MainActor.run {
                ScreenshotQueue.notifyDidChange()
                ScreenshotQueueProcessor.scheduleBackgroundTask(runId: runId)
                ScreenshotQueueProcessor.dispatchImmediately(runId: runId)
            }
            let msg = "已发给 AI 后台解析，识别成功后自动记账"
            if !emitDialogMode {
                Notifier.send(title: "截图已发给 AI", body: "正在后台异步解析，识别成功后自动记账，失败时进入待确认队列")
            }
            ScreenshotQueue.logEvent(
                runId: runId,
                stage: "intent.return",
                fields: "result=dispatched_async job=\(job.id.uuidString.prefix(8).lowercased()) \(ScreenshotQueue.shared.countSummary()) totalMs=\(elapsedMs(since: startedAt))"
            )
            return ScreenshotCaptureResult(dialogMessage: msg, outcome: "dispatched_async")
        }
    }
}
