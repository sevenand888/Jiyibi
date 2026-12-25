import Foundation

// MARK: - Diary Server Sync Client (independent from ezBookkeeping)

struct DiaryHealthResponse: Codable, Sendable {
    var ok: Bool
    var version: String?
    var protocolVersion: Int?
    var serverInstanceId: String?
    var recoveryGeneration: Int64?
    var capabilities: DiaryServerCapabilities?
    var dataPolicy: DiaryDataPolicy?
    var limits: DiaryServerLimits?
    var paging: DiaryServerPaging?
    var uptimeSec: Int64?
    var entriesCount: Int?
    var reportsCount: Int?
    var spendingDaysCount: Int?
    var deepseekConfigured: Bool?
    var lastAnalyzeAt: Int64?
    var lastAnalyzeStatus: String?
    var lastAnalyzeError: String?
    var nextAnalyzeAt: Int64?
    var lastBackupAt: Int64?

    enum CodingKeys: String, CodingKey {
        case ok
        case version
        case protocolVersion = "protocol_version"
        case serverInstanceId = "server_instance_id"
        case recoveryGeneration = "recovery_generation"
        case capabilities
        case dataPolicy = "data_policy"
        case limits
        case paging
        case uptimeSec = "uptime_sec"
        case entriesCount = "entries_count"
        case reportsCount = "reports_count"
        case spendingDaysCount = "spending_days_count"
        case deepseekConfigured = "deepseek_configured"
        case lastAnalyzeAt = "last_analyze_at"
        case lastAnalyzeStatus = "last_analyze_status"
        case lastAnalyzeError = "last_analyze_error"
        case nextAnalyzeAt = "next_analyze_at"
        case lastBackupAt = "last_backup_at"
    }
}

/// Photo metadata synced with the diary server. Image binaries NEVER touch the diary server.
struct DiarySyncPhotoPayload: Codable, Sendable {
    var id: String
    var createdAt: Int64
    var ossKey: String?
    var ossURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case ossKey = "oss_key"
        case ossURL = "oss_url"
    }

    init(from photo: DiaryPhoto) {
        id = photo.id.uuidString.lowercased()
        createdAt = Int64((photo.createdAt.timeIntervalSince1970 * 1000).rounded())
        let k = photo.ossKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = photo.ossURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        ossKey = (k?.isEmpty == false) ? k : nil
        ossURL = (u?.isEmpty == false) ? u : nil
    }

    func toDiaryPhoto() -> DiaryPhoto? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let k = ossKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = ossURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasURL = (u?.isEmpty == false)
        return DiaryPhoto(
            id: uuid,
            localFileName: "",
            createdAt: Date(timeIntervalSince1970: Double(createdAt) / 1000.0),
            ossKey: (k?.isEmpty == false) ? k : nil,
            ossURL: hasURL ? u : nil,
            uploadState: hasURL ? .uploaded : .localOnly
        )
    }
}

struct DiarySyncEntryPayload: Codable, Sendable {
    var id: String
    var dayKey: String
    var createdAt: Int64
    var updatedAt: Int64
    var text: String
    var rawText: String
    var source: String
    var mood: [String]
    var topics: [String]
    var people: [String]
    var linkedTxIds: [String]
    var photos: [DiarySyncPhotoPayload]
    var revision: Int
    var deletedAt: Int64?
    var serverSeq: Int64?

    enum CodingKeys: String, CodingKey {
        case id
        case dayKey = "day_key"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case text
        case rawText = "raw_text"
        case source
        case mood
        case topics
        case people
        case linkedTxIds = "linked_tx_ids"
        case photos
        case revision
        case deletedAt = "deleted_at"
        case serverSeq = "server_seq"
    }

