import Foundation
import Testing
@testable import Bookkeeping

struct DiaryBackdateTests {
    @Test func shiftDatePreservesTimeOfDayInShanghai() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        let original = cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 21, minute: 35, second: 42))!

        let shifted = DiaryCalendar.shiftDate(original, toDayKey: "2026-12-23")
        #expect(shifted != nil)
        guard let shifted else { return }

        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: shifted)
        #expect(comps.year == 2026)
        #expect(comps.month == 12)
        #expect(comps.day == 23)
        #expect(comps.hour == 21)
        #expect(comps.minute == 35)
        #expect(comps.second == 42)
        #expect(DiaryCalendar.calendarDayKey(for: shifted, calendar: cal) == "2026-12-23")
    }

    @Test func shiftDateRejectsInvalidDayKey() {
        #expect(DiaryCalendar.shiftDate(Date(), toDayKey: "bad") == nil)
        #expect(DiaryCalendar.shiftDate(Date(), toDayKey: "2026-12") == nil)
    }

    @Test func dbUpsertPreservesDayMoveAndMetadata() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("diary-backdate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = DiaryDB(databaseURL: dir.appendingPathComponent("diary.sqlite"))
        let txID = UUID()
        let createdAt = DiaryCalendar.shiftDate(Date(), toDayKey: "2026-12-27")!
        let original = DiaryEntry(
            id: UUID(),
            dayKey: "2026-12-27",
            createdAt: createdAt,
            updatedAt: createdAt,
            text: "原本写在昨天",
            rawText: "原本写在昨天",
            source: .text,
            mood: ["平静"],
            topics: ["日常"],
            people: [],
            linkedTxIds: [txID],
            photos: [],
            revision: 1,
            deletedAt: nil,
            syncState: .synced,
            serverSeq: 12
        )
        try await db.upsertEntry(original)

        var moved = original
        moved.dayKey = "2026-12-24"
        moved.createdAt = DiaryCalendar.shiftDate(original.createdAt, toDayKey: "2026-12-24")!
        moved.text = "补改到三天前"
        moved.revision = 2
        moved.updatedAt = Date()
        moved.syncState = .dirty
        try await db.upsertEntry(moved)

        let entries = try await db.fetchActiveEntries()
        #expect(entries.count == 1)
        let saved = entries[0]
        #expect(saved.id == original.id)
        #expect(saved.dayKey == "2026-12-24")
        #expect(saved.text == "补改到三天前")
        #expect(saved.revision == 2)
        #expect(saved.syncState == .dirty)
        #expect(saved.linkedTxIds == [txID])
        #expect(saved.mood == ["平静"])

        let oldDayEntries = try await db.fetchActiveEntries(forDayKey: "2026-12-27")
        let newDayEntries = try await db.fetchActiveEntries(forDayKey: "2026-12-24")
        #expect(oldDayEntries.isEmpty)
        #expect(newDayEntries.count == 1)
    }
}
