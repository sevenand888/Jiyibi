// Migrated from Tests/diary_main.swift to Swift Testing (P0-1, 2026-12-22).
// Assertions preserved verbatim; failure counter asserted at the end.
import Foundation
import Testing
@testable import Bookkeeping

struct DiaryTests {
    @Test func diaryLogic() {
        // Pure-logic verification suite for Diary modules (fictional data only).
        // Intended to be compiled on macOS alongside:
        //   App/Parser.swift App/DiaryModels.swift App/DiaryExporter.swift Tests/diary_main.swift

        var failures = 0

        func assertTrue(_ cond: @autoclosure () -> Bool, _ name: String) {
            if cond() {
                print("PASS \(name)")
            } else {
                print("FAIL \(name)")
                failures += 1
            }
        }

        func makeShanghaiDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }

        // 1) Logical day key with 04:00 cutoff
        let at0100 = makeShanghaiDate(year: 2026, month: 12, day: 21, hour: 1, minute: 0)
        let at0359 = makeShanghaiDate(year: 2026, month: 12, day: 21, hour: 3, minute: 59)
        let at0400 = makeShanghaiDate(year: 2026, month: 12, day: 21, hour: 4, minute: 0)
        assertTrue(DiaryCalendar.logicalDayKey(for: at0100, cutoffHour: 4) == "2026-12-20", "01:00 belongs to previous day")
        assertTrue(DiaryCalendar.logicalDayKey(for: at0359, cutoffHour: 4) == "2026-12-20", "03:59 belongs to previous day")
        assertTrue(DiaryCalendar.logicalDayKey(for: at0400, cutoffHour: 4) == "2026-12-21", "04:00 belongs to current day")
        assertTrue(DiaryCalendar.calendarDayKey(for: at0100) == "2026-12-21", "real calendarDayKey ignores 04:00 rollover")

        // 2) Local command interception
        assertTrue(DiaryCommandRouter.classify("这句不要存", hasActiveDraft: true) == .discardDraft, "discard draft on '这句不要存'")
        assertTrue(DiaryCommandRouter.classify("别存。", hasActiveDraft: true) == .discardDraft, "discard draft on '别存。'")
        assertTrue(DiaryCommandRouter.classify("删掉刚才那句", hasActiveDraft: false) == .deleteLastConfirmed, "delete last confirmed when no draft")
        assertTrue(DiaryCommandRouter.classify("今天老板让客户别存钱了，聊了很久", hasActiveDraft: true) == .none, "normal sentence containing 别存 is not intercepted")

        // 3) Bill candidate guard: omit empty/zero/low-confidence & strip diary正文 from note
        let rawBills = [
            DiaryAIBillCandidate(type: "支出", amount: 9.9, category: "外卖", merchant: "街角面馆", note: "猪肝面", confidence: "high"),
            DiaryAIBillCandidate(type: "支出", amount: nil, category: "餐饮", merchant: "", note: "没说金额", confidence: "high"),
            DiaryAIBillCandidate(type: "支出", amount: 20.0, category: "餐饮", merchant: "", note: "不确定", confidence: "low"),
            DiaryAIBillCandidate(type: "支出", amount: 12.0, category: "餐饮", merchant: "", note: "今天加班很累顺便吃了碗面", confidence: "high"),
        ]
        let filtered = DiaryDraftGuard.filterBillCandidates(rawBills, diaryText: "今天加班很累顺便吃了碗面")
        assertTrue(filtered.count == 2, "only high-confidence positive amounts survive")
        assertTrue(filtered[0].amountCents == 990 && filtered[0].category == "餐饮", "normalizes 外卖 -> 餐饮 and yuan -> cents")
        assertTrue(filtered[1].note.isEmpty, "diary body never leaks into bill note")

        // 4) Multi-turn revision preserves manually edited diary text & bill candidate
        let existing = DiaryDraft(
            dayKey: "2026-12-20",
            source: .voice,
            rawText: "今天开完会吃了猪肝面花了十九块九",
            diaryText: "我手改过的日记正文。",
            diaryTextManuallyEdited: true,
            summary: "我理解的是……",
            billCandidates: [
                DiaryBillCandidate(type: .expense, amountCents: 990, category: "餐饮", merchant: "面馆", note: "猪肝面", manuallyEdited: true)
            ]
        )
        let aiRevision = DiaryAIUnderstanding(
            diaryText: "AI 想覆盖掉的正文。",
            billCandidates: [DiaryAIBillCandidate(type: "支出", amount: 19.9, category: "餐饮", merchant: "别的店", note: "", confidence: "high")],
            changeNote: "已按补充处理"
        )
        let revised = DiaryDraftGuard.applyRevision(existing: existing, instructionRaw: "把面改成十九块九", ai: aiRevision)
        assertTrue(revised.diaryText == "我手改过的日记正文。", "manual diaryText is protected from AI overwrite")
        assertTrue(revised.billCandidates.first?.amountCents == 990, "manual bill candidate is protected from AI overwrite")
        assertTrue(revised.revisionCount == 1, "revision count increments")
        assertTrue(revised.summary.contains("已保留你手动修改的正文"), "summary explains manual protection")

