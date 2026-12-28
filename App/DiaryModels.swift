import Foundation
import CryptoKit

// MARK: - Diary Domain Models

enum DiaryEntrySource: String, Codable, Sendable {
    case voice
    case text
}

enum DiarySyncState: String, Codable, Sendable {
    case localOnly
    case dirty
    case synced
    case conflict
}

/// Photo upload state for optional Aliyun OSS backup.
enum DiaryPhotoUploadState: String, Codable, Sendable {
    case localOnly
    case pending
    case uploading
    case uploaded
    case failed
}

/// Photo metadata attached to a diary entry.
/// Image binaries live ONLY in Application Support/Diary/photos/<localFileName>
/// and (when configured) in the user's Aliyun OSS bucket — never sent to the diary server.
struct DiaryPhoto: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var localFileName: String       // Flat filename inside Application Support/Diary/photos/
    var createdAt: Date
    var ossKey: String?             // e.g. "prefix/2026/12/21/<uuid>.jpg"
    var ossURL: String?             // canonical https://<bucket>.<endpoint>/<ossKey>
    var uploadState: DiaryPhotoUploadState
    var lastUploadError: String?
    var isLocalSlimmed: Bool?       // True after OSS upload confirmed & local original replaced with ~400px thumb

    enum CodingKeys: String, CodingKey {
        case id
        case localFileName = "local_file_name"
        case createdAt = "created_at"
        case ossKey = "oss_key"
        case ossURL = "oss_url"
        case uploadState = "upload_state"
        case lastUploadError = "last_upload_error"
        case isLocalSlimmed = "is_local_slimmed"
    }

    init(
        id: UUID = UUID(),
        localFileName: String,
        createdAt: Date = Date(),
        ossKey: String? = nil,
        ossURL: String? = nil,
        uploadState: DiaryPhotoUploadState = .localOnly,
        lastUploadError: String? = nil,
        isLocalSlimmed: Bool? = nil
    ) {
        self.id = id
        self.localFileName = localFileName
        self.createdAt = createdAt
        self.ossKey = ossKey
        self.ossURL = ossURL
        self.uploadState = uploadState
        self.lastUploadError = lastUploadError
        self.isLocalSlimmed = isLocalSlimmed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        localFileName = (try? c.decode(String.self, forKey: .localFileName)) ?? ""
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
        ossKey = try? c.decodeIfPresent(String.self, forKey: .ossKey)
        ossURL = try? c.decodeIfPresent(String.self, forKey: .ossURL)
        let rawState = (try? c.decode(String.self, forKey: .uploadState)) ?? DiaryPhotoUploadState.localOnly.rawValue
        uploadState = DiaryPhotoUploadState(rawValue: rawState) ?? .localOnly
        lastUploadError = try? c.decodeIfPresent(String.self, forKey: .lastUploadError)
        isLocalSlimmed = try? c.decodeIfPresent(Bool.self, forKey: .isLocalSlimmed)
    }

    var isSlimmed: Bool {
        isLocalSlimmed == true
    }

    var hasRemoteURL: Bool {
        guard let ossURL else { return false }
        return !ossURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var needsOSSUpload: Bool {
        !hasRemoteURL && !localFileName.isEmpty
    }

    func syncMetadataEquals(_ other: DiaryPhoto) -> Bool {
        id == other.id
            && (ossKey ?? "") == (other.ossKey ?? "")
            && (ossURL ?? "") == (other.ossURL ?? "")
            && Int64((createdAt.timeIntervalSince1970 * 1000).rounded())
                == Int64((other.createdAt.timeIntervalSince1970 * 1000).rounded())
    }
}