    init(from entry: DiaryEntry) {
        id = entry.id.uuidString.lowercased()
        dayKey = entry.dayKey
        createdAt = Int64((entry.createdAt.timeIntervalSince1970 * 1000).rounded())
        updatedAt = Int64((entry.updatedAt.timeIntervalSince1970 * 1000).rounded())
        text = entry.text
        rawText = entry.rawText
        source = entry.source.rawValue
        mood = entry.mood
        topics = entry.topics
        people = entry.people
        linkedTxIds = entry.linkedTxIds.map { $0.uuidString.lowercased() }
        photos = entry.photos.map { DiarySyncPhotoPayload(from: $0) }
        revision = entry.revision
        deletedAt = entry.deletedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        serverSeq = entry.serverSeq > 0 ? entry.serverSeq : nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        dayKey = try c.decode(String.self, forKey: .dayKey)
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        text = (try c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        rawText = (try c.decodeIfPresent(String.self, forKey: .rawText)) ?? ""
        source = (try c.decodeIfPresent(String.self, forKey: .source)) ?? "text"
        mood = (try c.decodeIfPresent([String].self, forKey: .mood)) ?? []
        topics = (try c.decodeIfPresent([String].self, forKey: .topics)) ?? []
        people = (try c.decodeIfPresent([String].self, forKey: .people)) ?? []
        linkedTxIds = (try c.decodeIfPresent([String].self, forKey: .linkedTxIds)) ?? []
        photos = (try c.decodeIfPresent([DiarySyncPhotoPayload].self, forKey: .photos)) ?? []
        revision = (try c.decodeIfPresent(Int.self, forKey: .revision)) ?? 1
        deletedAt = try c.decodeIfPresent(Int64.self, forKey: .deletedAt)
        serverSeq = try c.decodeIfPresent(Int64.self, forKey: .serverSeq)
    }

    func toDiaryEntry(syncState: DiarySyncState) -> DiaryEntry? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return DiaryEntry(
            id: uuid,
            dayKey: dayKey,
            createdAt: Date(timeIntervalSince1970: Double(createdAt) / 1000.0),
            updatedAt: Date(timeIntervalSince1970: Double(updatedAt) / 1000.0),
            text: text,
            rawText: rawText,
            source: DiaryEntrySource(rawValue: source) ?? .text,
            mood: mood,
            topics: topics,
            people: people,
            linkedTxIds: linkedTxIds.compactMap { UUID(uuidString: $0) },
            photos: photos.compactMap { $0.toDiaryPhoto() },
            revision: revision,
            deletedAt: deletedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) },
            syncState: syncState,
            serverSeq: serverSeq ?? 0
        )
    }
}

struct DiarySyncReportPayload: Codable, Sendable {
    var id: String
    var periodStart: String
    var periodEnd: String
    var title: String
    var bodyMarkdown: String
    var createdAt: Int64
    var readAt: Int64?

    enum CodingKeys: String, CodingKey {
        case id
        case periodStart = "period_start"
        case periodEnd = "period_end"
        case title
        case bodyMarkdown = "body_markdown"
        case createdAt = "created_at"
        case readAt = "read_at"
    }

    func toReport() -> DiaryAnalysisReport {
        DiaryAnalysisReport(
            id: id,
            periodStart: periodStart,
            periodEnd: periodEnd,
            title: title,
            bodyMarkdown: bodyMarkdown,
            createdAt: Date(timeIntervalSince1970: Double(createdAt) / 1000.0),
            readAt: readAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        )
    }
}

struct DiarySyncConflictPayload: Codable, Sendable {
    var id: String
    var reason: String
    var serverEntry: DiarySyncEntryPayload

    enum CodingKeys: String, CodingKey {
        case id
        case reason
        case serverEntry = "server_entry"
    }
}

struct DiarySyncDigestPayload: Codable, Sendable {
    var logicalDate: String
    var text: String
    var generatedAt: Int64?
    var sourceFragmentIds: [String]
    var sourceFingerprint: String
    var editedManually: Bool
    var updatedAt: Int64
    var revision: Int
    var serverSeq: Int64?

    enum CodingKeys: String, CodingKey {
        case logicalDate = "logical_date"
        case text
        case generatedAt = "generated_at"
        case sourceFragmentIds = "source_fragment_ids"
        case sourceFingerprint = "source_fingerprint"
        case editedManually = "edited_manually"
        case updatedAt = "updated_at"
        case revision
        case serverSeq = "server_seq"
    }

