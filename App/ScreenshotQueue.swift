import Foundation
import BackgroundTasks
import CryptoKit
import Darwin
import Network
import UIKit

// MARK: - Concurrency & Background Task Guards

/// Thread-safe one-shot flag used to ensure BGTask/continuation completion runs strictly once.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func tryFire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

/// Thread-safe wrapper pairing UIApplication.beginBackgroundTask / endBackgroundTask exactly once.
final class BackgroundTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var taskId: UIBackgroundTaskIdentifier = .invalid
    private var endRequested = false

    func store(_ id: UIBackgroundTaskIdentifier) {
        lock.lock()
        if endRequested {
            lock.unlock()
            Self.endOnMain(id)
            return
        }
        taskId = id
        lock.unlock()
    }

    func endOnce() {
        lock.lock()
        if endRequested {
            lock.unlock()
            return
        }
        endRequested = true
        let id = taskId
        taskId = .invalid
        lock.unlock()
        Self.endOnMain(id)
    }

    private static func endOnMain(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(id)
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(id)
            }
        }
    }
}

private final class CurrentJobBox: @unchecked Sendable {
    private let lock = NSLock()
    private var jobId: UUID?

    func set(_ id: UUID) {
        lock.lock()
        jobId = id
        lock.unlock()
    }

    func clear(_ id: UUID) {
        lock.lock()
        if jobId == id { jobId = nil }
        lock.unlock()
    }

    func take() -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        let id = jobId
        jobId = nil
        return id
    }
}

private final class CancelTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Bool, Never>?
    private var cancelled = false

    func store(_ task: Task<Bool, Never>) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = shouldCancel ? nil : task
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }

    func clear() {
        lock.lock()
        task = nil
        lock.unlock()
    }
}

// MARK: - Queue Schema (with legacy PendingScreenshot migration)

/// Legacy build 25 queue entry kept strictly for backwards-compatible migration.
struct PendingScreenshot: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var ocrText: String
    var createdAt: Date = Date()
    var attempts: Int = 0
    var processing: Bool = false
}

enum ScreenshotJobState: String, Codable, Sendable {
    case pending
    case running
    case awaitingConfirmation // Accurate AI image result received; awaiting human confirm (build 28)
    case succeeded
    case needsManual
    case skippedDuplicate
    case abandoned
}

struct ScreenshotJob: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var ocrText: String
    var ocrNormalizedHash: String
    var source: String                      // "intent" | "url_scheme" | "legacy"
    var state: ScreenshotJobState = .pending
    var createdAt: Date = Date()
    var claimedAt: Date? = nil              // Stuck recovery checks claimedAt (NOT createdAt)
    var nextRetryAt: Date = Date()          // Exponential backoff: 1m -> 5m -> 30m
    var attempts: Int = 0
    var maxAttempts: Int = ScreenshotQueue.defaultMaxAttempts
    var aiModeAtEnqueue: String = AIMode.balanced.rawValue
    var providerSnapshot: String? = nil
    var modelSnapshot: String? = nil
    var lastOutcome: String? = nil          // Redacted token (e.g. "timeout", "http_502", "image_not_supported")
    var lastHTTPStatus: Int? = nil
    var lastErrorDomain: String? = nil
    var lastErrorCode: Int? = nil
    var linkedTxId: UUID? = nil             // Layer 2 idempotent transaction ID
    var linkedReviewId: String? = nil       // Linked PendingReviewStore item id
    // Build 28 multimodal image-first fields (optional for backwards-compatible decode).
    var imageFileName: String? = nil        // Sandbox file in PendingScreenshotImages/ (deleted on completion)
    var imageSha256: String? = nil          // SHA-256 of compressed JPEG bytes for dedupe
    var imageBytes: Int? = nil
    var imageMimeType: String? = nil
    var usedOCRFallback: Bool? = nil
    var isImageUnsupported: Bool? = nil
    var requiresHumanConfirm: Bool? = nil   // Legacy field retained when decoding queued jobs.
    var updatedAt: Date = Date()
}

struct ScreenshotQueueCounts: Equatable, Sendable {
    var pending: Int = 0
    var running: Int = 0
    var awaitingConfirmation: Int = 0
    var needsManual: Int = 0
    var succeeded: Int = 0
    var skippedDuplicate: Int = 0
    var abandoned: Int = 0
}

enum ScreenshotEnqueueResult: Equatable, Sendable {
    case enqueued(ScreenshotJob)
    case duplicate(existingId: UUID)
    case storageFailure
}

// MARK: - Persistent Queue Store (injectable for unit tests)

final class ScreenshotQueueStore: @unchecked Sendable {
    let queueURL: URL
    let logURL: URL
    let defaultMaxAttempts: Int
    let staleClaimSeconds: TimeInterval
    let dedupeWindowSeconds: TimeInterval
    let succeededOCRRetentionSeconds: TimeInterval
    let terminalRetentionSeconds: TimeInterval
    let logMaxBytes: Int
    private let lock = NSLock()
    private var storageFailure: String?
    private let reader: (URL) throws -> Data
    private let writer: (Data, URL) throws -> Void

    var persistenceError: String? {
        lock.lock()
        defer { lock.unlock() }
        return storageFailure
    }

    init(
        queueURL: URL,
        logURL: URL,
        defaultMaxAttempts: Int = 5,
        staleClaimSeconds: TimeInterval = 180,
        dedupeWindowSeconds: TimeInterval = 600,
        succeededOCRRetentionSeconds: TimeInterval = 86_400,
        terminalRetentionSeconds: TimeInterval = 72 * 3600,
        logMaxBytes: Int = 16_384,
        reader: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        writer: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        self.reader = reader
        self.writer = writer
        self.queueURL = queueURL
        self.logURL = logURL
        self.defaultMaxAttempts = defaultMaxAttempts
        self.staleClaimSeconds = staleClaimSeconds
        self.dedupeWindowSeconds = dedupeWindowSeconds
        self.succeededOCRRetentionSeconds = succeededOCRRetentionSeconds
        self.terminalRetentionSeconds = terminalRetentionSeconds
        self.logMaxBytes = logMaxBytes
    }

    // MARK: - Normalization & SHA-256 Fingerprint (Layer 1 dedupe)

    static func normalizedTextForHash(_ ocrText: String) -> String {
        let rawLines = ocrText
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var keptLines: [String] = []
        for (idx, line) in rawLines.enumerated() {
            // Strip only leading status-bar noise lines (time, carrier, 5G/4G/WiFi, battery %)
            // so re-capturing the same screen 1 minute later matches the same hash,
            // while payment timestamps deeper in the bill stay intact.
            if idx < 2 && isStatusBarNoiseLine(line) {
                continue
            }
            keptLines.append(line)
        }
        let body = (keptLines.isEmpty ? rawLines : keptLines).joined(separator: "")
        return body
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined()
    }