/// Persisted confirmed diary entry (SQLite table: diary_entries).
/// Drafts are NEVER persisted here until the user explicitly taps "确认保存".
struct DiaryEntry: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var dayKey: String              // Logical day "YYYY-MM-DD" (shifted by rollover hour)
    var createdAt: Date
    var updatedAt: Date
    var text: String                // Confirmed diary body
    var rawText: String             // Original ASR transcript or raw typed text
    var source: DiaryEntrySource
    var mood: [String]
    var topics: [String]
    var people: [String]
    var linkedTxIds: [UUID]         // Weak references to LedgerStore Tx IDs (no diary text stored in Tx)
    var photos: [DiaryPhoto]        // Local photo files + optional OSS metadata
    var revision: Int
    var deletedAt: Date?
    var syncState: DiarySyncState
    var serverSeq: Int64

    var isDeleted: Bool { deletedAt != nil }

    init(
        id: UUID = UUID(),
        dayKey: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        text: String,
        rawText: String,
        source: DiaryEntrySource,
        mood: [String] = [],
        topics: [String] = [],
        people: [String] = [],
        linkedTxIds: [UUID] = [],
        photos: [DiaryPhoto] = [],
        revision: Int = 1,
        deletedAt: Date? = nil,
        syncState: DiarySyncState = .dirty,
        serverSeq: Int64 = 0
    ) {
        self.id = id
        self.dayKey = dayKey
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.text = text
        self.rawText = rawText
        self.source = source
        self.mood = mood
        self.topics = topics
        self.people = people
        self.linkedTxIds = linkedTxIds
        self.photos = photos
        self.revision = revision
        self.deletedAt = deletedAt
        self.syncState = syncState
        self.serverSeq = serverSeq
    }

    func contentEquals(_ other: DiaryEntry) -> Bool {
        let photosEqual: Bool = {
            guard photos.count == other.photos.count else { return false }
            for (a, b) in zip(photos, other.photos) {
                if !a.syncMetadataEquals(b) { return false }
            }
            return true
        }()
        return dayKey == other.dayKey
            && text == other.text
            && rawText == other.rawText
            && source == other.source
            && mood == other.mood
            && topics == other.topics
            && people == other.people
            && linkedTxIds == other.linkedTxIds
            && photosEqual
            && (deletedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
                == other.deletedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) })
    }
}

/// Optional bill candidate shown inside the confirmation card ONLY when an explicit amount was stated.
struct DiaryBillCandidate: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var type: TxType
    var amountCents: Int
    var category: String
    var merchant: String
    var note: String                // Bill-only info (merchant/product/payment), NEVER diary text
    var confidence: String          // "high" | "medium" | "low"
    var isSelected: Bool
    var manuallyEdited: Bool

    init(
        id: UUID = UUID(),
        type: TxType = .expense,
        amountCents: Int,
        category: String = "餐饮",
        merchant: String = "",
        note: String = "",
        confidence: String = "high",
        isSelected: Bool = true,
        manuallyEdited: Bool = false
    ) {
        self.id = id
        self.type = type
        self.amountCents = amountCents
        self.category = category
        self.merchant = merchant
        self.note = note
        self.confidence = confidence
        self.isSelected = isSelected
        self.manuallyEdited = manuallyEdited
    }

    var amountYuan: Double {
        Double(amountCents) / 100.0
    }
}

/// In-memory unconfirmed draft. Never written to SQLite, LedgerStore, or server until confirmed.
struct DiaryDraft: Identifiable, Equatable, Sendable {
    var id: UUID
    var dayKey: String
    var createdAt: Date
    var source: DiaryEntrySource
    var rawText: String             // Accumulated original text(s)
    var diaryText: String           // Editable understood diary text
    var diaryTextManuallyEdited: Bool
    var summary: String             // One-sentence check summary ("我理解的是…" / "已把…改为…")
    var uncertain: [String]         // Unclear words/numbers
    var mood: [String]
    var topics: [String]
    var people: [String]
    var billCandidates: [DiaryBillCandidate]
    var photos: [DiaryPhoto]          // Attached photos preserved across multi-turn revisions
    var revisionCount: Int          // Multi-turn revision counter
    var isLocalFallback: Bool       // True if AI was unavailable and text fell back locally
    var warningMessage: String?     // Non-blocking warning (e.g., ASR fallback / AI offline)
    var pendingAudioPath: String?   // Temp/retry audio file path; always deleted on confirm or discard
    var showBillInHomeQuickMode: Bool

    init(
        id: UUID = UUID(),
        dayKey: String,
        createdAt: Date = Date(),
        source: DiaryEntrySource,
        rawText: String,
        diaryText: String,
        diaryTextManuallyEdited: Bool = false,
        summary: String,
        uncertain: [String] = [],
        mood: [String] = [],
        topics: [String] = [],
        people: [String] = [],
        billCandidates: [DiaryBillCandidate] = [],
        photos: [DiaryPhoto] = [],
        revisionCount: Int = 0,
        isLocalFallback: Bool = false,
        warningMessage: String? = nil,
        pendingAudioPath: String? = nil,
        showBillInHomeQuickMode: Bool = false
    ) {
        self.id = id
        self.dayKey = dayKey
        self.createdAt = createdAt
        self.source = source
        self.rawText = rawText
        self.diaryText = diaryText
        self.diaryTextManuallyEdited = diaryTextManuallyEdited
        self.summary = summary
        self.uncertain = uncertain
        self.mood = mood
        self.topics = topics
        self.people = people
        self.billCandidates = billCandidates
        self.photos = photos
        self.revisionCount = revisionCount
        self.isLocalFallback = isLocalFallback
        self.warningMessage = warningMessage
        self.pendingAudioPath = pendingAudioPath
        self.showBillInHomeQuickMode = showBillInHomeQuickMode
    }
}

