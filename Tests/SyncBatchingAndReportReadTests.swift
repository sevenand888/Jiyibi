import Foundation
import Testing
@testable import Bookkeeping

@Suite("Sync Batching & Durable Report Reads")
struct SyncBatchingAndReportReadTests {
    @Test func multibyteBacklogChunksUnderByteBudgetAndIsolatesOversized() {
        let largeChinese = String(repeating: "中文测试内容", count: 4000) // ~72 KiB UTF-8
        var entries: [DiarySyncEntryPayload] = []
        for i in 0..<60 {
            let e = DiaryEntry(
                id: UUID(),
                dayKey: "2026-12-20",
                createdAt: Date(),
                updatedAt: Date(),
                text: "\(i)-\(largeChinese)",
                rawText: "",
                source: .text,
                revision: 1,
                syncState: .dirty
            )
            entries.append(DiarySyncEntryPayload(from: e))
        }
        // Oversized single item > 2 MiB budget
        let huge = DiaryEntry(
            id: UUID(),
            dayKey: "2026-12-20",
            createdAt: Date(),
            updatedAt: Date(),
            text: String(repeating: "超", count: 800_000),
            rawText: "",
            source: .text,
            revision: 1,
            syncState: .dirty
        )
        entries.append(DiarySyncEntryPayload(from: huge))

        let plan = DiarySyncBatcher.plan(entries: entries, digests: [], maxPayloadBytes: 2 * 1024 * 1024, maxItems: 50)
        #expect(plan.oversizedEntryIds == [huge.id.uuidString.lowercased()])
        #expect(plan.batches.count >= 3)
        #expect(plan.batches.allSatisfy { $0.estimatedBytes <= 2 * 1024 * 1024 })
        #expect(plan.batches.reduce(0) { $0 + $1.entries.count } == 60)
    }

    @Test func reportReadOutboxPersistsRetriesAndRemovesOnConfirm() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("report-read-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let db = DiaryDB(databaseURL: url)
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        let report = DiaryAnalysisReport(
            id: "rep-1",
            periodStart: "2026-12-13",
            periodEnd: "2026-12-19",
            title: "周报",
            bodyMarkdown: "内容",
            createdAt: now,
            readAt: nil
        )
        try await db.upsertReports([report])
        try await db.markReportReadWithOutbox(id: "rep-1", readAt: now.addingTimeInterval(60), serverScope: "https://example.test/diary")

        let pending1 = try await db.fetchPendingReportReads(serverScope: "https://example.test/diary")
        #expect(pending1.count == 1)
        #expect(pending1[0].reportId == "rep-1")
        #expect(pending1[0].attempts == 0)

        try await db.recordPendingReportReadFailure(serverScope: "https://example.test/diary", reportId: "rep-1", error: "timeout")
        let pending2 = try await db.fetchPendingReportReads(serverScope: "https://example.test/diary")
        #expect(pending2[0].attempts == 1)
        #expect(pending2[0].lastError == "timeout")

        // Remote unread report MUST NOT wipe local read_at
        try await db.upsertReports([report])
        let reports = try await db.fetchReports()
        #expect(reports.first?.readAt != nil)

        try await db.removePendingReportRead(serverScope: "https://example.test/diary", reportId: "rep-1")
        let pending3 = try await db.fetchPendingReportReads(serverScope: "https://example.test/diary")
        #expect(pending3.isEmpty)

        // Sync scope state round-trip
        let scope = SyncScopeStateRecord(
            scopeKey: "https://example.test/diary",
            serverInstanceId: "inst-1",
            recoveryGeneration: 2,
            entriesCursor: 15,
            digestsCursor: 4,
            reportsSeqCursor: 3,
            updatedAtMs: 1_766_200_060_000
        )
        try await db.saveSyncScopeState(scope)
        let loaded = try await db.fetchSyncScopeState(scopeKey: "https://example.test/diary")
        #expect(loaded == scope)
    }
}
