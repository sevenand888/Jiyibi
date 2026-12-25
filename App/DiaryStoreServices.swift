import Foundation
import Combine
import UIKit
import UserNotifications
import Network

extension DiaryStore {
    // MARK: - XiaoEr Consumption Candidates (Review-only; NEVER auto-applied)

    func refreshXiaoerCandidates(silent: Bool = true) async {
        // Disabled by default: Xiaoer audio recording is inaccurate;
        // do not link Xiaoer recordings to bills. Keep code recoverable.
        guard PendingReviewStore.xiaoerBillCandidatesEnabled else {
            PendingReviewStore.shared.purgeXiaoerBillCandidates()
            return
        }
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        do {
            let items = try await DiarySyncClient.fetchXiaoerCandidates(serverURL: serverURL, token: token)
            PendingReviewStore.shared.mergeServerCandidates(items)
        } catch {
            if !silent {
                showFeedback("拉取小耳候选失败：\(error.localizedDescription)", tone: .warning)
            }
        }
    }

    func resolveXiaoerCandidate(id: String, action: String) async {
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        try? await DiarySyncClient.resolveXiaoerCandidate(serverURL: serverURL, token: token, id: id, action: action)
    }


    // MARK: - iRecorder Work Session Cards ("上班干了啥")

    static let workCardsCacheKey = "diaryWorkCardsCacheV1"

    static func loadCachedWorkCards() -> [String: [WorkSessionCardPayload]] {
        guard let data = UserDefaults.standard.data(forKey: workCardsCacheKey),
              let cards = try? JSONDecoder().decode([WorkSessionCardPayload].self, from: data) else {
            return [:]
        }
        return Dictionary(grouping: cards.filter { !$0.isDismissed }, by: \.dayKey)
            .mapValues { $0.sorted { $0.ordinal < $1.ordinal } }
    }

    func workCards(for dayKey: String) -> [WorkSessionCardPayload] {
        (workCardsByDay[dayKey] ?? []).filter { !$0.isDismissed }
    }

    func refreshWorkCards(silent: Bool = true) async {
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        do {
            let cards = try await DiarySyncClient.fetchWorkCards(serverURL: serverURL, token: token)
            if let data = try? JSONEncoder().encode(cards) {
                UserDefaults.standard.set(data, forKey: Self.workCardsCacheKey)
            }
            workCardsByDay = Dictionary(grouping: cards.filter { !$0.isDismissed }, by: \.dayKey)
                .mapValues { $0.sorted { $0.ordinal < $1.ordinal } }
        } catch {
            if !silent {
                showFeedback("拉取上班记录失败：\(error.localizedDescription)", tone: .warning)
            }
        }
    }

    // MARK: - Reports