    private static func isStatusBarNoiseLine(_ line: String) -> Bool {
        if line.contains("¥") || line.contains("￥") || line.contains("元") { return false }
        let tokens = line
            .components(separatedBy: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "·•|")))
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return true }
        let fixedStatusTokens: Set<String> = [
            "5g", "4g", "3g", "2g", "lte", "hd", "vpn", "volte", "wifi", "wi-fi",
            "中国移动", "中国联通", "中国电信", "中国广电", "无服务", "飞行模式", "勿扰", "sos"
        ]
        for rawTok in tokens {
            let tok = rawTok.lowercased()
            if fixedStatusTokens.contains(tok) { continue }
            if tok.range(of: #"^\d{1,2}:\d{2}(?::\d{2})?$"#, options: .regularExpression) != nil { continue }
            if tok.range(of: #"^\d{1,3}%$"#, options: .regularExpression) != nil { continue }
            if tok.range(of: #"^\d{1,3}$"#, options: .regularExpression) != nil { continue }
            if tok == "🔋" || tok == "📶" || tok == "📡" || tok == "🌙" { continue }
            return false
        }
        return true
    }

    static func normalizedHash(_ ocrText: String) -> String {
        let canonical = normalizedTextForHash(ocrText)
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func retryBackoffSeconds(forAttempts attempts: Int) -> TimeInterval {
        switch attempts {
        case ...1: return 60      // 1m
        case 2: return 300        // 5m
        default: return 1800      // 30m
        }
    }

    // MARK: - Redacted Stage Log (16KB ring buffer + OSLog)

    func logEvent(runId: String, stage: String, fields: String = "") {
        let safeRunId = String(runId.prefix(12))
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        let suffix = fields.isEmpty ? "" : " \(fields)"
        let line = "\(f.string(from: Date())) [\(safeRunId)] \(stage)\(suffix)\n"
        AppLog.capture.info("\(line, privacy: .public)")
        lock.lock()
        defer { lock.unlock() }
        let existing = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        let combined = trimToMaxUTF8Bytes(existing + line, maxBytes: logMaxBytes)
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? combined.write(to: logURL, atomically: true, encoding: .utf8)
    }

    func recentLog() -> String {
        lock.lock()
        defer { lock.unlock() }
        let s = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return s.isEmpty ? "暂无记录" : s
    }

    private func trimToMaxUTF8Bytes(_ text: String, maxBytes: Int) -> String {
        let data = Data(text.utf8)
        guard data.count > maxBytes else { return text }
        var lines = text.components(separatedBy: "\n")
        var currentBytes = data.count
        while lines.count > 1 && currentBytes > maxBytes {
            let removed = lines.removeFirst()
            currentBytes -= removed.utf8.count + 1
        }
        let joined = lines.joined(separator: "\n")
        if joined.utf8.count <= maxBytes { return joined }
        // Fallback if a single line exceeded maxBytes
        let tailData = Data(joined.utf8.suffix(maxBytes))
        return String(decoding: tailData, as: UTF8.self)
    }

    // MARK: - Persistence & Legacy Migration

    func loadAll() -> [ScreenshotJob] {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked() ?? []
    }

    private func loadUnlocked() -> [ScreenshotJob]? {
        let data: Data
        do {
            data = try reader(queueURL)
            storageFailure = nil
        } catch {
            if (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileReadNoSuchFileError {
                storageFailure = nil
                return []
            }
            storageFailure = "截图队列读取失败，请解锁设备后重试"
            return nil
        }
        if let jobs = try? JSONDecoder().decode([ScreenshotJob].self, from: data) {
            return jobs
        }
        // Migrate legacy build 25 PendingScreenshot[] format without losing existing items.
        if let legacy = try? JSONDecoder().decode([PendingScreenshot].self, from: data) {
            let now = Date()
            let migrated: [ScreenshotJob] = legacy.map { old in
                ScreenshotJob(
                    id: old.id,
                    ocrText: old.ocrText,
                    ocrNormalizedHash: Self.normalizedHash(old.ocrText),
                    source: "legacy",
                    state: old.attempts >= defaultMaxAttempts ? .needsManual : (old.processing ? .running : .pending),
                    createdAt: old.createdAt,
                    claimedAt: old.processing ? old.createdAt : nil,
                    nextRetryAt: old.createdAt,
                    attempts: old.attempts,
                    maxAttempts: defaultMaxAttempts,
                    aiModeAtEnqueue: AIModeStore.current.rawValue,
                    lastOutcome: old.attempts >= defaultMaxAttempts ? "legacy_exhausted" : nil,
                    updatedAt: now
                )
            }
            return migrated
        }
        storageFailure = "截图队列文件损坏，请恢复原文件后重试"
        return nil
    }

    @discardableResult
    private func saveUnlocked(_ items: [ScreenshotJob]) -> Bool {
        do {
            let data = try JSONEncoder().encode(items)
            try FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writer(data, queueURL)
            storageFailure = nil
            return true
        } catch {
            storageFailure = "截图队列保存失败，请重试；原数据已保留"
            return false
        }
    }

    private func maintenanceUnlocked(_ items: inout [ScreenshotJob], now: Date) {
        // Recover stuck running items strictly by claimedAt (NEVER createdAt).
        for i in items.indices where items[i].state == .running {
            let claimTime = items[i].claimedAt ?? items[i].updatedAt
            if now.timeIntervalSince(claimTime) > staleClaimSeconds {
                items[i].state = .pending
                items[i].claimedAt = nil
                items[i].nextRetryAt = now.addingTimeInterval(Self.retryBackoffSeconds(forAttempts: items[i].attempts))
                items[i].lastOutcome = "stale_recovered"
                items[i].updatedAt = now
            }
        }
        // Scrub OCR text on succeeded items after retention window while keeping hash for dedupe audit.
        for i in items.indices where items[i].state == .succeeded && !items[i].ocrText.isEmpty {
            if now.timeIntervalSince(items[i].updatedAt) > succeededOCRRetentionSeconds {
                items[i].ocrText = ""
            }
        }
        // Prune expired terminal entries (never prune pending / running / awaitingConfirmation / needsManual).
        items.removeAll { job in
            switch job.state {
            case .succeeded, .skippedDuplicate, .abandoned:
                return now.timeIntervalSince(job.updatedAt) > terminalRetentionSeconds
            case .pending, .running, .awaitingConfirmation, .needsManual:
                return false
            }
        }
    }

    // MARK: - Queue Operations

    func findRecentDuplicate(ocrText: String, now: Date = Date()) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard let items = loadUnlocked() else { return nil }
        let hash = Self.normalizedHash(ocrText)
        return findDuplicateUnlocked(hash: hash, in: items, now: now)
    }

    func findRecentDuplicate(imageSha256: String, now: Date = Date()) -> UUID? {
        guard !imageSha256.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let items = loadUnlocked() else { return nil }
        return findImageDuplicateUnlocked(sha256: imageSha256, in: items, now: now)
    }

    private func findDuplicateUnlocked(hash: String, in items: [ScreenshotJob], now: Date) -> UUID? {
        items.first(where: {
            $0.ocrNormalizedHash == hash
                && !$0.ocrNormalizedHash.isEmpty
                && $0.state != .abandoned
                && $0.state != .skippedDuplicate
                && now.timeIntervalSince($0.createdAt) < dedupeWindowSeconds
        })?.id
    }

    private func findImageDuplicateUnlocked(sha256: String, in items: [ScreenshotJob], now: Date) -> UUID? {
        items.first(where: {
            $0.imageSha256 == sha256
                && $0.state != .abandoned
                && $0.state != .skippedDuplicate
                && now.timeIntervalSince($0.createdAt) < dedupeWindowSeconds
        })?.id
    }

    @discardableResult
    func enqueueImage(
        id: UUID = UUID(),
        imageFileName: String?,
        imageSha256: String,
        imageBytes: Int,
        imageMimeType: String,
        ocrText: String = "",
        source: String = "intent",
        initialState: ScreenshotJobState = .pending,
        mode: AIMode = AIModeStore.current,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        lastOutcome: String? = nil,
        usedOCRFallback: Bool = false,
        requiresHumanConfirm: Bool = false,
        maxAttempts: Int? = nil,
        now: Date = Date()
    ) -> ScreenshotEnqueueResult {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return .storageFailure }
        maintenanceUnlocked(&items, now: now)
        if let dupId = findImageDuplicateUnlocked(sha256: imageSha256, in: items, now: now) {
            guard saveUnlocked(items) else { return .storageFailure }
            return .duplicate(existingId: dupId)
        }
        let ocrHash = ocrText.isEmpty ? "" : Self.normalizedHash(ocrText)
        let job = ScreenshotJob(
            id: id,
            ocrText: ocrText,
            ocrNormalizedHash: ocrHash,
            source: source,
            state: initialState,
            createdAt: now,
            claimedAt: nil,
            nextRetryAt: now,
            attempts: 0,
            maxAttempts: maxAttempts ?? defaultMaxAttempts,
            aiModeAtEnqueue: mode.rawValue,
            providerSnapshot: providerSnapshot,
            modelSnapshot: modelSnapshot,
            lastOutcome: lastOutcome,
            imageFileName: imageFileName,
            imageSha256: imageSha256,
            imageBytes: imageBytes,
            imageMimeType: imageMimeType,
            usedOCRFallback: usedOCRFallback,
            requiresHumanConfirm: requiresHumanConfirm,
            updatedAt: now
        )
        items.append(job)
        guard saveUnlocked(items) else { return .storageFailure }
        return .enqueued(job)
    }

    func imageReferencesForCleanup() -> (active: Set<String>, protected: Set<String>)? {
        lock.lock()
        defer { lock.unlock() }
        guard let items = loadUnlocked() else { return nil }
        let active = Set(items.compactMap(\.imageFileName).map(ScreenshotImageStore.sanitizedFileName))
        let protected = Set(items.filter {
            $0.state == .needsManual || $0.state == .awaitingConfirmation || $0.state == .running
                || $0.linkedReviewId != nil
        }.compactMap(\.imageFileName).map(ScreenshotImageStore.sanitizedFileName))
        return (active, protected)
    }

    func activeImageFileNames(now: Date = Date()) -> Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return nil }
        maintenanceUnlocked(&items, now: now)
        guard saveUnlocked(items) else { return nil }
        var names: Set<String> = []
        for item in items where (item.state == .pending || item.state == .running || item.state == .needsManual) {
            if let fileName = item.imageFileName, !fileName.isEmpty {
                names.insert(ScreenshotImageStore.sanitizedFileName(fileName))
            }
        }
        return names
    }

    func protectedImageFileNames() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        guard let items = loadUnlocked() else { return [] }
        return Set(items.filter {
            $0.state == .needsManual || (($0.state == .pending || $0.state == .running) && $0.linkedReviewId != nil)
        }.compactMap { $0.imageFileName }.map { ScreenshotImageStore.sanitizedFileName($0) })
    }

    func hasPendingImageJobs(now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let items = loadUnlocked() else { return false }
        return items.contains {
            $0.state == .pending
                && ($0.imageFileName?.isEmpty == false)
                && $0.nextRetryAt <= now
        }
    }

    func claimNextPendingImageJob(now: Date = Date()) -> ScreenshotJob? {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return nil }
        maintenanceUnlocked(&items, now: now)
        guard let idx = items.firstIndex(where: {
            $0.state == .pending && ($0.imageFileName?.isEmpty == false)
        }) else {
            guard saveUnlocked(items) else { return nil }
            return nil
        }
        items[idx].state = .running
        items[idx].claimedAt = now
        items[idx].attempts += 1
        items[idx].updatedAt = now
        let claimed = items[idx]
        guard saveUnlocked(items) else { return nil }
        return claimed
    }

    func expireMissingOrOldImages(expiredFileNames: Set<String>, now: Date = Date()) -> [ScreenshotJob] {
        guard !expiredFileNames.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return [] }
        var moved: [ScreenshotJob] = []
        for i in items.indices where (items[i].state == .pending || items[i].state == .running) {
            if let fileName = items[i].imageFileName,
               expiredFileNames.contains(ScreenshotImageStore.sanitizedFileName(fileName)) {
                items[i].state = .needsManual
                items[i].claimedAt = nil
                items[i].lastOutcome = "temp_image_expired"
                items[i].updatedAt = now
                moved.append(items[i])
            }
        }
        if !moved.isEmpty { guard saveUnlocked(items) else { return [] } }
        return moved
    }

    @discardableResult
    func enqueue(
        ocrText: String,
        source: String = "intent",
        mode: AIMode = AIModeStore.current,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        lastOutcome: String? = nil,
        lastHTTPStatus: Int? = nil,
        lastErrorDomain: String? = nil,
        lastErrorCode: Int? = nil,
        nextRetryAt: Date? = nil,
        maxAttempts: Int? = nil,
        now: Date = Date()
    ) -> ScreenshotEnqueueResult {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return .storageFailure }
        maintenanceUnlocked(&items, now: now)
        let hash = Self.normalizedHash(ocrText)
        if let dupId = findDuplicateUnlocked(hash: hash, in: items, now: now) {
            guard saveUnlocked(items) else { return .storageFailure }
            return .duplicate(existingId: dupId)
        }
        let job = ScreenshotJob(
            ocrText: ocrText,
            ocrNormalizedHash: hash,
            source: source,
            state: .pending,
            createdAt: now,
            claimedAt: nil,
            nextRetryAt: nextRetryAt ?? now,
            attempts: 0,
            maxAttempts: maxAttempts ?? defaultMaxAttempts,
            aiModeAtEnqueue: mode.rawValue,
            providerSnapshot: providerSnapshot,
            modelSnapshot: modelSnapshot,
            lastOutcome: lastOutcome,
            lastHTTPStatus: lastHTTPStatus,
            lastErrorDomain: lastErrorDomain,
            lastErrorCode: lastErrorCode,
            updatedAt: now
        )
        items.append(job)
        guard saveUnlocked(items) else { return .storageFailure }
        return .enqueued(job)
    }

    /// Atomically claims the next runnable pending item and increments attempts.
    /// Any pending item already at/above maxAttempts moves to `needsManual` (returned in `exhausted`).
    func claimNext(ignoreBackoff: Bool = false, now: Date = Date()) -> (item: ScreenshotJob?, exhausted: [ScreenshotJob]) {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return (nil, []) }
        maintenanceUnlocked(&items, now: now)

        var exhausted: [ScreenshotJob] = []
        for i in items.indices where items[i].state == .pending && items[i].attempts >= items[i].maxAttempts {
            items[i].state = .needsManual
            items[i].claimedAt = nil
            items[i].updatedAt = now
            if items[i].lastOutcome == nil { items[i].lastOutcome = "max_attempts" }
            exhausted.append(items[i])
        }

        guard let idx = items.firstIndex(where: {
            $0.state == .pending && (ignoreBackoff || $0.nextRetryAt <= now)
        }) else {
            guard saveUnlocked(items) else { return (nil, []) }
            return (nil, exhausted)
        }
        items[idx].state = .running
        items[idx].claimedAt = now
        items[idx].attempts += 1
        items[idx].updatedAt = now
        let claimed = items[idx]
        guard saveUnlocked(items) else { return (nil, []) }
        return (claimed, exhausted)
    }

    /// Expires pending saver-mode jobs that waited too long without idle conditions.
    func expireStalePending(olderThan seconds: TimeInterval, outcome: String, now: Date = Date()) -> [ScreenshotJob] {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return [] }
        var moved: [ScreenshotJob] = []
        for i in items.indices where items[i].state == .pending && now.timeIntervalSince(items[i].createdAt) > seconds {
            items[i].state = .needsManual
            items[i].claimedAt = nil
            items[i].lastOutcome = outcome
            items[i].updatedAt = now
            moved.append(items[i])
        }
        if !moved.isEmpty { guard saveUnlocked(items) else { return [] } }
        return moved
    }

    /// Moves all pending items straight to needsManual (e.g. saver mode with no DeepSeek Key).
    func moveAllPendingToNeedsManual(outcome: String, now: Date = Date()) -> [ScreenshotJob] {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return [] }
        var moved: [ScreenshotJob] = []
        for i in items.indices where items[i].state == .pending {
            items[i].state = .needsManual
            items[i].claimedAt = nil
            items[i].lastOutcome = outcome
            items[i].updatedAt = now
            moved.append(items[i])
        }
        if !moved.isEmpty { guard saveUnlocked(items) else { return [] } }
        return moved
    }

    /// Persists the idempotent transaction ID BEFORE calling LedgerStore.add.
    @discardableResult
    func setLinkedTxId(id: UUID, txId: UUID, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].linkedTxId = txId
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    @discardableResult
    func markAwaitingConfirmation(
        id: UUID,
        outcome: String,
        httpStatus: Int? = nil,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        reviewId: String,
        now: Date = Date()
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].state = .awaitingConfirmation
        items[idx].claimedAt = nil
        items[idx].imageFileName = nil
        items[idx].linkedReviewId = reviewId
        items[idx].lastOutcome = outcome
        items[idx].lastHTTPStatus = httpStatus
        if let providerSnapshot { items[idx].providerSnapshot = providerSnapshot }
        if let modelSnapshot { items[idx].modelSnapshot = modelSnapshot }
        items[idx].usedOCRFallback = false
        items[idx].isImageUnsupported = false
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    @discardableResult
    func markSucceeded(id: UUID, txId: UUID, outcome: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].state = .succeeded
        items[idx].claimedAt = nil
        items[idx].imageFileName = nil
        items[idx].linkedTxId = txId
        items[idx].linkedReviewId = nil
        items[idx].lastOutcome = outcome
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    @discardableResult
    func markSkippedDuplicate(id: UUID, txId: UUID?, outcome: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].state = .skippedDuplicate
        items[idx].claimedAt = nil
        items[idx].imageFileName = nil
        items[idx].linkedTxId = txId
        items[idx].linkedReviewId = nil
        items[idx].lastOutcome = outcome
        items[idx].ocrText = ""
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    /// Handles retryable transient errors: returns updated job (now `.pending` with backoff or `.needsManual` when exhausted).
    @discardableResult
    func markRetryableFailure(
        id: UUID,
        outcome: String,
        httpStatus: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        now: Date = Date()
    ) -> ScreenshotJob? {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return nil }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        items[idx].claimedAt = nil
        items[idx].lastOutcome = outcome
        items[idx].lastHTTPStatus = httpStatus
        items[idx].lastErrorDomain = errorDomain
        items[idx].lastErrorCode = errorCode
        if let providerSnapshot { items[idx].providerSnapshot = providerSnapshot }
        if let modelSnapshot { items[idx].modelSnapshot = modelSnapshot }
        items[idx].updatedAt = now
        if items[idx].attempts >= items[idx].maxAttempts {
            items[idx].state = .needsManual
        } else {
            items[idx].state = .pending
            items[idx].nextRetryAt = now.addingTimeInterval(Self.retryBackoffSeconds(forAttempts: items[idx].attempts))
        }
        let updated = items[idx]
        guard saveUnlocked(items) else { return nil }
        return updated
    }

    /// Safely releases a running job when BGTask expires or Swift Task is cancelled (does NOT consume attempts).
    @discardableResult
    func releaseOnCancellation(id: UUID, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }), items[idx].state == .running else { return false }
        items[idx].state = .pending
        items[idx].claimedAt = nil
        items[idx].attempts = max(0, items[idx].attempts - 1)
        items[idx].nextRetryAt = now
        items[idx].lastOutcome = "cancelled"
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    @discardableResult
    func markNeedsManual(
        id: UUID,
        outcome: String,
        httpStatus: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        reviewId: String? = nil,
        ocrText: String? = nil,
        clearImageFileName: Bool = false,
        usedOCRFallback: Bool? = nil,
        isImageUnsupported: Bool? = nil,
        now: Date = Date()
    ) -> ScreenshotJob? {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return nil }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return nil }
        if let reviewId, reviewId.isEmpty { return nil }
        items[idx].state = .needsManual
        items[idx].claimedAt = nil
        items[idx].lastOutcome = outcome
        items[idx].lastHTTPStatus = httpStatus
        items[idx].lastErrorDomain = errorDomain
        items[idx].lastErrorCode = errorCode
        if let providerSnapshot { items[idx].providerSnapshot = providerSnapshot }
        if let modelSnapshot { items[idx].modelSnapshot = modelSnapshot }
        if let reviewId { items[idx].linkedReviewId = reviewId }
        if let ocrText {
            items[idx].ocrText = ocrText
            if items[idx].ocrNormalizedHash.isEmpty && !ocrText.isEmpty {
                items[idx].ocrNormalizedHash = Self.normalizedHash(ocrText)
            }
        }
        if clearImageFileName { items[idx].imageFileName = nil }
        if let usedOCRFallback { items[idx].usedOCRFallback = usedOCRFallback }
        if let isImageUnsupported { items[idx].isImageUnsupported = isImageUnsupported }
        items[idx].updatedAt = now
        let updated = items[idx]
        guard saveUnlocked(items) else { return nil }
        return updated
    }

    @discardableResult
    func setReviewId(id: UUID, reviewId: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        guard !reviewId.isEmpty else { return false }
        items[idx].linkedReviewId = reviewId
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    @discardableResult
    func markAbandoned(id: UUID, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        items[idx].state = .abandoned
        items[idx].claimedAt = nil
        items[idx].imageFileName = nil
        items[idx].updatedAt = now
        return saveUnlocked(items)
    }

    @discardableResult
    func requeueForManualRetry(id: UUID, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return false }
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        guard items[idx].state == .needsManual || items[idx].state == .pending else { return false }
        if items[idx].state == .needsManual {
            items[idx].maxAttempts = max(items[idx].maxAttempts, items[idx].attempts + 3)
        }
        items[idx].state = .pending
        items[idx].claimedAt = nil
        items[idx].nextRetryAt = now
        items[idx].updatedAt = now
        guard saveUnlocked(items) else { return false }
        return true
    }

    @discardableResult
    func requeueAllForManualRetry(now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return 0 }
        var count = 0
        for i in items.indices where items[i].state == .needsManual || items[i].state == .pending {
            if items[i].state == .needsManual {
                items[i].maxAttempts = max(items[i].maxAttempts, items[i].attempts + 3)
            }
            items[i].state = .pending
            items[i].claimedAt = nil
            items[i].nextRetryAt = now
            items[i].updatedAt = now
            count += 1
        }
        if count > 0 { guard saveUnlocked(items) else { return 0 } }
        return count
    }

    func job(id: UUID) -> ScreenshotJob? {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()?.first(where: { $0.id == id })
    }

    func counts(now: Date = Date()) -> ScreenshotQueueCounts {
        lock.lock()
        defer { lock.unlock() }
        guard var items = loadUnlocked() else { return ScreenshotQueueCounts() }
        var dirty = false
        for i in items.indices where items[i].state == .running {
            let claimTime = items[i].claimedAt ?? items[i].updatedAt
            if now.timeIntervalSince(claimTime) > staleClaimSeconds {
                items[i].state = .pending
                items[i].claimedAt = nil
                items[i].nextRetryAt = now.addingTimeInterval(Self.retryBackoffSeconds(forAttempts: items[i].attempts))
                items[i].lastOutcome = "stale_recovered"
                items[i].updatedAt = now
                dirty = true
            }
        }
        if dirty { guard saveUnlocked(items) else { return ScreenshotQueueCounts() } }
        var c = ScreenshotQueueCounts()
        for item in items {
            switch item.state {
            case .pending: c.pending += 1
            case .running: c.running += 1
            case .awaitingConfirmation: c.awaitingConfirmation += 1
            case .needsManual: c.needsManual += 1
            case .succeeded: c.succeeded += 1
            case .skippedDuplicate: c.skippedDuplicate += 1
            case .abandoned: c.abandoned += 1
            }
        }
        return c
    }

    func countSummary(now: Date = Date()) -> String {
        let c = counts(now: now)
        return "pending=\(c.pending) running=\(c.running) confirm=\(c.awaitingConfirmation) manual=\(c.needsManual)"
    }
}