    init(from digest: DiaryDailyDigest) {
        logicalDate = digest.logicalDate
        text = digest.text
        generatedAt = digest.generatedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        sourceFragmentIds = digest.sourceFragmentIds.map { $0.uuidString.lowercased() }
        sourceFingerprint = digest.sourceFingerprint
        editedManually = digest.editedManually
        updatedAt = Int64((digest.updatedAt.timeIntervalSince1970 * 1000).rounded())
        revision = digest.revision
        serverSeq = digest.serverSeq > 0 ? digest.serverSeq : nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        logicalDate = try c.decode(String.self, forKey: .logicalDate)
        text = (try c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        generatedAt = try c.decodeIfPresent(Int64.self, forKey: .generatedAt)
        sourceFragmentIds = (try c.decodeIfPresent([String].self, forKey: .sourceFragmentIds)) ?? []
        sourceFingerprint = (try c.decodeIfPresent(String.self, forKey: .sourceFingerprint)) ?? ""
        editedManually = (try c.decodeIfPresent(Bool.self, forKey: .editedManually)) ?? false
        updatedAt = (try c.decodeIfPresent(Int64.self, forKey: .updatedAt)) ?? 0
        revision = (try c.decodeIfPresent(Int.self, forKey: .revision)) ?? 1
        serverSeq = try c.decodeIfPresent(Int64.self, forKey: .serverSeq)
    }

    func toDigest(syncState: DiarySyncState) -> DiaryDailyDigest {
        DiaryDailyDigest(
            logicalDate: logicalDate,
            text: text,
            generatedAt: generatedAt.map { Date(timeIntervalSince1970: Double($0) / 1000.0) },
            sourceFragmentIds: sourceFragmentIds.compactMap { UUID(uuidString: $0) },
            sourceFingerprint: sourceFingerprint,
            editedManually: editedManually,
            updatedAt: Date(timeIntervalSince1970: Double(updatedAt) / 1000.0),
            revision: revision,
            syncState: syncState,
            serverSeq: serverSeq ?? 0
        )
    }
}

struct DiarySyncDigestConflictPayload: Codable, Sendable {
    var logicalDate: String
    var reason: String
    var serverDigest: DiarySyncDigestPayload

    enum CodingKeys: String, CodingKey {
        case logicalDate = "logical_date"
        case reason
        case serverDigest = "server_digest"
    }
}

struct FinanceTxSyncPayload: Codable, Sendable {
    var id: String
    var dayKey: String
    var txTime: Int64
    var type: String
    var amountCents: Int
    var category: String
    var merchant: String
    var note: String
    var platform: String
    var source: String

    enum CodingKeys: String, CodingKey {
        case id
        case dayKey = "day_key"
        case txTime = "tx_time"
        case type
        case amountCents = "amount_cents"
        case category
        case merchant
        case note
        case platform
        case source
    }
}


// MARK: - iRecorder Work Session Cards ("上班干了啥")

/// One work segment summarized server-side from iRecorder keyboard records.
/// Raw typed text never leaves the server/OSS; only this summary syncs.
struct WorkSessionCardPayload: Codable, Sendable, Identifiable, Equatable {
    var id: String
    var dayKey: String
    var ordinal: Int
    var startAt: Int64 // Unix ms
    var endAt: Int64   // Unix ms
    var mainApps: [String]
    var eventCount: Int
    var typeCount: Int
    var pasteCount: Int
    var summary: String
    var summaryStatus: String
    var status: String // pending | confirmed | dismissed