        // 5) Remote sync merge conflict handling
        let baseEntry = DiaryEntry(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            dayKey: "2026-12-20",
            createdAt: at0400,
            updatedAt: at0400,
            text: "本地未同步修改",
            rawText: "本地原话",
            source: .text,
            revision: 2,
            syncState: .dirty
        )
        var remoteNewer = baseEntry
        remoteNewer.revision = 3
        remoteNewer.text = "服务器较新版本"
        remoteNewer.syncState = .synced
        assertTrue(
            {
                if case .conflict = DiaryDraftGuard.resolveRemoteMerge(local: baseEntry, remote: remoteNewer) { return true }
                return false
            }(),
            "dirty local + newer remote raises conflict instead of silent overwrite"
        )

        // 6) Clean remote update when local is synced
        var cleanLocal = baseEntry
        cleanLocal.syncState = .synced
        assertTrue(DiaryDraftGuard.resolveRemoteMerge(local: cleanLocal, remote: remoteNewer) == .updatedFromRemote, "clean local accepts newer remote")

        // 7) ZIP archive build (ZIPFoundation, P1-2): PK magic + non-empty;
        // full round-trip lives in StatementImportTests.
        let zipData = (try? DiaryZipArchive.build(files: [(path: "a.txt", data: Data("123456789".utf8))])) ?? Data()
        assertTrue(zipData.count > 22 && zipData.prefix(2) == Data([0x50, 0x4B]), "Diary ZIP archive builds with PK header")

        // 8) Photo metadata preserved across multi-turn revision
        let samplePhoto = DiaryPhoto(localFileName: "sample-photo.jpg", createdAt: at0400)
        var draftWithPhoto = existing
        draftWithPhoto.photos = [samplePhoto]
        let revisedWithPhoto = DiaryDraftGuard.applyRevision(existing: draftWithPhoto, instructionRaw: "补个句号", ai: aiRevision)
        assertTrue(revisedWithPhoto.photos.count == 1 && revisedWithPhoto.photos[0].id == samplePhoto.id, "multi-turn revision preserves photos")

        // 9) DiaryEntry contentEquals compares photo OSS metadata
        var eWithPhotoA = baseEntry
        eWithPhotoA.photos = [DiaryPhoto(id: samplePhoto.id, localFileName: "a.jpg", createdAt: at0400)]
        var eWithPhotoB = baseEntry
        eWithPhotoB.photos = [DiaryPhoto(id: samplePhoto.id, localFileName: "", createdAt: at0400)]
        assertTrue(eWithPhotoA.contentEquals(eWithPhotoB), "contentEquals ignores local-only fileName differences")
        eWithPhotoB.photos[0].ossURL = "https://example-bucket.oss-cn-hangzhou.aliyuncs.com/diary/2026/12/21/a.jpg"
        assertTrue(!eWithPhotoA.contentEquals(eWithPhotoB), "contentEquals detects ossURL backfill")

        // 10) Daily digest fingerprint, stale detection, and conflict-safe merge
        let frag1 = DiaryEntry(
            id: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!,
            dayKey: "2026-12-21",
            createdAt: at0400,
            updatedAt: at0400,
            text: "上午去散步了。",
            rawText: "上午去散步了",
            source: .text,
            revision: 1
        )
        let fp1 = DiaryDigestHelper.computeFingerprint(for: [frag1])
        var frag1Edited = frag1
        frag1Edited.text = "上午去公园散步了。"
        frag1Edited.updatedAt = at0400.addingTimeInterval(60)
        frag1Edited.revision = 2
        let fp2 = DiaryDigestHelper.computeFingerprint(for: [frag1Edited])
        assertTrue(!fp1.isEmpty && fp1 != fp2, "digest fingerprint changes when fragment is edited")

        let digest = DiaryDailyDigest(
            logicalDate: "2026-12-21",
            text: "上午去散步了。",
            generatedAt: at0400,
            sourceFragmentIds: [frag1.id],
            sourceFingerprint: fp1,
            editedManually: false,
            updatedAt: at0400,
            revision: 1,
            syncState: .dirty
        )
        assertTrue(DiaryDigestHelper.status(fragments: [frag1], digest: digest, isGenerating: false) == .upToDate(editedManually: false), "digest is upToDate when fingerprint matches")
        assertTrue(DiaryDigestHelper.status(fragments: [frag1Edited], digest: digest, isGenerating: false) == .stale(editedManually: false), "digest becomes stale after fragment edit")

        var remoteDigestNewer = digest
        remoteDigestNewer.revision = 2
        remoteDigestNewer.text = "远端整理稿"
        remoteDigestNewer.syncState = .synced
        assertTrue(
            {
                if case .conflict = DiaryDigestHelper.resolveRemoteDigestMerge(local: digest, remote: remoteDigestNewer) { return true }
                return false
            }(),
            "dirty local digest + newer remote raises conflict"
        )
        var syncedDigest = digest
        syncedDigest.syncState = .synced
        assertTrue(DiaryDigestHelper.resolveRemoteDigestMerge(local: syncedDigest, remote: remoteDigestNewer) == .updatedFromRemote, "clean local digest accepts newer remote")

        assertTrue(DiaryCalendar.previousDayKey(before: "2026-12-21") == "2026-12-20", "previousDayKey computes yesterday correctly")
        #expect(failures == 0)
    }
}
