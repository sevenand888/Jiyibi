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

final class CurrentJobBox: @unchecked Sendable {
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

final class CancelTaskBox: @unchecked Sendable {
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

