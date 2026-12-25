import Foundation
import UIKit
import Vision
import UserNotifications
import Security
import CoreImage
import ImageIO

// MARK: - Model

struct Tx: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var type: TxType
    var amountCents: Int
    var category: String
    var note: String
    var merchant: String
    var platform: String
    var date: Date
    var source: String // manual / screenshot / shortcut / server
    var synced: Bool? = nil
    var serverId: String? = nil

    var amount: Double { Double(amountCents) / 100.0 }
}

let defaultExpenseCategories = CategorySystem.defaultExpenseNames
let defaultIncomeCategories = CategorySystem.defaultIncomeNames
var expenseCategories: [String] { CategoryStore.list(key: "customExpenseCategories", defaults: defaultExpenseCategories) }
var incomeCategories: [String] { CategoryStore.list(key: "customIncomeCategories", defaults: defaultIncomeCategories) }

enum CategoryStore {
    static let expenseKey = "customExpenseCategories"
    static let incomeKey = "customIncomeCategories"
    static func list(key: String, defaults: [String]) -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? defaults
    }
    static func save(_ list: [String], key: String) { UserDefaults.standard.set(list, forKey: key) }
}

/// Subcategories (from AI, screenshots, statement imports, or 木木 import) mapped to canonical categories.
func normalizedCategory(_ c: String, type: TxType? = nil) -> String {
    CategorySystem.normalize(c, type: type)
}

func categoryIcon(_ c: String, type: TxType? = nil) -> String {
    CategorySystem.icon(for: c, type: type)
}

// MARK: - Store (local JSON first, ezBookkeeping server sync)

final class LedgerStore: ObservableObject {
    static let shared = LedgerStore()

    @Published private var storedTxs: [Tx] = []
    var txs: [Tx] {
        get { storedTxs }
        set { do { try replaceDurably(newValue) } catch { persistenceError = error.localizedDescription } }
    }
    @Published private(set) var persistenceError: String?
    private var loadBlocked = false
    private let storageURL: URL
    private let writer: (Data, URL) throws -> Void
    private struct SyncJournal: Codable {
        var deletions: [Tx] = []
        var creations: [Tx] = []
    }
    private var journal = SyncJournal()
    private var journalURL: URL { storageURL.appendingPathExtension("sync-intents.json") }
    var canReadStorage: Bool { !loadBlocked }
    var deletionIntents: [Tx] { journal.deletions }
    func creationSnapshot(id: UUID) -> Tx? { journal.creations.first { $0.id == id } }

    enum StorageError: LocalizedError {
        case blocked, conflictingID
        var errorDescription: String? {
            switch self {
            case .blocked: "账本文件读取失败，已停止写入，请先恢复原文件后重新打开 App"
            case .conflictingID: "同一账单 ID 已有不同内容，请核对后重试"
            }
        }
    }

    static func sameBusinessContent(_ lhs: Tx, _ rhs: Tx) -> Bool {
        var a = lhs, b = rhs
        a.synced = nil; b.synced = nil
        a.serverId = nil; b.serverId = nil
        return a == b
    }

    func replaceDurably(_ candidate: [Tx]) throws {
        guard !loadBlocked else { throw StorageError.blocked }
        do {
            try writer(JSONEncoder().encode(candidate), storageURL)
            storedTxs = candidate
            persistenceError = nil
        } catch {
            persistenceError = "账本保存失败：\(error.localizedDescription)"
            throw error
        }
    }

    private func saveJournal(_ candidate: SyncJournal) throws {
        guard !loadBlocked else { throw StorageError.blocked }
        try writer(JSONEncoder().encode(candidate), journalURL)
        journal = candidate
    }

    func prepareCreation(_ tx: Tx) throws {
        guard storedTxs.contains(where: { $0.id == tx.id }),
              !journal.deletions.contains(where: { $0.id == tx.id }) else { throw StorageError.blocked }
        var next = journal
        next.creations.removeAll { $0.id == tx.id }
        next.creations.append(tx)
        try saveJournal(next)
    }

    func acknowledge(_ snapshot: Tx, serverID: String?) throws {
        guard let serverID, !serverID.isEmpty else { return }
        if let i = storedTxs.firstIndex(where: { $0.id == snapshot.id }),
           !journal.deletions.contains(where: { $0.id == snapshot.id }) {
            var next = storedTxs
            next[i].serverId = serverID
            next[i].synced = Self.sameBusinessContent(next[i], snapshot)
            try replaceDurably(next)
            var intents = journal
            intents.creations.removeAll { $0.id == snapshot.id }
            try saveJournal(intents)
        } else {
            var next = journal
            var deleted = next.deletions.first(where: { $0.id == snapshot.id }) ?? snapshot
            deleted.serverId = serverID
            next.deletions.removeAll { $0.id == snapshot.id }
            next.deletions.append(deleted)
            next.creations.removeAll { $0.id == snapshot.id }
            try saveJournal(next)
            if !deletedServerIds.contains(serverID) { deletedServerIds.append(serverID) }
        }
    }

    func acknowledgeDeletion(serverID: String) throws {
        var next = journal
        let ids = Set(next.deletions.filter { $0.serverId == serverID }.map(\.id))
        next.deletions.removeAll { $0.serverId == serverID }
        next.creations.removeAll { ids.contains($0.id) }
        // Complete a ledger removal interrupted after the durable deletion intent.
        try replaceDurably(storedTxs.filter { !ids.contains($0.id) })
        try saveJournal(next)
        deletedServerIds.removeAll { $0 == serverID }
    }
    @Published var budgetYuan: Double {
        didSet { UserDefaults.standard.set(budgetYuan, forKey: "budgetYuan") }
    }
    @Published var cycleStartDay: Int {
        didSet { UserDefaults.standard.set(cycleStartDay, forKey: "cycleStartDay") }
    }
    @Published var serverURL: String {
        didSet { UserDefaults.standard.set(serverURL, forKey: "serverURL") }
    }
    @Published var expenseCategories: [String] {
        didSet { CategoryStore.save(expenseCategories, key: CategoryStore.expenseKey) }
    }
    @Published var incomeCategories: [String] {
        didSet { CategoryStore.save(incomeCategories, key: CategoryStore.incomeKey) }
    }
    @Published var deletedServerIds: [String] {
        didSet { UserDefaults.standard.set(deletedServerIds, forKey: "deletedServerIds") }
    }
    @Published var lastSyncAt: Double {
        didSet { UserDefaults.standard.set(lastSyncAt, forKey: "lastSyncAt") }
    }
    @Published var isSyncing: Bool = false
    @Published var syncProgress: String = ""
    @Published var syncProgressValue: Double = 0
    @Published var syncStartedAt: Date?
    @Published var lastOCRText: String = ""
    @Published var pendingEditId: UUID?

    var unsyncedCount: Int {
        txs.filter { $0.synced != true }.count + deletedServerIds.count
    }

    private var fileURL: URL { storageURL }

