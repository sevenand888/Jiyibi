// P1-1 GRDB pilot (2026-12-22): DiaryDB storage round-trips and takeover of
// a legacy raw-SQLite database file. Fictional data only, temp files only.
import Foundation
import SQLite3
import Testing
@testable import Bookkeeping

struct DiaryDBTests {
    private func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("diarydb-test-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("diary.sqlite")
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test func entryDigestReportAndCursorRoundTrip() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let t0 = Date(timeIntervalSince1970: 1_766_000_000)
        let txId = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let photo = DiaryPhoto(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            localFileName: "sample.jpg",
            createdAt: t0,
            ossKey: "diary/2026/12/21/sample.jpg",
            uploadState: .uploaded
        )
        let entry = DiaryEntry(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            dayKey: "2026-12-21",
            createdAt: t0,
            updatedAt: t0.addingTimeInterval(60),
            text: "虚构日记正文",
            rawText: "虚构原话",
            source: .voice,
            mood: ["平静"],
            topics: ["工作"],
            people: ["同事"],
            linkedTxIds: [txId],
            photos: [photo],
            revision: 3,
            syncState: .dirty,
            serverSeq: 7
        )
        try await db.upsertEntry(entry)
        let fetched = try await db.fetchEntry(id: entry.id)
        #expect(fetched == entry)
        #expect(try await db.fetchActiveEntries().count == 1)
        #expect(try await db.fetchActiveEntries(forDayKey: "2026-12-21").count == 1)
        #expect(try await db.fetchUnsyncedEntries().map(\.id) == [entry.id])

        // markSynced raises server_seq monotonically and clears dirty.
        try await db.markEntriesSynced(snapshots: [entry], acceptedIDs: [entry.id], serverSeq: 5)
        var after = try #require(try await db.fetchEntry(id: entry.id))
        #expect(after.syncState == .synced)
        #expect(after.serverSeq == 7)
        #expect(try await db.fetchUnsyncedEntries().isEmpty)

        // Soft delete: hidden from active, still fetchable with deletedAt.
        after.deletedAt = t0.addingTimeInterval(120)
        after.syncState = .dirty
        try await db.upsertEntry(after)
        #expect(try await db.fetchActiveEntries().isEmpty)
        #expect(try await db.fetchEntry(id: entry.id)?.deletedAt == after.deletedAt)

        // Conflict rows are never marked synced.
        var conflict = after
        conflict.deletedAt = nil
        conflict.syncState = .conflict
        try await db.upsertEntry(conflict)
        try await db.markEntriesSynced(snapshots: [conflict], acceptedIDs: [entry.id], serverSeq: 99)
        #expect(try await db.fetchEntry(id: entry.id)?.syncState == .conflict)

        // Digest round-trip + mark synced.
        let digest = DiaryDailyDigest(
            logicalDate: "2026-12-21",
            text: "虚构整理稿",
            generatedAt: t0,
            sourceFragmentIds: [entry.id],
            sourceFingerprint: "fp-1",
            editedManually: true,
            updatedAt: t0,
            revision: 2,
            syncState: .dirty,
            serverSeq: 4
        )
        try await db.upsertDigest(digest)
        #expect(try await db.fetchDigest(logicalDate: "2026-12-21") == digest)
        #expect(try await db.fetchUnsyncedDigests().count == 1)
        try await db.markDigestsSynced(snapshots: [digest], acceptedDates: ["2026-12-21"], serverSeq: 9)
        let syncedDigest = try #require(try await db.fetchDigest(logicalDate: "2026-12-21"))
        #expect(syncedDigest.syncState == .synced)
        #expect(syncedDigest.serverSeq == 9)

        // Reports: upsert preserves an existing read_at.
        let report = DiaryAnalysisReport(
            id: "r1", periodStart: "2026-12-14", periodEnd: "2026-12-20",
            title: "周报", bodyMarkdown: "# 虚构", createdAt: t0, readAt: nil
        )
        try await db.upsertReports([report])
        try await db.markReportRead(id: "r1", readAt: t0.addingTimeInterval(30))
        var refreshed = report
        refreshed.bodyMarkdown = "# 虚构 v2"
        try await db.upsertReports([refreshed])
        let reports = try await db.fetchReports()
        #expect(reports.count == 1)
        #expect(reports[0].bodyMarkdown == "# 虚构 v2")
        #expect(reports[0].readAt == t0.addingTimeInterval(30))

        // Sync cursor round-trip.
        let state = DiarySyncStateRecord(lastSyncAt: 100, serverCursor: 200, lastReportsSince: 300, digestCursor: 400)
        try await db.saveSyncState(state)
        #expect(try await db.fetchSyncState() == state)

        // Reopen the same file with a fresh instance: data survives.
        let reopened = DiaryDB(databaseURL: url)
        #expect(try await reopened.fetchEntry(id: entry.id)?.text == "虚构日记正文")
        #expect(try await reopened.fetchSyncState() == state)
    }