    func markReportRead(_ report: DiaryAnalysisReport) {
        guard report.isUnread else { return }
        let now = Date()
        let scope = DiaryDataConsentStore.normalizedScopeKey(for: serverURL) ?? ""
        Task {
            do {
                try await db.markReportReadWithOutbox(id: report.id, readAt: now, serverScope: scope)
                await reloadFromDB()
                await flushPendingReportReads()
            } catch {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func flushPendingReportReads() async {
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty,
              let scope = DiaryDataConsentStore.normalizedScopeKey(for: serverURL) else { return }
        guard let pending = try? await db.fetchPendingReportReads(serverScope: scope), !pending.isEmpty else { return }
        for item in pending {
            do {
                let readDate = Date(timeIntervalSince1970: Double(item.readAtMs) / 1000.0)
                try await DiarySyncClient.markReportRead(
                    serverURL: serverURL,
                    token: token,
                    reportId: item.reportId,
                    readAt: readDate
                )
                try? await db.removePendingReportRead(serverScope: scope, reportId: item.reportId)
            } catch {
                try? await db.recordPendingReportReadFailure(
                    serverScope: scope,
                    reportId: item.reportId,
                    error: error.localizedDescription
                )
                if case DiarySyncError.httpError(let code, _) = error, code == 401 || code == 403 {
                    capabilityCache.invalidate(serverURL: serverURL, token: token)
                    break
                }
            }
        }
    }

    // MARK: - Optional Aliyun OSS Upload Queue

    @discardableResult
    func saveOSSConfig(
        endpoint: String,
        bucket: String,
        prefix: String,
        accessKeyId: String,
        accessKeySecret: String
    ) -> Bool {
        let ok = DiaryOSSConfig.save(
            endpoint: endpoint,
            bucket: bucket,
            prefix: prefix,
            accessKeyId: accessKeyId,
            accessKeySecret: accessKeySecret
        )
        ossConfig = DiaryOSSConfig.loadCurrent()
        if ossConfig.isConfigured {
            lastPhotoUploadSuccess = true
            lastPhotoUploadMessage = "OSS 已配置，正在检查待上传照片"
            Task { await processPhotoUploadQueue(manual: false) }
        } else {
            lastPhotoUploadSuccess = true
            lastPhotoUploadMessage = "未完整配置，自动上传已关闭"
        }
        return ok
    }

    func clearOSSConfig() {
        DiaryOSSConfig.clearAll()
        ossConfig = DiaryOSSConfig.loadCurrent()
        lastPhotoUploadSuccess = true
        lastPhotoUploadMessage = "已清空 OSS 配置，自动上传已关闭（本地照片保留）"
    }

    func processPhotoUploadQueue(manual: Bool = false) async {
        guard ossConfig.isConfigured else {
            // Silently disabled when OSS is not configured (zero error, zero network).
            return
        }
        guard !isUploadingPhotos else { return }
        if !manual, let last = lastPhotoUploadAttemptAt, Date().timeIntervalSince(last) < 15 {
            return
        }

        let currentConfig = ossConfig
        isUploadingPhotos = true
        lastPhotoUploadAttemptAt = Date()
        defer { isUploadingPhotos = false }

        do {
            let active = try await db.fetchActiveEntries()
            let targets = active.filter { entry in
                entry.photos.contains { $0.needsOSSUpload }
            }
            if targets.isEmpty {
                lastPhotoUploadSuccess = true
                if manual {
                    lastPhotoUploadMessage = "没有待上传照片"
                    showFeedback("没有待上传照片", tone: .info)
                }
                return
            }

            var uploadedCount = 0
            var failedCount = 0
            var firstError = ""

            for target in targets {
                var uploadedIds: [UUID: DiaryOSSUploadResult] = [:]
                var failedIds: [UUID: String] = [:]

                for photo in target.photos where photo.needsOSSUpload {
                    do {
                        let res = try await DiaryOSSUploader.uploadPhoto(photo, config: currentConfig)
                        uploadedIds[photo.id] = res
                        uploadedCount += 1
                    } catch {
                        failedIds[photo.id] = error.localizedDescription
                        if firstError.isEmpty { firstError = error.localizedDescription }
                        failedCount += 1
                    }
                }

                let uploadedPhotos = try await db.updatePhotoUploadResults(
                    entryID: target.id, expectedPhotos: target.photos, uploaded: uploadedIds, failed: failedIds
                )
                for photo in uploadedPhotos where photo.hasRemoteURL && !photo.localFileName.isEmpty && !photo.isSlimmed {
                    if await DiaryPhotoStore.slimLocalFileToThumbnail(fileName: photo.localFileName) {
                        let marked = try await db.markPhotoSlimmed(entryID: target.id, photoID: photo.id, expectedFileName: photo.localFileName)
                        if !marked { await deleteCommittedLocalPhotoIfUnreferenced(photo.localFileName) }
                    }
                }
            }

            await reloadFromDB()

            if failedCount == 0 {
                lastPhotoUploadSuccess = true
                lastPhotoUploadMessage = "已上传 \(uploadedCount) 张照片到 OSS"
                if manual { showFeedback(lastPhotoUploadMessage, tone: .success) }
            } else {
                lastPhotoUploadSuccess = false
                lastPhotoUploadMessage = "上传 \(uploadedCount) 张成功，\(failedCount) 张失败（已排队重试）：\(firstError)"
                if manual { showFeedback(lastPhotoUploadMessage, tone: .warning) }
            }

            if uploadedCount > 0 && hasConfiguredToken {
                await syncNow(silent: true)
            }
        } catch {
            lastPhotoUploadSuccess = false
            lastPhotoUploadMessage = error.localizedDescription
            if manual { showFeedback(error.localizedDescription, tone: .error) }
        }
    }

    /// Slims any already-uploaded (confirmed OSS URL + key) photos whose local copy is still full-res.
    /// NEVER touches unuploaded or failed photos.
    func slimUploadedPhotosIfNeeded(manual: Bool = false) async {
        guard !isSlimmingPhotos else { return }
        isSlimmingPhotos = true
        defer { isSlimmingPhotos = false }
        var slimmedCount = 0
        do {
            let active = try await db.fetchActiveEntries()
            let targets = active.filter { entry in
                entry.photos.contains {
                    $0.hasRemoteURL && !$0.isSlimmed && !$0.localFileName.isEmpty && DiaryPhotoStore.fileExists($0.localFileName)
                }
            }
            for target in targets {
                for photo in target.photos where photo.hasRemoteURL && !photo.isSlimmed && !photo.localFileName.isEmpty {
                    if await DiaryPhotoStore.slimLocalFileToThumbnail(fileName: photo.localFileName) {
                        if try await db.markPhotoSlimmed(entryID: target.id, photoID: photo.id, expectedFileName: photo.localFileName) {
                            slimmedCount += 1
                        } else { await deleteCommittedLocalPhotoIfUnreferenced(photo.localFileName) }
                    }
                }
            }
            if slimmedCount > 0 {
                await reloadFromDB()
                if manual {
                    showFeedback("已瘦身 \(slimmedCount) 张已上传照片（保留 ~400px 缩略图）", tone: .success)
                }
            } else if manual {
                showFeedback("已上传照片均已完成瘦身", tone: .info)
            }
        } catch {
            if manual { showFeedback("瘦身失败：\(error.localizedDescription)", tone: .error) }
        }
    }

    func clearOSSFullImageCache() {
        DiaryPhotoStore.clearOSSFullCache()
        ossFullCacheBytes = DiaryPhotoStore.ossCacheStorageBytes()
        showFeedback("已清空大图缓存（不影响本地缩略图与 OSS 原图）", tone: .success)
    }

    func refreshOSSCacheSize() {
        ossFullCacheBytes = DiaryPhotoStore.ossCacheStorageBytes()
    }

    // MARK: - Export

    func exportArchiveZIP() throws -> URL {
        try DiaryExporter.exportZIP(entries: entries, digests: Array(digestsByDay.values), reports: reports)
    }

    func exportPlainText() throws -> URL {
        try DiaryExporter.exportPlainText(entries: entries, digests: Array(digestsByDay.values))
    }

    // MARK: - Local Notifications (no ntfy, no APNs)

    func rescheduleNotifications() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [
            "diary.nightly.reminder",
            "diary.weekly.analysis"
        ])

        if nightlyReminderEnabled {
            let content = UNMutableNotificationContent()
            content.title = "记一笔 · 日记时间"
            content.body = "用语音随手说说今天发生了什么吧"
            content.sound = .default
            content.userInfo = ["openDiaryTab": "record"]

            var comps = DateComponents()
            comps.hour = min(max(nightlyReminderHour, 0), 23)
            comps.minute = min(max(nightlyReminderMinute, 0), 59)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
            let req = UNNotificationRequest(identifier: "diary.nightly.reminder", content: content, trigger: trigger)
            center.add(req)
        }

        if weeklyReminderEnabled {
            let content = UNMutableNotificationContent()
            content.title = "本周日记分析已就绪"
            content.body = "打开「日记 → 分析」看看这周的线索"
            content.sound = .default
            content.userInfo = ["openDiaryTab": "analysis"]

            var comps = DateComponents()
            comps.weekday = 1 // Sunday in Gregorian calendar
            comps.hour = 8
            comps.minute = 30
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
            let req = UNNotificationRequest(identifier: "diary.weekly.analysis", content: content, trigger: trigger)
            center.add(req)
        }
    }
}