// MARK: - Default Shared Queue Facade

enum ScreenshotQueue {
    static let didChangeNotification = Notification.Name("ScreenshotQueueDidChange")
    static let defaultMaxAttempts = 5
    static let maxAttempts = defaultMaxAttempts

    static func notifyDidChange() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: didChangeNotification, object: nil)
            }
        }
    }

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var queueURL: URL { directory.appendingPathComponent("pending-screenshots.json") }
    static var logURL: URL { directory.appendingPathComponent("intent-log.txt") }

    static let shared: ScreenshotQueueStore = ScreenshotQueueStore(
        queueURL: queueURL,
        logURL: logURL,
        defaultMaxAttempts: defaultMaxAttempts
    )

    static func shortRunId() -> String {
        String(UUID().uuidString.prefix(8)).lowercased()
    }

    static func physFootprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    static func logEvent(runId: String, stage: String, fields: String = "") {
        shared.logEvent(runId: runId, stage: stage, fields: fields)
    }

    static func recentLog() -> String {
        shared.recentLog()
    }

    static func normalizedHash(_ ocrText: String) -> String {
        ScreenshotQueueStore.normalizedHash(ocrText)
    }

    static func counts(now: Date = Date()) -> ScreenshotQueueCounts {
        shared.counts(now: now)
    }

    static var pendingCount: Int {
        shared.counts().pending
    }

    static func findRecentDuplicate(ocrText: String, now: Date = Date()) -> UUID? {
        shared.findRecentDuplicate(ocrText: ocrText, now: now)
    }

    static func findRecentDuplicate(imageSha256: String, now: Date = Date()) -> UUID? {
        shared.findRecentDuplicate(imageSha256: imageSha256, now: now)
    }

    static func activeImageFileNames(now: Date = Date()) -> Set<String>? {
        shared.activeImageFileNames(now: now)
    }

    @discardableResult
    static func enqueue(ocrText: String, now: Date = Date()) -> Bool {
        if case .enqueued = shared.enqueue(ocrText: ocrText, source: "intent", mode: AIModeStore.current, now: now) {
            return true
        }
        return false
    }

    @discardableResult
    static func enqueueDetailed(
        ocrText: String,
        source: String,
        mode: AIMode,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        lastOutcome: String? = nil,
        lastHTTPStatus: Int? = nil,
        lastErrorDomain: String? = nil,
        lastErrorCode: Int? = nil,
        nextRetryAt: Date? = nil,
        now: Date = Date()
    ) -> ScreenshotEnqueueResult {
        shared.enqueue(
            ocrText: ocrText,
            source: source,
            mode: mode,
            providerSnapshot: providerSnapshot,
            modelSnapshot: modelSnapshot,
            lastOutcome: lastOutcome,
            lastHTTPStatus: lastHTTPStatus,
            lastErrorDomain: lastErrorDomain,
            lastErrorCode: lastErrorCode,
            nextRetryAt: nextRetryAt,
            now: now
        )
    }

    @discardableResult
    static func markSucceeded(id: UUID, txId: UUID, outcome: String, now: Date = Date()) -> Bool {
        shared.markSucceeded(id: id, txId: txId, outcome: outcome, now: now)
    }

    @discardableResult
    static func markSkippedDuplicate(id: UUID, txId: UUID?, outcome: String, now: Date = Date()) -> Bool {
        shared.markSkippedDuplicate(id: id, txId: txId, outcome: outcome, now: now)
    }

    @discardableResult
    static func markAbandoned(id: UUID, now: Date = Date()) -> Bool {
        shared.markAbandoned(id: id, now: now)
    }

    static func releaseOnCancellation(id: UUID, now: Date = Date()) {
        shared.releaseOnCancellation(id: id, now: now)
    }

    static func requeueForManualRetry(id: UUID, now: Date = Date()) -> Bool {
        shared.requeueForManualRetry(id: id, now: now)
    }

    static func requeueAllForManualRetry(now: Date = Date()) -> Int {
        shared.requeueAllForManualRetry(now: now)
    }
}