    @Test func takesOverLegacyRawSQLiteFile() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        // Legacy schema as created before photos_json / digest_cursor existed.
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        let legacySQL = """
        CREATE TABLE diary_entries (
            id TEXT PRIMARY KEY, day_key TEXT NOT NULL,
            created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
            text TEXT NOT NULL, raw_text TEXT NOT NULL, source TEXT NOT NULL,
            mood_json TEXT NOT NULL DEFAULT '[]', topics_json TEXT NOT NULL DEFAULT '[]',
            people_json TEXT NOT NULL DEFAULT '[]', linked_tx_ids_json TEXT NOT NULL DEFAULT '[]',
            revision INTEGER NOT NULL DEFAULT 1, deleted_at INTEGER,
            sync_state TEXT NOT NULL DEFAULT 'dirty', server_seq INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO diary_entries(id, day_key, created_at, updated_at, text, raw_text, source, revision, sync_state, server_seq)
        VALUES ('44444444-4444-4444-4444-444444444444', '2026-12-20', 1766000000000, 1766000000000,
                '旧库正文', '旧库原话', 'text', 2, 'synced', 42);
        CREATE TABLE sync_state (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            last_sync_at INTEGER NOT NULL DEFAULT 0,
            server_cursor INTEGER NOT NULL DEFAULT 0,
            last_reports_since INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO sync_state(id, last_sync_at, server_cursor, last_reports_since) VALUES (1, 10, 42, 20);
        """
        #expect(sqlite3_exec(handle, legacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)

        let db = DiaryDB(databaseURL: url)
        let id = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
        let entry = try #require(try await db.fetchEntry(id: id))
        #expect(entry.text == "旧库正文")
        #expect(entry.revision == 2)
        #expect(entry.serverSeq == 42)
        #expect(entry.photos.isEmpty)
        let state = try await db.fetchSyncState()
        #expect(state.serverCursor == 42)
        #expect(state.digestCursor == 0)

