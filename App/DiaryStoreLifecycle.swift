import Foundation
import Combine
import UIKit
import UserNotifications
import Network

extension DiaryStore {
    // MARK: - Computed
    var todayDayKey: String {
        DiaryCalendar.logicalDayKey(for: Date(), cutoffHour: dayRolloverHour)
    }

    /// Chronological ascending order for today's fragments (append naturally at the bottom).
    var todayEntries: [DiaryEntry] {
        fragments(for: todayDayKey)
    }

    var todayDigest: DiaryDailyDigest? {
        digestsByDay[todayDayKey]
    }

    func fragments(for dayKey: String) -> [DiaryEntry] {
        entries
            .filter { !$0.isDeleted && $0.dayKey == dayKey }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
    }

    func digest(for dayKey: String) -> DiaryDailyDigest? {
        digestsByDay[dayKey]
    }

    func digestStatus(for dayKey: String) -> DiaryDigestStatus {
        DiaryDigestHelper.status(
            fragments: fragments(for: dayKey),
            digest: digestsByDay[dayKey],
            isGenerating: generatingDigestDays.contains(dayKey)
        )
    }

    var currentAIProvider: AIProvider {
        AIParser.currentProvider
    }

    var currentAIProviderDisplayName: String {
        AIParser.activeProviderDisplayName
    }

    var hasCurrentAIAPIKey: Bool {
        AIParser.hasCurrentAPIKey
    }

    var hasDeepSeekAPIKey: Bool {
        AIParser.hasDeepSeekAPIKey
    }

    var isDeviceCharging: Bool {
        let state = UIDevice.current.batteryState
        return state == .charging || state == .full
    }

    var unreadReportsCount: Int {
        reports.filter { $0.isUnread }.count
    }

    var hasConfiguredToken: Bool {
        !Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isOSSConfigured: Bool {
        ossConfig.isConfigured
    }

    var photoUploadStats: (total: Int, pending: Int, failed: Int, uploaded: Int, slimmed: Int, unslimmedUploaded: Int) {
        var total = 0
        var pending = 0
        var failed = 0
        var uploaded = 0
        var slimmed = 0
        var unslimmedUploaded = 0
        for entry in entries where !entry.isDeleted {
            for photo in entry.photos {
                total += 1
                if photo.hasRemoteURL || photo.uploadState == .uploaded {
                    uploaded += 1
                    if photo.isSlimmed {
                        slimmed += 1
                    } else if !photo.localFileName.isEmpty && DiaryPhotoStore.fileExists(photo.localFileName) {
                        unslimmedUploaded += 1
                    }
                } else if photo.uploadState == .failed {
                    failed += 1
                } else if ossConfig.isConfigured && !photo.localFileName.isEmpty {
                    pending += 1
                }
            }
        }
        return (total, pending, failed, uploaded, slimmed, unslimmedUploaded)
    }

    /// Past-year entries matching today's MM-DD (logical day), grouped by year descending (Req 7b).
    var onThisDayMemories: [(year: Int, dayKey: String, digest: DiaryDailyDigest?, entries: [DiaryEntry])] {
        let today = todayDayKey
        guard today.count == 10 else { return [] }
        let todayYear = Int(today.prefix(4)) ?? 2026
        let todayMMDD = String(today.suffix(5)) // "MM-DD"
        var dayKeys = Set<String>()
        for entry in entries where !entry.isDeleted {
            if entry.dayKey.count == 10 && entry.dayKey.hasSuffix(todayMMDD) {
                if let y = Int(entry.dayKey.prefix(4)), y < todayYear {
                    dayKeys.insert(entry.dayKey)
                }
            }
        }
        for (day, digest) in digestsByDay {
            guard !digest.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  day.count == 10, day.hasSuffix(todayMMDD),
                  let y = Int(day.prefix(4)), y < todayYear else { continue }
            dayKeys.insert(day)
        }
        return dayKeys.sorted(by: >).compactMap { day -> (year: Int, dayKey: String, digest: DiaryDailyDigest?, entries: [DiaryEntry])? in
            guard let y = Int(day.prefix(4)) else { return nil }
            return (year: y, dayKey: day, digest: digestsByDay[day], entries: fragments(for: day))
        }
    }

    // MARK: - Loading & Lifecycle

    func loadIfNeeded() async {
        guard !loaded else { return }
        loaded = true
        startEnvironmentMonitoring()
        await recoverPendingConfirmations()
        await reloadFromDB()
        rescheduleNotifications()
    }

    private func startEnvironmentMonitoring() {
        guard !monitoringStarted else { return }
        monitoringStarted = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            Task { @MainActor [weak self] in
                self?.isOnWiFi = wifi
            }
        }
        monitor.start(queue: pathMonitorQueue)
        pathMonitor = monitor
    }