/// Failed audio recording retained only in local draft area until user retries or discards.
struct DiaryPendingAudio: Identifiable, Equatable, Sendable {
    var id: UUID
    var fileURL: URL
    var durationSec: TimeInterval
    var createdAt: Date
    var errorMessage: String
    var isRetrying: Bool
    var attachesToActiveDraft: Bool

    init(
        id: UUID = UUID(),
        fileURL: URL,
        durationSec: TimeInterval,
        createdAt: Date = Date(),
        errorMessage: String,
        isRetrying: Bool = false,
        attachesToActiveDraft: Bool = false
    ) {
        self.id = id
        self.fileURL = fileURL
        self.durationSec = durationSec
        self.createdAt = createdAt
        self.errorMessage = errorMessage
        self.isRetrying = isRetrying
        self.attachesToActiveDraft = attachesToActiveDraft
    }
}

/// Weekly analysis report pulled from server (SQLite table: analysis_reports).
struct DiaryAnalysisReport: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var periodStart: String         // "YYYY-MM-DD"
    var periodEnd: String           // "YYYY-MM-DD"
    var title: String
    var bodyMarkdown: String
    var createdAt: Date
    var readAt: Date?

    var isUnread: Bool { readAt == nil }
}

/// Persisted server sync cursor and last sync timestamp (SQLite table: sync_state).
struct DiarySyncStateRecord: Codable, Equatable, Sendable {
    var lastSyncAt: Int64           // Unix epoch ms
    var serverCursor: Int64
    var lastReportsSince: Int64     // Unix epoch ms
    var digestCursor: Int64

    init(
        lastSyncAt: Int64 = 0,
        serverCursor: Int64 = 0,
        lastReportsSince: Int64 = 0,
        digestCursor: Int64 = 0
    ) {
        self.lastSyncAt = lastSyncAt
        self.serverCursor = serverCursor
        self.lastReportsSince = lastReportsSince
        self.digestCursor = digestCursor
    }
}

/// Controls when AI daily digest generation runs automatically.
/// Voice transcription (ASR) and confirmation-card understanding ALWAYS stay immediate.
enum DiaryOrganizeTiming: String, CaseIterable, Identifiable, Codable, Sendable {
    case idle = "idle"
    case realtime = "realtime"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .idle: return "闲时调用"
        case .realtime: return "随时调用"
        }
    }
}

/// Independently stored AI daily digest (SQLite table: daily_digests).
/// Never overwrites raw fragments in diary_entries.
struct DiaryDailyDigest: Identifiable, Codable, Equatable, Sendable {
    var id: String { logicalDate }
    var logicalDate: String         // "YYYY-MM-DD"
    var text: String                // Plain body text organized from fragments
    var generatedAt: Date?          // Timestamp when AI last generated this digest
    var sourceFragmentIds: [UUID]   // Active fragment IDs included when generated
    var sourceFingerprint: String   // Fingerprint of (id, updatedAtMs, revision) for stale detection
    var editedManually: Bool        // When true, auto-organize never overwrites; manual regen confirms
    var updatedAt: Date             // Last modified time (AI generate or manual edit)
    var revision: Int
    var syncState: DiarySyncState
    var serverSeq: Int64

    init(
        logicalDate: String,
        text: String,
        generatedAt: Date? = nil,
        sourceFragmentIds: [UUID] = [],
        sourceFingerprint: String = "",
        editedManually: Bool = false,
        updatedAt: Date = Date(),
        revision: Int = 1,
        syncState: DiarySyncState = .dirty,
        serverSeq: Int64 = 0
    ) {
        self.logicalDate = logicalDate
        self.text = text
        self.generatedAt = generatedAt
        self.sourceFragmentIds = sourceFragmentIds
        self.sourceFingerprint = sourceFingerprint
        self.editedManually = editedManually
        self.updatedAt = updatedAt
        self.revision = revision
        self.syncState = syncState
        self.serverSeq = serverSeq
    }