    init(storageURL: URL? = nil, writer: @escaping (Data, URL) throws -> Void = { data, url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }) {
        self.storageURL = storageURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ledger.json")
        self.writer = writer
        CategorySystem.migrateCategoriesIfNeeded()
        AIModeStore.migrateIfNeeded()
        budgetYuan = UserDefaults.standard.double(forKey: "budgetYuan")
        let d = UserDefaults.standard.integer(forKey: "cycleStartDay")
        cycleStartDay = (1...28).contains(d) ? d : 11
        serverURL = UserDefaults.standard.string(forKey: "serverURL") ?? ""
        expenseCategories = CategoryStore.list(key: CategoryStore.expenseKey, defaults: defaultExpenseCategories)
        incomeCategories = CategoryStore.list(key: CategoryStore.incomeKey, defaults: defaultIncomeCategories)
        deletedServerIds = UserDefaults.standard.stringArray(forKey: "deletedServerIds") ?? []
        lastSyncAt = UserDefaults.standard.double(forKey: "lastSyncAt")
        do {
            do { journal = try JSONDecoder().decode(SyncJournal.self, from: Data(contentsOf: journalURL)) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {}
            let data: Data
            do { data = try Data(contentsOf: fileURL) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return }
            let decoded = try JSONDecoder().decode([Tx].self, from: data)
            var loaded = decoded.map { t in
                var t = t
                t.category = normalizedCategory(t.category, type: t.type)
                return t
            }
            // build 24 一次性迁移：统一 merchant=商户、note=商品总结语义（保守启发式）
            if UserDefaults.standard.integer(forKey: "txSemanticsMigrationVersion") < 1 {
                let backupURL = fileURL.deletingLastPathComponent()
                    .appendingPathComponent("ledger-backup-pre-semantics-v1.json")
                try data.write(to: backupURL, options: .atomic)
                var changedCount = 0
                for i in loaded.indices where TxSemantics.migrate(&loaded[i]) {
                    changedCount += 1
                    loaded[i].synced = false // 下次同步把新顺序 comment 推回服务器
                }
                try writer(JSONEncoder().encode(loaded), self.storageURL)
                UserDefaults.standard.set(1, forKey: "txSemanticsMigrationVersion")
                UserDefaults.standard.set(changedCount, forKey: "txSemanticsMigrationChangedCount")
                AppLog.sync.info("tx semantics migration v1 changed=\(changedCount, privacy: .public)")
            }
            storedTxs = loaded.filter { tx in !journal.deletions.contains(where: { $0.id == tx.id }) }
            deletedServerIds = Array(Set(deletedServerIds + journal.deletions.compactMap(\.serverId)))
        } catch {
            loadBlocked = true
            persistenceError = "账本读取失败：\(error.localizedDescription)"
        }
    }

    func categories(for type: TxType) -> [String] {
        type == .expense ? expenseCategories : incomeCategories
    }

    @discardableResult
    func addCategory(_ rawName: String, type: TxType) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        if type == .expense {
            guard !expenseCategories.contains(name) else { return false }
            expenseCategories.append(name)
        } else {
            guard !incomeCategories.contains(name) else { return false }
            incomeCategories.append(name)
        }
        return true
    }

    @discardableResult
    func removeCategory(_ name: String, type: TxType) -> Bool {
        if type == .expense {
            guard expenseCategories.count > 1 else { return false }
            expenseCategories.removeAll { $0 == name }
        } else {
            guard incomeCategories.count > 1 else { return false }
            incomeCategories.removeAll { $0 == name }
        }
        return true
    }

    enum AddTxResult: Equatable {
        case added
        case duplicateSameId
        case duplicateContent
        case persistenceFailed
    }

    @discardableResult
    func add(_ tx: Tx) -> Bool {
        addWithResult(tx) == .added
    }

    @discardableResult
    func addWithResult(_ tx: Tx) -> AddTxResult {
        // Layer 2 idempotency: never insert the same transaction ID twice (e.g. queue retry after crash).
        if let existing = txs.first(where: { $0.id == tx.id }) {
            return Self.sameBusinessContent(existing, tx) ? .duplicateSameId : .persistenceFailed
        }
        // Layer 3 dedupe: same amount+merchant within 3 minutes from screenshot source.
        if tx.source == "screenshot" {
            let dup = txs.contains {
                $0.amountCents == tx.amountCents && $0.merchant == tx.merchant &&
                abs($0.date.timeIntervalSince(tx.date)) < 180
            }
            if dup { return .duplicateContent }
        }
        var copy = tx
        copy.category = normalizedCategory(copy.category, type: copy.type)
        copy.merchant = copy.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.note = copy.note.trimmingCharacters(in: .whitespacesAndNewlines)
        do { try replaceDurably(([copy] + txs).sorted { $0.date > $1.date }) }
        catch { return .persistenceFailed }
        publishCommittedAdditions([copy])
        return .added
    }

    /// Called after the owning confirmation has committed. Batch persistence itself has no external effects.
    func publishCommittedAdditions(
        _ transactions: [Tx],
        recordRecent: (Tx) -> Void = { CategorySystem.recordRecent($0.category, type: $0.type) },
        webhook: (Tx) -> Void = { Webhook.send($0) },
        learn: (Tx) -> Void = { tx in Task { @MainActor in CategoryLearningCoordinator.shared.observe(tx) } }
    ) {
        for transaction in transactions {
            recordRecent(transaction)
            webhook(transaction)
            if ["manual", "chat", "diary", "screenshot"].contains(transaction.source) { learn(transaction) }
        }
    }

    @discardableResult
    func addBatch(_ list: [Tx]) -> Int {
        do { return try addBatchDurably(list) }
        catch { persistenceError = error.localizedDescription; return 0 }
    }

    @discardableResult
    func addBatchDurably(_ list: [Tx]) throws -> Int {
        guard !list.isEmpty else { return 0 }
        var copies: [Tx] = []
        copies.reserveCapacity(list.count)
        for item in list {
            var copy = item
            copy.category = normalizedCategory(copy.category, type: copy.type)
            copy.merchant = copy.merchant.trimmingCharacters(in: .whitespacesAndNewlines)
            copy.note = copy.note.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = (txs + copies).first(where: { $0.id == copy.id }) {
                guard Self.sameBusinessContent(existing, copy) else { throw StorageError.conflictingID }
                continue
            }
            copies.append(copy)
        }
        var updated = txs
        updated.append(contentsOf: copies)
        updated.sort { $0.date > $1.date }
        try replaceDurably(updated)
        return copies.count
    }

    @discardableResult
    func update(id: UUID, type: TxType, amountCents: Int, category: String, note: String, merchant: String, date: Date) -> Bool {
        guard let i = txs.firstIndex(where: { $0.id == id }) else { return false }
        let previousCategory = txs[i].category
        let normCat = normalizedCategory(category, type: type)
        var updated = txs
        updated[i].type = type
        updated[i].amountCents = amountCents
        updated[i].category = normCat
        updated[i].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[i].merchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[i].date = date
        updated[i].synced = false
        updated.sort { $0.date > $1.date }
        do { try replaceDurably(updated) } catch { return false }
        CategorySystem.recordRecent(normCat, type: type)
        if let confirmed = txs.first(where: { $0.id == id }) {
            Task { @MainActor in CategoryLearningCoordinator.shared.observe(confirmed, categoryChanged: previousCategory != normCat) }
        }
        return true
    }

