import Foundation
import Combine
import UIKit
import UserNotifications
import Network

extension DiaryStore {
    // MARK: - Photos (Composer / Draft / Entry)

    func drainComposerPhotos() -> [DiaryPhoto] {
        let taken = composerPhotos
        composerPhotos = []
        return taken
    }

    func addPickedPhotoData(_ dataItems: [Data], pasteNotice: String? = nil) {
        guard !dataItems.isEmpty else {
            if let pasteNotice, !pasteNotice.isEmpty {
                showFeedback(pasteNotice, tone: .warning)
            }
            return
        }
        let initialState: DiaryPhotoUploadState = ossConfig.isConfigured ? .pending : .localOnly
        isAddingPhotos = true
        Task {
            defer { isAddingPhotos = false }
            var added: [DiaryPhoto] = []
            var failCount = 0
            for data in dataItems {
                do {
                    let photo = try await DiaryPhotoStore.saveCompressed(data: data, initialState: initialState)
                    added.append(photo)
                } catch {
                    failCount += 1
                }
            }
            var attachedToDraft = false
            if !added.isEmpty {
                if var draft = activeDraft {
                    draft.photos.append(contentsOf: added)
                    activeDraft = draft
                    attachedToDraft = true
                } else {
                    composerPhotos.append(contentsOf: added)
                }
                localPhotoStorageBytes = DiaryPhotoStore.totalStorageBytes()
            }
            if let pasteNotice, !pasteNotice.isEmpty {
                if failCount > 0 {
                    showFeedback("\(pasteNotice)（另 \(failCount) 张读取或压缩失败）", tone: .warning)
                } else {
                    showFeedback(pasteNotice, tone: .warning)
                }
            } else if failCount > 0 {
                showFeedback("有 \(failCount) 张照片读取或压缩失败", tone: .warning)
            } else if attachedToDraft {
                showFeedback("已附加 \(added.count) 张照片到当前草稿", tone: .info)
            }
        }
    }

    func addCapturedPhoto(_ image: UIImage) {
        let initialState: DiaryPhotoUploadState = ossConfig.isConfigured ? .pending : .localOnly
        isAddingPhotos = true
        Task {
            defer { isAddingPhotos = false }
            do {
                let photo = try await DiaryPhotoStore.saveCompressed(image: image, initialState: initialState)
                if var draft = activeDraft {
                    draft.photos.append(photo)
                    activeDraft = draft
                    showFeedback("已附加拍摄照片到当前草稿", tone: .info)
                } else {
                    composerPhotos.append(photo)
                }
                localPhotoStorageBytes = DiaryPhotoStore.totalStorageBytes()
            } catch {
                showFeedback(error.localizedDescription, tone: .warning)
            }
        }
    }

    func removeComposerPhoto(id: UUID) {
        guard let idx = composerPhotos.firstIndex(where: { $0.id == id }) else { return }
        let removed = composerPhotos.remove(at: idx)
        deleteLocalPhotoIfUnreferenced(removed.localFileName)
        localPhotoStorageBytes = DiaryPhotoStore.totalStorageBytes()
    }

    func removeDraftPhoto(id: UUID) {
        guard var draft = activeDraft,
              let idx = draft.photos.firstIndex(where: { $0.id == id }) else { return }
        let removed = draft.photos.remove(at: idx)
        activeDraft = draft
        deleteLocalPhotoIfUnreferenced(removed.localFileName)
        localPhotoStorageBytes = DiaryPhotoStore.totalStorageBytes()
    }