    func reloadFromDB() async {
        do {
            let active = try await db.fetchActiveEntries()
            let unsynced = try await db.fetchUnsyncedEntries()
            let digests = try await db.fetchAllDigests()
            let unsyncedDigests = try await db.fetchUnsyncedDigests()
            let reps = try await db.fetchReports()
            let state = try await db.fetchSyncState()
            let conflicts = try await db.fetchPendingConflicts()
            pendingConflicts = conflicts.entries
            pendingDigestConflicts = conflicts.digests
            entries = active
            digestsByDay = Dictionary(uniqueKeysWithValues: digests.map { ($0.logicalDate, $0) })
            unsyncedCount = unsynced.count + unsyncedDigests.count
            reports = reps
            lastSyncAt = state.lastSyncAt
            await processPendingPhotoDeletions()
            localPhotoStorageBytes = DiaryPhotoStore.totalStorageBytes()
            ossFullCacheBytes = DiaryPhotoStore.ossCacheStorageBytes()
        } catch {
            showFeedback(error.localizedDescription, tone: .error)
        }
    }

    func onAppActive() {
        Task {
            await loadIfNeeded()
            await recoverPendingConfirmations()
            ossConfig = DiaryOSSConfig.loadCurrent()
            scheduleNextRolloverTask()
            // Avoid hammering server on rapid foreground flicks, still sync on every real app open
            let shouldSync = lastSyncAttemptAt.map { Date().timeIntervalSince($0) >= 10 } ?? true
            if shouldSync && hasConfiguredToken {
                await syncNow(silent: true)
            }
            if shouldSync && ossConfig.isConfigured {
                await processPhotoUploadQueue(manual: false)
            }
            await slimUploadedPhotosIfNeeded(manual: false)
            await catchUpArchivedDigests(maxDays: 5)
        }
    }

    func onAppBackground() {
        rolloverTimerTask?.cancel()
        rolloverTimerTask = nil

        // In 0.6.0 three-tier AI mode, automatic daily digests run STRICTLY on idle
        // (charging + Wi-Fi + background) in both 常规 and AI 模式, and NEVER in 省钱.
        guard AIModeStore.current.allowsAutoIdleAI && isDeviceCharging && isOnWiFi && hasCurrentAIAPIKey else {
            return
        }
        startBackgroundDigestWork(name: "diary.idle.digest") { [weak self] in
            await self?.runIdleBatchDigests(maxDays: 5)
        }
    }

    private func finishActiveBackgroundTask() {
        if activeBackgroundTaskId != .invalid {
            let taskId = activeBackgroundTaskId
            activeBackgroundTaskId = .invalid
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }

    private func startBackgroundDigestWork(name: String, work: @escaping () async -> Void) {
        idleBackgroundTask?.cancel()
        finishActiveBackgroundTask()
        activeBackgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor [weak self] in
                self?.idleBackgroundTask?.cancel()
                self?.idleBackgroundTask = nil
                self?.finishActiveBackgroundTask()
            }
        }
        idleBackgroundTask = Task { @MainActor [weak self] in
            await work()
            self?.idleBackgroundTask = nil
            self?.finishActiveBackgroundTask()
        }
    }

    private func scheduleNextRolloverTask() {
        rolloverTimerTask?.cancel()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        let now = Date()
        let cutoff = DiaryCalendar.clampedRolloverHour(dayRolloverHour)
        var target = cal.date(bySettingHour: cutoff, minute: 0, second: 5, of: now) ?? now.addingTimeInterval(3600)
        if target <= now {
            target = cal.date(byAdding: .day, value: 1, to: target) ?? now.addingTimeInterval(3600)
        }
        let delay = max(5, target.timeIntervalSince(now))
        guard delay < 86_500 else { return }
        rolloverTimerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.catchUpArchivedDigests(maxDays: 5)
            self?.scheduleNextRolloverTask()
        }
    }

    func showFeedback(_ message: String, tone: DiaryFeedbackTone) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let now = Date()
        if let current = feedback, current.message == trimmed, current.tone == tone {
            return
        }
        if (tone == .warning || tone == .error),
           lastShownFeedbackMessage == trimmed,
           lastShownFeedbackTone == tone,
           now.timeIntervalSince(lastShownFeedbackAt) < 15 {
            return
        }
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil
        lastShownFeedbackMessage = trimmed
        lastShownFeedbackTone = tone
        lastShownFeedbackAt = now
        let nextFeedback = DiaryFeedback(message: trimmed, tone: tone)
        feedback = nextFeedback

        let delayNS = AppToastDurationPolicy.nanoseconds(forDiaryTone: tone)
        let sleep = feedbackSleepOperation
        feedbackDismissTask = Task { @MainActor [weak self] in
            do {
                try await sleep(delayNS)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.feedback?.id == nextFeedback.id else { return }
            self.feedback = nil
            self.feedbackDismissTask = nil
        }
    }

    func clearFeedback() {
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil
        feedback = nil
    }
}
