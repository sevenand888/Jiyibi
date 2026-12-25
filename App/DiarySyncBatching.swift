import Foundation

// MARK: - Bounded Sync Batching & Oversized Item Isolation (Package 4)

struct DiarySyncBatch: Sendable {
    var entries: [DiarySyncEntryPayload]
    var digests: [DiarySyncDigestPayload]
    var estimatedBytes: Int
}

struct DiarySyncBatchPlan: Sendable {
    var batches: [DiarySyncBatch]
    var oversizedEntryIds: [String]
    var oversizedDigestDates: [String]
}

enum DiarySyncBatcher {
    /// Default 2 MiB UTF-8 payload budget leaves headroom below server's 4 MiB
    /// limit and typical reverse proxy 5 MiB caps for JSON wrapper + headers.
    static let defaultMaxPayloadBytes = 2 * 1024 * 1024
    static let defaultMaxItems = 50

    static func plan(
        entries: [DiarySyncEntryPayload],
        digests: [DiarySyncDigestPayload],
        maxPayloadBytes: Int = defaultMaxPayloadBytes,
        maxItems: Int = defaultMaxItems
    ) -> DiarySyncBatchPlan {
        let encoder = JSONEncoder()
        let byteCap = max(256, maxPayloadBytes)
        let itemCap = max(1, maxItems)

        var batches: [DiarySyncBatch] = []
        var oversizedEntries: [String] = []
        var oversizedDigests: [String] = []

        var curEntries: [DiarySyncEntryPayload] = []
        var curDigests: [DiarySyncDigestPayload] = []
        var curBytes = 256 // envelope overhead allowance

        func flush() {
            if !curEntries.isEmpty || !curDigests.isEmpty {
                batches.append(DiarySyncBatch(entries: curEntries, digests: curDigests, estimatedBytes: curBytes))
                curEntries = []
                curDigests = []
                curBytes = 256
            }
        }

        for entry in entries {
            let size = (try? encoder.encode(entry).count) ?? 0
            if size + 256 > byteCap {
                oversizedEntries.append(entry.id)
                continue
            }
            if !curEntries.isEmpty && (curEntries.count + curDigests.count >= itemCap || curBytes + size > byteCap) {
                flush()
            }
            curEntries.append(entry)
            curBytes += size + 1
        }

        for digest in digests {
            let size = (try? encoder.encode(digest).count) ?? 0
            if size + 256 > byteCap {
                oversizedDigests.append(digest.logicalDate)
                continue
            }
            if (!curEntries.isEmpty || !curDigests.isEmpty) && (curEntries.count + curDigests.count >= itemCap || curBytes + size > byteCap) {
                flush()
            }
            curDigests.append(digest)
            curBytes += size + 1
        }

        flush()
        return DiarySyncBatchPlan(
            batches: batches,
            oversizedEntryIds: oversizedEntries,
            oversizedDigestDates: oversizedDigests
        )
    }
}

struct PendingReportReadRecord: Equatable, Sendable {
    var serverScope: String
    var reportId: String
    var readAtMs: Int64
    var attempts: Int
    var lastError: String
    var createdAtMs: Int64
}

struct SyncScopeStateRecord: Equatable, Sendable {
    var scopeKey: String
    var serverInstanceId: String
    var recoveryGeneration: Int64
    var entriesCursor: Int64
    var digestsCursor: Int64
    var reportsSeqCursor: Int64
    var updatedAtMs: Int64
}