        // New columns are usable after takeover.
        var updated = entry
        updated.photos = [DiaryPhoto(localFileName: "legacy.jpg", createdAt: entry.createdAt)]
        try await db.upsertEntry(updated)
        #expect(try await db.fetchEntry(id: id)?.photos.count == 1)
    }
    private func entry() -> DiaryEntry {
        let time = Date(timeIntervalSince1970: 1_766_000_000)
        return DiaryEntry(dayKey: "2026-12-21", createdAt: time, updatedAt: time,
                          text: "本机正文", rawText: "本机原话", source: .text, revision: 7)
    }

    private func response() throws -> DiarySyncResponsePayload {
        var result = try JSONDecoder().decode(DiarySyncResponsePayload.self, from: Data("{}".utf8))
        result.serverCursor = 80
        result.digestCursor = 90
        result.serverTime = 1_766_000_100_000
        return result
    }

    @Test func delayedAcknowledgementsPreserveEditsDeletesAndPhotoMetadata() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let sent = entry()
        for mutation in 0..<3 {
            var current = sent
            if mutation == 0 { current.text = "上传期间的新正文" }
            if mutation == 1 { current.deletedAt = sent.updatedAt.addingTimeInterval(1) }
            if mutation == 2 { current.photos = [DiaryPhoto(localFileName: "new.jpg", createdAt: sent.createdAt)] }
            current.revision += 1
            current.updatedAt = sent.updatedAt.addingTimeInterval(1)
            try await db.upsertEntry(current)
            let count = try await db.markEntriesSynced(snapshots: [sent], acceptedIDs: [sent.id, sent.id, UUID()], serverSeq: 80)
            #expect(count == 0)
            #expect(try await db.fetchEntry(id: sent.id) == current)
        }
        // Millisecond timestamp matching also guards a revision that did not change.
        var timestampOnly = sent
        timestampOnly.updatedAt = sent.updatedAt.addingTimeInterval(0.001)
        try await db.upsertEntry(timestampOnly)
        #expect(try await db.markEntriesSynced(snapshots: [sent], acceptedIDs: [sent.id], serverSeq: 80) == 0)
        try await db.upsertEntry(sent)
        #expect(try await db.markEntriesSynced(snapshots: [sent], acceptedIDs: [sent.id, sent.id], serverSeq: 80) == 1)
        #expect(try await db.fetchEntry(id: sent.id)?.syncState == .synced)

        let digest = DiaryDailyDigest(logicalDate: "2026-12-21", text: "旧整理稿", updatedAt: sent.updatedAt, revision: 7)
        var edited = digest
        edited.text = "上传期间改写整理稿"
        edited.updatedAt = sent.updatedAt.addingTimeInterval(1)
        edited.revision += 1
        try await db.upsertDigest(edited)
        #expect(try await db.markDigestsSynced(snapshots: [digest], acceptedDates: [digest.logicalDate, "2099-01-01"], serverSeq: 90) == 0)
        #expect(try await db.fetchDigest(logicalDate: digest.logicalDate) == edited)
    }

    @Test func sameBatchExplicitConflictProtectsPhotosAndSurvivesReopen() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        var local = entry()
        local.photos = [DiaryPhoto(localFileName: "retained.jpg", createdAt: local.createdAt)]
        try await db.upsertEntry(local)
        var remote = local
        remote.revision = 8
        remote.text = "服务器正文"
        remote.deletedAt = local.updatedAt.addingTimeInterval(1)
        remote.syncState = .synced
        let payload = DiarySyncEntryPayload(from: remote)
        var resp = try response()
        resp.conflicts = [DiarySyncConflictPayload(id: payload.id, reason: "newer", serverEntry: payload),
                          DiarySyncConflictPayload(id: payload.id, reason: "newer", serverEntry: payload)]
        resp.changes = [payload]
        let applied = try await db.applySyncResponse(resp, entrySnapshots: [local], digestSnapshots: [])
        #expect(applied.localFilesToDelete.isEmpty)
        let protected = try #require(try await db.fetchEntry(id: local.id))
        #expect(protected.text == local.text)
        #expect(protected.deletedAt == nil)
        #expect(protected.photos == local.photos)
        #expect(protected.syncState == .conflict)
        let reopened = DiaryDB(databaseURL: url)
        let conflicts = try await reopened.fetchPendingConflicts()
        #expect(conflicts.entries.count == 1)
        #expect(conflicts.entries[0].remote.isDeleted)
        #expect(try await reopened.fetchSyncState().serverCursor == 80)
        // The merge helper independently protects a previously conflicted row.
        if case .conflict = DiaryDraftGuard.resolveRemoteMerge(local: protected, remote: remote) {} else {
            Issue.record("conflict row must stay protected")
        }
        try await reopened.resolveConflict(conflicts.entries[0], keepLocal: true)
        #expect(try await reopened.fetchPendingConflicts().entries.isEmpty)
        #expect(try await reopened.fetchEntry(id: local.id)?.revision == 9)
        #expect(try await reopened.fetchEntry(id: local.id)?.syncState == .dirty)
    }

    @Test func conflictResolutionRejectsAnOlderDisplayedVersion() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let local = entry()
        try await db.upsertEntry(local)
        var remote = local
        remote.revision += 1
        remote.text = "服务器另一版本"
        var resp = try response()
        resp.changes = [DiarySyncEntryPayload(from: remote)]
        try await db.applySyncResponse(resp, entrySnapshots: [], digestSnapshots: [])
        let shown = try #require(try await db.fetchPendingConflicts().entries.first)
        var edited = shown.local
        edited.text = "查看冲突后编辑的内容"
        edited.revision += 1
        edited.updatedAt = local.updatedAt.addingTimeInterval(1)
        try await db.upsertEntry(edited)
        do {
            try await db.resolveConflict(shown, keepLocal: false)
            Issue.record("stale conflict choice must fail")
        } catch {}
        #expect(try await db.fetchEntry(id: local.id)?.text == edited.text)
        let refreshed = try #require(try await db.fetchPendingConflicts().entries.first)
        #expect(refreshed.local.text == edited.text)
        try await db.resolveConflict(refreshed, keepLocal: true)
        #expect(try await db.fetchPendingConflicts().entries.isEmpty)
    }

    @Test func invalidRemoteIDRollsBackAcknowledgementAndCursors() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let local = entry()
        try await db.upsertEntry(local)
        var bad = DiarySyncEntryPayload(from: local)
        bad.id = "invalid-id"
        var resp = try response()
        resp.acceptedIds = [local.id.uuidString]
        resp.changes = [bad]
        do {
            try await db.applySyncResponse(resp, entrySnapshots: [local], digestSnapshots: [])
            Issue.record("invalid remote identity must fail atomically")
        } catch {}
        #expect(try await db.fetchEntry(id: local.id)?.syncState == .dirty)
        #expect(try await db.fetchSyncState() == DiarySyncStateRecord())
    }

    @Test func sqliteFailureRollsBackWholeResponse() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let sent = entry()
        var conflicted = entry()
        conflicted.id = UUID()
        try await db.upsertEntry(sent)
        try await db.upsertEntry(conflicted)
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "CREATE TRIGGER fail_conflict BEFORE INSERT ON diary_conflicts BEGIN SELECT RAISE(ABORT, 'injected'); END;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        var remote = conflicted
        remote.revision += 1
        remote.text = "远端冲突"
        var resp = try response()
        resp.acceptedIds = [sent.id.uuidString]
        resp.changes = [DiarySyncEntryPayload(from: remote)]
        do {
            try await db.applySyncResponse(resp, entrySnapshots: [sent], digestSnapshots: [])
            Issue.record("injected database failure must fail")
        } catch {}
        #expect(try await db.fetchEntry(id: sent.id)?.syncState == .dirty)
        #expect(try await db.fetchEntry(id: conflicted.id)?.syncState == .dirty)
        #expect(try await db.fetchPendingConflicts().entries.isEmpty)
        #expect(try await db.fetchSyncState() == DiarySyncStateRecord())
    }

    @Test func confirmationOutboxReopensWithStableIDsAndCompletesOnce() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        var local = entry()
        let transaction = Tx(type: .expense, amountCents: 1200, category: "餐饮", note: "午餐", merchant: "样例店", platform: "", date: local.createdAt, source: "diary")
        local.linkedTxIds = [transaction.id]
        let pending = try await db.prepareConfirmation(entry: local, transactions: [transaction])
        #expect(try await db.fetchEntry(id: local.id) == nil)
        let reopened = DiaryDB(databaseURL: url)
        #expect(try await reopened.fetchPendingConfirmations().count == 1)
        #expect(try await reopened.fetchPendingConfirmations().first?.transactions == pending.transactions)
        var changed = local
        changed.text = "重试不能替换已准备的操作"
        let retry = try await reopened.prepareConfirmation(entry: changed, transactions: [])
        #expect(retry.entry == pending.entry)
        #expect(retry.transactions == pending.transactions)
        try await reopened.finishConfirmation(entryID: local.id)
        #expect(try await reopened.fetchEntry(id: local.id)?.linkedTxIds == [transaction.id])
        #expect(try await reopened.fetchPendingConfirmations().isEmpty)
        var edited = local
        edited.text = "完成后编辑"
        edited.revision += 1
        try await reopened.upsertEntry(edited)
        try await reopened.finishConfirmation(entryID: local.id)
        #expect(try await reopened.fetchEntry(id: local.id)?.text == edited.text)
    }

    @Test func photoResultsAndSlimmingOnlyMutateCurrentMatchingPhoto() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        var local = entry()
        let photo = DiaryPhoto(localFileName: "original.jpg", createdAt: local.createdAt)
        local.photos = [photo]
        try await db.upsertEntry(local)
        var edited = local
        edited.text = "上传期间编辑正文"
        edited.revision += 1
        try await db.upsertEntry(edited)
        let upload = DiaryOSSUploadResult(ossKey: "test/image.jpg", ossURL: "https://example.invalid/image.jpg")
        let uploaded = try await db.updatePhotoUploadResults(entryID: local.id, expectedPhotos: [photo], uploaded: [photo.id: upload], failed: [:])
        #expect(uploaded.count == 1)
        let current = try #require(try await db.fetchEntry(id: local.id))
        #expect(current.text == edited.text)
        #expect(current.revision == edited.revision + 1)
        #expect(current.photos.first?.hasRemoteURL == true)
        var removed = current
        removed.photos = []
        removed.text = "缩略图生成期间删图"
        removed.revision += 1
        try await db.upsertEntry(removed)
        #expect(try await db.markPhotoSlimmed(entryID: local.id, photoID: photo.id, expectedFileName: photo.localFileName) == false)
        #expect(try await db.updatePhotoUploadResults(entryID: local.id, expectedPhotos: [photo], uploaded: [photo.id: upload], failed: [:]).isEmpty)
        #expect(try await db.fetchEntry(id: local.id)?.photos.isEmpty == true)
        #expect(try await db.fetchPendingPhotoDeletions() == ["original.jpg"])
        #expect(try await db.isLocalPhotoReferenced("original.jpg") == false)
        // A retained ID with a different file must not receive an old upload result.
        var replacement = removed
        replacement.photos = [DiaryPhoto(id: photo.id, localFileName: "replacement.jpg", createdAt: photo.createdAt)]
        try await db.upsertEntry(replacement)
        #expect(try await db.updatePhotoUploadResults(entryID: local.id, expectedPhotos: [photo], uploaded: [photo.id: upload], failed: [:]).isEmpty)
        #expect(try await db.fetchEntry(id: local.id)?.photos.first?.hasRemoteURL == false)
        var deleted = replacement
        deleted.deletedAt = local.updatedAt.addingTimeInterval(2)
        try await db.upsertEntry(deleted)
        #expect(try await db.markPhotoSlimmed(entryID: local.id, photoID: photo.id, expectedFileName: "replacement.jpg") == false)
        #expect(try await db.updatePhotoUploadResults(entryID: local.id, expectedPhotos: replacement.photos, uploaded: [photo.id: upload], failed: [:]).isEmpty)
        #expect(try await db.fetchEntry(id: local.id)?.isDeleted == true)
    }

    @Test func digestConflictIsDeduplicatedPersistedAndResolved() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let local = DiaryDailyDigest(logicalDate: "2026-12-21", text: "本机整理稿", updatedAt: Date(timeIntervalSince1970: 1_766_000_000), revision: 7)
        try await db.upsertDigest(local)
        var remote = local
        remote.revision = 8
        remote.text = "服务器整理稿"
        let payload = DiarySyncDigestPayload(from: remote)
        var resp = try response()
        resp.digestConflicts = [DiarySyncDigestConflictPayload(logicalDate: local.logicalDate, reason: "newer", serverDigest: payload)]
        resp.digestChanges = [payload]
        try await db.applySyncResponse(resp, entrySnapshots: [], digestSnapshots: [local])
        let reopened = DiaryDB(databaseURL: url)
        let pending = try await reopened.fetchPendingConflicts()
        #expect(pending.digests.count == 1)
        #expect(try await reopened.fetchDigest(logicalDate: local.logicalDate)?.text == local.text)
        #expect(try await reopened.fetchDigest(logicalDate: local.logicalDate)?.syncState == .conflict)
        try await reopened.resolveDigestConflict(pending.digests[0], keepLocal: false)
        #expect(try await reopened.fetchDigest(logicalDate: local.logicalDate)?.text == remote.text)
        #expect(try await reopened.fetchPendingConflicts().digests.isEmpty)
    }

    @Test func legacyOrphanConflictsResetCursorsAndRecoverRemoteCopy() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        var local = entry()
        local.syncState = .conflict
        try await db.upsertEntry(local)
        try await db.upsertDigest(DiaryDailyDigest(logicalDate: local.dayKey, text: "旧冲突整理稿", syncState: .conflict))
        try await db.saveSyncState(DiarySyncStateRecord(serverCursor: 80, digestCursor: 90))
        // Recreate the pre-conflict-migration schema with orphan conflict rows.
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "DROP TABLE diary_conflicts; DELETE FROM grdb_migrations WHERE identifier = '003-diary-persistent-conflicts';", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let reopened = DiaryDB(databaseURL: url)
        #expect(try await reopened.fetchSyncState().serverCursor == 0)
        #expect(try await reopened.fetchSyncState().digestCursor == 0)
        var remote = local
        remote.syncState = .synced
        var resp = try response()
        resp.changes = [DiarySyncEntryPayload(from: remote)]
        try await reopened.applySyncResponse(resp, entrySnapshots: [], digestSnapshots: [])
        #expect(try await reopened.fetchPendingConflicts().entries.count == 1)
        #expect(try await reopened.fetchEntry(id: local.id)?.text == local.text)
    }

    @Test func confirmationCompletionFailureKeepsRecoverableOperation() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        let local = entry()
        try await db.prepareConfirmation(entry: local, transactions: [])
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "CREATE TRIGGER fail_confirmation BEFORE INSERT ON diary_entries BEGIN SELECT RAISE(ABORT, 'injected'); END;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        do {
            try await db.finishConfirmation(entryID: local.id)
            Issue.record("completion must report injected failure")
        } catch {}
        #expect(try await db.fetchEntry(id: local.id) == nil)
        #expect(try await db.fetchPendingConfirmations().count == 1)
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "DROP TRIGGER fail_confirmation", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let reopened = DiaryDB(databaseURL: url)
        try await reopened.finishConfirmation(entryID: local.id)
        #expect(try await reopened.fetchEntry(id: local.id)?.text == local.text)
        #expect(try await reopened.fetchPendingConfirmations().isEmpty)
    }

    @MainActor @Test func recoveredConfirmationRetainsLaterEditsAndOtherDrafts() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let store = DiaryStore(db: DiaryDB(databaseURL: url))
        let local = entry()
        let pending = DiaryPendingConfirmation(entry: local, transactions: [])
        let original = DiaryDraft(id: local.id, dayKey: local.dayKey, createdAt: local.createdAt,
                                  source: local.source, rawText: local.rawText, diaryText: local.text, summary: "待确认")
        store.activeDraft = original
        #expect(pending.matches(draft: original))
        #expect(store.finishConfirmedDraft(pending) == false)
        #expect(store.activeDraft == nil)
        var edited = original
        edited.diaryText = "确认失败后继续编辑"
        edited.pendingAudioPath = "/fictional-retained-audio.m4a"
        store.activeDraft = edited
        #expect(store.finishConfirmedDraft(pending))
        #expect(store.activeDraft?.id != local.id)
        #expect(store.activeDraft?.diaryText == edited.diaryText)
        #expect(store.activeDraft?.pendingAudioPath == edited.pendingAudioPath)
        let otherID = try #require(store.activeDraft?.id)
        #expect(store.finishConfirmedDraft(pending) == false)
        #expect(store.activeDraft?.id == otherID)
        #expect(store.activeDraft?.pendingAudioPath == edited.pendingAudioPath)
    }

    @Test func conflictPhotoCopiesKeepLocalFilesReferencedUntilResolution() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let db = DiaryDB(databaseURL: url)
        var local = entry()
        local.photos = [DiaryPhoto(localFileName: "conflict-kept.jpg", createdAt: local.createdAt)]
        try await db.upsertEntry(local)
        var remote = local
        remote.revision += 1
        remote.text = "可恢复的服务器副本"
        var resp = try response()
        resp.changes = [DiarySyncEntryPayload(from: remote)]
        try await db.applySyncResponse(resp, entrySnapshots: [], digestSnapshots: [])
        var edited = try #require(try await db.fetchEntry(id: local.id))
        edited.photos = []
        edited.revision += 1
        try await db.upsertEntry(edited)
        #expect(try await db.fetchPendingPhotoDeletions() == ["conflict-kept.jpg"])
        #expect(try await db.isLocalPhotoReferenced("conflict-kept.jpg"))
        let reopened = DiaryDB(databaseURL: url)
        #expect(try await reopened.isLocalPhotoReferenced("conflict-kept.jpg"))
        let conflict = try #require(try await reopened.fetchPendingConflicts().entries.first)
        #expect(conflict.remote.photos.first?.localFileName == "conflict-kept.jpg")
        try await reopened.resolveConflict(conflict, keepLocal: true)
        #expect(try await reopened.isLocalPhotoReferenced("conflict-kept.jpg") == false)
    }

    @Test func malformedResponseFieldsThrowInsteadOfSkippingRows() throws {
        let invalid = [
            #"{"server_cursor":80,"changes":[{}]}"#,
            #"{"server_cursor":80,"changes":"invalid"}"#,
            #"{"digest_cursor":90,"digest_changes":[{}]}"#,
            #"{"server_cursor":"invalid"}"#,
            #"{"conflicts":[{}]}"#,
            #"{"reports":[{}]}"#
        ]
        for json in invalid {
            do {
                _ = try JSONDecoder().decode(DiarySyncResponsePayload.self, from: Data(json.utf8))
                Issue.record("malformed response must fail decoding")
            } catch is DecodingError {}
        }
        // Legacy responses may omit the digest extension fields.
        let legacy = try JSONDecoder().decode(DiarySyncResponsePayload.self, from: Data(#"{"server_cursor":80,"changes":[],"accepted_ids":[]}"#.utf8))
        #expect(legacy.serverCursor == 80)
        #expect(legacy.digestChanges.isEmpty)
        #expect(legacy.digestCursor == 0)
    }

}


extension DiaryDBTests {
    @Test @MainActor func confirmationEffectsWaitForDiaryCommitAndRecoverOnlyNewTransactions() async throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let ledgerURL = url.deletingLastPathComponent().appendingPathComponent("ledger.json")
        let ledger = LedgerStore(storageURL: ledgerURL)
        let db = DiaryDB(databaseURL: url)
        var local = entry()
        let existing = Tx(type: .expense, amountCents: 100, category: "其他", note: "既有候选", merchant: "", platform: "", date: local.createdAt, source: "diary")
        var fresh = existing; fresh.id = UUID(); fresh.amountCents = 200
        try ledger.addBatchDurably([existing])
        local.linkedTxIds = [existing.id, fresh.id]
        let pending = try await db.prepareConfirmation(entry: local, transactions: [existing, fresh], newTransactionIDs: [fresh.id])
        #expect(try ledger.addBatchDurably(pending.transactions) == 1)
        var recent: [UUID] = [], webhooks: [UUID] = [], learned: [UUID] = []
        let publish: ([Tx]) -> Void = { transactions in
            ledger.publishCommittedAdditions(transactions,
                recordRecent: { recent.append($0.id) },
                webhook: { webhooks.append($0.id) },
                learn: { learned.append($0.id) })
        }
        var handle: OpaquePointer?
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "CREATE TRIGGER fail_confirmation_effects BEFORE INSERT ON diary_entries BEGIN SELECT RAISE(ABORT, 'injected'); END;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        do {
            try await DiaryConfirmationCommitter.finish(db: db, entryID: local.id, publish: publish)
            Issue.record("Expected injected diary commit failure")
        } catch {}
        #expect(recent.isEmpty && webhooks.isEmpty && learned.isEmpty)
        #expect(try await db.fetchPendingConfirmations().first?.newTransactionIDs == [fresh.id])
        #expect(sqlite3_open(url.path, &handle) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "DROP TRIGGER fail_confirmation_effects", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let reopened = DiaryDB(databaseURL: url)
        let restored = try #require(try await reopened.fetchPendingConfirmations().first)
        // Recovery finds both ledger rows already durable, but retains which one was originally new.
        #expect(try ledger.addBatchDurably(restored.transactions) == 0)
        try await DiaryConfirmationCommitter.finish(db: reopened, entryID: local.id, publish: publish)
        #expect(recent == [fresh.id])
        #expect(webhooks == [fresh.id])
        #expect(learned == [fresh.id])
        try await DiaryConfirmationCommitter.finish(db: reopened, entryID: local.id, publish: publish)
        #expect(recent.count == 1 && webhooks.count == 1 && learned.count == 1)
        #expect(try await reopened.fetchPendingConfirmations().isEmpty)
    }

    @Test @MainActor func additionEffectsPreserveSourceLearningPolicyWithoutExternalCalls() throws {
        let url = tempDBURL()
        defer { cleanup(url) }
        let ledger = LedgerStore(storageURL: url.deletingLastPathComponent().appendingPathComponent("ledger.json"))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let transactions = ["manual", "chat", "diary", "recurring", "screenshot"].map { source in
            Tx(type: .expense, amountCents: 100, category: "其他", note: "合成记录", merchant: "", platform: "", date: date, source: source)
        }
        var recent: [UUID] = [], webhooks: [UUID] = [], learned: [String] = []
        ledger.publishCommittedAdditions(transactions,
            recordRecent: { recent.append($0.id) }, webhook: { webhooks.append($0.id) }, learn: { learned.append($0.source) })
        #expect(recent == transactions.map(\.id))
        #expect(webhooks == transactions.map(\.id))
        #expect(learned == ["manual", "chat", "diary", "screenshot"])
    }
}