    func contentEquals(_ other: DiaryDailyDigest) -> Bool {
        let idsA = sourceFragmentIds.map { $0.uuidString.lowercased() }.sorted()
        let idsB = other.sourceFragmentIds.map { $0.uuidString.lowercased() }.sorted()
        let genA = generatedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        let genB = other.generatedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        return logicalDate == other.logicalDate
            && text == other.text
            && genA == genB
            && idsA == idsB
            && sourceFingerprint == other.sourceFingerprint
            && editedManually == other.editedManually
    }
}

enum DiaryDigestStatus: Equatable, Sendable {
    case noTextFragments
    case generating
    case pending
    case stale(editedManually: Bool)
    case upToDate(editedManually: Bool)
}

enum DiaryDigestMergeOutcome: Equatable, Sendable {
    case inserted
    case updatedFromRemote
    case keptLocalNewer
    case conflict(local: DiaryDailyDigest, remote: DiaryDailyDigest)
    case unchanged
}

enum DiaryDigestHelper {
    /// Deterministic fingerprint of active fragments (ID + updatedAtMs + revision) so any add/edit/delete
    /// marks an existing digest as stale without fragile manual flags.
    static func computeFingerprint(for fragments: [DiaryEntry]) -> String {
        let active = fragments.filter { !$0.isDeleted }
        guard !active.isEmpty else { return "" }
        let canonical = active
            .map { entry -> String in
                let ms = Int64((entry.updatedAt.timeIntervalSince1970 * 1000).rounded())
                return "\(entry.id.uuidString.lowercased()):\(ms):\(entry.revision)"
            }
            .sorted()
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return "v1:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func sortedFragmentIds(for fragments: [DiaryEntry]) -> [UUID] {
        fragments
            .filter { !$0.isDeleted }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
            .map(\.id)
    }