    enum CodingKeys: String, CodingKey {
        case id
        case dayKey = "day_key"
        case ordinal
        case startAt = "start_at"
        case endAt = "end_at"
        case mainApps = "main_apps"
        case eventCount = "event_count"
        case typeCount = "type_count"
        case pasteCount = "paste_count"
        case summary
        case summaryStatus = "summary_status"
        case status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        dayKey = try c.decode(String.self, forKey: .dayKey)
        ordinal = (try? c.decodeIfPresent(Int.self, forKey: .ordinal)) ?? 0
        startAt = (try? c.decodeIfPresent(Int64.self, forKey: .startAt)) ?? 0
        endAt = (try? c.decodeIfPresent(Int64.self, forKey: .endAt)) ?? 0
        mainApps = (try? c.decodeIfPresent([String].self, forKey: .mainApps)) ?? []
        eventCount = (try? c.decodeIfPresent(Int.self, forKey: .eventCount)) ?? 0
        typeCount = (try? c.decodeIfPresent(Int.self, forKey: .typeCount)) ?? 0
        pasteCount = (try? c.decodeIfPresent(Int.self, forKey: .pasteCount)) ?? 0
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary)) ?? ""
        summaryStatus = (try? c.decodeIfPresent(String.self, forKey: .summaryStatus)) ?? "pending"
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "pending"
    }

    var isDismissed: Bool { status == "dismissed" }
    var hasSummary: Bool { !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

struct XiaoerCandidatePayload: Codable, Sendable {
    var id: String
    var kind: String
    var dayKey: String
    var txId: String?
    var suggestedNote: String?
    var suggestedAmountCents: Int?
    var suggestedCategory: String?
    var suggestedMerchant: String?
    var eventTime: Int64
    var sourceType: String
    var sourceKey: String?
    var evidenceSnippet: String?
    var attributionVerified: Bool
    var attributionWarning: String?
    var status: String

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case dayKey = "day_key"
        case txId = "tx_id"
        case suggestedNote = "suggested_note"
        case suggestedAmountCents = "suggested_amount_cents"
        case suggestedCategory = "suggested_category"
        case suggestedMerchant = "suggested_merchant"
        case eventTime = "event_time"
        case sourceType = "source_type"
        case sourceKey = "source_key"
        case evidenceSnippet = "evidence_snippet"
        case attributionVerified = "attribution_verified"
        case attributionWarning = "attribution_warning"
        case status
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        dayKey = try c.decode(String.self, forKey: .dayKey)
        txId = try? c.decodeIfPresent(String.self, forKey: .txId)
        suggestedNote = try? c.decodeIfPresent(String.self, forKey: .suggestedNote)
        suggestedAmountCents = try? c.decodeIfPresent(Int.self, forKey: .suggestedAmountCents)
        suggestedCategory = try? c.decodeIfPresent(String.self, forKey: .suggestedCategory)
        suggestedMerchant = try? c.decodeIfPresent(String.self, forKey: .suggestedMerchant)
        eventTime = (try? c.decodeIfPresent(Int64.self, forKey: .eventTime)) ?? 0
        sourceType = (try? c.decodeIfPresent(String.self, forKey: .sourceType)) ?? ""
        sourceKey = try? c.decodeIfPresent(String.self, forKey: .sourceKey)
        evidenceSnippet = try? c.decodeIfPresent(String.self, forKey: .evidenceSnippet)
        attributionVerified = (try? c.decodeIfPresent(Bool.self, forKey: .attributionVerified)) ?? false
        attributionWarning = try? c.decodeIfPresent(String.self, forKey: .attributionWarning)
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "pending"
    }
}

struct DiarySyncRequestPayload: Codable, Sendable {
    var cursor: Int64
    var entries: [DiarySyncEntryPayload]
    var dailySpending: [DiaryDailySpendingSummary]?
    var recentTxs: [FinanceTxSyncPayload]?
    var reportsSince: Int64
    var digestCursor: Int64
    var digests: [DiarySyncDigestPayload]

    enum CodingKeys: String, CodingKey {
        case cursor
        case entries
        case dailySpending = "daily_spending"
        case recentTxs = "recent_txs"
        case reportsSince = "reports_since"
        case digestCursor = "digest_cursor"
        case digests
    }
}

struct DiarySyncResponsePayload: Codable, Sendable {
    var serverCursor: Int64
    var serverTime: Int64
    var acceptedIds: [String]
    var conflicts: [DiarySyncConflictPayload]
    var changes: [DiarySyncEntryPayload]
    var reports: [DiarySyncReportPayload]
    var digestCursor: Int64
    var digestAcceptedIds: [String]
    var digestConflicts: [DiarySyncDigestConflictPayload]
    var digestChanges: [DiarySyncDigestPayload]

    enum CodingKeys: String, CodingKey {
        case serverCursor = "server_cursor"
        case serverTime = "server_time"
        case acceptedIds = "accepted_ids"
        case conflicts
        case changes
        case reports
        case digestCursor = "digest_cursor"
        case digestAcceptedIds = "digest_accepted_ids"
        case digestConflicts = "digest_conflicts"
        case digestChanges = "digest_changes"
    }

