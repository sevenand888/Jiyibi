import Foundation
import CryptoKit

// MARK: - Protocol Negotiation & Server Capabilities (Package 1)

enum DiaryProtocolMode: Equatable, Sendable {
    case v1
    case v2
}

struct DiaryServerCapabilities: Codable, Equatable, Sendable {
    var purposeConsent: Bool
    var financeWindow: Bool
    var syncPagination: Bool
    var reportSeq: Bool
    var asyncJobs: Bool
    var requestBudget: Bool

    enum CodingKeys: String, CodingKey {
        case purposeConsent = "purpose_consent"
        case financeWindow = "finance_window"
        case syncPagination = "sync_pagination"
        case reportSeq = "report_seq"
        case asyncJobs = "async_jobs"
        case requestBudget = "request_budget"
    }

    init(
        purposeConsent: Bool = false,
        financeWindow: Bool = false,
        syncPagination: Bool = false,
        reportSeq: Bool = false,
        asyncJobs: Bool = false,
        requestBudget: Bool = false
    ) {
        self.purposeConsent = purposeConsent
        self.financeWindow = financeWindow
        self.syncPagination = syncPagination
        self.reportSeq = reportSeq
        self.asyncJobs = asyncJobs
        self.requestBudget = requestBudget
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        purposeConsent = (try c.decodeIfPresent(Bool.self, forKey: .purposeConsent)) ?? false
        financeWindow = (try c.decodeIfPresent(Bool.self, forKey: .financeWindow)) ?? false
        syncPagination = (try c.decodeIfPresent(Bool.self, forKey: .syncPagination)) ?? false
        reportSeq = (try c.decodeIfPresent(Bool.self, forKey: .reportSeq)) ?? false
        asyncJobs = (try c.decodeIfPresent(Bool.self, forKey: .asyncJobs)) ?? false
        requestBudget = (try c.decodeIfPresent(Bool.self, forKey: .requestBudget)) ?? false
    }
}

struct DiaryServerLimits: Codable, Equatable, Sendable {
    var maxBodyBytes: Int
    var maxSnapshotTxs: Int
    var maxSyncPageItems: Int
    var maxSyncPageBytes: Int

    enum CodingKeys: String, CodingKey {
        case maxBodyBytes = "max_body_bytes"
        case maxSnapshotTxs = "max_snapshot_txs"
        case maxSyncPageItems = "max_sync_page_items"
        case maxSyncPageBytes = "max_sync_page_bytes"
    }
}

struct DiaryServerPaging: Codable, Equatable, Sendable {
    var defaultPageItems: Int
    var maxPageItems: Int
    var maxPageBytes: Int

    enum CodingKeys: String, CodingKey {
        case defaultPageItems = "default_page_items"
        case maxPageItems = "max_page_items"
        case maxPageBytes = "max_page_bytes"
    }
}

struct DiaryCapabilityScope: Hashable, Sendable {
    let normalizedURL: String
    let tokenFingerprint: String

    init?(serverURL: String, token: String) {
        guard let url = DiarySyncClient.normalizedBaseURL(serverURL) else { return nil }
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { return nil }
        self.normalizedURL = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let digest = SHA256.hash(data: Data(trimmedToken.utf8))
        self.tokenFingerprint = digest.map { String(format: "%02x", $0) }.joined()
    }
}

struct DiaryCapabilityUpdateResult: Equatable, Sendable {
    let mode: DiaryProtocolMode
    let instanceChanged: Bool
    let generationChanged: Bool
    let previousInstanceId: String?
    let previousGeneration: Int64?
}

/// Caches negotiated server capabilities strictly scoped to (serverURL, tokenFingerprint).
/// Any URL, token, server_instance_id, or recovery_generation change invalidates prior state.
/// Raw tokens are never stored.
final class DiaryCapabilityCache {
    private var entries: [DiaryCapabilityScope: DiaryHealthResponse] = [:]

    func update(health: DiaryHealthResponse, serverURL: String, token: String) -> DiaryCapabilityUpdateResult {
        guard let scope = DiaryCapabilityScope(serverURL: serverURL, token: token) else {
            return DiaryCapabilityUpdateResult(
                mode: .v1,
                instanceChanged: false,
                generationChanged: false,
                previousInstanceId: nil,
                previousGeneration: nil
            )
        }
        let previous = entries[scope]
        let prevInstance = previous?.serverInstanceId
        let prevGen = previous?.recoveryGeneration

        let instanceChanged = (prevInstance != nil && health.serverInstanceId != nil && prevInstance != health.serverInstanceId)
            || (prevInstance != nil && health.serverInstanceId == nil)
        let generationChanged = (prevGen != nil && health.recoveryGeneration != nil && prevGen != health.recoveryGeneration)
            || (prevGen != nil && health.recoveryGeneration == nil)

        entries[scope] = health
        let mode: DiaryProtocolMode = (health.protocolVersion ?? 1) >= 2 ? .v2 : .v1
        return DiaryCapabilityUpdateResult(
            mode: mode,
            instanceChanged: instanceChanged,
            generationChanged: generationChanged,
            previousInstanceId: prevInstance,
            previousGeneration: prevGen
        )
    }

    func health(for serverURL: String, token: String) -> DiaryHealthResponse? {
        guard let scope = DiaryCapabilityScope(serverURL: serverURL, token: token) else { return nil }
        return entries[scope]
    }

    func protocolMode(for serverURL: String, token: String) -> DiaryProtocolMode {
        guard let h = health(for: serverURL, token: token),
              (h.protocolVersion ?? 1) >= 2 else {
            return .v1
        }
        return .v2
    }