    static func hasOrganizableText(in fragments: [DiaryEntry]) -> Bool {
        fragments.contains { !$0.isDeleted && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func totalPhotoCount(in fragments: [DiaryEntry]) -> Int {
        fragments.filter { !$0.isDeleted }.reduce(0) { $0 + $1.photos.count }
    }

    static func status(
        fragments: [DiaryEntry],
        digest: DiaryDailyDigest?,
        isGenerating: Bool
    ) -> DiaryDigestStatus {
        if isGenerating { return .generating }
        let active = fragments.filter { !$0.isDeleted }
        let hasDigestText = !(digest?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if !hasOrganizableText(in: active) {
            if let digest, hasDigestText {
                return .stale(editedManually: digest.editedManually)
            }
            return .noTextFragments
        }
        guard let digest, hasDigestText else {
            return .pending
        }
        let currentFP = computeFingerprint(for: active)
        if digest.sourceFingerprint != currentFP {
            return .stale(editedManually: digest.editedManually)
        }
        return .upToDate(editedManually: digest.editedManually)
    }

    /// Formats chronological raw fragments for clipboard copy (upper section "原稿").
    static func formatRawCopyText(dayKey: String, fragments: [DiaryEntry]) -> String {
        let sorted = fragments
            .filter { !$0.isDeleted }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased()
            }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = DiaryCalendar.shanghaiTimeZone
        fmt.dateFormat = "HH:mm"

        var blocks: [String] = ["\(dayKey) 原稿"]
        for item in sorted {
            let t = fmt.string(from: item.createdAt)
            let body = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var lines: [String] = ["[\(t)]"]
            if !body.isEmpty { lines.append(body) }
            if !item.photos.isEmpty {
                lines.append("（附 \(item.photos.count) 张照片）")
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    /// Conflict-safe merge for daily digests during sync.
    static func resolveRemoteDigestMerge(local: DiaryDailyDigest?, remote: DiaryDailyDigest) -> DiaryDigestMergeOutcome {
        guard let local else { return .inserted }
        if local.syncState == .conflict { return .conflict(local: local, remote: remote) }
        if local.contentEquals(remote) && local.revision == remote.revision {
            return .unchanged
        }
        if remote.revision > local.revision {
            if local.syncState == .dirty || local.syncState == .conflict {
                return .conflict(local: local, remote: remote)
            }
            return .updatedFromRemote
        }
        if remote.revision < local.revision {
            return .keptLocalNewer
        }
        if remote.updatedAt > local.updatedAt {
            if local.syncState == .dirty || local.syncState == .conflict {
                return .conflict(local: local, remote: remote)
            }
            return .updatedFromRemote
        }
        if local.updatedAt > remote.updatedAt {
            return .keptLocalNewer
        }
        if local.contentEquals(remote) {
            return .unchanged
        }
        return .conflict(local: local, remote: remote)
    }
}

/// Aggregated daily spending sent with diary sync (NO transaction notes/merchants).
struct DiaryDailySpendingSummary: Codable, Equatable, Sendable {
    var dayKey: String
    var expenseCents: Int
    var incomeCents: Int
    var txCount: Int
    var categoryTotals: [String: Int]

    enum CodingKeys: String, CodingKey {
        case dayKey = "day_key"
        case expenseCents = "expense_cents"
        case incomeCents = "income_cents"
        case txCount = "tx_count"
        case categoryTotals = "category_totals"
    }
}

/// Outcome of merging a remote diary entry with local state.
enum DiaryMergeOutcome: Equatable, Sendable {
    case inserted
    case updatedFromRemote
    case keptLocalNewer
    case conflict(local: DiaryEntry, remote: DiaryEntry)
    case unchanged
}

// MARK: - Logical Day Key (default 04:00 rollover)

enum DiaryCalendar {
    static let shanghaiTimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current

    static func clampedRolloverHour(_ hour: Int) -> Int {
        min(max(hour, 0), 6)
    }

    /// Computes logical day key "YYYY-MM-DD". At 01:00 with cutoffHour=4, belongs to previous day.
    /// NOTE: Ledger transactions NEVER use this rollover; they keep real payment timestamps.
    static func logicalDayKey(for date: Date, cutoffHour: Int = 4, calendar: Calendar? = nil) -> String {
        var cal = calendar ?? Calendar(identifier: .gregorian)
        if calendar == nil { cal.timeZone = shanghaiTimeZone }
        let cutoff = clampedRolloverHour(cutoffHour)
        let shifted = cal.date(byAdding: .hour, value: -cutoff, to: date) ?? date
        let comps = cal.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }

    /// Computes real calendar day key "YYYY-MM-DD" without rollover (for spending aggregation).
    static func calendarDayKey(for date: Date, calendar: Calendar? = nil) -> String {
        logicalDayKey(for: date, cutoffHour: 0, calendar: calendar)
    }

    static func date(fromDayKey key: String) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTimeZone
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: 12))
    }

    /// Shifts `original`'s calendar date in Asia/Shanghai to `dayKey` while preserving its time of day.
    static func shiftDate(_ original: Date, toDayKey dayKey: String) -> Date? {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTimeZone
        let t = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: original)
        return cal.date(from: DateComponents(
            year: y,
            month: m,
            day: d,
            hour: t.hour ?? 12,
            minute: t.minute ?? 0,
            second: t.second ?? 0,
            nanosecond: t.nanosecond ?? 0
        ))
    }

    static func previousDayKey(before dayKey: String) -> String? {
        guard let d = date(fromDayKey: dayKey) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghaiTimeZone
        guard let prev = cal.date(byAdding: .day, value: -1, to: d) else { return nil }
        return calendarDayKey(for: prev, calendar: cal)
    }

    static func displayTitle(for dayKey: String, todayKey: String) -> String {
        if dayKey == todayKey { return "今天" }
        if let todayDate = date(fromDayKey: todayKey),
           let targetDate = date(fromDayKey: dayKey) {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = shanghaiTimeZone
            if let yesterday = cal.date(byAdding: .day, value: -1, to: todayDate),
               cal.isDate(targetDate, inSameDayAs: yesterday) {
                return "昨天"
            }
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "zh_CN")
            fmt.timeZone = shanghaiTimeZone
            fmt.dateFormat = "M月d日 EEE"
            return fmt.string(from: targetDate)
        }
        return dayKey
    }

    static func monthKey(from dayKey: String) -> String {
        String(dayKey.prefix(7))
    }

    static func monthTitle(year: Int, month: Int) -> String {
        "\(year)年\(month)月"
    }
}

// MARK: - Local Command Interception (runs before network/AI)

enum DiaryLocalCommand: Equatable, Sendable {
    case none
    case discardDraft
    case deleteLastConfirmed
}