    init(
        serverCursor: Int64,
        serverTime: Int64,
        acceptedIds: [String],
        conflicts: [DiarySyncConflictPayload],
        changes: [DiarySyncEntryPayload],
        reports: [DiarySyncReportPayload],
        digestCursor: Int64,
        digestAcceptedIds: [String],
        digestConflicts: [DiarySyncDigestConflictPayload],
        digestChanges: [DiarySyncDigestPayload]
    ) {
        self.serverCursor = serverCursor
        self.serverTime = serverTime
        self.acceptedIds = acceptedIds
        self.conflicts = conflicts
        self.changes = changes
        self.reports = reports
        self.digestCursor = digestCursor
        self.digestAcceptedIds = digestAcceptedIds
        self.digestConflicts = digestConflicts
        self.digestChanges = digestChanges
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverCursor = (try c.decodeIfPresent(Int64.self, forKey: .serverCursor)) ?? 0
        serverTime = (try c.decodeIfPresent(Int64.self, forKey: .serverTime)) ?? 0
        acceptedIds = (try c.decodeIfPresent([String].self, forKey: .acceptedIds)) ?? []
        conflicts = (try c.decodeIfPresent([DiarySyncConflictPayload].self, forKey: .conflicts)) ?? []
        changes = (try c.decodeIfPresent([DiarySyncEntryPayload].self, forKey: .changes)) ?? []
        reports = (try c.decodeIfPresent([DiarySyncReportPayload].self, forKey: .reports)) ?? []
        digestCursor = (try c.decodeIfPresent(Int64.self, forKey: .digestCursor)) ?? 0
        digestAcceptedIds = (try c.decodeIfPresent([String].self, forKey: .digestAcceptedIds)) ?? []
        digestConflicts = (try c.decodeIfPresent([DiarySyncDigestConflictPayload].self, forKey: .digestConflicts)) ?? []
        digestChanges = (try c.decodeIfPresent([DiarySyncDigestPayload].self, forKey: .digestChanges)) ?? []
    }
}

enum DiarySyncError: LocalizedError {
    case missingToken
    case invalidURL
    case httpError(Int, String)
    case badResponse
    case contractViolation(String)

    var errorDescription: String? {
        switch self {
        case .missingToken: return "未填写日记服务器令牌"
        case .invalidURL: return "日记服务器地址不正确"
        case .httpError(let code, let msg):
            if code == 401 || code == 403 {
                return "日记服务器令牌无效或无权限 (HTTP \(code))"
            }
            return msg.isEmpty ? "日记同步失败 (HTTP \(code))" : "日记同步失败：\(msg) (HTTP \(code))"
        case .badResponse: return "日记服务器返回格式异常"
        case .contractViolation(let detail): return "日记服务器响应不符合协议约定：\(detail)"
        }
    }
}

enum DiarySyncClient {
    static let defaultServerURL = ""
    static let tokenKeychainKey = "diaryApiToken"

    static func normalizedBaseURL(_ raw: String) -> URL? {
        var trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.lowercased().hasSuffix("/diary"),
           let parsed = URL(string: trimmed),
           parsed.path.isEmpty || parsed.path == "/" {
            trimmed += "/diary"
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    static func endpoint(baseURL: String, path: String, queryItems: [URLQueryItem] = []) -> URL? {
        guard let base = normalizedBaseURL(baseURL) else { return nil }
        let cleanBase = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var comps = URLComponents(string: "\(cleanBase)/\(cleanPath)") else { return nil }
        if !queryItems.isEmpty { comps.queryItems = queryItems }
        return comps.url
    }

    /// Aggregates daily spending totals & category totals ONLY — never sends merchant names or notes.
    static func buildDailySpendingSummaries(txs: [Tx], daysBack: Int = 45, now: Date = Date()) -> [DiaryDailySpendingSummary] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        guard let cutoff = cal.date(byAdding: .day, value: -daysBack, to: cal.startOfDay(for: now)) else {
            return []
        }
        var grouped: [String: DiaryDailySpendingSummary] = [:]
        for tx in txs where tx.date >= cutoff {
            let key = DiaryCalendar.calendarDayKey(for: tx.date)
            var s = grouped[key] ?? DiaryDailySpendingSummary(
                dayKey: key,
                expenseCents: 0,
                incomeCents: 0,
                txCount: 0,
                categoryTotals: [:]
            )
            s.txCount += 1
            if tx.type == .expense {
                s.expenseCents += tx.amountCents
                let cat = normalizedCategory(tx.category, type: tx.type)
                s.categoryTotals[cat, default: 0] += tx.amountCents
            } else {
                s.incomeCents += tx.amountCents
            }
            grouped[key] = s
        }
        return grouped.values.sorted { $0.dayKey < $1.dayKey }
    }

    static func buildRecentTxPayloads(txs: [Tx], daysBack: Int = 45, now: Date = Date()) -> [FinanceTxSyncPayload] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = DiaryCalendar.shanghaiTimeZone
        guard let cutoff = cal.date(byAdding: .day, value: -daysBack, to: cal.startOfDay(for: now)) else {
            return []
        }
        return txs.filter { $0.date >= cutoff }.prefix(500).map { tx in
            FinanceTxSyncPayload(
                id: tx.id.uuidString.lowercased(),
                dayKey: DiaryCalendar.calendarDayKey(for: tx.date),
                txTime: Int64((tx.date.timeIntervalSince1970 * 1000).rounded()),
                type: tx.type.rawValue,
                amountCents: tx.amountCents,
                category: tx.category,
                merchant: tx.merchant,
                note: tx.note,
                platform: tx.platform,
                source: tx.source
            )
        }
    }

