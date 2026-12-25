// Build 26 : verify Xiaoer audio-to-bill candidates stay
// disabled and hidden in PendingReviewStore while keeping normal review items intact.
import Foundation
import Testing
@testable import Bookkeeping

struct XiaoerDisabledTests {
    private func makeTempStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("xiaoer-disabled-tests-\(UUID().uuidString)")
            .appendingPathComponent("pending_reviews.json")
    }

    @Test func disabledFlagIsFalseByDefault() {
        #expect(!PendingReviewStore.xiaoerBillCandidatesEnabled)
    }

    @Test func initPurgesPersistedXiaoerCandidatesAndPreservesRegularItems() throws {
        let url = makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let seeded: [PendingReviewItem] = [
            PendingReviewItem(
                id: "cls:11111111-1111-1111-1111-111111111111",
                kind: .classification,
                dayKey: "2026-12-24",
                eventTime: Date(timeIntervalSince1970: 1_766_534_400),
                amountCents: 2800,
                merchant: "示例面馆",
                suggestedCategory: "餐饮·午餐"
            ),
            PendingReviewItem(
                id: "srv:cand-ctx",
                kind: .xiaoerContextNote,
                dayKey: "2026-12-24",
                eventTime: Date(timeIntervalSince1970: 1_766_534_400),
                suggestedNote: "足迹：示例商圈",
                sourceType: "footprint",
                serverCandidateId: "cand-ctx"
            ),
            PendingReviewItem(
                id: "srv:cand-missed",
                kind: .xiaoerMissedExpense,
                dayKey: "2026-12-24",
                eventTime: Date(timeIntervalSince1970: 1_766_534_400),
                amountCents: 3550,
                suggestedCategory: "宠物",
                sourceType: "xiaoer_transcript_unattributed",
                attributionVerified: false,
                serverCandidateId: "cand-missed"
            ),
        ]
        try JSONEncoder().encode(seeded).write(to: url, options: .atomic)

        let store = PendingReviewStore(storageURL: url)
        #expect(store.totalCount == 1)
        #expect(store.classificationItems.count == 1)
        #expect(store.contextNoteItems.isEmpty)
        #expect(store.missedExpenseItems.isEmpty)
        #expect(store.bannerText == "1 笔待确认分类")

        // Persisted file should also have dropped the stale Xiaoer candidates.
        let reloaded = try JSONDecoder().decode([PendingReviewItem].self, from: Data(contentsOf: url))
        #expect(reloaded.count == 1)
        #expect(reloaded[0].kind == .classification)
    }

    @Test func mergeAndEnqueueIgnoreXiaoerCandidatesWhenDisabled() throws {
        let url = makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = PendingReviewStore(storageURL: url)

        store.enqueue(PendingReviewItem(
            id: "srv:direct",
            kind: .xiaoerMissedExpense,
            dayKey: "2026-12-24",
            eventTime: Date(),
            amountCents: 1990,
            sourceType: "xiaoer_transcript_unattributed",
            attributionVerified: false,
            serverCandidateId: "direct"
        ))
        #expect(store.totalCount == 0)

        let json = """
        [
          {"id":"srv-1","kind":"missed_expense","day_key":"2026-12-24","suggested_amount_cents":1200,"event_time":0,"source_type":"xiaoer_transcript_unattributed","attribution_verified":false,"status":"pending"},
          {"id":"srv-2","kind":"context_note","day_key":"2026-12-24","suggested_note":"足迹：测试店","event_time":0,"source_type":"footprint","attribution_verified":true,"status":"pending"}
        ]
        """
        let payloads = try JSONDecoder().decode([XiaoerCandidatePayload].self, from: Data(json.utf8))
        store.mergeServerCandidates(payloads)

        #expect(store.totalCount == 0)
        #expect(store.contextNoteItems.isEmpty)
        #expect(store.missedExpenseItems.isEmpty)
    }
}