enum DiaryCommandRouter {
    /// Deterministic local interception for privacy/discard intents so we never rely on the LLM.
    static func classify(_ rawInput: String, hasActiveDraft: Bool) -> DiaryLocalCommand {
        let normalized = rawInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "。", with: "")
            .replacingOccurrences(of: "，", with: "")
            .replacingOccurrences(of: "！", with: "")
            .replacingOccurrences(of: "!", with: "")
            .replacingOccurrences(of: "？", with: "")
            .replacingOccurrences(of: "?", with: "")
            .replacingOccurrences(of: " ", with: "")

        guard !normalized.isEmpty else { return .none }

        let discardExact: Set<String> = [
            "不要存", "别存", "这句不要存", "这句别存", "刚才那句不要存", "刚才那句别存",
            "这条不要存", "这条别存", "不要记", "别记", "这句别记", "不要记了",
            "丢弃", "不要了", "算了", "算了吧", "取消", "取消吧", "清空草稿", "不保存", "别保存"
        ]
        if discardExact.contains(normalized) {
            return hasActiveDraft ? .discardDraft : .deleteLastConfirmed
        }

        let deleteLastExact: Set<String> = [
            "删掉刚才那句", "删除刚才那句", "删掉上一句", "删除上一句",
            "删掉刚才那条", "删除刚才那条", "撤回刚才那句", "撤回刚才那条",
            "把刚才那句删了", "把刚才那条删了", "把刚才那句删掉", "把刚才那条删掉"
        ]
        if deleteLastExact.contains(normalized) {
            return hasActiveDraft ? .discardDraft : .deleteLastConfirmed
        }

        // Short prefix/contains rules: only intercept whole short utterances so normal diary text
        // like "他让我别存钱了" is never mistakenly dropped.
        if normalized.count <= 14 {
            if normalized.hasPrefix("这句不要存") || normalized.hasPrefix("这句别存")
                || normalized.contains("不要存了") || normalized.contains("别存这句") {
                return hasActiveDraft ? .discardDraft : .deleteLastConfirmed
            }
            if !hasActiveDraft && (normalized.contains("删掉刚才") || normalized.contains("删除刚才") || normalized.contains("撤回刚才")) {
                return .deleteLastConfirmed
            }
        }

        return .none
    }
}

// MARK: - AI Understanding Response & Draft Guard

struct DiaryAIUnderstanding: Codable, Equatable, Sendable {
    var diaryText: String
    var mood: [String]
    var topics: [String]
    var people: [String]
    var billCandidates: [DiaryAIBillCandidate]
    var uncertain: [String]
    var summary: String
    var changeNote: String?

    init(
        diaryText: String,
        mood: [String] = [],
        topics: [String] = [],
        people: [String] = [],
        billCandidates: [DiaryAIBillCandidate] = [],
        uncertain: [String] = [],
        summary: String = "",
        changeNote: String? = nil
    ) {
        self.diaryText = diaryText
        self.mood = mood
        self.topics = topics
        self.people = people
        self.billCandidates = billCandidates
        self.uncertain = uncertain
        self.summary = summary
        self.changeNote = changeNote
    }

    enum CodingKeys: String, CodingKey {
        case diaryText
        case mood
        case topics
        case people
        case billCandidates
        case uncertain
        case summary
        case changeNote
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        diaryText = (try? c.decode(String.self, forKey: .diaryText)) ?? ""
        mood = (try? c.decode([String].self, forKey: .mood)) ?? []
        topics = (try? c.decode([String].self, forKey: .topics)) ?? []
        people = (try? c.decode([String].self, forKey: .people)) ?? []
        billCandidates = (try? c.decode([DiaryAIBillCandidate].self, forKey: .billCandidates)) ?? []
        uncertain = (try? c.decode([String].self, forKey: .uncertain)) ?? []
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        changeNote = try? c.decode(String.self, forKey: .changeNote)
    }
}

struct DiaryAIBillCandidate: Codable, Equatable, Sendable {
    var type: String                // "支出"/"expense" or "收入"/"income"
    var amount: Double?             // Yuan
    var category: String
    var merchant: String
    var note: String
    var confidence: String

    enum CodingKeys: String, CodingKey {
        case type, amount, category, merchant, note, confidence
    }