    static func sync(
        serverURL: String,
        token: String,
        cursor: Int64,
        reportsSince: Int64,
        unsyncedEntries: [DiaryEntry],
        dailySpending: [DiaryDailySpendingSummary]?,
        recentTxs: [FinanceTxSyncPayload]? = nil,
        digestCursor: Int64 = 0,
        unsyncedDigests: [DiaryDailyDigest] = []
    ) async throws -> DiarySyncResponsePayload {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        guard let url = endpoint(baseURL: serverURL, path: "sync") else { throw DiarySyncError.invalidURL }

        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")

        let payload = DiarySyncRequestPayload(
            cursor: cursor,
            entries: unsyncedEntries.map { DiarySyncEntryPayload(from: $0) },
            dailySpending: dailySpending,
            recentTxs: recentTxs,
            reportsSince: reportsSince,
            digestCursor: digestCursor,
            digests: unsyncedDigests.map { DiarySyncDigestPayload(from: $0) }
        )
        req.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw DiarySyncError.httpError(status, extractError(from: data))
        }
        guard let decoded = try? JSONDecoder().decode(DiarySyncResponsePayload.self, from: data) else {
            throw DiarySyncError.badResponse
        }
        return decoded
    }

    static func health(serverURL: String, token: String) async throws -> DiaryHealthResponse {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        guard let url = endpoint(baseURL: serverURL, path: "health") else { throw DiarySyncError.invalidURL }

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "GET"
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw DiarySyncError.httpError(status, extractError(from: data))
        }
        guard let decoded = try? JSONDecoder().decode(DiaryHealthResponse.self, from: data) else {
            throw DiarySyncError.badResponse
        }
        return decoded
    }

    static func markReportRead(serverURL: String, token: String, reportId: String, readAt: Date) async throws {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        let encodedId = reportId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? reportId
        guard let url = endpoint(baseURL: serverURL, path: "reports/\(encodedId)/read") else {
            throw DiarySyncError.invalidURL
        }

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        let ms = Int64((readAt.timeIntervalSince1970 * 1000).rounded())
        req.httpBody = try JSONSerialization.data(withJSONObject: ["read_at": ms])

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw DiarySyncError.httpError(status, extractError(from: data))
        }
    }

    static func fetchXiaoerCandidates(serverURL: String, token: String) async throws -> [XiaoerCandidatePayload] {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        guard let url = endpoint(baseURL: serverURL, path: "xiaoer/candidates", queryItems: [URLQueryItem(name: "status", value: "pending")]) else {
            throw DiarySyncError.invalidURL
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw DiarySyncError.httpError(status, extractError(from: data))
        }
        struct Resp: Decodable {
            var candidates: [XiaoerCandidatePayload]?
        }
        guard let decoded = try? JSONDecoder().decode(Resp.self, from: data) else {
            throw DiarySyncError.badResponse
        }
        return decoded.candidates ?? []
    }

    static func resolveXiaoerCandidate(serverURL: String, token: String, id: String, action: String) async throws {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        guard let url = endpoint(baseURL: serverURL, path: "xiaoer/candidates/\(encodedId)/resolve") else {
            throw DiarySyncError.invalidURL
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["action": action])
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw DiarySyncError.httpError(status, extractError(from: data))
        }
    }


    static func fetchWorkCards(serverURL: String, token: String) async throws -> [WorkSessionCardPayload] {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw DiarySyncError.missingToken }
        guard let url = endpoint(baseURL: serverURL, path: "irecorder/cards", queryItems: [
            URLQueryItem(name: "status", value: "all"),
            URLQueryItem(name: "limit", value: "500"),
        ]) else {
            throw DiarySyncError.invalidURL
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw DiarySyncError.httpError(status, extractError(from: data))
        }
        struct Resp: Decodable {
            var cards: [WorkSessionCardPayload]?
        }
        guard let decoded = try? JSONDecoder().decode(Resp.self, from: data) else {
            throw DiarySyncError.badResponse
        }
        return decoded.cards ?? []
    }

    private static func extractError(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let msg = obj["error"] as? String { return msg }
            if let msg = obj["message"] as? String { return msg }
        }
        return ""
    }
}
