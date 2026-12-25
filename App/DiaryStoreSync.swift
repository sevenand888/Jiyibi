import Foundation
import Combine
import UIKit
import UserNotifications
import Network

extension DiaryStore {
    // MARK: - Daily Digest Generation, Editing & Scheduling

    func scheduleAfterFragmentChange(dayKey: String) {
        digestErrors.removeValue(forKey: dayKey)
        // Automatic daily digests always run idle-only (04:00 rollover catch-up or charging + Wi-Fi + background).
        realtimeDebounceTask?.cancel()
        realtimeDebounceTask = nil
        pendingRealtimeDayKey = nil
    }

    /// Catches up archived days (`dayKey < todayDayKey`) after logical-day 04:00 rollover.
    /// - Never overwrites manually edited digests.
    /// - Auto-organizes any missing archived day, plus yesterday if stale and not manually edited.
    /// - Older days that already have a digest stay stale until manually re-organized.
    func catchUpArchivedDigests(maxDays: Int = 5) async {
        guard maxDays > 0, AIModeStore.current.allowsAutoIdleAI else { return }
        let today = todayDayKey
        let yesterday = DiaryCalendar.previousDayKey(before: today)
        let grouped = Dictionary(grouping: entries.filter { !$0.isDeleted && $0.dayKey < today }, by: \.dayKey)
        let candidates = grouped.keys.sorted(by: >).filter { day in
            let dayFragments = grouped[day] ?? []
            guard DiaryDigestHelper.hasOrganizableText(in: dayFragments) else { return false }
            let existing = digestsByDay[day]
            if existing?.editedManually == true { return false }
            if existing == nil || (existing?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                return true
            }
            if day == yesterday {
                let fp = DiaryDigestHelper.computeFingerprint(for: dayFragments)
                return existing?.sourceFingerprint != fp
            }
            return false
        }
        guard !candidates.isEmpty else { return }
        if !hasCurrentAIAPIKey {
            let pName = currentAIProviderDisplayName
            for day in candidates.prefix(maxDays) {
                digestErrors[day] = "未配置 \(pName) Key，暂待整理"
            }
            return
        }
        for day in candidates.prefix(maxDays) {
            if Task.isCancelled { break }
            await organizeDay(day, manual: false, overwriteManual: false)
        }
    }

    /// Idle batch triggered on charging + Wi-Fi + background.
    /// Handles today (if pending/stale) + yesterday (if pending/stale) + missing older archived days.
    func runIdleBatchDigests(maxDays: Int = 5) async {
        guard maxDays > 0, AIModeStore.current.allowsAutoIdleAI, hasCurrentAIAPIKey else { return }
        let today = todayDayKey
        let yesterday = DiaryCalendar.previousDayKey(before: today)
        let grouped = Dictionary(grouping: entries.filter { !$0.isDeleted }, by: \.dayKey)
        let candidates = grouped.keys.sorted(by: >).filter { day in
            let dayFragments = grouped[day] ?? []
            guard DiaryDigestHelper.hasOrganizableText(in: dayFragments) else { return false }
            let existing = digestsByDay[day]
            if existing?.editedManually == true { return false }
            if existing == nil || (existing?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                return true
            }
            if day == today || day == yesterday {
                let fp = DiaryDigestHelper.computeFingerprint(for: dayFragments)
                return existing?.sourceFingerprint != fp
            }
            return false
        }
        for day in candidates.prefix(maxDays) {
            if Task.isCancelled { break }
            await organizeDay(day, manual: false, overwriteManual: false)
        }
    }

    /// Generates or regenerates the AI digest for `dayKey`.
    /// Manual triggers bypass idle-mode restrictions. Auto triggers NEVER overwrite manual edits or spam popups.
    func organizeDay(_ dayKey: String, manual: Bool, overwriteManual: Bool) async {
        if !AIModeStore.current.allowsManualPureAI {
            if manual {
                saverPromptFeature = "AI 整理稿"
            }
            return
        }
        guard !generatingDigestDays.contains(dayKey) else {
            if manual { showFeedback("这一天正在整理中，请稍候", tone: .info) }
            return
        }

        do {
            let active = try await db.fetchActiveEntries(forDayKey: dayKey)
            guard DiaryDigestHelper.hasOrganizableText(in: active) else {
                if manual {
                    showFeedback("这一天没有可整理的文字碎片", tone: .info)
                }
                return
            }

            let existing = try await db.fetchDigest(logicalDate: dayKey)
            if !overwriteManual && existing?.editedManually == true {
                return
            }

            guard hasCurrentAIAPIKey else {
                let pName = currentAIProviderDisplayName
                digestErrors[dayKey] = "未配置 \(pName) Key，暂待整理"
                if manual {
                    showFeedback("还没配置 \(pName) API Key，请先去「设置 → AI 解析」填入；当前保持待整理状态", tone: .info)
                }
                return
            }

            generatingDigestDays.insert(dayKey)
            digestErrors.removeValue(forKey: dayKey)
            defer { generatingDigestDays.remove(dayKey) }

            let organizedText = try await DiaryAI.organizeDay(logicalDate: dayKey, fragments: active)
            let snapshotIds = DiaryDigestHelper.sortedFragmentIds(for: active)
            let snapshotFP = DiaryDigestHelper.computeFingerprint(for: active)

            // Re-read digest after async AI call so concurrent manual edits are never clobbered.
            let latest = try await db.fetchDigest(logicalDate: dayKey)
            if !overwriteManual && latest?.editedManually == true {
                return
            }

            let now = Date()
            let digest = DiaryDailyDigest(
                logicalDate: dayKey,
                text: organizedText,
                generatedAt: now,
                sourceFragmentIds: snapshotIds,
                sourceFingerprint: snapshotFP,
                editedManually: false,
                updatedAt: now,
                revision: (latest?.revision ?? 0) + 1,
                syncState: .dirty,
                serverSeq: latest?.serverSeq ?? 0
            )
            try await db.upsertDigest(digest)
            await reloadFromDB()
            digestErrors.removeValue(forKey: dayKey)

            if manual {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showFeedback("整理稿已更新 ✓", tone: .success)
            }
            if hasConfiguredToken {
                await syncNow(silent: true)
            }
        } catch {
            digestErrors[dayKey] = error.localizedDescription
            if manual {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                showFeedback("整理失败：\(error.localizedDescription)", tone: .warning)
            }
        }
    }