    func supports(_ capability: KeyPath<DiaryServerCapabilities, Bool>, serverURL: String, token: String) -> Bool {
        guard let h = health(for: serverURL, token: token),
              (h.protocolVersion ?? 1) >= 2,
              let caps = h.capabilities else {
            return false
        }
        return caps[keyPath: capability]
    }

    func invalidate(serverURL: String, token: String) {
        guard let scope = DiaryCapabilityScope(serverURL: serverURL, token: token) else { return }
        entries.removeValue(forKey: scope)
    }

    func clearAll() {
        entries.removeAll()
    }
}

// MARK: - Strict v2 Sync Response Decoding

struct DiarySyncPageMeta: Codable, Equatable, Sendable {
    var cursor: Int64
    var highWater: Int64
    var nextCursor: Int64
    var hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case cursor
        case highWater = "high_water"
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }

    func validate(label: String) throws {
        guard cursor >= 0, highWater >= 0, nextCursor >= 0 else {
            throw DiarySyncError.contractViolation("\(label) 游标不能为负数")
        }
        guard highWater >= cursor else {
            throw DiarySyncError.contractViolation("\(label) high_water 小于 cursor")
        }
        guard nextCursor >= cursor && nextCursor <= highWater else {
            throw DiarySyncError.contractViolation("\(label) next_cursor 越界")
        }
    }
}

enum DiaryDateValidator {
    private static let pattern = #"^\d{4}-\d{2}-\d{2}$"#

    static func isValidDayKey(_ value: String) -> Bool {
        guard value.range(of: pattern, options: .regularExpression) != nil else { return false }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = parts[0]
        comps.month = parts[1]
        comps.day = parts[2]
        guard let date = cal.date(from: comps) else { return false }
        let roundTrip = cal.dateComponents([.year, .month, .day], from: date)
        return roundTrip.year == parts[0] && roundTrip.month == parts[1] && roundTrip.day == parts[2]
    }
}

/// Strict v2 sync response. Unlike v1, missing/null required fields, negative
/// cursors, out-of-bounds paging state, or invalid day keys fail the entire page.
struct DiarySyncV2ResponsePayload: Codable, Sendable {
    var protocolVersion: Int
    var serverInstanceId: String
    var recoveryGeneration: Int64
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
    var entriesPage: DiarySyncPageMeta?
    var digestsPage: DiarySyncPageMeta?
    var reportsPage: DiarySyncPageMeta?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case serverInstanceId = "server_instance_id"
        case recoveryGeneration = "recovery_generation"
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
        case entriesPage = "entries_page"
        case digestsPage = "digests_page"
        case reportsPage = "reports_page"
    }

    static func decodeStrict(from data: Data) throws -> DiarySyncV2ResponsePayload {
        guard let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DiarySyncError.contractViolation("v2 同步响应不是有效的 JSON 对象")
        }
        let requiredArrays = [
            "accepted_ids", "conflicts", "changes", "reports",
            "digest_accepted_ids", "digest_conflicts", "digest_changes"
        ]
        for key in requiredArrays {
            guard let value = rawObj[key], !(value is NSNull), value is [Any] else {
                throw DiarySyncError.contractViolation("v2 同步响应缺少或 null 数组字段：\(key)")
            }
        }
        let decoded: DiarySyncV2ResponsePayload
        do {
            decoded = try JSONDecoder().decode(DiarySyncV2ResponsePayload.self, from: data)
        } catch {
            throw DiarySyncError.contractViolation("v2 同步响应解码失败：\(error.localizedDescription)")
        }
        guard decoded.protocolVersion >= 2 else {
            throw DiarySyncError.contractViolation("v2 同步响应 protocol_version 非法")
        }
        guard !decoded.serverInstanceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DiarySyncError.contractViolation("v2 同步响应缺少 server_instance_id")
        }
        guard decoded.recoveryGeneration >= 1 else {
            throw DiarySyncError.contractViolation("v2 同步响应 recovery_generation 非法")
        }
        guard decoded.serverCursor >= 0, decoded.digestCursor >= 0, decoded.serverTime > 0 else {
            throw DiarySyncError.contractViolation("v2 同步响应游标或时间戳非法")
        }
        for entry in decoded.changes {
            guard DiaryDateValidator.isValidDayKey(entry.dayKey) else {
                throw DiarySyncError.contractViolation("v2 片段 day_key 非法：\(entry.dayKey)")
            }
        }
        for digest in decoded.digestChanges {
            guard DiaryDateValidator.isValidDayKey(digest.logicalDate) else {
                throw DiarySyncError.contractViolation("v2 整理稿 logical_date 非法：\(digest.logicalDate)")
            }
        }
        for report in decoded.reports {
            guard DiaryDateValidator.isValidDayKey(report.periodStart),
                  DiaryDateValidator.isValidDayKey(report.periodEnd) else {
                throw DiarySyncError.contractViolation("v2 报告日期非法")
            }
        }
        try decoded.entriesPage?.validate(label: "entries_page")
        try decoded.digestsPage?.validate(label: "digests_page")
        try decoded.reportsPage?.validate(label: "reports_page")
        return decoded
    }

    func toLegacyResponse() -> DiarySyncResponsePayload {
        DiarySyncResponsePayload(
            serverCursor: serverCursor,
            serverTime: serverTime,
            acceptedIds: acceptedIds,
            conflicts: conflicts,
            changes: changes,
            reports: reports,
            digestCursor: digestCursor,
            digestAcceptedIds: digestAcceptedIds,
            digestConflicts: digestConflicts,
            digestChanges: digestChanges
        )
    }
}