    init(
        type: String = "expense",
        amount: Double? = nil,
        category: String = "其他",
        merchant: String = "",
        note: String = "",
        confidence: String = "high"
    ) {
        self.type = type
        self.amount = amount
        self.category = category
        self.merchant = merchant
        self.note = note
        self.confidence = confidence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decode(String.self, forKey: .type)) ?? "expense"
        if let d = try? c.decode(Double.self, forKey: .amount) {
            amount = d
        } else if let s = try? c.decode(String.self, forKey: .amount), let d = Double(s) {
            amount = d
        } else {
            amount = nil
        }
        category = (try? c.decode(String.self, forKey: .category)) ?? "其他"
        merchant = (try? c.decode(String.self, forKey: .merchant)) ?? ""
        note = (try? c.decode(String.self, forKey: .note)) ?? ""
        confidence = (try? c.decode(String.self, forKey: .confidence)) ?? "high"
    }
}

enum DiaryDraftGuard {
    /// Strict filter: never keep zero/negative/missing/low-confidence bill candidates.
    static func filterBillCandidates(_ raw: [DiaryAIBillCandidate], diaryText: String) -> [DiaryBillCandidate] {
        var result: [DiaryBillCandidate] = []
        let trimmedDiary = diaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        for item in raw {
            guard let amount = item.amount, amount.isFinite, amount > 0, amount < 1_000_000 else { continue }
            let conf = item.confidence.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if conf == "low" || conf == "uncertain" { continue }
            let cents = Int((amount * 100).rounded())
            guard cents > 0 else { continue }
            let typeRaw = item.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let txType: TxType = (typeRaw == "收入" || typeRaw == "income") ? .income : .expense
            let merchant = item.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
            var note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
            // Guarantee diary正文 never leaks into bill note
            if !trimmedDiary.isEmpty && note == trimmedDiary {
                note = ""
            } else if note.count > 40 {
                note = String(note.prefix(40))
            }
            let cat = normalizedCategory(item.category.trimmingCharacters(in: .whitespacesAndNewlines), type: txType)
            result.append(DiaryBillCandidate(
                type: txType,
                amountCents: cents,
                category: cat.isEmpty ? "其他" : cat,
                merchant: merchant,
                note: note,
                confidence: conf.isEmpty ? "high" : conf,
                isSelected: true,
                manuallyEdited: false
            ))
        }
        return result
    }

    /// Merges a multi-turn AI revision into the existing draft while protecting manually edited fields.
    static func applyRevision(
        existing: DiaryDraft,
        instructionRaw: String,
        ai: DiaryAIUnderstanding
    ) -> DiaryDraft {
        var updated = existing
        updated.revisionCount += 1
        updated.isLocalFallback = false
        updated.warningMessage = nil

        var protectedNotes: [String] = []

        // 1) Diary body protection: if user manually edited diaryText, NEVER overwrite it.
        if existing.diaryTextManuallyEdited {
            let trimmedAI = ai.diaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedAI.isEmpty && trimmedAI != existing.diaryText.trimmingCharacters(in: .whitespacesAndNewlines) {
                protectedNotes.append("已保留你手动修改的正文")
            }
        } else {
            let cleaned = ai.diaryText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                updated.diaryText = cleaned
            }
        }

        // 2) Tags: keep existing if AI returned empty
        if !ai.mood.isEmpty { updated.mood = cleanTags(ai.mood) }
        if !ai.topics.isEmpty { updated.topics = cleanTags(ai.topics) }
        if !ai.people.isEmpty { updated.people = cleanTags(ai.people) }
        updated.uncertain = cleanTags(ai.uncertain)

        // 3) Bill candidates protection: keep manually edited candidates intact;
        //    only replace non-manual candidates with AI's revised candidate list.
        let manualBills = existing.billCandidates.filter { $0.manuallyEdited }
        let aiBills = filterBillCandidates(ai.billCandidates, diaryText: updated.diaryText)
        if manualBills.isEmpty {
            updated.billCandidates = aiBills
        } else {
            var mergedBills = manualBills
            if aiBills.count > manualBills.count {
                // Keep newly added AI items without overwriting manually edited ones
                for candidate in aiBills.dropFirst(manualBills.count) {
                    mergedBills.append(candidate)
                }
            }
            if !aiBills.isEmpty {
                protectedNotes.append("已保留你手动修改的记账项")
            }
            updated.billCandidates = mergedBills
        }

        // 4) Summary explanation (never append revision instruction into rawText or diaryText!)
        let baseSummary = [ai.changeNote, ai.summary]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "已按你的补充更新草稿"
        if protectedNotes.isEmpty {
            updated.summary = baseSummary
        } else {
            updated.summary = "\(baseSummary)（\(protectedNotes.joined(separator: "；"))）"
        }