    func saveManualDigest(logicalDate: String, newText: String) {
        let cleaned = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            showFeedback("整理稿不能为空", tone: .warning)
            return
        }
        Task {
            do {
                let existing = try await db.fetchDigest(logicalDate: logicalDate)
                let active = try await db.fetchActiveEntries(forDayKey: logicalDate)
                let now = Date()
                let digest = DiaryDailyDigest(
                    logicalDate: logicalDate,
                    text: cleaned,
                    generatedAt: existing?.generatedAt,
                    sourceFragmentIds: existing?.sourceFragmentIds ?? DiaryDigestHelper.sortedFragmentIds(for: active),
                    sourceFingerprint: existing?.sourceFingerprint ?? DiaryDigestHelper.computeFingerprint(for: active),
                    editedManually: true,
                    updatedAt: now,
                    revision: (existing?.revision ?? 0) + 1,
                    syncState: .dirty,
                    serverSeq: existing?.serverSeq ?? 0
                )
                try await db.upsertDigest(digest)
                digestErrors.removeValue(forKey: logicalDate)
                await reloadFromDB()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showFeedback("已保存手动整理稿（自动整理不会覆盖）", tone: .success)
                if hasConfiguredToken {
                    await syncNow(silent: true)
                }
            } catch {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func resolveDigestConflict(_ conflict: DiaryDigestConflictItem, keepLocal: Bool) {
        Task {
            do {
                try await db.resolveDigestConflict(conflict, keepLocal: keepLocal)
                pendingDigestConflicts.removeAll { $0.id == conflict.id }
                await reloadFromDB()
                showFeedback(keepLocal ? "已保留本机整理稿，等待同步" : "已采用服务器整理稿", tone: .success)
                if keepLocal && hasConfiguredToken {
                    await syncNow(silent: true)
                }
            } catch {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    // MARK: - Conflicts

    func resolveConflict(_ conflict: DiaryConflictItem, keepLocal: Bool) {
        Task {
            do {
                try await db.resolveConflict(conflict, keepLocal: keepLocal)
                if !keepLocal && conflict.remote.isDeleted {
                    for photo in conflict.local.photos { await deleteCommittedLocalPhotoIfUnreferenced(photo.localFileName) }
                }
                pendingConflicts.removeAll { $0.id == conflict.id }
                await reloadFromDB()
                showFeedback(keepLocal ? "已保留本机版本，等待同步" : "已采用服务器版本", tone: .success)
                if keepLocal && hasConfiguredToken {
                    await syncNow(silent: true)
                }
            } catch {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    // MARK: - Server Sync

    func syncNow(silent: Bool = false) async {
        guard !isSyncing else {
            syncRequestedWhileRunning = true
            return
        }
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            if !silent {
                lastSyncSuccess = false
                lastSyncMessage = "还没填写日记服务器令牌"
                showFeedback(lastSyncMessage, tone: .warning)
            }
            return
        }
        isSyncing = true
        lastSyncAttemptAt = Date()
        var succeeded = false
        defer {
            isSyncing = false
            let shouldFollowUp = succeeded && syncRequestedWhileRunning
            syncRequestedWhileRunning = false
            if shouldFollowUp { Task { await self.syncNow(silent: true) } }
        }

        do {
            let syncState = try await db.fetchSyncState()
            let unsynced = try await db.fetchUnsyncedEntries()
            let unsyncedDigests = try await db.fetchUnsyncedDigests()
            let consent = consentStore.consent(for: serverURL)
            let ledgerReadable = LedgerStore.shared.canReadStorage
            // Unconsented or unreadable financial payloads are omitted (key absent), never sent as clearing arrays.
            let spending: [DiaryDailySpendingSummary]? = (consent.syncDailySpending && ledgerReadable)
                ? DiarySyncClient.buildDailySpendingSummaries(txs: LedgerStore.shared.txs, daysBack: 45)
                : nil
            let recentTxs: [FinanceTxSyncPayload]? = (consent.syncRecentTxs && ledgerReadable)
                ? DiarySyncClient.buildRecentTxPayloads(txs: LedgerStore.shared.txs, daysBack: 45)
                : nil

            let resp = try await DiarySyncClient.sync(
                serverURL: serverURL,
                token: token,
                cursor: syncState.serverCursor,
                reportsSince: syncState.lastReportsSince,
                unsyncedEntries: unsynced,
                dailySpending: spending,
                recentTxs: recentTxs,
                digestCursor: syncState.digestCursor,
                unsyncedDigests: unsyncedDigests
            )

            let applied = try await db.applySyncResponse(resp, entrySnapshots: unsynced, digestSnapshots: unsyncedDigests)
            for fileName in applied.localFilesToDelete {
                await deleteCommittedLocalPhotoIfUnreferenced(fileName)
            }
            let acceptedUUIDs = Set(resp.acceptedIds.compactMap { UUID(uuidString: $0) })
                .intersection(unsynced.map(\.id))
            let acceptedDigestDates = Set(resp.digestAcceptedIds).intersection(unsyncedDigests.map(\.logicalDate))
            let stillPending = try await db.fetchUnsyncedEntries()
            let stillPendingDigests = try await db.fetchUnsyncedDigests()
            let pendingAccepted = stillPending.filter { acceptedUUIDs.contains($0.id) }.count
                + stillPendingDigests.filter { acceptedDigestDates.contains($0.logicalDate) }.count
            if pendingAccepted > 0 { syncRequestedWhileRunning = true }
            let newReports = resp.reports
            await reloadFromDB()
            succeeded = true

            lastSyncSuccess = true
            var parts: [String] = []
            if !acceptedUUIDs.isEmpty { parts.append("上传 \(acceptedUUIDs.count) 条") }
            if !acceptedDigestDates.isEmpty { parts.append("上传整理稿 \(acceptedDigestDates.count) 篇") }
            if pendingAccepted > 0 { parts.append("本机新版本待上传 \(pendingAccepted) 条") }
            if !resp.changes.isEmpty { parts.append("拉取 \(resp.changes.count) 条") }
            if !resp.digestChanges.isEmpty { parts.append("拉取整理稿 \(resp.digestChanges.count) 篇") }
            if !newReports.isEmpty { parts.append("新报告 \(newReports.count) 份") }
            let totalConflicts = pendingConflicts.count + pendingDigestConflicts.count
            if totalConflicts > 0 { parts.append("冲突 \(totalConflicts) 条") }
            lastSyncMessage = parts.isEmpty ? "已是最新" : parts.joined(separator: "，")
            if !silent {
                showFeedback("日记同步完成：\(lastSyncMessage)", tone: .success)
            }
            // Gated by PendingReviewStore.xiaoerBillCandidatesEnabled (default false by default).
            await flushPendingReportReads()
            await refreshXiaoerCandidates(silent: true)
            // Pull iRecorder work-session cards for the diary's "上班干了啥" section.
            await refreshWorkCards(silent: true)
        } catch {
            if case DiarySyncError.httpError(let code, _) = error, code == 401 || code == 403 {
                capabilityCache.invalidate(serverURL: serverURL, token: token)
            }
            AppLog.diary.error("diary sync failed domain=\(AppLog.domain(of: error), privacy: .public) code=\(AppLog.code(of: error), privacy: .public)")
            lastSyncSuccess = false
            lastSyncMessage = error.localizedDescription
            if !silent {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func checkServerHealth() async {
        let token = Keychain.get(DiarySyncClient.tokenKeychainKey).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            showFeedback("先保存日记服务器令牌再测试连接", tone: .warning)
            return
        }
        do {
            let h = try await DiarySyncClient.health(serverURL: serverURL, token: token)
            let negotiation = capabilityCache.update(health: h, serverURL: serverURL, token: token)
            lastHealth = h
            let keyHint = (h.deepseekConfigured == true) ? "周分析 Key 已就绪" : "周分析 Key 未配置（将自动跳过）"
            let protoHint = negotiation.mode == .v2 ? "协议 v2" : "协议 v1"
            showFeedback("连接正常 ✓（\(protoHint)，\(keyHint)）", tone: .success)
        } catch {
            if case DiarySyncError.httpError(let code, _) = error, code == 401 || code == 403 {
                capabilityCache.invalidate(serverURL: serverURL, token: token)
            }
            showFeedback(error.localizedDescription, tone: .error)
        }
    }

    func updateDataConsent(_ updated: DiaryDataConsent) {
        consentStore.save(updated, for: serverURL)
        dataConsent = consentStore.consent(for: serverURL)
    }

    func revokeAllFinanceDataSharing() {
        activeSyncTask?.cancel()
        activeSyncTask = nil
        consentStore.revokeAll(for: serverURL)
        dataConsent = consentStore.consent(for: serverURL)
        showFeedback("已撤销当前服务器的财务数据共享授权", tone: .info)
    }
}