    @discardableResult
    func delete(_ tx: Tx) -> Bool {
        do {
            var intents = journal
            if (tx.serverId?.isEmpty ?? true) && !intents.creations.contains(where: { $0.id == tx.id }) {
                try replaceDurably(txs.filter { $0.id != tx.id })
                return true
            }
            var deleted = intents.creations.first(where: { $0.id == tx.id }) ?? tx
            deleted.serverId = tx.serverId ?? deleted.serverId
            intents.deletions.removeAll { $0.id == tx.id }
            intents.deletions.append(deleted)
            try saveJournal(intents)
            if let sid = deleted.serverId, !sid.isEmpty, !deletedServerIds.contains(sid) {
                deletedServerIds.append(sid)
            }
            try replaceDurably(txs.filter { $0.id != tx.id })
            return true
        } catch { persistenceError = "删除保存失败：\(error.localizedDescription)"; return false }
    }

    // MARK: cycle (default: 11th -> next month 10th)
    func cycleRange(for date: Date = Date()) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let thisStart = cal.date(from: DateComponents(year: comps.year, month: comps.month, day: cycleStartDay)) ?? date
        let start: Date
        if (comps.day ?? 1) < cycleStartDay {
            start = cal.date(byAdding: .month, value: -1, to: thisStart) ?? thisStart
        } else {
            start = thisStart
        }
        let nextStart = cal.date(byAdding: .month, value: 1, to: start) ?? start
        let end = cal.date(byAdding: .day, value: -1, to: nextStart) ?? nextStart
        return (cal.startOfDay(for: start), cal.startOfDay(for: end))
    }

    func cycleRange(offset: Int) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let current = cycleRange(for: Date())
        guard offset != 0 else { return current }
        let start = cal.date(byAdding: .month, value: offset, to: current.start) ?? current.start
        let nextStart = cal.date(byAdding: .month, value: 1, to: start) ?? start
        let end = cal.date(byAdding: .day, value: -1, to: nextStart) ?? nextStart
        return (cal.startOfDay(for: start), cal.startOfDay(for: end))
    }

    func txsInCycle(_ date: Date = Date()) -> [Tx] {
        let r = cycleRange(for: date)
        let endExclusive = Calendar.current.date(byAdding: .day, value: 1, to: r.end) ?? r.end
        return txs.filter { $0.date >= r.start && $0.date < endExclusive }
    }

    func txsInCycle(offset: Int) -> [Tx] {
        let r = cycleRange(offset: offset)
        let endExclusive = Calendar.current.date(byAdding: .day, value: 1, to: r.end) ?? r.end
        return txs.filter { $0.date >= r.start && $0.date < endExclusive }
    }

    func sum(_ list: [Tx], type: TxType) -> Double {
        list.filter { $0.type == type }.reduce(0) { $0 + $1.amount }
    }

    func exportCSV() -> Data {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func esc(_ s: String) -> String {
            let needsQuote = s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r")
            let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
            return needsQuote ? "\"\(escaped)\"" : escaped
        }
        var lines = ["时间,类型,金额,分类,商户,平台,备注,来源,同步状态"]
        for tx in txs.sorted(by: { $0.date > $1.date }) {
            let syncedLabel = tx.synced == true ? "已同步" : "待同步"
            let row = [
                fmt.string(from: tx.date),
                tx.type.rawValue,
                String(format: "%.2f", tx.amount),
                tx.category,
                tx.merchant,
                tx.platform,
                tx.note,
                tx.source,
                syncedLabel,
            ].map(esc).joined(separator: ",")
            lines.append(row)
        }
        // UTF-8 BOM for Excel compatibility on Windows/macOS
        let content = "\u{FEFF}" + lines.joined(separator: "\r\n")
        return Data(content.utf8)
    }
}

// MARK: - Keychain (API token & AI key)

enum Keychain {
    struct ReadResult: Equatable, Sendable {
        var value: String
        var status: OSStatus
        var isSuccess: Bool { status == errSecSuccess }
    }

    @discardableResult
    static func set(_ value: String, key: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query
        add.merge(attributes) { _, new in new }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
    /// Diagnostic read preserving OSStatus so callers can distinguish missing key (-25300)
    /// from locked/before-first-unlock (-25308) without logging any key material.
    static func getWithStatus(_ key: String) -> ReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            return ReadResult(value: "", status: status)
        }
        return ReadResult(value: String(decoding: data, as: UTF8.self), status: errSecSuccess)
    }
    static func get(_ key: String) -> String {
        getWithStatus(key).value
    }
    @discardableResult
    static func delete(_ key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - Local notification

extension Notification.Name {
    static let diaryOpenTabRequested = Notification.Name("diaryOpenTabRequested")
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        if let s = userInfo["txId"] as? String,
           let id = UUID(uuidString: s) {
            DispatchQueue.main.async { LedgerStore.shared.pendingEditId = id }
        } else if let target = userInfo["openDiaryTab"] as? String {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .diaryOpenTabRequested, object: target)
            }
        }
        completionHandler()
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

enum Notifier {
    static func requestAuth() {
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationDelegate.shared
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                let ns = error as NSError
                AppLog.capture.error("notify auth err domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                ScreenshotQueue.logEvent(runId: "notify", stage: "notify.auth", fields: "granted=0 errDomain=\(ns.domain) errCode=\(ns.code)")
            } else if !granted {
                AppLog.capture.info("notify auth denied")
                ScreenshotQueue.logEvent(runId: "notify", stage: "notify.auth", fields: "granted=0")
            }
        }
    }
    static func send(title: String, body: String, txId: UUID? = nil) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let status = settings.authorizationStatus
            if status != .authorized && status != .provisional && status != .ephemeral {
                AppLog.capture.info("notify skipped authStatus=\(status.rawValue, privacy: .public)")
                ScreenshotQueue.logEvent(runId: "notify", stage: "notify.skip", fields: "auth=\(status.rawValue)")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            if let txId { content.userInfo = ["txId": txId.uuidString] }
            let req = UNNotificationRequest(identifier: UUID().uuidString, content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.2, repeats: false))
            center.add(req) { error in
                if let error {
                    let ns = error as NSError
                    AppLog.capture.error("notify send err domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public)")
                    ScreenshotQueue.logEvent(runId: "notify", stage: "notify.err", fields: "errDomain=\(ns.domain) errCode=\(ns.code)")
                }
            }
        }
    }
}

// MARK: - OCR (on-device Vision, screenshot never leaves phone)

enum OCR {
    private static func cgImageOrientation(from orientation: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }

    private static func resolveCGImage(from image: UIImage) -> (CGImage, CGImagePropertyOrientation)? {
        if let cg = image.cgImage {
            return (cg, cgImageOrientation(from: image.imageOrientation))
        }
        if let ci = image.ciImage {
            let ctx = CIContext()
            if let cg = ctx.createCGImage(ci, from: ci.extent) {
                return (cg, .up)
            }
        }
        let renderer = UIGraphicsImageRenderer(size: image.size)
        let rendered = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: image.size)) }
        if let cg = rendered.cgImage {
            return (cg, .up)
        }
        return nil
    }

    static func recognize(_ image: UIImage) async -> String {
        guard let (cg, orientation) = resolveCGImage(from: image) else { return "" }
        return await withCheckedContinuation { cont in
            let req = VNRecognizeTextRequest { request, _ in
                // Group observations into visual rows so label+value stay on one line
                // (otherwise Vision may return the label column and value column separately).
                let items: [(y: CGFloat, x: CGFloat, text: String)] =
                    (request.results as? [VNRecognizedTextObservation] ?? []).compactMap { obs in
                        guard let t = obs.topCandidates(1).first?.string else { return nil }
                        return (obs.boundingBox.midY, obs.boundingBox.minX, t)
                    }.sorted { $0.y > $1.y }
                var rows: [[(y: CGFloat, x: CGFloat, text: String)]] = []
                for item in items {
                    if var last = rows.last, let first = last.first, abs(first.y - item.y) < 0.012 {
                        last.append(item)
                        rows[rows.count - 1] = last
                    } else {
                        rows.append([item])
                    }
                }
                let lines = rows.map { row in
                    row.sorted { $0.x < $1.x }.map(\.text).joined(separator: " ")
                }
                cont.resume(returning: lines.joined(separator: "\n"))
            }
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["zh-Hans", "en-US"]
            req.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cg, orientation: orientation, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([req])
                } catch {
                    AppLog.capture.error("ocr failed domain=\(AppLog.domain(of: error), privacy: .public) code=\(AppLog.code(of: error), privacy: .public)")
                    cont.resume(returning: "")
                }
            }
        }
    }
}


// MARK: - Webhook
enum Webhook {
    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "webhookEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "webhookEnabled") }
    }
    static var urlString: String {
        get { UserDefaults.standard.string(forKey: "webhookURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "webhookURL") }
    }
    static func send(_ tx: Tx) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, let url = URL(string: trimmed), url.scheme?.hasPrefix("http") == true else { return }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let fmt = ISO8601DateFormatter()
        let body: [String: Any] = [
            "event": "transaction.created",
            "amount": Double(tx.amountCents) / 100,
            "type": tx.type.rawValue,
            "category": tx.category,
            "merchant": tx.merchant,
            "platform": tx.platform,
            "note": tx.note,
            "source": tx.source,
            "date": fmt.string(from: tx.date),
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req).resume()
    }
}


// MARK: - ezBookkeeping sync (local first, periodic push/pull)
enum ServerSync {
    static func maybeSync(store: LedgerStore) {
        let last = UserDefaults.standard.double(forKey: "lastSyncAt")
        guard Date().timeIntervalSince1970 - last > 3 * 3600 else { return }
        sync(store: store)
    }

    static func syncAsync(store: LedgerStore, session: URLSession = .shared, tokenOverride: String? = nil) async -> (message: String, ok: Bool) {
        await withCheckedContinuation { continuation in
            let once = OnceFlag()
            sync(store: store, session: session, tokenOverride: tokenOverride) { msg, ok in
                if once.tryFire() {
                    continuation.resume(returning: (msg, ok))
                }
            }
        }
    }

    static func sync(store: LedgerStore, session: URLSession = .shared, tokenOverride: String? = nil, done: ((String, Bool) -> Void)? = nil) {
        guard store.canReadStorage else {
            done?(store.persistenceError ?? "账本读取失败，请恢复原文件后重试", false)
            return
        }
        let token = (tokenOverride ?? Keychain.get("apiToken")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            done?("还没保存服务器 Token，先在上面填 Token 保存", false)
            return
        }
        let rawURL = store.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty,
              let base = URL(string: rawURL),
              let scheme = base.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            done?("服务器地址不对：\(rawURL)", false)
            return
        }