// MARK: - Queue Processor & Capture Pipeline

enum QueueRunTrigger: String, Sendable {
    case intentAsync = "intent_async"
    case foreground
    case bgTask = "bg_task"
    case urlScheme = "url_scheme"
    case manualRetryAll = "manual_retry"
    case pullToRefresh = "pull_refresh"
}

enum RecordTxOutcome: Equatable, Sendable {
    case added(txId: UUID, dialog: String)
    case duplicateSameTxId(txId: UUID, dialog: String)
    case duplicateOtherTx(dialog: String)
    case missingAmount
    case persistenceFailed
}

struct QueueProcessDependencies {
    var queue: ScreenshotQueueStore
    var mode: () -> AIMode
    var isIdleChargingAndWiFi: () async -> Bool
    var hasDeepSeekKey: () -> Bool
    var parse: @Sendable (ScreenshotJob, AIMode, AIProvider?) async -> AIParseResult
    var recordTx: @MainActor (ParsedBill, UUID, Bool) -> RecordTxOutcome
    var enqueueManualReview: @MainActor (ScreenshotJob, ParsedBill, String, String) -> String
    var removeManualReview: @MainActor (UUID) -> Void
    var notify: (String, String, UUID?) -> Void
    var now: () -> Date
    var saverPendingExpirySeconds: TimeInterval = 48 * 3600
    // Build 28 multimodal image-first hooks (optional defaults keep legacy OCR tests intact).
    var parseImage: (@Sendable (ScreenshotJob, Data, String, AIMode, AIProvider?) async -> AIParseResult)? = nil
    var loadImageData: ((String) -> Data?)? = nil
    var deleteImage: ((String?) -> Void)? = nil
    var runOCRFallback: (@Sendable (Data) async -> String)? = nil
    var enqueueParsedConfirm: (@MainActor (ScreenshotJob, ParsedBill, String) -> String)? = nil
    var removeManualReviewDurably: (@MainActor (UUID) -> Bool)? = nil
}

@MainActor
enum ScreenshotQueueProcessor {
    private static var running = false

    /// Dynamic Bundle ID prefix matches Info.plist `org.jiyibi.app.screenshot-queue`
    /// under the fixed Bundle ID and also adapts if both plist entries are rewritten on resign.
    static var bgTaskIdentifier: String {
        let bundleId = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prefix = bundleId.isEmpty ? "org.jiyibi.app" : bundleId
        return "\(prefix).screenshot-queue"
    }

    static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgTaskIdentifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let runId = ScreenshotQueue.shortRunId()
            let once = OnceFlag()
            let currentJobBox = CurrentJobBox()