        _ = instructionRaw
        return updated
    }

    static func cleanTags(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in items {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty, !seen.contains(s) else { continue }
            seen.insert(s)
            out.append(s)
        }
        return Array(out.prefix(8))
    }

    /// Conflict-safe merge used by both client sync and unit tests.
    static func resolveRemoteMerge(local: DiaryEntry?, remote: DiaryEntry) -> DiaryMergeOutcome {
        guard let local else { return .inserted }
        if local.syncState == .conflict { return .conflict(local: local, remote: remote) }
        if local.contentEquals(remote) && local.revision == remote.revision {
            return .unchanged
        }
        if remote.revision > local.revision {
            if local.syncState == .dirty || local.syncState == .conflict || local.syncState == .localOnly {
                return .conflict(local: local, remote: remote)
            }
            return .updatedFromRemote
        }
        if remote.revision < local.revision {
            return .keptLocalNewer
        }
        // Same revision: compare updatedAt
        if remote.updatedAt > local.updatedAt {
            if local.syncState == .dirty || local.syncState == .conflict || local.syncState == .localOnly {
                return .conflict(local: local, remote: remote)
            }
            return .updatedFromRemote
        }
        if local.updatedAt > remote.updatedAt {
            return .keptLocalNewer
        }
        if local.contentEquals(remote) {
            return .unchanged
        }
        return .conflict(local: local, remote: remote)
    }
}

struct DiaryConflictItem: Identifiable, Codable, Equatable, Sendable {
    var id: UUID { local.id }
    var local: DiaryEntry
    var remote: DiaryEntry
    var reason: String
}

struct DiaryDigestConflictItem: Identifiable, Codable, Equatable, Sendable {
    var id: String { local.logicalDate }
    var local: DiaryDailyDigest
    var remote: DiaryDailyDigest
    var reason: String
}

struct DiaryPendingConfirmation: Codable {
    var entry: DiaryEntry
    var transactions: [Tx]
    var newTransactionIDs: [UUID]? = nil

    var committedAdditions: [Tx] {
        let ids = Set(newTransactionIDs ?? [])
        return transactions.filter { ids.contains($0.id) }
    }

    func matches(draft: DiaryDraft) -> Bool {
        let text = draft.diaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = draft.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard entry.dayKey == draft.dayKey, entry.text == text, entry.rawText == raw,
              entry.source == draft.source, entry.mood == draft.mood,
              entry.topics == draft.topics, entry.people == draft.people,
              entry.photos.count == draft.photos.count,
              zip(entry.photos, draft.photos).allSatisfy({ pair in pair.0.syncMetadataEquals(pair.1) }) else { return false }
        let selected = draft.billCandidates.filter { $0.isSelected && $0.amountCents > 0 }
        guard selected.count == transactions.count else { return false }
        return zip(selected, transactions).allSatisfy { candidate, transaction in
            let note = candidate.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeNote = note == text || note == raw ? "" : note
            return candidate.id == transaction.id && candidate.type == transaction.type
                && candidate.amountCents == transaction.amountCents
                && normalizedCategory(candidate.category, type: candidate.type) == transaction.category
                && candidate.merchant.trimmingCharacters(in: .whitespacesAndNewlines) == transaction.merchant
                && safeNote == transaction.note
        }
    }
}

struct DiaryPersistedConflicts: Sendable {
    var entries: [DiaryConflictItem] = []
    var digests: [DiaryDigestConflictItem] = []
}

struct DiarySyncApplicationResult: Sendable {
    var acknowledgedEntries: Int
    var acknowledgedDigests: Int
    var localFilesToDelete: [String]
}

extension DiaryPhoto {
    static func mergeRemote(local: [DiaryPhoto], remote: [DiaryPhoto]) -> [DiaryPhoto] {
        let localById = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return remote.map { rem in
            guard let loc = localById[rem.id] else { return rem }
            var merged = rem
            merged.localFileName = loc.localFileName
            if !merged.hasRemoteURL && loc.hasRemoteURL {
                merged.ossKey = loc.ossKey
                merged.ossURL = loc.ossURL
            }
            if merged.hasRemoteURL {
                merged.uploadState = .uploaded
                merged.lastUploadError = nil
                merged.isLocalSlimmed = loc.isLocalSlimmed
            } else {
                merged.uploadState = loc.uploadState
                merged.lastUploadError = loc.lastUploadError
                merged.isLocalSlimmed = loc.isLocalSlimmed
            }
            return merged
        }
    }

}