        Task {
            // Keep syncing for a while after the app goes to background (paired & once-guarded).
            let bgHolder = BackgroundTaskHolder()
            await MainActor.run {
                let id = UIApplication.shared.beginBackgroundTask(withName: "bookkeeping-sync") {
                    bgHolder.endOnce()
                }
                bgHolder.store(id)
            }
            defer { bgHolder.endOnce() }
            let started = await MainActor.run { () -> Bool in
                if store.isSyncing { return false }
                store.isSyncing = true
                store.syncProgress = "连接服务器…"
                store.syncProgressValue = 0.05
                store.syncStartedAt = Date()
                return true
            }
            guard started else {
                await MainActor.run { done?("正在同步中，请稍等", true) }
                return
            }

            do {
                let unresolved = await MainActor.run { store.deletionIntents.filter { $0.serverId?.isEmpty ?? true } }
                if !unresolved.isEmpty {
                    let remote = try await get(base, path: "api/v1/transactions/list/all.json", token: token, session: session) as? [[String: Any]] ?? []
                    for snapshot in unresolved {
                        let matches = remote.filter { matchesSnapshot($0, snapshot: snapshot) }
                        if matches.count == 1, let sid = idString(matches[0]["id"]) {
                            let localOwners = unresolved.filter { matchesSnapshot(matches[0], snapshot: $0) }
                            let alreadyBound = await MainActor.run { store.txs.contains { $0.id != snapshot.id && $0.serverId == sid } }
                            if localOwners.count == 1 && !alreadyBound {
                                try await MainActor.run { try store.acknowledge(snapshot, serverID: sid) }
                            }
                        }
                    }
                }
                let (pendingDeletes, pendingTxs) = await MainActor.run {
                    (store.deletedServerIds, store.txs.filter { tx in
                        tx.synced != true && !store.deletionIntents.contains(where: { $0.id == tx.id })
                    })
                }

                // 1) Process queued remote deletions one at a time.
                // ezBookkeeping uses SQLite; concurrent writes return
                // "database table is locked" and can lose success bookkeeping.
                var deletedCount = 0
                var failedCount = 0
                var firstErrorMessage: String?
                var deletionRecoveryAttempted = false
                var deletionRecoveryItems: [[String: Any]]?
                func recordFailure(_ error: Error, context: String) {
                    failedCount += 1
                    if firstErrorMessage == nil {
                        firstErrorMessage = error.localizedDescription
                    }
                    AppLog.sync.error("ez \(context, privacy: .public) failed domain=\(AppLog.domain(of: error), privacy: .public) code=\(AppLog.code(of: error), privacy: .public)")
                }

                if !pendingDeletes.isEmpty {
                    await MainActor.run {
                        store.syncProgress = "删除服务器记录 0/\(pendingDeletes.count)"
                        store.syncProgressValue = 0.10
                    }
                    for (idx, sid) in pendingDeletes.enumerated() {
                        do {
                            try await withLockedRetry {
                                try await deleteOne(serverId: sid, base: base, token: token, session: session)
                            }
                            deletedCount += 1
                            try await MainActor.run { try store.acknowledgeDeletion(serverID: sid) }
                        } catch {
                            let deleteError = error
                            // A lost delete response is complete only when a successful typed full list
                            // proves the ID absent. One snapshot per run can prove absence, never presence.
                            if !deletionRecoveryAttempted {
                                deletionRecoveryAttempted = true
                                if let result = try? await get(base, path: "api/v1/transactions/list/all.json", token: token, session: session),
                                   let rows = result as? [[String: Any]],
                                   rows.allSatisfy({ item in idString(item["id"]).map { !$0.isEmpty } ?? false }) {
                                    deletionRecoveryItems = rows
                                }
                            }
                            if let rows = deletionRecoveryItems, !rows.contains(where: { idString($0["id"]) == sid }) {
                                do {
                                    try await MainActor.run { try store.acknowledgeDeletion(serverID: sid) }
                                    deletedCount += 1
                                } catch { recordFailure(error, context: "delete acknowledgement") }
                            } else {
                                recordFailure(deleteError, context: "delete")
                            }
                        }
                        let doneDeletes = idx + 1, totalDeletes = pendingDeletes.count
                        await MainActor.run {
                            store.syncProgress = "删除服务器记录 \(doneDeletes)/\(totalDeletes)"
                            store.syncProgressValue = 0.10 + 0.10 * Double(doneDeletes) / Double(max(totalDeletes, 1))
                        }
                    }
                }

                // 2) Fetch accounts, categories and existing transactions in
                // parallel (reads are safe), then write serially. The pre-pull
                // also adopts a record that reached the server during an
                // earlier partially-failed sync instead of adding it again.
                var pushedCount = 0
                var modifiedCount = 0
                var skippedNoChangeCount = 0
                var adoptedCount = 0
                if !pendingTxs.isEmpty {
                    await MainActor.run {
                        store.syncProgress = "拉取账户和分类…"
                        store.syncProgressValue = 0.25
                    }
                    async let accountsReq = get(base, path: "api/v1/accounts/list.json", token: token, session: session)
                    async let expenseCatsReq = get(base, path: "api/v1/transaction/categories/list.json",
                                                   queryItems: [URLQueryItem(name: "type", value: "2")], token: token, session: session)
                    async let incomeCatsReq = get(base, path: "api/v1/transaction/categories/list.json",
                                                  queryItems: [URLQueryItem(name: "type", value: "1")], token: token, session: session)
                    async let existingReq = get(base, path: "api/v1/transactions/list/all.json", token: token, session: session)
                    let accounts = try await accountsReq as? [[String: Any]] ?? []
                    guard let accountId = resolveAccountId(from: accounts) else {
                        throw NSError(domain: "ezBookkeeping", code: 3,
                                      userInfo: [NSLocalizedDescriptionKey: "服务器上没有可用账户，请先在 ezBookkeeping 里建一个账户"])
                    }
                    let expenseTops = (try await expenseCatsReq as? [String: Any])?["2"] as? [[String: Any]] ?? []
                    let incomeTops = (try await incomeCatsReq as? [String: Any])?["1"] as? [[String: Any]] ?? []
                    let existingItems = try await existingReq as? [[String: Any]] ?? []

                    var existingById: [String: [String: Any]] = [:]
                    for item in existingItems {
                        if let serverId = idString(item["id"]), !serverId.isEmpty { existingById[serverId] = item }
                    }

                    struct Job { let tx: Tx; let categoryId: String; let accountId: String; let existingItem: [String: Any]? }
                    var jobs: [Job] = []
                    let pendingSnapshots = await MainActor.run { pendingTxs.map { store.creationSnapshot(id: $0.id) ?? $0 } }
                    for tx in pendingTxs {
                        if tx.serverId?.isEmpty ?? true {
                            let snapshot = await MainActor.run { store.creationSnapshot(id: tx.id) ?? tx }
                            let matches = existingItems.filter { matchesSnapshot($0, snapshot: snapshot) }
                            let uniqueLocalCount = pendingSnapshots.filter { other in
                                matches.first.map { matchesSnapshot($0, snapshot: other) } ?? false
                            }.count
                            if matches.count == 1, uniqueLocalCount <= 1,
                               let existingId = idString(matches[0]["id"]) {
                                let alreadyBound = await MainActor.run { store.txs.contains { $0.id != tx.id && $0.serverId == existingId } }
                                if !alreadyBound {
                                    try await MainActor.run { try store.acknowledge(snapshot, serverID: existingId) }
                                    adoptedCount += 1
                                    continue
                                }
                                recordFailure(LedgerStore.StorageError.conflictingID, context: "server ID already bound")
                                continue
                            }
                            if matches.count > 1 || uniqueLocalCount > 1 {
                                recordFailure(LedgerStore.StorageError.conflictingID, context: "ambiguous adoption")
                                continue
                            }
                        }
                        let tops = tx.type == .income ? incomeTops : expenseTops
                        guard let categoryId = resolveCategoryId(from: tops, name: tx.category) else {
                            let catErr = NSError(
                                domain: "ezBookkeeping",
                                code: 4,
                                userInfo: [NSLocalizedDescriptionKey: "服务器上没有可用的\(tx.type == .income ? "收入" : "支出")分类（\(tx.category)）"]
                            )
                            recordFailure(catErr, context: "category")
                            continue
                        }
                        let existingItem = tx.serverId.flatMap { existingById[$0] }
                        let existingAccountId = existingItem.flatMap {
                            idString($0["sourceAccountId"]) ?? idString(($0["sourceAccount"] as? [String: Any])?["id"])
                        }
                        let targetAccountId = (existingAccountId?.isEmpty == false) ? existingAccountId! : accountId
                        jobs.append(Job(tx: tx, categoryId: categoryId, accountId: targetAccountId, existingItem: existingItem))
                    }

                    let jobCount = jobs.count
                    await MainActor.run {
                        store.syncProgress = "推送账单 0/\(jobCount)"
                        store.syncProgressValue = 0.35
                    }
                    for (index, job) in jobs.enumerated() {
                        do {
                            var resolvedServerId: String?
                            if let sid = job.tx.serverId, !sid.isEmpty {
                                if let existingItem = job.existingItem,
                                   matchesExistingServerItem(existingItem, tx: job.tx, accountId: job.accountId, categoryId: job.categoryId) {
                                    skippedNoChangeCount += 1
                                } else {
                                    let result = try await withLockedRetry {
                                        try await modifyOne(job.tx, serverId: sid, accountId: job.accountId,
                                                            categoryId: job.categoryId, base: base, token: token, session: session)
                                    }
                                    switch result {
                                    case .updated:
                                        modifiedCount += 1
                                    case .skippedNoChange:
                                        skippedNoChangeCount += 1
                                    }
                                }
                                resolvedServerId = sid
                            } else {
                                try await MainActor.run { try store.prepareCreation(job.tx) }
                                resolvedServerId = try await withLockedRetry {
                                    try await addOne(job.tx, accountId: job.accountId,
                                                     categoryId: job.categoryId, base: base, token: token, session: session)
                                }
                                pushedCount += 1
                            }
                            let finalServerId = resolvedServerId
                            try await MainActor.run { try store.acknowledge(job.tx, serverID: finalServerId) }
                        } catch {
                            recordFailure(error, context: (job.tx.serverId?.isEmpty == false) ? "modify" : "add")
                        }
                        let doneJobs = index + 1, totalJobs = jobs.count
                        await MainActor.run {
                            store.syncProgress = "推送账单 \(doneJobs)/\(totalJobs)"
                            store.syncProgressValue = 0.35 + 0.45 * Double(doneJobs) / Double(max(totalJobs, 1))
                        }
                    }
                }

                await MainActor.run {
                    store.syncProgress = "拉取服务器账单…"
                    store.syncProgressValue = 0.85
                }
                // 3) Pull all and merge (dedupe by serverId first, then normalized time+amount+comment)
                let items = try await get(base, path: "api/v1/transactions/list/all.json", token: token, session: session) as? [[String: Any]] ?? []
                // Recover a successful creation whose HTTP response was lost, using its durable upload snapshot.
                for pending in pendingTxs where pending.serverId?.isEmpty ?? true {
                    guard let snapshot = await MainActor.run(body: { store.creationSnapshot(id: pending.id) }) else { continue }
                    let matches = items.filter { matchesSnapshot($0, snapshot: snapshot) }
                    if matches.count == 1, let sid = idString(matches[0]["id"]) {
                        let eligible = await MainActor.run {
                            !store.txs.contains { $0.id != snapshot.id && $0.serverId == sid } &&
                            pendingTxs.filter { matchesSnapshot(matches[0], snapshot: store.creationSnapshot(id: $0.id) ?? $0) }.count == 1
                        }
                        if eligible { try await MainActor.run { try store.acknowledge(snapshot, serverID: sid) } }
                    }
                }
                let finalPushedCount = pushedCount
                let finalModifiedCount = modifiedCount
                let finalSkippedNoChangeCount = skippedNoChangeCount
                let finalDeletedCount = deletedCount
                let finalAdoptedCount = adoptedCount
                let finalFailedCount = failedCount
                let finalFirstErrorMessage = firstErrorMessage
                try await MainActor.run {
                    var added = 0
                    let deletedSet = Set(store.deletedServerIds + pendingDeletes)
                    var knownServerIds = Set(store.txs.compactMap { $0.serverId }.filter { !$0.isEmpty })
                    var updatedTxs = store.txs
                    var toAdd: [Tx] = []
                    for it in items {
                        // Only import income (2) and expense (3); skip balance modify (1) and transfer (4)
                        let txTypeInt = parseInt(it["type"]) ?? 3
                        guard txTypeInt == 2 || txTypeInt == 3 else { continue }
                        guard let time = parseInt64(it["time"]), let amount = parseInt(it["sourceAmount"]) else { continue }
                        let serverId = idString(it["id"])
                        if let serverId, deletedSet.contains(serverId) { continue }
                        if store.deletionIntents.contains(where: { intent in
                            if let sid = intent.serverId, !sid.isEmpty { return sid == serverId }
                            return matchesSnapshot(it, snapshot: intent)
                        }) { continue }
                        if let serverId, knownServerIds.contains(serverId) { continue }

                        let comment = normalizeComment(it["comment"] as? String ?? "")
                        // Remote identities remain distinct even when amount, time and comment coincide.
                        if let sid = serverId, !sid.isEmpty {
                            let candidates = updatedTxs.indices.filter { index in
                                (updatedTxs[index].serverId?.isEmpty ?? true) && matchesSnapshot(it, snapshot: updatedTxs[index])
                            }
                            if candidates.count == 1 {
                                let index = candidates[0]
                                let remoteMatches = items.filter { matchesSnapshot($0, snapshot: updatedTxs[index]) }
                                if remoteMatches.count == 1 {
                                    updatedTxs[index].serverId = sid
                                    knownServerIds.insert(sid)
                                    continue
                                }
                            }
                            knownServerIds.insert(sid)
                        }
                        added += 1
                        let txType: TxType = txTypeInt == 2 ? .income : .expense
                        let cat = normalizedCategory((it["category"] as? [String: Any])?["name"] as? String ?? "其他", type: txType)
                        let split = TxSemantics.splitServerComment(comment)
                        toAdd.append(Tx(
                            type: txType,
                            amountCents: amount,
                            category: cat,
                            note: split.note,
                            merchant: split.merchant,
                            platform: "",
                            date: Date(timeIntervalSince1970: TimeInterval(time)),
                            source: "server",
                            synced: true,
                            serverId: serverId
                        ))
                    }

                    if !toAdd.isEmpty {
                        updatedTxs.append(contentsOf: toAdd)
                        updatedTxs.sort { $0.date > $1.date }
                    }
                    // Single assignment = single JSON write & single SwiftUI update
                    try store.replaceDurably(updatedTxs)
                    if finalFailedCount == 0 {
                        store.lastSyncAt = Date().timeIntervalSince1970
                    }
                    store.syncProgress = finalFailedCount == 0 ? "同步完成" : "部分同步完成（\(finalFailedCount) 笔待重试）"
                    store.syncProgressValue = 1
                    store.isSyncing = false
                    store.syncStartedAt = nil

                    var parts: [String] = []
                    if finalPushedCount > 0 { parts.append("推送 \(finalPushedCount) 笔") }
                    if finalModifiedCount > 0 { parts.append("更新 \(finalModifiedCount) 笔") }
                    if finalSkippedNoChangeCount > 0 { parts.append("无变更跳过 \(finalSkippedNoChangeCount) 笔") }
                    if finalDeletedCount > 0 { parts.append("删除 \(finalDeletedCount) 笔") }
                    if finalAdoptedCount > 0 { parts.append("服务器已有 \(finalAdoptedCount) 笔") }
                    parts.append("新拉取 \(added) 笔")
                    if finalFailedCount > 0 {
                        let detail = finalFirstErrorMessage.map { "：\($0)" } ?? ""
                        done?("部分同步完成：\(parts.joined(separator: "，"))；失败 \(finalFailedCount) 笔（可重试）\(detail)", false)
                    } else {
                        done?("同步完成：\(parts.joined(separator: "，"))（服务器共 \(items.count) 笔）", true)
                    }
                }
            } catch {
                AppLog.sync.error("ez sync failed domain=\(AppLog.domain(of: error), privacy: .public) code=\(AppLog.code(of: error), privacy: .public)")
                await MainActor.run {
                    store.isSyncing = false
                    store.syncProgress = ""
                    store.syncProgressValue = 0
                    store.syncStartedAt = nil
                    done?("同步失败：\(error.localizedDescription)", false)
                }
            }
        }
    }

    private static func matchesSnapshot(_ item: [String: Any], snapshot: Tx) -> Bool {
        guard parseInt64(item["time"]) == Int64(snapshot.date.timeIntervalSince1970),
              parseInt(item["sourceAmount"]) == snapshot.amountCents,
              parseInt(item["type"]) == (snapshot.type == .income ? 2 : 3) else { return false }
        let comment = normalizeComment(item["comment"] as? String ?? "")
        return [serverComment(note: snapshot.note, merchant: snapshot.merchant),
                legacyServerComment(note: snapshot.note, merchant: snapshot.merchant), snapshot.note]
            .map(normalizeComment).contains(comment)
    }

    // MARK: - Helpers

    /// Retry only explicit server-side SQLite lock failures. A timeout is
    /// not retried because the write may already have reached the server.
    private static func withLockedRetry<T>(_ operation: () async throws -> T) async throws -> T {
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                return try await operation()
            } catch {
                lastError = error
                let message = error.localizedDescription.lowercased()
                let isLocked = message.contains("database table is locked")
                    || message.contains("database operation failed")
                    || message.contains("operation failed")
                guard isLocked, attempt < 2 else { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 500_000_000)
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    private static func normalizeComment(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// ezBookkeeping comment 顺序：商品总结在前、商户在后（与流水大字/小字一致）
    static func serverComment(note: String, merchant: String) -> String {
        normalizeComment([note, merchant].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// 旧版 comment 顺序（商户在前），仅用于去重兼容存量数据
    static func legacyServerComment(note: String, merchant: String) -> String {
        normalizeComment([merchant, note].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private static func dedupeKey(ts: Int64, amount: Int, comment: String) -> String {
        "\(ts)|\(amount)|\(normalizeComment(comment))"
    }

    private static func apiURL(base: URL, path: String, queryItems: [URLQueryItem] = []) -> URL? {
        let baseString = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var comps = URLComponents(string: "\(baseString)/\(cleanPath)") else { return nil }
        if !queryItems.isEmpty { comps.queryItems = queryItems }
        return comps.url
    }

    private static func tzOffsetMinutes(for date: Date = Date()) -> Int {
        TimeZone.current.secondsFromGMT(for: date) / 60
    }

    private static func decodeEZResponse(data: Data, response: URLResponse, action: String) throws -> [String: Any] {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let obj, obj["success"] as? Bool == true {
            return obj
        }
        if let msg = obj?["errorMessage"] as? String, !msg.isEmpty {
            let code = (status > 0 && status != 200) ? " (HTTP \(status))" : ""
            throw NSError(domain: "ezBookkeeping", code: status == 401 ? 401 : 1,
                          userInfo: [NSLocalizedDescriptionKey: "\(action)失败：\(msg)\(code)"])
        }
        if status == 401 || status == 403 {
            throw NSError(domain: "ezBookkeeping", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "\(action)失败：Token 无效或没权限 (HTTP \(status))"])
        }
        if status >= 400 || status == 0 {
            throw NSError(domain: "ezBookkeeping", code: status,
                          userInfo: [NSLocalizedDescriptionKey: "\(action)失败：服务器返回异常 (HTTP \(status))"])
        }
        throw NSError(domain: "ezBookkeeping", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "\(action)失败：服务器返回格式不对或未确认成功"])
    }

    enum ModifyResult: Equatable {
        case updated
        case skippedNoChange
    }

    static func isNothingToUpdateError(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("nothing will be updated") || message.contains("nothing to update")
    }

    static func matchesExistingServerItem(_ item: [String: Any], tx: Tx, accountId: String, categoryId: String) -> Bool {
        let desiredType = tx.type == .income ? 2 : 3
        let desiredTime = Int64(tx.date.timeIntervalSince1970)
        let desiredComment = serverComment(note: tx.note, merchant: tx.merchant)
        let desiredOffset = tzOffsetMinutes(for: tx.date)

        guard let serverType = parseInt(item["type"]), serverType == desiredType,
              let serverCategoryId = idString(item["categoryId"]) ?? idString((item["category"] as? [String: Any])?["id"]),
              serverCategoryId == categoryId,
              let serverAccountId = idString(item["sourceAccountId"]) ?? idString((item["sourceAccount"] as? [String: Any])?["id"]),
              serverAccountId == accountId,
              let serverTime = parseInt64(item["time"]), serverTime == desiredTime,
              let serverAmount = parseInt(item["sourceAmount"]), serverAmount == tx.amountCents,
              let rawComment = item["comment"] as? String else {
            return false
        }
        if let serverOffset = parseInt(item["utcOffset"]), serverOffset != desiredOffset {
            return false
        }
        return normalizeComment(rawComment) == desiredComment
    }

    private static func addOne(_ tx: Tx, accountId: String, categoryId: String, base: URL, token: String, session: URLSession) async throws -> String? {
        guard let url = apiURL(base: base, path: "api/v1/transactions/add.json") else {
            throw URLError(.badURL)
        }
        let offset = tzOffsetMinutes(for: tx.date)
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("\(offset)", forHTTPHeaderField: "X-Timezone-Offset")
        let comment = serverComment(note: tx.note, merchant: tx.merchant)
        let body: [String: Any] = [
            "type": tx.type == .income ? 2 : 3,
            "utcOffset": offset,
            "categoryId": categoryId,
            "time": Int64(tx.date.timeIntervalSince1970),
            "sourceAccountId": accountId,
            "sourceAmount": tx.amountCents,
            "comment": comment,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        let obj = try decodeEZResponse(data: data, response: response, action: "入账")
        return idString((obj["result"] as? [String: Any])?["id"])
    }

    private static func modifyOne(_ tx: Tx, serverId: String, accountId: String, categoryId: String, base: URL, token: String, session: URLSession) async throws -> ModifyResult {
        guard let url = apiURL(base: base, path: "api/v1/transactions/modify.json") else {
            throw URLError(.badURL)
        }
        let offset = tzOffsetMinutes(for: tx.date)
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("\(offset)", forHTTPHeaderField: "X-Timezone-Offset")
        let comment = serverComment(note: tx.note, merchant: tx.merchant)
        let body: [String: Any] = [
            "id": serverId,
            "type": tx.type == .income ? 2 : 3,
            "utcOffset": offset,
            "categoryId": categoryId,
            "time": Int64(tx.date.timeIntervalSince1970),
            "sourceAccountId": accountId,
            "sourceAmount": tx.amountCents,
            "comment": comment,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        do {
            _ = try decodeEZResponse(data: data, response: response, action: "更新")
            return .updated
        } catch {
            if isNothingToUpdateError(error) {
                return .skippedNoChange
            }
            throw error
        }
    }

    private static func deleteOne(serverId: String, base: URL, token: String, session: URLSession) async throws {
        guard let url = apiURL(base: base, path: "api/v1/transactions/delete.json") else {
            throw URLError(.badURL)
        }
        let offset = tzOffsetMinutes()
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("\(offset)", forHTTPHeaderField: "X-Timezone-Offset")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["id": serverId])
        let (data, response) = try await session.data(for: req)
        _ = try decodeEZResponse(data: data, response: response, action: "删除")
    }

    private static func get(_ base: URL, path: String, queryItems: [URLQueryItem] = [], token: String, session: URLSession) async throws -> Any {
        guard let url = apiURL(base: base, path: path, queryItems: queryItems) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("\(tzOffsetMinutes())", forHTTPHeaderField: "X-Timezone-Offset")
        let (data, response) = try await session.data(for: req)
        let obj = try decodeEZResponse(data: data, response: response, action: "读取")
        return obj["result"] ?? [:]
    }

    private static func idString(_ v: Any?) -> String? {
        if let s = v as? String, !s.isEmpty { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    private static func parseInt64(_ v: Any?) -> Int64? {
        if let i = v as? Int64 { return i }
        if let i = v as? Int { return Int64(i) }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    private static func parseInt(_ v: Any?) -> Int? {
        guard let i64 = parseInt64(v), let i = Int(exactly: i64) else { return nil }
        return i
    }

    private static func resolveAccountId(from accounts: [[String: Any]]) -> String? {
        var fallback: String?
        for acc in accounts {
            let hidden = (acc["hidden"] as? Bool) == true
            let subs = acc["subAccounts"] as? [[String: Any]] ?? []
            let accType = parseInt(acc["type"]) ?? 1
            if accType == 2 || !subs.isEmpty {
                for sub in subs {
                    let subHidden = (sub["hidden"] as? Bool) == true
                    if let id = idString(sub["id"]) {
                        if !hidden && !subHidden { return id }
                        if fallback == nil { fallback = id }
                    }
                }
            } else if let id = idString(acc["id"]) {
                if !hidden { return id }
                if fallback == nil { fallback = id }
            }
        }
        return fallback
    }

    static func resolveCategoryId(from tops: [[String: Any]], name: String) -> String? {
        func normalizeLabel(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "-", with: "·")
                .replacingOccurrences(of: "/", with: "·")
                .replacingOccurrences(of: " ·", with: "·")
                .replacingOccurrences(of: "· ", with: "·")
        }
        func same(_ a: String, _ b: String) -> Bool {
            normalizeLabel(a).caseInsensitiveCompare(normalizeLabel(b)) == .orderedSame
        }

        let normName = normalizeLabel(name)
        let parts = normName.split(separator: "·", maxSplits: 1, omittingEmptySubsequences: true).map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let topPart: String? = parts.count == 2 ? parts[0] : nil
        let subPart: String? = parts.count == 2 ? parts[1] : nil

        struct TopEntry {
            let name: String
            let id: String?
            let hidden: Bool
            let subs: [(name: String, id: String, hidden: Bool)]
        }

        var entries: [TopEntry] = []
        var firstVisible: String?
        var firstAny: String?
        for top in tops {
            let topHidden = (top["hidden"] as? Bool) == true
            let topName = (top["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let topId = idString(top["id"])
            var subs: [(name: String, id: String, hidden: Bool)] = []
            for sub in (top["subCategories"] as? [[String: Any]] ?? []) {
                guard let sid = idString(sub["id"]) else { continue }
                let subHidden = (sub["hidden"] as? Bool) == true
                let subName = (sub["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                subs.append((subName, sid, subHidden))
                if firstAny == nil { firstAny = sid }
                if !topHidden && !subHidden && firstVisible == nil { firstVisible = sid }
            }
            if subs.isEmpty, let topId {
                if firstAny == nil { firstAny = topId }
                if !topHidden && firstVisible == nil { firstVisible = topId }
            }
            entries.append(TopEntry(name: topName, id: topId, hidden: topHidden, subs: subs))
        }

        // 1) Exact match against full "top·sub" across all entries (avoids parent/sub name collision).
        func matchFullSubPath(_ target: String) -> String? {
            var hiddenHit: String?
            for entry in entries {
                for sub in entry.subs where same("\(entry.name)·\(sub.name)", target) {
                    if !entry.hidden && !sub.hidden { return sub.id }
                    if hiddenHit == nil { hiddenHit = sub.id }
                }
            }
            return hiddenHit
        }

        func matchParentAndChild(parent: String, child: String) -> String? {
            var hiddenHit: String?
            for entry in entries where same(entry.name, parent) {
                for sub in entry.subs where same(sub.name, child) {
                    if !entry.hidden && !sub.hidden { return sub.id }
                    if hiddenHit == nil { hiddenHit = sub.id }
                }
            }
            return hiddenHit
        }

        func matchTop(_ target: String) -> String? {
            var hiddenHit: String?
            for entry in entries where same(entry.name, target) {
                // Prefer a subcategory with the exact same name as the parent before falling back to the first sub.
                let sameNameSub = entry.subs.first { same($0.name, target) && !$0.hidden }
                    ?? entry.subs.first { same($0.name, target) }
                let chosen = sameNameSub?.id
                    ?? entry.subs.first { !$0.hidden }?.id
                    ?? entry.subs.first?.id
                    ?? entry.id
                if let chosen {
                    if !entry.hidden { return chosen }
                    if hiddenHit == nil { hiddenHit = chosen }
                }
            }
            return hiddenHit
        }

        func matchSubName(_ target: String) -> String? {
            var hiddenHit: String?
            for entry in entries {
                for sub in entry.subs where same(sub.name, target) {
                    if !entry.hidden && !sub.hidden { return sub.id }
                    if hiddenHit == nil { hiddenHit = sub.id }
                }
            }
            return hiddenHit
        }

        // 1) Exact match against full "top·sub" across all entries
        if let hit = matchFullSubPath(normName) { return hit }
        // 2) Exact parent + child match for secondary categories (e.g. "餐饮·晚餐", "购物·数码")
        if let topPart, let subPart, let hit = matchParentAndChild(parent: topPart, child: subPart) { return hit }
        // 3) Exact top-level category match (preferring same-name sub over first sub; avoids "购物·其他" preempting top "其他")
        if let hit = matchTop(normName) { return hit }
        // 4) Standalone subcategory name across any top
        if let hit = matchSubName(normName) { return hit }
        // 5) Child subcategory name across any top (e.g. server nests "晚餐" under "饮食")
        if let subPart, let hit = matchSubName(subPart) { return hit }

        // 5) Fallback parent/alias mapping for 0.6.0 secondary categories when ezBookkeeping
        // server only has top-level/legacy category names (local LedgerStore keeps exact name).
        var fallbacks: [String] = []
        switch normName {
        case "餐饮·早餐": fallbacks = ["早餐", "餐饮"]
        case "餐饮·午餐": fallbacks = ["午餐", "餐饮"]
        case "餐饮·晚餐": fallbacks = ["晚餐", "餐饮"]
        case "零食", "水果", "烟酒": fallbacks = ["餐饮"]
        case "交通·地铁": fallbacks = ["地铁", "交通"]
        case "交通·充电": fallbacks = ["充电", "交通"]
        case "购物·数码": fallbacks = ["数码", "购物"]
        case "购物·服饰": fallbacks = ["服饰", "购物"]
        case "日常·理发": fallbacks = ["理发", "美容", "日用"]
        case "日常·电费": fallbacks = ["电费", "居住", "日用"]
        case "学习·考试": fallbacks = ["考试", "学习"]
        case "AI", "ai": fallbacks = ["软件", "其他"]
        default:
            if let subPart { fallbacks.append(subPart) }
            if let topPart { fallbacks.append(topPart) }
        }
        for cand in fallbacks {
            if let hit = matchFullSubPath(cand) ?? matchTop(cand) ?? matchSubName(cand) {
                return hit
            }
        }

        // 6) Prefer "其他" over an arbitrary first category (e.g. "餐饮") when truly unmapped.
        if !same(normName, "其他"), let otherHit = matchFullSubPath("其他") ?? matchTop("其他") ?? matchSubName("其他") {
            return otherHit
        }
        return firstVisible ?? firstAny
    }
}