            let work = Task { @MainActor in
                let ok = await processAll(
                    trigger: .bgTask,
                    runId: runId,
                    onClaimed: { currentJobBox.set($0) },
                    onFinishedJob: { currentJobBox.clear($0) }
                )
                if once.tryFire() {
                    processing.setTaskCompleted(success: ok)
                }
                scheduleBackgroundTask(runId: runId)
            }
            processing.expirationHandler = {
                work.cancel()
                if let runningId = currentJobBox.take() {
                    ScreenshotQueue.releaseOnCancellation(id: runningId)
                    ScreenshotQueue.logEvent(
                        runId: runId,
                        stage: "bg.expire",
                        fields: "job=\(runningId.uuidString.prefix(8).lowercased()) action=requeue_no_penalty"
                    )
                } else {
                    ScreenshotQueue.logEvent(runId: runId, stage: "bg.expire", fields: "job=none")
                }
                if once.tryFire() {
                    processing.setTaskCompleted(success: false)
                }
            }
        }
    }

    static func scheduleBackgroundTask(runId: String = ScreenshotQueue.shortRunId()) {
        let counts = ScreenshotQueue.counts()
        guard counts.pending > 0 else { return }
        let mode = AIModeStore.current
        if mode == .saver && !AIParser.hasDeepSeekAPIKey {
            ScreenshotQueue.logEvent(runId: runId, stage: "bg.skip", fields: "reason=saver_no_ds_key pending=\(counts.pending)")
            return
        }
        let request = BGProcessingTaskRequest(identifier: bgTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = mode.queueBGRequiresExternalPower
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            ScreenshotQueue.logEvent(
                runId: runId,
                stage: "bg.submit",
                fields: "ok=1 mode=\(mode.rawValue) extPower=\(request.requiresExternalPower ? 1 : 0) pending=\(counts.pending)"
            )
        } catch {
            let ns = error as NSError
            ScreenshotQueue.logEvent(
                runId: runId,
                stage: "bg.submit",
                fields: "ok=0 errDomain=\(ns.domain) errCode=\(ns.code) mode=\(mode.rawValue)"
            )
        }
    }

    /// Fire-and-forget protected foreground execution (survives user locking/switching right after launch).
    static func runProtected(trigger: QueueRunTrigger, ignoreBackoff: Bool = false) {
        Task { @MainActor in
            _ = await processAllProtected(trigger: trigger, ignoreBackoff: ignoreBackoff)
        }
    }

    /// Awaitable protected execution wrapping `beginBackgroundTask` / `endBackgroundTask` cleanly.
    @discardableResult
    static func processAllProtected(trigger: QueueRunTrigger, ignoreBackoff: Bool = false) async -> Bool {
        let runId = ScreenshotQueue.shortRunId()
        let bgHolder = BackgroundTaskHolder()
        let cancelBox = CancelTaskBox()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "screenshot-queue-\(trigger.rawValue)") {
            cancelBox.cancel()
            ScreenshotQueue.logEvent(runId: runId, stage: "fg.bg_expire", fields: "trigger=\(trigger.rawValue)")
            bgHolder.endOnce()
        }
        bgHolder.store(taskId)
        let work = Task { @MainActor in
            await processAll(trigger: trigger, runId: runId, ignoreBackoff: ignoreBackoff)
        }
        cancelBox.store(work)
        let ok = await work.value
        cancelBox.clear()
        bgHolder.endOnce()
        return ok
    }

    /// Immediately acquires a background task assertion on MainActor and dispatches
    /// queued multimodal image requests asynchronously without blocking `perform()`.
    static func dispatchImmediately(runId: String = ScreenshotQueue.shortRunId()) {
        let bgHolder = BackgroundTaskHolder()
        let cancelBox = CancelTaskBox()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "screenshot-queue-intent-async") {
            cancelBox.cancel()
            ScreenshotQueue.logEvent(runId: runId, stage: "intent.bg_expire", fields: "trigger=intent_async")
            bgHolder.endOnce()
        }
        bgHolder.store(taskId)
        let work = Task { @MainActor in
            await processAll(trigger: .intentAsync, runId: runId, ignoreBackoff: true)
        }
        cancelBox.store(work)
        Task { @MainActor in
            _ = await work.value
            cancelBox.clear()
            bgHolder.endOnce()
        }
    }

    /// Keeps manual recovery images until the job succeeds or is abandoned.
    static func cleanupExpiredTempImages(now: Date = Date()) {
        guard let references = ScreenshotQueue.shared.imageReferencesForCleanup() else { return }
        let result = ScreenshotImageStore.shared.cleanupExpired(
            referencedActiveFileNames: references.active,
            protectedFileNames: references.protected,
            maxAgeSeconds: ScreenshotImageStore.defaultMaxAgeSeconds,
            now: now,
            deleteExpiredReferencedFiles: false
        )
        let expiredJobs = ScreenshotQueue.shared.expireMissingOrOldImages(
            expiredFileNames: result.expiredFileNames,
            now: now
        )
        for job in expiredJobs {
            let reason = "临时图片已过期清理，请重新截图或手动记账"
            let reviewId = PendingReviewStore.shared.enqueueScreenshotFailure(
                jobId: job.id,
                ocrText: job.ocrText,
                draft: ParsedBill(date: job.createdAt),
                reason: reason,
                lastOutcome: "temp_image_expired",
                isOCRFallback: false,
                isImageUnsupported: false
            )
            if ScreenshotQueue.shared.setReviewId(id: job.id, reviewId: reviewId, now: now) {
                ScreenshotImageStore.shared.delete(fileName: job.imageFileName)
            }
        }
        if result.deletedOrphans > 0 || !result.expiredFileNames.isEmpty {
            ScreenshotQueue.logEvent(
                runId: "cleanup",
                stage: "img.cleanup",
                fields: "orphans=\(result.deletedOrphans) expired=\(result.expiredFileNames.count)"
            )
            ScreenshotQueue.notifyDidChange()
        }
    }

    static func liveDependencies() -> QueueProcessDependencies {
        QueueProcessDependencies(
            queue: ScreenshotQueue.shared,
            mode: { AIModeStore.current },
            isIdleChargingAndWiFi: {
                await currentIdleChargingAndWiFi()
            },
            hasDeepSeekKey: {
                AIParser.hasDeepSeekAPIKey
            },
            parse: { job, mode, providerOverride in
                let fullTimeout = AIParser.timeoutInterval
                return await AIParser.parseOutcome(
                    ocrText: job.ocrText,
                    mode: mode,
                    providerOverride: providerOverride,
                    timeoutCap: fullTimeout,
                    wallClockDeadline: fullTimeout
                )
            },
            recordTx: { parsed, txId, shouldNotify in
                record(parsed: parsed, txId: txId, shouldNotify: shouldNotify)
            },
            enqueueManualReview: { job, draft, reason, lastOutcome in
                PendingReviewStore.shared.enqueueScreenshotFailure(
                    jobId: job.id,
                    ocrText: job.ocrText,
                    draft: draft,
                    reason: reason,
                    lastOutcome: lastOutcome,
                    isOCRFallback: job.usedOCRFallback ?? !job.ocrText.isEmpty,
                    isImageUnsupported: job.isImageUnsupported ?? (lastOutcome == AIParser.imageUnsupportedReasonCode)
                )
            },
            removeManualReview: { jobId in
                PendingReviewStore.shared.removeScreenshotFailure(jobId: jobId)
            },
            notify: { title, body, txId in
                Notifier.send(title: title, body: body, txId: txId)
            },
            now: { Date() },
            parseImage: { job, data, mimeType, mode, providerOverride in
                let fullTimeout = AIParser.timeoutInterval
                return await AIParser.parseImageOutcome(
                    imageData: data,
                    mimeType: mimeType,
                    userText: "",
                    chat: false,
                    mode: mode,
                    providerOverride: providerOverride,
                    timeoutCap: fullTimeout,
                    wallClockDeadline: fullTimeout
                )
            },
            loadImageData: { fileName in
                ScreenshotImageStore.shared.load(fileName: fileName)
            },
            deleteImage: { fileName in
                ScreenshotImageStore.shared.delete(fileName: fileName)
            },
            runOCRFallback: { data in
                guard let ui = UIImage(data: data) else { return "" }
                return await OCR.recognize(ui)
            },
            enqueueParsedConfirm: { job, bill, outcome in
                PendingReviewStore.shared.enqueueScreenshotPendingConfirm(
                    jobId: job.id,
                    bill: bill,
                    lastOutcome: outcome
                )
            },
            removeManualReviewDurably: { jobID in
                PendingReviewStore.shared.removeScreenshotFailure(jobId: jobID)
            }
        )
    }

    /// Checks charging + Wi-Fi accurately even when cold-launched by BGProcessingTask before DiaryStore UI loads.
    private static func currentIdleChargingAndWiFi() async -> Bool {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        let charging = (state == .charging || state == .full)
        guard charging else { return false }
        if DiaryStore.shared.isOnWiFi { return true }
        return await probeWiFiPath()
    }

    private static func probeWiFiPath() async -> Bool {
        await withCheckedContinuation { continuation in
            let once = OnceFlag()
            let monitor = NWPathMonitor()
            let q = DispatchQueue(label: "jiyibi.queue.wifi-probe")
            monitor.pathUpdateHandler = { path in
                let onWiFi = path.status == .satisfied && path.usesInterfaceType(.wifi)
                monitor.cancel()
                if once.tryFire() { continuation.resume(returning: onWiFi) }
            }
            monitor.start(queue: q)
            q.asyncAfter(deadline: .now() + 1.0) {
                monitor.cancel()
                if once.tryFire() { continuation.resume(returning: false) }
            }
        }
    }

    @discardableResult
    static func processAll(
        trigger: QueueRunTrigger = .foreground,
        runId: String = ScreenshotQueue.shortRunId(),
        ignoreBackoff: Bool = false,
        deps: QueueProcessDependencies? = nil,
        onClaimed: ((UUID) -> Void)? = nil,
        onFinishedJob: ((UUID) -> Void)? = nil
    ) async -> Bool {
        guard !running else { return true }
        running = true
        defer { running = false }
        let resolvedDeps = deps ?? liveDependencies()
        return await runQueueLoop(
            trigger: trigger,
            runId: runId,
            ignoreBackoff: ignoreBackoff,
            deps: resolvedDeps,
            onClaimed: onClaimed,
            onFinishedJob: onFinishedJob
        )
    }

    /// Injectable core loop so unit tests can verify all 3 AI modes and queue state transitions with fake clock/parser.
    @discardableResult
    static func runQueueLoop(
        trigger: QueueRunTrigger,
        runId: String = ScreenshotQueue.shortRunId(),
        ignoreBackoff: Bool = false,
        deps: QueueProcessDependencies,
        onClaimed: ((UUID) -> Void)? = nil,
        onFinishedJob: ((UUID) -> Void)? = nil
    ) async -> Bool {
        let mode = deps.mode()
        let nowStart = deps.now()
        let startCounts = deps.queue.counts(now: nowStart)
        guard deps.queue.persistenceError == nil else { return false }
        guard startCounts.pending > 0 || startCounts.running > 0 else {
            return true
        }
        deps.queue.logEvent(
            runId: runId,
            stage: "queue.start",
            fields: "trigger=\(trigger.rawValue) mode=\(mode.rawValue) pending=\(startCounts.pending) running=\(startCounts.running) manual=\(startCounts.needsManual)"
        )

        // Saver mode policy:
        // - Image-backed jobs (build 28): ZERO AI calls; immediately run local OCR fallback,
        //   delete temp image, push into PendingReviewStore for human confirmation (never auto-record).
        // - Legacy OCR-only jobs: preserve existing idle (charging + Wi-Fi) DeepSeek backfill policy.
        var providerOverride: AIProvider? = nil
        if mode == .saver {
            while let imgJob = deps.queue.claimNextPendingImageJob(now: deps.now()) {
                onClaimed?(imgJob.id)
                let fallbackNow = deps.now()
                guard await finalizeImageWithOCRFallback(
                    job: imgJob,
                    reasonCode: "saver_local_fallback",
                    reason: "省钱模式未调用 AI，已用本地 OCR 兜底，请人工确认",
                    notificationTitle: "截图待确认（OCR 兜底）",
                    notificationBody: "省钱模式未调用 AI，已用本地 OCR 兜底，打开待确认队列核对",
                    isImageUnsupported: false,
                    deps: deps,
                    runId: runId,
                    now: fallbackNow
                ) else { return false }
                onFinishedJob?(imgJob.id)
                ScreenshotQueue.notifyDidChange()
            }
            guard deps.queue.persistenceError == nil else { return false }
            let afterImageCounts = deps.queue.counts(now: deps.now())
            guard afterImageCounts.pending > 0 else {
                deps.queue.logEvent(runId: runId, stage: "queue.saver_img_done", fields: deps.queue.countSummary(now: deps.now()))
                return true
            }
            guard deps.hasDeepSeekKey() else {
                let moved = deps.queue.moveAllPendingToNeedsManual(outcome: "saver_no_ds_key", now: nowStart)
                guard deps.queue.persistenceError == nil else { return false }
                for job in moved {
                    let draft = BillParser.parse(job.ocrText, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                    let reviewId = deps.enqueueManualReview(job, draft, "省钱模式未配置 DeepSeek Key，请人工核对或补充 Key", "saver_no_ds_key")
                    guard !reviewId.isEmpty else { return false }
                    deps.queue.setReviewId(id: job.id, reviewId: reviewId, now: nowStart)
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图待确认", "省钱模式未配置 DeepSeek Key，打开待确认队列查看原文", nil)
                }
                deps.queue.logEvent(runId: runId, stage: "queue.saver_no_ds", fields: "moved=\(moved.count)")
                ScreenshotQueue.notifyDidChange()
                return true
            }
            let expired = deps.queue.expireStalePending(olderThan: deps.saverPendingExpirySeconds, outcome: "saver_idle_timeout", now: nowStart)
            guard deps.queue.persistenceError == nil else { return false }
            for job in expired {
                let draft = BillParser.parse(job.ocrText, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                let reviewId = deps.enqueueManualReview(job, draft, "长期未满足充电+Wi-Fi 闲时条件，请人工核对", "saver_idle_timeout")
                guard !reviewId.isEmpty else { return false }
                deps.queue.setReviewId(id: job.id, reviewId: reviewId, now: nowStart)
                guard deps.queue.persistenceError == nil else { return false }
                deps.notify("截图待确认", "截图长期未在充电+Wi-Fi 闲时解析，打开待确认队列查看", nil)
            }
            let idle = await deps.isIdleChargingAndWiFi()
            guard idle else {
                deps.queue.logEvent(runId: runId, stage: "queue.saver_wait_idle", fields: "trigger=\(trigger.rawValue) expired=\(expired.count)")
                return true
            }
            providerOverride = .deepseek
        }

        var hadTransientFailure = false
        while true {
            if Task.isCancelled {
                deps.queue.logEvent(runId: runId, stage: "queue.cancelled", fields: "before_claim=1")
                return false
            }
            let now = deps.now()
            let (claimed, exhausted) = deps.queue.claimNext(ignoreBackoff: ignoreBackoff, now: now)
            guard deps.queue.persistenceError == nil else { return false }
            for job in exhausted {
                if let imgName = job.imageFileName, !imgName.isEmpty {
                    guard await finalizeImageWithOCRFallback(
                        job: job,
                        reasonCode: job.lastOutcome ?? "max_attempts",
                        reason: "多次自动解析未成功（\(friendlyReason(for: job.lastOutcome))），已用本地 OCR 兜底，请人工核对",
                        notificationTitle: "截图记账待确认",
                        notificationBody: "多次解析未成功，已用本地 OCR 兜底，打开待确认队列查看原文",
                        isImageUnsupported: job.isImageUnsupported ?? false,
                        deps: deps,
                        runId: runId,
                        now: now
                    ) else { return false }
                } else {
                    let draft = BillParser.parse(job.ocrText, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
                    let reason = "多次自动解析未成功（\(friendlyReason(for: job.lastOutcome))），请人工核对"
                    let reviewId = deps.enqueueManualReview(job, draft, reason, job.lastOutcome ?? "max_attempts")
                    guard !reviewId.isEmpty else { return false }
                    deps.queue.setReviewId(id: job.id, reviewId: reviewId, now: now)
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图记账待确认", "多次解析未成功，打开待确认队列查看原文", nil)
                }
                deps.queue.logEvent(runId: runId, stage: "queue.exhausted", fields: "job=\(shortId(job.id)) attempts=\(job.attempts) outcome=\(job.lastOutcome ?? "none")")
            }
            guard let item = claimed else { break }
            onClaimed?(item.id)
            defer { onFinishedJob?(item.id) }

            deps.queue.logEvent(
                runId: runId,
                stage: "queue.claim",
                fields: "job=\(shortId(item.id)) attempt=\(item.attempts)/\(item.maxAttempts) mode=\(mode.rawValue) hasImg=\(item.imageFileName != nil ? 1 : 0) override=\(providerOverride?.rawValue ?? "none")"
            )

            // Branch 1: Multimodal image-first job (build 28)
            if let imageFileName = item.imageFileName, !imageFileName.isEmpty,
               let parseImage = deps.parseImage,
               let loadImageData = deps.loadImageData {
                guard let imageData = loadImageData(imageFileName), !imageData.isEmpty else {
                    var missingJob = item
                    missingJob.usedOCRFallback = false
                    let reason = "临时图片已清理或丢失，请重新截图或手动记账"
                    let reviewId = deps.enqueueManualReview(missingJob, ParsedBill(date: item.createdAt), reason, "temp_image_missing")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(
                        id: item.id,
                        outcome: "temp_image_missing",
                        reviewId: reviewId,
                        clearImageFileName: false,
                        usedOCRFallback: false,
                        now: deps.now()
                    ) != nil else { return false }
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图记账待确认", reason, nil)
                    deps.queue.logEvent(runId: runId, stage: "img.missing", fields: "job=\(shortId(item.id))")
                    continue
                }

                let mimeType = item.imageMimeType ?? ScreenshotImageStore.mimeType(for: imageData)
                let result = await parseImage(item, imageData, mimeType, mode, providerOverride)
                let doneNow = deps.now()

                if Task.isCancelled {
                    deps.queue.releaseOnCancellation(id: item.id, now: doneNow)
                    deps.queue.logEvent(runId: runId, stage: "queue.cancelled", fields: "job=\(shortId(item.id)) action=requeue_keep_img")
                    return false
                }

                let kcField = result.keychainStatus.map(String.init) ?? "ok"
                deps.queue.logEvent(
                    runId: runId,
                    stage: "ai.img.done",
                    fields: "job=\(shortId(item.id)) outcome=\(result.outcome.rawValue) reason=\(result.reasonCode) http=\(result.httpStatus ?? 0) errDomain=\(result.errorDomain ?? "none") errCode=\(result.errorCode ?? 0) kc=\(kcField) tMs=\(result.aiDurationMs)"
                )

                switch result.outcome {
                case .userRuleHit, .aiSuccess:
                    guard let cents = result.bill.amountCents, cents > 0 else {
                        guard await finalizeImageWithOCRFallback(
                            job: item,
                            imageData: imageData,
                            reasonCode: "no_amount",
                            reason: "AI 未解析出金额，已用本地 OCR 兜底，请人工核对",
                            notificationTitle: "截图记账待确认",
                            notificationBody: "AI 未解析出金额，已用本地 OCR 兜底，打开待确认队列查看原文",
                            isImageUnsupported: false,
                            deps: deps,
                            runId: runId,
                            httpStatus: result.httpStatus,
                            providerSnapshot: result.provider?.rawValue,
                            modelSnapshot: result.model,
                            now: doneNow
                        ) else { return false }
                        continue
                    }
                    let txId = item.linkedTxId ?? item.id
                    guard deps.queue.setLinkedTxId(id: item.id, txId: txId, now: doneNow) else { return false }
                    let rec = deps.recordTx(result.bill, txId, false)
                    switch rec {
                    case .added(let savedId, _), .duplicateSameTxId(let savedId, _):
                        guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                        guard deps.queue.markSucceeded(id: item.id, txId: savedId, outcome: result.outcome.rawValue, now: doneNow) else { return false }
                        if case .added(_, let dialog) = rec { deps.notify("已记账", dialog, savedId) }
                        deps.deleteImage?(imageFileName)
                    case .duplicateOtherTx:
                        guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                        guard deps.queue.markSkippedDuplicate(id: item.id, txId: nil, outcome: "dup_ledger", now: doneNow) else { return false }
                        guard deps.queue.persistenceError == nil else { return false }
                        deps.notify("已跳过重复账单", "3 分钟内已有相同账单，已跳过", nil)
                        deps.deleteImage?(imageFileName)
                    case .persistenceFailed:
                        hadTransientFailure = true
                        let reviewId = deps.enqueueManualReview(item, result.bill, "账本保存失败，请重试", "ledger_save_failed")
                        guard !reviewId.isEmpty else { return false }
                        guard deps.queue.markNeedsManual(id: item.id, outcome: "ledger_save_failed", reviewId: reviewId, now: doneNow) != nil else { return false }
                    case .missingAmount:
                        let reviewId = deps.enqueueManualReview(item, result.bill, "未解析出有效金额，请人工核对", "no_amount")
                        guard !reviewId.isEmpty else { return false }
                        guard deps.queue.markNeedsManual(id: item.id, outcome: "no_amount", reviewId: reviewId, now: doneNow) != nil else { return false }
                    }

                case .aiTransientError:
                    // Keep temp image intact while retries remain; fall back to OCR once exhausted.
                    hadTransientFailure = true
                    let updated = deps.queue.markRetryableFailure(
                        id: item.id,
                        outcome: result.reasonCode,
                        httpStatus: result.httpStatus,
                        errorDomain: result.errorDomain,
                        errorCode: result.errorCode,
                        providerSnapshot: result.provider?.rawValue,
                        modelSnapshot: result.model,
                        now: doneNow
                    )
                    if let updated, updated.state == .needsManual {
                        guard await finalizeImageWithOCRFallback(
                            job: updated,
                            imageData: imageData,
                            reasonCode: result.reasonCode,
                            reason: "多次自动解析未成功（\(friendlyReason(for: result.reasonCode))），已用本地 OCR 兜底，请人工核对",
                            notificationTitle: "截图记账待确认",
                            notificationBody: "多次解析未成功，已用本地 OCR 兜底，打开待确认队列查看原文",
                            isImageUnsupported: false,
                            deps: deps,
                            runId: runId,
                            httpStatus: result.httpStatus,
                            errorDomain: result.errorDomain,
                            errorCode: result.errorCode,
                            providerSnapshot: result.provider?.rawValue,
                            modelSnapshot: result.model,
                            now: doneNow
                        ) else { return false }
                        continue
                    }
                    deps.queue.logEvent(runId: runId, stage: "queue.retry_later", fields: "job=\(shortId(item.id)) attempt=\(item.attempts) reason=\(result.reasonCode) keepImg=1")
                    break

                case .aiConfigError, .aiInvalidOutput:
                    let unsupported = (result.reasonCode == AIParser.imageUnsupportedReasonCode)
                    let reason: String
                    let notifyTitle: String
                    let notifyBody: String
                    if unsupported {
                        reason = "\(AIParser.imageUnsupportedMessage)（本次已用本地 OCR 兜底，请核对）"
                        notifyTitle = "模型不支持图片解析"
                        notifyBody = "\(AIParser.imageUnsupportedMessage)（本次已用本地 OCR 兜底，存入待确认队列）"
                    } else {
                        let friendly = friendlyReason(for: result.reasonCode, warning: result.warning)
                        reason = "\(friendly)，已用本地 OCR 兜底，请人工核对"
                        notifyTitle = "截图记账待确认"
                        notifyBody = "\(friendly)，已用本地 OCR 兜底，打开待确认队列查看原文"
                    }
                    guard await finalizeImageWithOCRFallback(
                        job: item,
                        imageData: imageData,
                        reasonCode: result.reasonCode,
                        reason: reason,
                        notificationTitle: notifyTitle,
                        notificationBody: notifyBody,
                        isImageUnsupported: unsupported,
                        deps: deps,
                        runId: runId,
                        httpStatus: result.httpStatus,
                        errorDomain: result.errorDomain,
                        errorCode: result.errorCode,
                        providerSnapshot: result.provider?.rawValue,
                        modelSnapshot: result.model,
                        now: doneNow
                    ) else { return false }

                case .localOnly:
                    guard await finalizeImageWithOCRFallback(
                        job: item,
                        imageData: imageData,
                        reasonCode: "saver_local_fallback",
                        reason: "省钱模式未调用 AI，已用本地 OCR 兜底，请人工确认",
                        notificationTitle: "截图待确认（OCR 兜底）",
                        notificationBody: "省钱模式未调用 AI，已用本地 OCR 兜底，打开待确认队列核对",
                        isImageUnsupported: false,
                        deps: deps,
                        runId: runId,
                        now: doneNow
                    ) else { return false }
                }
                if hadTransientFailure { break }
                continue
            }

            // Branch 2: Legacy OCR-text job (existing retry & manual review semantics)
            let result = await deps.parse(item, mode, providerOverride)
            let doneNow = deps.now()

            if Task.isCancelled {
                deps.queue.releaseOnCancellation(id: item.id, now: doneNow)
                deps.queue.logEvent(runId: runId, stage: "queue.cancelled", fields: "job=\(shortId(item.id)) action=requeue_no_penalty")
                return false
            }

            let kcField = result.keychainStatus.map(String.init) ?? "ok"
            deps.queue.logEvent(
                runId: runId,
                stage: "ai.done",
                fields: "job=\(shortId(item.id)) outcome=\(result.outcome.rawValue) reason=\(result.reasonCode) http=\(result.httpStatus ?? 0) errDomain=\(result.errorDomain ?? "none") errCode=\(result.errorCode ?? 0) kc=\(kcField) tMs=\(result.aiDurationMs)"
            )

            switch result.outcome {
            case .userRuleHit, .aiSuccess:
                guard let cents = result.bill.amountCents, cents > 0 else {
                    let reviewId = deps.enqueueManualReview(item, result.bill, "AI 未解析出金额，请人工核对", "no_amount")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(
                        id: item.id,
                        outcome: "no_amount",
                        httpStatus: result.httpStatus,
                        providerSnapshot: result.provider?.rawValue,
                        modelSnapshot: result.model,
                        reviewId: reviewId,
                        now: doneNow
                    ) != nil else { return false }
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图待确认", "没识别出金额，打开待确认队列查看原文", nil)
                    continue
                }
                let txId = item.linkedTxId ?? item.id
                guard deps.queue.setLinkedTxId(id: item.id, txId: txId, now: doneNow) else { return false }
                let rec = deps.recordTx(result.bill, txId, false)
                switch rec {
                case .added(let savedId, _), .duplicateSameTxId(let savedId, _):
                    guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                    guard deps.queue.markSucceeded(id: item.id, txId: savedId, outcome: result.outcome.rawValue, now: doneNow) else { return false }
                    if case .added(_, let dialog) = rec { deps.notify("已记账", dialog, savedId) }
                case .duplicateOtherTx:
                    guard removeManualReview(jobID: item.id, deps: deps) else { return false }
                    guard deps.queue.markSkippedDuplicate(id: item.id, txId: nil, outcome: "dup_ledger", now: doneNow) else { return false }
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("已跳过重复账单", "3 分钟内已有相同账单，已跳过", nil)
                case .persistenceFailed:
                    hadTransientFailure = true
                    let reviewId = deps.enqueueManualReview(item, result.bill, "账本保存失败，请重试", "ledger_save_failed")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(id: item.id, outcome: "ledger_save_failed", reviewId: reviewId, now: doneNow) != nil else { return false }
                case .missingAmount:
                    let reviewId = deps.enqueueManualReview(item, result.bill, "未解析出金额，请人工核对", "no_amount")
                    guard !reviewId.isEmpty else { return false }
                    guard deps.queue.markNeedsManual(id: item.id, outcome: "no_amount", reviewId: reviewId, now: doneNow) != nil else { return false }
                }

            case .aiTransientError:
                // Never record unreliable local regex output into the formal ledger on transient errors!
                hadTransientFailure = true
                let updated = deps.queue.markRetryableFailure(
                    id: item.id,
                    outcome: result.reasonCode,
                    httpStatus: result.httpStatus,
                    errorDomain: result.errorDomain,
                    errorCode: result.errorCode,
                    providerSnapshot: result.provider?.rawValue,
                    modelSnapshot: result.model,
                    now: doneNow
                )
                if let updated, updated.state == .needsManual {
                    let reason = "多次自动解析未成功（\(friendlyReason(for: result.reasonCode))），请人工核对"
                    let reviewId = deps.enqueueManualReview(updated, result.bill, reason, result.reasonCode)
                    guard !reviewId.isEmpty else { return false }
                    deps.queue.setReviewId(id: updated.id, reviewId: reviewId, now: doneNow)
                    guard deps.queue.persistenceError == nil else { return false }
                    deps.notify("截图记账待确认", "多次解析未成功，打开待确认队列查看原文", nil)
                    deps.queue.logEvent(runId: runId, stage: "queue.needs_manual", fields: "job=\(shortId(item.id)) reason=\(result.reasonCode)")
                    continue
                }
                deps.queue.logEvent(runId: runId, stage: "queue.retry_later", fields: "job=\(shortId(item.id)) attempt=\(item.attempts) reason=\(result.reasonCode)")
                break // Wait for backoff / next trigger instead of hammering failing network

            case .aiConfigError, .aiInvalidOutput:
                // Non-retryable error: keep OCR in PendingReviewStore, never discard or mis-record.
                let reason = friendlyReason(for: result.reasonCode, warning: result.warning)
                let reviewId = deps.enqueueManualReview(item, result.bill, reason, result.reasonCode)
                guard !reviewId.isEmpty else { return false }
                guard deps.queue.markNeedsManual(
                    id: item.id,
                    outcome: result.reasonCode,
                    httpStatus: result.httpStatus,
                    errorDomain: result.errorDomain,
                    errorCode: result.errorCode,
                    providerSnapshot: result.provider?.rawValue,
                    modelSnapshot: result.model,
                    reviewId: reviewId,
                    now: doneNow
                ) != nil else { return false }
                guard deps.queue.persistenceError == nil else { return false }
                deps.notify("截图记账待确认", "\(reason)，打开待确认队列核对", nil)
                deps.queue.logEvent(runId: runId, stage: "queue.needs_manual", fields: "job=\(shortId(item.id)) reason=\(result.reasonCode)")

            case .localOnly:
                // Mode switched mid-flight to saver without override; release without consuming attempt.
                guard deps.queue.releaseOnCancellation(id: item.id, now: doneNow) else { return false }
                deps.queue.logEvent(runId: runId, stage: "queue.defer_saver", fields: "job=\(shortId(item.id))")
                return true
            }
            if hadTransientFailure { break }
        }

        let endCounts = deps.queue.counts(now: deps.now())
        deps.queue.logEvent(
            runId: runId,
            stage: "queue.done",
            fields: "ok=\(!hadTransientFailure ? 1 : 0) pending=\(endCounts.pending) running=\(endCounts.running) confirm=\(endCounts.awaitingConfirmation) manual=\(endCounts.needsManual)"
        )
        ScreenshotQueue.notifyDidChange()
        return !hadTransientFailure && deps.queue.persistenceError == nil
    }

    private static func removeManualReview(jobID: UUID, deps: QueueProcessDependencies) -> Bool {
        if let remove = deps.removeManualReviewDurably { return remove(jobID) }
        deps.removeManualReview(jobID)
        return true
    }

    /// Runs local OCR fallback on an image-backed job, deletes its temp image,
    /// preserves OCR text in `PendingReviewStore`, and notifies the user explicitly.
    private static func finalizeImageWithOCRFallback(
        job: ScreenshotJob,
        imageData preloadedData: Data? = nil,
        reasonCode: String,
        reason: String,
        notificationTitle: String,
        notificationBody: String,
        isImageUnsupported: Bool,
        deps: QueueProcessDependencies,
        runId: String,
        httpStatus: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        providerSnapshot: String? = nil,
        modelSnapshot: String? = nil,
        now: Date
    ) async -> Bool {
        let imageData = preloadedData ?? job.imageFileName.flatMap { deps.loadImageData?($0) }
        let fallbackOCR: String
        if let imageData, !imageData.isEmpty, let runOCR = deps.runOCRFallback {
            fallbackOCR = await runOCR(imageData)
        } else {
            fallbackOCR = job.ocrText
        }
        let draft = fallbackOCR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ParsedBill(date: job.createdAt)
            : BillParser.parse(fallbackOCR, referenceDate: job.createdAt, userRules: CategoryRuleStore.shared.activeRulesSnapshot())

        var jobWithOCR = job
        jobWithOCR.ocrText = fallbackOCR
        jobWithOCR.imageFileName = nil
        jobWithOCR.usedOCRFallback = true
        jobWithOCR.isImageUnsupported = isImageUnsupported

        let reviewId = deps.enqueueManualReview(jobWithOCR, draft, reason, reasonCode)
        guard !reviewId.isEmpty else { return false }
        guard deps.queue.markNeedsManual(
            id: job.id,
            outcome: reasonCode,
            httpStatus: httpStatus,
            errorDomain: errorDomain,
            errorCode: errorCode,
            providerSnapshot: providerSnapshot,
            modelSnapshot: modelSnapshot,
            reviewId: reviewId,
            ocrText: fallbackOCR,
            clearImageFileName: true,
            usedOCRFallback: true,
            isImageUnsupported: isImageUnsupported,
            now: now
        ) != nil else { return false }
        deps.deleteImage?(job.imageFileName)
        deps.notify(notificationTitle, notificationBody, nil)
        deps.queue.logEvent(
            runId: runId,
            stage: "ocr.fallback",
            fields: "job=\(shortId(job.id)) reason=\(reasonCode) unsupported=\(isImageUnsupported ? 1 : 0) ocrChars=\(fallbackOCR.count) imgDeleted=1"
        )
        return true
    }

    @discardableResult
    static func retrySingle(jobId: UUID) async -> (ok: Bool, deferredForIdle: Bool) {
        let mode = AIModeStore.current
        if mode == .saver {
            if !AIParser.hasDeepSeekAPIKey { return (false, false) }
            let idle = await currentIdleChargingAndWiFi()
            if !idle { return (false, true) }
        }
        guard ScreenshotQueue.requeueForManualRetry(id: jobId) else { return (false, false) }
        let ok = await processAllProtected(trigger: .manualRetryAll, ignoreBackoff: true)
        return (ok, false)
    }

    @discardableResult
    static func retryAllNow() async -> (requeued: Int, succeededAll: Bool, remainingPending: Int, deferredForIdle: Bool) {
        let mode = AIModeStore.current
        if mode == .saver {
            if !AIParser.hasDeepSeekAPIKey {
                let c = ScreenshotQueue.counts()
                return (0, false, c.pending, false)
            }
            let idle = await currentIdleChargingAndWiFi()
            if !idle {
                let c = ScreenshotQueue.counts()
                return (0, false, c.pending, true)
            }
        }
        let requeued = ScreenshotQueue.requeueAllForManualRetry()
        guard ScreenshotQueue.shared.persistenceError == nil else { return (0, false, 0, false) }
        guard requeued > 0 else { return (0, true, 0, false) }
        let ok = await processAllProtected(trigger: .manualRetryAll, ignoreBackoff: true)
        let after = ScreenshotQueue.counts()
        return (requeued, ok, after.pending, false)
    }

    /// Idempotent record into LedgerStore. Uses explicit txId (tied to ScreenshotJob.id) so retries never duplicate.
    @discardableResult
    static func record(
        parsed: ParsedBill, txId: UUID? = nil, shouldNotify: Bool = true,
        addTx: ((Tx) -> LedgerStore.AddTxResult)? = nil,
        synchronize: (() -> Void)? = nil,
        notify: ((String, String, UUID?) -> Void)? = nil
    ) -> RecordTxOutcome {
        guard let cents = parsed.amountCents, cents > 0 else { return .missingAmount }
        let finalId = txId ?? UUID()
        let tx = Tx(
            id: finalId,
            type: parsed.type,
            amountCents: cents,
            category: parsed.category,
            note: parsed.product,
            merchant: parsed.merchant,
            platform: parsed.platform,
            date: parsed.date,
            source: "screenshot"
        )
        let addResult = addTx?(tx) ?? LedgerStore.shared.addWithResult(tx)
        let send = notify ?? { title, body, id in Notifier.send(title: title, body: body, txId: id) }
        let msg = "\(parsed.type.rawValue) \(yuan(tx.amount)) · \(parsed.merchant.isEmpty ? parsed.category : parsed.merchant) · \(parsed.category)"
        switch addResult {
        case .added:
            if let synchronize { synchronize() } else { ServerSync.sync(store: LedgerStore.shared) }
            if shouldNotify {
                send("已记账", msg, tx.id)
            }
            return .added(txId: tx.id, dialog: "已记账 \(msg)")

        case .persistenceFailed:
            return .persistenceFailed
        case .duplicateSameId:
            return .duplicateSameTxId(txId: tx.id, dialog: "已记账 \(msg)")

        case .duplicateContent:
            if shouldNotify {
                send("已跳过重复账单", msg, nil)
            }
            return .duplicateOtherTx(dialog: "3 分钟内已有相同账单，已跳过")
        }
    }

    nonisolated static func friendlyReason(for code: String?, warning: String? = nil) -> String {
        switch code {
        case AIParser.imageUnsupportedReasonCode: return AIParser.imageUnsupportedMessage
        case "timeout": return "请求超时"
        case "cancelled": return "任务被中断"
        case "no_key": return "未配置 API Key"
        case "saver_local_fallback": return "省钱模式未调用 AI"
        case "temp_image_expired": return "临时图片已过期清理"
        case "temp_image_missing": return "临时图片已丢失"
        case "saver_no_ds_key": return "省钱模式未配置 DeepSeek Key"
        case "saver_idle_timeout": return "长期未满足充电+Wi-Fi 闲时条件"
        case "keychain_locked": return "设备未首次解锁，无法读取 Key"
        case "http_401", "http_403": return "API Key 无效或无权限"
        case "http_429": return "接口触发限流"
        case "bad_url": return "AI 接口地址格式不对"
        case "no_model": return "未填写模型名"
        case "no_custom_profile": return "未配置自定义 AI"
        case "empty_content", "invalid_response": return "AI 返回内容为空或异常"
        case "bad_json": return "AI 返回 JSON 无法解析"
        case "no_amount": return "AI 未解析出金额"
        default:
            if let code, code.hasPrefix("http_") {
                return "服务器返回 \(code.replacingOccurrences(of: "http_", with: "HTTP "))"
            }
            if let warning, !warning.isEmpty {
                return warning
            }
            return "解析失败"
        }
    }

    private static func shortId(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }
}

// MARK: - Unified Screenshot Capture Pipeline (shared by AppIntent & jiyibi://screenshot)

struct ScreenshotCaptureResult: Sendable {
    var dialogMessage: String
    var outcome: String
}

enum ScreenshotCapturePipeline {
    static let totalBudgetSeconds: TimeInterval = 22.0
    static let minRemainingForAI: TimeInterval = 5.0
    static let finishReserveSeconds: TimeInterval = 3.0

    /// Computes hard wall-clock AI deadline from elapsed monotonic time.
    /// Returns nil when remaining budget < 5s (caller must enqueue immediately without calling AI).
    static func computeSyncAIBudget(
        elapsedSeconds: TimeInterval,
        userCapSeconds: Int,
        totalBudgetSeconds: TimeInterval = totalBudgetSeconds,
        minRemainingForAI: TimeInterval = minRemainingForAI,
        finishReserveSeconds: TimeInterval = finishReserveSeconds
    ) -> TimeInterval? {
        let remaining = totalBudgetSeconds - max(0, elapsedSeconds)
        guard remaining >= minRemainingForAI else { return nil }
        let cappedUser = TimeInterval(min(max(userCapSeconds, AIParser.minShortcutTimeoutSeconds), AIParser.maxShortcutTimeoutSeconds))
        let available = remaining - finishReserveSeconds
        guard available >= 1.0 else { return nil }
        return min(cappedUser, available)
    }

    private static func elapsedSeconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let d = start.duration(to: ContinuousClock.now)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        Int((elapsedSeconds(since: start) * 1000.0).rounded())
    }

    /// Unified entry point for `RecordScreenshotIntent` and `jiyibi://screenshot` (build 28 finalized flow).
    /// - Balanced / AI mode: compresses image, saves temp file in App sandbox, enqueues job,
    ///   fires background async multimodal request and returns immediately WITHOUT waiting for AI
    ///   and WITHOUT running OCR or inserting any placeholder bill.
    ///   Accurate results land in PendingReviewStore for human confirmation; OCR runs only as fallback.
    /// - Saver mode: zero AI calls, zero temp image kept; runs local OCR + local parse into PendingReviewStore.
    static func handle(
        image: UIImage?,
        imageData: Data? = nil,
        imageBytes: Int,
        source: String,
        emitDialogMode: Bool,
        syncBudgetEnabled: Bool,
        startedAt: ContinuousClock.Instant = ContinuousClock.now
    ) async -> ScreenshotCaptureResult {
        let runId = ScreenshotQueue.shortRunId()
        let mode = AIModeStore.current
        let provider = AIParser.currentProvider
        ScreenshotQueue.logEvent(
            runId: runId,
            stage: "intent.start",
            fields: "src=\(source) bytes=\(imageBytes) memMB=\(ScreenshotQueue.physFootprintMB()) mode=\(mode.rawValue) provider=\(provider.rawValue)"
        )

        let compressed: CompressedScreenshotImage?
        if let imageData, !imageData.isEmpty {
            compressed = ScreenshotImageStore.compress(data: imageData)
        } else if let image {
            compressed = ScreenshotImageStore.compress(image: image, originalBytes: imageBytes)
        } else {
            compressed = nil
        }

        guard let payload = compressed else {
            ScreenshotQueue.logEvent(runId: runId, stage: "img.fail", fields: "reason=nil_or_decode")
            let msg = source == "url_scheme" ? "剪贴板里没有截图" : "截图读取失败，请重新截屏再试"
            if !emitDialogMode {
                Notifier.send(title: "记账失败", body: msg)
            }
            return ScreenshotCaptureResult(dialogMessage: msg, outcome: "img_fail")
        }

        ScreenshotQueue.logEvent(
            runId: runId,
            stage: "img.compressed",
            fields: "origBytes=\(payload.originalBytes) outBytes=\(payload.data.count) px=\(payload.width)x\(payload.height) mime=\(payload.mimeType) tMs=\(elapsedMs(since: startedAt)) memMB=\(ScreenshotQueue.physFootprintMB())"
        )

        let now = Date()
        if ScreenshotQueue.findRecentDuplicate(imageSha256: payload.sha256, now: now) != nil {
            let msg = "这张截图刚提交过，已跳过"
            if !emitDialogMode {
                Notifier.send(title: "已跳过重复截图", body: msg)
            }
            ScreenshotQueue.logEvent(runId: runId, stage: "queue.dup", fields: "totalMs=\(elapsedMs(since: startedAt))")
            return ScreenshotCaptureResult(dialogMessage: msg, outcome: "duplicate")
        }

        // Saver mode: ZERO AI calls, ZERO temp image persisted -> immediate local OCR fallback into PendingReviewStore.
        if mode == .saver {
            let uiForOCR = image ?? UIImage(data: payload.data)
            let ocrText: String
            if let uiForOCR {
                ocrText = await OCR.recognize(uiForOCR)
            } else {
                ocrText = ""
            }
            if ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let msg = "截图里没识别到文字，换账单详情页再试"
                if !emitDialogMode { Notifier.send(title: "记账失败", body: msg) }
                ScreenshotQueue.logEvent(runId: runId, stage: "intent.return", fields: "result=saver_ocr_empty totalMs=\(elapsedMs(since: startedAt))")
                return ScreenshotCaptureResult(dialogMessage: msg, outcome: "ocr_empty")
            }
            let draft = BillParser.parse(ocrText, referenceDate: now, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
            let enq = ScreenshotQueue.shared.enqueueImage(
                imageFileName: nil,
                imageSha256: payload.sha256,
                imageBytes: payload.data.count,
                imageMimeType: payload.mimeType,
                ocrText: ocrText,
                source: source,
                initialState: .needsManual,
                mode: mode,
                providerSnapshot: nil,
                modelSnapshot: nil,
                lastOutcome: "saver_local_fallback",
                usedOCRFallback: true,
                requiresHumanConfirm: true,
                now: now
            )
            switch enq {
            case .storageFailure:
                return ScreenshotCaptureResult(dialogMessage: "截图队列保存失败，请重试", outcome: "queue_save_failed")
            case .duplicate:
                return ScreenshotCaptureResult(dialogMessage: "这张截图刚提交过，已跳过", outcome: "duplicate")
            case .enqueued(let job):
                let reviewSaved = await MainActor.run {
                    LedgerStore.shared.lastOCRText = ocrText
                    let reason = "省钱模式未调用 AI，已用本地 OCR 兜底，请人工确认"
                    let reviewId = PendingReviewStore.shared.enqueueScreenshotFailure(
                        jobId: job.id,
                        ocrText: ocrText,
                        draft: draft,
                        reason: reason,
                        lastOutcome: "saver_local_fallback",
                        isOCRFallback: true,
                        isImageUnsupported: false
                    )
                    guard !reviewId.isEmpty,
                          ScreenshotQueue.shared.setReviewId(id: job.id, reviewId: reviewId, now: now) else { return false }
                    if !emitDialogMode {
                        Notifier.send(title: "截图待确认（OCR 兜底）", body: "省钱模式未调用 AI，已用本地 OCR 兜底，打开待确认队列核对")
                    }
                    ScreenshotQueue.notifyDidChange()
                    return true
                }
                guard reviewSaved else {
                    return ScreenshotCaptureResult(dialogMessage: "待确认队列保存失败，截图文字已保留在任务中，请重试", outcome: "review_save_failed")
                }
                ScreenshotQueue.logEvent(runId: runId, stage: "intent.return", fields: "result=saver_ocr_fallback totalMs=\(elapsedMs(since: startedAt))")
                return ScreenshotCaptureResult(dialogMessage: "省钱模式未调用 AI，已用本地 OCR 兜底并存入待确认队列", outcome: "saver_ocr_fallback")
            }
        }

        // Balanced / AI mode (21:18 finalized async flow):
        // Save compressed temp image in sandbox, enqueue job, kick off background async dispatch, return immediately!
        let jobId = UUID()
        let savedFileName: String
        do {
            savedFileName = try ScreenshotImageStore.shared.save(data: payload.data, for: jobId, fileExtension: "jpg", awaitingQueueCommit: true)
        } catch {
            // Disk write failure fallback: run local OCR directly into PendingReviewStore without losing the bill.
            let uiForOCR = image ?? UIImage(data: payload.data)
            let ocrText: String
            if let uiForOCR {
                ocrText = await OCR.recognize(uiForOCR)
            } else {
                ocrText = ""
            }
            let draft = ocrText.isEmpty ? ParsedBill(date: now) : BillParser.parse(ocrText, referenceDate: now, userRules: CategoryRuleStore.shared.activeRulesSnapshot())
            let reviewSaved = await MainActor.run {
                let reason = "临时图片保存失败，已用本地 OCR 兜底，请人工确认"
                let reviewID = PendingReviewStore.shared.enqueueScreenshotFailure(
                    jobId: jobId,
                    ocrText: ocrText,
                    draft: draft,
                    reason: reason,
                    lastOutcome: "temp_save_failed",
                    isOCRFallback: true,
                    isImageUnsupported: false
                )
                guard !reviewID.isEmpty else { return false }
                if !emitDialogMode { Notifier.send(title: "截图待确认（OCR 兜底）", body: reason) }
                return true
            }
            guard reviewSaved else {
                return ScreenshotCaptureResult(dialogMessage: "截图与待确认队列保存失败，请保留系统截图并重试", outcome: "review_save_failed")
            }
            ScreenshotQueue.logEvent(runId: runId, stage: "img.save_fail", fields: "errDomain=\(AppLog.domain(of: error)) errCode=\(AppLog.code(of: error))")
            return ScreenshotCaptureResult(dialogMessage: "临时图片保存失败，已用本地 OCR 兜底并存入待确认队列", outcome: "temp_save_failed")
        }

        let modelName = AIParser.effectiveModel(for: provider)
        let enq = ScreenshotQueue.shared.enqueueImage(
            id: jobId,
            imageFileName: savedFileName,
            imageSha256: payload.sha256,
            imageBytes: payload.data.count,
            imageMimeType: payload.mimeType,
            ocrText: "",
            source: source,
            initialState: .pending,
            mode: mode,
            providerSnapshot: provider.rawValue,
            modelSnapshot: modelName.isEmpty ? nil : modelName,
            lastOutcome: "queued_async",
            usedOCRFallback: false,
            requiresHumanConfirm: false,
            now: now
        )
        switch enq {
        case .storageFailure:
            return ScreenshotCaptureResult(dialogMessage: "截图队列保存失败，原图已保留，请重试", outcome: "queue_save_failed")
        case .duplicate:
            ScreenshotImageStore.shared.delete(fileName: savedFileName)
            ScreenshotQueue.logEvent(runId: runId, stage: "queue.dup", fields: "totalMs=\(elapsedMs(since: startedAt))")
            return ScreenshotCaptureResult(dialogMessage: "这张截图刚提交过，已跳过", outcome: "duplicate")
        case .enqueued(let job):
            ScreenshotImageStore.shared.releaseQueueCommitProtection(fileName: savedFileName)
            await MainActor.run {
                ScreenshotQueue.notifyDidChange()
                ScreenshotQueueProcessor.scheduleBackgroundTask(runId: runId)
                ScreenshotQueueProcessor.dispatchImmediately(runId: runId)
            }
            let msg = "已发给 AI 后台解析，识别成功后自动记账"
            if !emitDialogMode {
                Notifier.send(title: "截图已发给 AI", body: "正在后台异步解析，识别成功后自动记账，失败时进入待确认队列")
            }
            ScreenshotQueue.logEvent(
                runId: runId,
                stage: "intent.return",
                fields: "result=dispatched_async job=\(job.id.uuidString.prefix(8).lowercased()) \(ScreenshotQueue.shared.countSummary()) totalMs=\(elapsedMs(since: startedAt))"
            )
            return ScreenshotCaptureResult(dialogMessage: msg, outcome: "dispatched_async")
        }
    }
}