    func createPhotoOnlyDraft() {
        guard !composerPhotos.isEmpty, activeDraft == nil else { return }
        let photos = drainComposerPhotos()
        activeDraft = DiaryDraft(
            dayKey: todayDayKey,
            createdAt: Date(),
            source: .text,
            rawText: "",
            diaryText: "",
            diaryTextManuallyEdited: false,
            summary: "已附带 \(photos.count) 张照片，可直接保存，也可以再补几句或录段语音",
            photos: photos
        )
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func deleteLocalPhotoIfUnreferenced(_ fileName: String) {
        Task { await deleteCommittedLocalPhotoIfUnreferenced(fileName) }
    }

    /// Returns true when edits made after the frozen operation remain in a new draft.
    @discardableResult
    func finishConfirmedDraft(_ pending: DiaryPendingConfirmation) -> Bool {
        pendingConfirmationDraftIDs.remove(pending.entry.id)
        guard var draft = activeDraft, draft.id == pending.entry.id else { return false }
        if !pending.matches(draft: draft) {
            draft.id = UUID()
            activeDraft = draft
            return true
        }
        DiaryRecorder.deleteFile(path: draft.pendingAudioPath)
        if let audio = pendingAudio, audio.attachesToActiveDraft {
            DiaryRecorder.deleteFile(audio.fileURL)
            pendingAudio = nil
        }
        activeDraft = nil
        return false
    }

    func deleteCommittedLocalPhotoIfUnreferenced(_ fileName: String) async {
        guard !fileName.isEmpty,
              !(activeDraft?.photos.contains { $0.localFileName == fileName } ?? false),
              !composerPhotos.contains(where: { $0.localFileName == fileName }) else { return }
        do {
            if try await db.isLocalPhotoReferenced(fileName) == false {
                DiaryPhotoStore.deleteLocalFile(fileName: fileName)
                if !DiaryPhotoStore.fileExists(fileName) { try await db.finishPhotoDeletion(fileName) }
            }
        } catch { showFeedback(error.localizedDescription, tone: .error) }
    }

    func processPendingPhotoDeletions() async {
        do {
            for fileName in try await db.fetchPendingPhotoDeletions() {
                await deleteCommittedLocalPhotoIfUnreferenced(fileName)
            }
        } catch { showFeedback(error.localizedDescription, tone: .error) }
    }

    func recoverPendingConfirmations() async {
        guard !isConfirmingDraft else { return }
        isConfirmingDraft = true
        defer { isConfirmingDraft = false }
        do {
            let pending = try await db.fetchPendingConfirmations()
            var retainedEdits = false
            for task in pending {
                pendingConfirmationDraftIDs.insert(task.entry.id)
                try LedgerStore.shared.addBatchDurably(task.transactions)
                try await DiaryConfirmationCommitter.finish(db: db, entryID: task.entry.id) {
                    LedgerStore.shared.publishCommittedAdditions($0)
                }
                retainedEdits = finishConfirmedDraft(task) || retainedEdits
            }
            if !pending.isEmpty {
                await reloadFromDB()
                ServerSync.sync(store: LedgerStore.shared)
            }
            if retainedEdits { showFeedback("上次记录已恢复，修改内容仍保留在草稿", tone: .info) }
        } catch { showFeedback("待完成的日记保存失败：\(error.localizedDescription)", tone: .error) }
    }

    // MARK: - Draft Confirmation & Discard (Single Persistence Gate)

    func confirmActiveDraft() {
        guard !isConfirmingDraft, let draft = activeDraft else { return }
        let finalText = draft.diaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !finalText.isEmpty || !draft.photos.isEmpty else {
            showFeedback("日记正文和照片都是空的，先写一点、选张照片或直接丢弃", tone: .warning)
            return
        }

        isConfirmingDraft = true
        var transactions: [Tx] = []
        for candidate in draft.billCandidates where candidate.isSelected && candidate.amountCents > 0 {
            let safeNote: String = {
                let n = candidate.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if n == finalText || n == draft.rawText.trimmingCharacters(in: .whitespacesAndNewlines) {
                    return ""
                }
                return n
            }()
            let tx = Tx(
                id: candidate.id,
                type: candidate.type,
                amountCents: candidate.amountCents,
                category: normalizedCategory(candidate.category, type: candidate.type),
                note: safeNote,
                merchant: candidate.merchant.trimmingCharacters(in: .whitespacesAndNewlines),
                platform: "",
                date: Date(timeIntervalSince1970: Double(Int64((draft.createdAt.timeIntervalSince1970 * 1000).rounded())) / 1000), // Stable capture time, never 04:00 shifted
                source: "diary"
            )
            transactions.append(tx)
        }

        if !pendingConfirmationDraftIDs.contains(draft.id), transactions.contains(where: { transaction in
            guard let existing = LedgerStore.shared.txs.first(where: { $0.id == transaction.id }) else { return false }
            return !LedgerStore.sameBusinessContent(existing, transaction)
        }) {
            isConfirmingDraft = false
            showFeedback("候选账单已记账且内容有变化，请先在流水中修改，取消勾选后再保存日记", tone: .warning)
            return
        }

        // 2) Persist confirmed diary entry locally (photos stay on disk, upload state tracks OSS queue)
        let savedPhotos: [DiaryPhoto] = draft.photos.map { p in
            var copy = p
            if !copy.hasRemoteURL {
                copy.uploadState = ossConfig.isConfigured ? .pending : .localOnly
            }
            return copy
        }
        let now = Date()
        let entry = DiaryEntry(
            id: draft.id,
            dayKey: draft.dayKey,
            createdAt: draft.createdAt,
            updatedAt: now,
            text: finalText,
            rawText: draft.rawText.trimmingCharacters(in: .whitespacesAndNewlines),
            source: draft.source,
            mood: draft.mood,
            topics: draft.topics,
            people: draft.people,
            linkedTxIds: transactions.map(\.id),
            photos: savedPhotos,
            revision: 1,
            deletedAt: nil,
            syncState: .dirty,
            serverSeq: 0
        )

        let finalTransactions = transactions
        Task {
            defer { isConfirmingDraft = false }
            do {
                let existingIDs = Set(LedgerStore.shared.txs.map(\.id))
                let newIDs = finalTransactions.map(\.id).filter { !existingIDs.contains($0) }
                let pending = try await db.prepareConfirmation(entry: entry, transactions: finalTransactions, newTransactionIDs: newIDs)
                pendingConfirmationDraftIDs.insert(pending.entry.id)
                let finalAddedBillCount = try LedgerStore.shared.addBatchDurably(pending.transactions)
                try await DiaryConfirmationCommitter.finish(db: db, entryID: pending.entry.id) {
                    LedgerStore.shared.publishCommittedAdditions($0)
                }
                let retainedEdits = finishConfirmedDraft(pending)
                if finalAddedBillCount > 0 { ServerSync.sync(store: LedgerStore.shared) }
                await reloadFromDB()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                if retainedEdits {
                    showFeedback("上次记录已恢复，修改内容仍保留在草稿", tone: .info)
                } else if finalAddedBillCount > 0 {
                    showFeedback("已保存日记，并顺便记了 \(finalAddedBillCount) 笔账", tone: .success)
                } else if finalText.isEmpty && !savedPhotos.isEmpty {
                    showFeedback("已保存 \(savedPhotos.count) 张照片日记", tone: .success)
                } else if !savedPhotos.isEmpty {
                    showFeedback("已保存日记（含 \(savedPhotos.count) 张照片）", tone: .success)
                } else {
                    showFeedback("已保存日记", tone: .success)
                }
                // Immediate metadata sync attempt (queues offline if unreachable)
                if hasConfiguredToken {
                    await syncNow(silent: true)
                }
                // Upload photo binaries ONLY to user's configured OSS (no-op if unconfigured)
                if !savedPhotos.isEmpty && ossConfig.isConfigured {
                    await processPhotoUploadQueue(manual: false)
                }
                scheduleAfterFragmentChange(dayKey: entry.dayKey)
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func discardActiveDraft(reason: String = "已丢弃，未保存任何内容") {
        guard !isConfirmingDraft else { return }
        if let draft = activeDraft, pendingConfirmationDraftIDs.contains(draft.id) {
            showFeedback("上次保存尚未完成，请重试确认以恢复记录", tone: .warning)
            return
        }
        if let draft = activeDraft {
            DiaryRecorder.deleteFile(path: draft.pendingAudioPath)
            for photo in draft.photos {
                deleteLocalPhotoIfUnreferenced(photo.localFileName)
            }
        }
        if let pending = pendingAudio, pending.attachesToActiveDraft {
            DiaryRecorder.deleteFile(pending.fileURL)
            pendingAudio = nil
        }
        activeDraft = nil
        localPhotoStorageBytes = DiaryPhotoStore.totalStorageBytes()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        showFeedback(reason, tone: .info)
    }

    // MARK: - Confirmed Entry Backdate Create, Edit & Delete

    func createBackdatedEntry(
        dayKey: String,
        text: String,
        mood: [String],
        topics: [String],
        people: [String],
        photos: [DiaryPhoto] = []
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPhotos: [DiaryPhoto] = photos.map { p in
            var copy = p
            if !copy.hasRemoteURL {
                copy.uploadState = ossConfig.isConfigured ? .pending : .localOnly
            }
            return copy
        }
        guard !cleaned.isEmpty || !savedPhotos.isEmpty else {
            showFeedback("正文和照片不能同时为空", tone: .warning)
            return
        }
        let now = Date()
        let entryDate = DiaryCalendar.shiftDate(now, toDayKey: dayKey)
            ?? DiaryCalendar.date(fromDayKey: dayKey)
            ?? now
        let entry = DiaryEntry(
            id: UUID(),
            dayKey: dayKey,
            createdAt: entryDate,
            updatedAt: now,
            text: cleaned,
            rawText: "",
            source: .text,
            mood: DiaryDraftGuard.cleanTags(mood),
            topics: DiaryDraftGuard.cleanTags(topics),
            people: DiaryDraftGuard.cleanTags(people),
            linkedTxIds: [],
            photos: savedPhotos,
            revision: 1,
            deletedAt: nil,
            syncState: .dirty,
            serverSeq: 0
        )

        Task {
            do {
                try await db.upsertEntry(entry)
                await reloadFromDB()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showFeedback("已补记 \(dayKey) 的日记", tone: .success)
                if hasConfiguredToken {
                    await syncNow(silent: true)
                }
                if ossConfig.isConfigured && savedPhotos.contains(where: { $0.needsOSSUpload }) {
                    await processPhotoUploadQueue(manual: false)
                }
                scheduleAfterFragmentChange(dayKey: dayKey)
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func updateEntry(
        _ entry: DiaryEntry,
        newText: String,
        mood: [String],
        topics: [String],
        people: [String],
        photos: [DiaryPhoto]? = nil,
        removedLocalFileNames: [String] = [],
        newDayKey: String? = nil
    ) {
        let cleaned = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPhotos = (photos ?? entry.photos).map { p -> DiaryPhoto in
            var copy = p
            if !copy.hasRemoteURL && copy.uploadState == .localOnly && ossConfig.isConfigured {
                copy.uploadState = .pending
            }
            return copy
        }
        guard !cleaned.isEmpty || !finalPhotos.isEmpty else {
            showFeedback("正文和照片不能同时为空", tone: .warning)
            return
        }
        let oldDayKey = entry.dayKey
        let targetDayKey: String = {
            guard let candidate = newDayKey?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty,
                  DiaryCalendar.date(fromDayKey: candidate) != nil else {
                return oldDayKey
            }
            return candidate
        }()
        var updated = entry
        if targetDayKey != oldDayKey {
            updated.dayKey = targetDayKey
            if let shifted = DiaryCalendar.shiftDate(entry.createdAt, toDayKey: targetDayKey) {
                updated.createdAt = shifted
            }
        }
        updated.text = cleaned
        updated.mood = DiaryDraftGuard.cleanTags(mood)
        updated.topics = DiaryDraftGuard.cleanTags(topics)
        updated.people = DiaryDraftGuard.cleanTags(people)
        updated.photos = finalPhotos
        updated.revision += 1
        updated.updatedAt = Date()
        updated.syncState = .dirty

        let finalEntry = updated
        Task {
            do {
                try await db.upsertEntry(finalEntry)
                for fileName in removedLocalFileNames { await deleteCommittedLocalPhotoIfUnreferenced(fileName) }
                await reloadFromDB()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showFeedback(targetDayKey != oldDayKey ? "已更新并移动到 \(targetDayKey)" : "已更新日记", tone: .success)
                if hasConfiguredToken {
                    await syncNow(silent: true)
                }
                if ossConfig.isConfigured && finalPhotos.contains(where: { $0.needsOSSUpload }) {
                    await processPhotoUploadQueue(manual: false)
                }
                if targetDayKey != oldDayKey {
                    scheduleAfterFragmentChange(dayKey: oldDayKey)
                }
                scheduleAfterFragmentChange(dayKey: finalEntry.dayKey)
            } catch {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func deleteEntry(_ entry: DiaryEntry) {
        var tombstone = entry
        let now = Date()
        tombstone.photos = entry.photos.map { p in
            var copy = p
            copy.localFileName = ""
            copy.lastUploadError = nil
            return copy
        }
        tombstone.deletedAt = now
        tombstone.updatedAt = now
        tombstone.revision += 1
        tombstone.syncState = .dirty

        let finalTombstone = tombstone
        Task {
            do {
                try await db.upsertEntry(finalTombstone)
                for photo in entry.photos { await deleteCommittedLocalPhotoIfUnreferenced(photo.localFileName) }
                await reloadFromDB()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showFeedback(
                    entry.photos.isEmpty ? "已删除日记（账单保持不变）" : "已删除日记及本地照片（账单与 OSS 备份保留）",
                    tone: .info
                )
                if hasConfiguredToken {
                    await syncNow(silent: true)
                }
                scheduleAfterFragmentChange(dayKey: entry.dayKey)
            } catch {
                showFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    func deleteMostRecentEntry() {
        guard let latest = entries.first(where: { !$0.isDeleted }) else {
            showFeedback("目前没有可删除的日记", tone: .info)
            return
        }
        deleteEntry(latest)
    }
}


@MainActor
enum DiaryConfirmationCommitter {
    static func finish(db: DiaryDB, entryID: UUID, publish: ([Tx]) -> Void) async throws {
        if let committed = try await db.finishConfirmation(entryID: entryID) {
            publish(committed.committedAdditions)
        }
    }
}
