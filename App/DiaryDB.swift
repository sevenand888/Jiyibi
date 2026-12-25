import Foundation
import GRDB

enum DiaryDBError: LocalizedError {
    case openFailed(String)
    case execFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let m): return "日记数据库打开失败：\(m)"
        case .execFailed(let m): return "日记数据库执行失败：\(m)"
        case .prepareFailed(let m): return "日记数据库查询准备失败：\(m)"
        case .stepFailed(let m): return "日记数据库写入失败：\(m)"
        }
    }
}

/// Serialized SQLite store for diary entries, analysis reports, and sync cursor.
/// GRDB owns connection, transactions, migrations and queries in the existing
/// diary.sqlite file. Confirmation operations, conflicts and file cleanup use
/// local recovery tables; entry revisions and soft deletes retain their format.
/// WAL mode and NSFileProtectionComplete are preserved.
actor DiaryDB {
    static let shared = DiaryDB()

    private var queue: DatabaseQueue?
    private let customURL: URL?

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()

    init(databaseURL: URL? = nil) {
        self.customURL = databaseURL
    }

    private func dbFileURL() throws -> URL {
        if let customURL {
            let dir = customURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return customURL
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("Diary", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        applyCompleteProtection(to: dir)
        return dir.appendingPathComponent("diary.sqlite")
    }

    private func applyCompleteProtection(to url: URL) {
        let path = url.path
        guard FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: path)
    }

    private func protectDatabaseFiles(baseURL: URL) {
        applyCompleteProtection(to: baseURL)
        applyCompleteProtection(to: URL(fileURLWithPath: baseURL.path + "-wal"))
        applyCompleteProtection(to: URL(fileURLWithPath: baseURL.path + "-shm"))
    }

    private func openIfNeeded() throws -> DatabaseQueue {
        if let queue { return queue }
        let url = try dbFileURL()
        var config = Configuration()
        config.journalMode = .wal
        config.busyMode = .timeout(5)
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL;")
        }
        let opened: DatabaseQueue
        do {
            opened = try DatabaseQueue(path: url.path, configuration: config)
            try Self.migrator.migrate(opened)
        } catch {
            throw DiaryDBError.openFailed(String(describing: error))
        }
        queue = opened
        protectDatabaseFiles(baseURL: url)
        return opened
    }

    /// Baseline migration: the exact schema the raw-SQLite implementation
    /// created with CREATE TABLE IF NOT EXISTS + ensureColumn. Idempotent on
    /// existing databases; future schema changes add new migrations here.
    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("001-baseline") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS diary_entries (
                id TEXT PRIMARY KEY,
                day_key TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL,
                text TEXT NOT NULL,
                raw_text TEXT NOT NULL,
                source TEXT NOT NULL,
                mood_json TEXT NOT NULL DEFAULT '[]',
                topics_json TEXT NOT NULL DEFAULT '[]',
                people_json TEXT NOT NULL DEFAULT '[]',
                linked_tx_ids_json TEXT NOT NULL DEFAULT '[]',
                photos_json TEXT NOT NULL DEFAULT '[]',
                revision INTEGER NOT NULL DEFAULT 1,
                deleted_at INTEGER,
                sync_state TEXT NOT NULL DEFAULT 'dirty',
                server_seq INTEGER NOT NULL DEFAULT 0
            );
            """)
            try ensureColumn(db, table: "diary_entries", column: "photos_json", definition: "TEXT NOT NULL DEFAULT '[]'")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_diary_day ON diary_entries(day_key, created_at);")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_diary_sync ON diary_entries(sync_state);")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_diary_deleted ON diary_entries(deleted_at);")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS analysis_reports (
                id TEXT PRIMARY KEY,
                period_start TEXT NOT NULL,
                period_end TEXT NOT NULL,
                title TEXT NOT NULL,
                body_markdown TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                read_at INTEGER
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_report_end ON analysis_reports(period_end DESC);")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS daily_digests (
                logical_date TEXT PRIMARY KEY,
                text TEXT NOT NULL,
                generated_at INTEGER,
                source_fragment_ids_json TEXT NOT NULL DEFAULT '[]',
                source_fingerprint TEXT NOT NULL DEFAULT '',
                edited_manually INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL,
                revision INTEGER NOT NULL DEFAULT 1,
                sync_state TEXT NOT NULL DEFAULT 'dirty',
                server_seq INTEGER NOT NULL DEFAULT 0
            );
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_digest_sync ON daily_digests(sync_state);")

            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS sync_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                last_sync_at INTEGER NOT NULL DEFAULT 0,
                server_cursor INTEGER NOT NULL DEFAULT 0,
                last_reports_since INTEGER NOT NULL DEFAULT 0,
                digest_cursor INTEGER NOT NULL DEFAULT 0
            );
            """)
            try ensureColumn(db, table: "sync_state", column: "digest_cursor", definition: "INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "INSERT OR IGNORE INTO sync_state(id, last_sync_at, server_cursor, last_reports_since, digest_cursor) VALUES (1, 0, 0, 0, 0);")
        }
        migrator.registerMigration("002-diary-confirmation-outbox") { db in
            try db.execute(sql: """
            CREATE TABLE diary_confirmations (
                entry_id TEXT PRIMARY KEY, payload BLOB NOT NULL
            );
            """)
        }
        migrator.registerMigration("003-diary-persistent-conflicts") { db in
            try db.execute(sql: """
            CREATE TABLE diary_conflicts (
                kind TEXT NOT NULL, item_id TEXT NOT NULL, payload BLOB NOT NULL,
                PRIMARY KEY(kind, item_id)
            );
            UPDATE sync_state SET server_cursor = 0
            WHERE EXISTS (SELECT 1 FROM diary_entries WHERE sync_state = 'conflict');
            UPDATE sync_state SET digest_cursor = 0
            WHERE EXISTS (SELECT 1 FROM daily_digests WHERE sync_state = 'conflict');
            """)
        }
        migrator.registerMigration("004-diary-photo-cleanup") { db in
            try db.execute(sql: "CREATE TABLE diary_photo_cleanup (file_name TEXT PRIMARY KEY)")
        }
        migrator.registerMigration("005-sync-scope-and-pending-reads") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS sync_scope_state (
                scope_key TEXT PRIMARY KEY,
                server_instance_id TEXT NOT NULL DEFAULT '',
                recovery_generation INTEGER NOT NULL DEFAULT 1,
                entries_cursor INTEGER NOT NULL DEFAULT 0,
                digests_cursor INTEGER NOT NULL DEFAULT 0,
                reports_seq_cursor INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS pending_report_reads (
                server_scope TEXT NOT NULL,
                report_id TEXT NOT NULL,
                read_at_ms INTEGER NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_error TEXT NOT NULL DEFAULT '',
                created_at INTEGER NOT NULL,
                PRIMARY KEY(server_scope, report_id)
            );
            """)
        }
        return migrator
    }

    private static func ensureColumn(_ db: Database, table: String, column: String, definition: String) throws {
        let columns = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?)", arguments: [table])
        if !columns.contains(column) {
            try db.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
        }
    }

    // MARK: - Access helpers (preserve DiaryDBError surface)

    private func read<T>(_ body: (Database) throws -> T) throws -> T {
        let queue = try openIfNeeded()
        do {
            return try queue.read(body)
        } catch let error as DiaryDBError {
            throw error
        } catch {
            throw DiaryDBError.prepareFailed(String(describing: error))
        }
    }

    private func write<T>(_ body: (Database) throws -> T) throws -> T {
        let queue = try openIfNeeded()
        do {
            return try queue.write(body)
        } catch let error as DiaryDBError {
            throw error
        } catch {
            throw DiaryDBError.stepFailed(String(describing: error))
        }
    }

    // MARK: - Value helpers

    private static func encodeJSON<T: Encodable>(_ value: T, fallback: String = "[]") -> String {
        guard let data = try? encoder.encode(value),
              let str = String(data: data, encoding: .utf8) else { return fallback }
        return str
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from str: String, fallback: T) -> T {
        guard let data = str.data(using: .utf8),
              let value = try? decoder.decode(type, from: data) else { return fallback }
        return value
    }

    private static func ms(from date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func date(fromMs value: Int64) -> Date {
        Date(timeIntervalSince1970: Double(value) / 1000.0)
    }

    private static func string(_ row: Row, _ column: String) -> String {
        let value: String? = row[column]
        return value ?? ""
    }

    private static func int64(_ row: Row, _ column: String) -> Int64 {
        let value: Int64? = row[column]
        return value ?? 0
    }

    private static func optionalInt64(_ row: Row, _ column: String) -> Int64? {
        let value: Int64? = row[column]
        return value
    }

    private static let entryColumns = """
        id, day_key, created_at, updated_at, text, raw_text, source,
        mood_json, topics_json, people_json, linked_tx_ids_json,
        revision, deleted_at, sync_state, server_seq, photos_json
        """

    private static func mapEntry(_ row: Row) -> DiaryEntry? {
        guard let id = UUID(uuidString: string(row, "id")) else { return nil }
        let txStrings = decodeJSON([String].self, from: string(row, "linked_tx_ids_json"), fallback: [])
        return DiaryEntry(
            id: id,
            dayKey: string(row, "day_key"),
            createdAt: date(fromMs: int64(row, "created_at")),
            updatedAt: date(fromMs: int64(row, "updated_at")),
            text: string(row, "text"),
            rawText: string(row, "raw_text"),
            source: DiaryEntrySource(rawValue: string(row, "source")) ?? .text,
            mood: decodeJSON([String].self, from: string(row, "mood_json"), fallback: []),
            topics: decodeJSON([String].self, from: string(row, "topics_json"), fallback: []),
            people: decodeJSON([String].self, from: string(row, "people_json"), fallback: []),
            linkedTxIds: txStrings.compactMap { UUID(uuidString: $0) },
            photos: decodeJSON([DiaryPhoto].self, from: string(row, "photos_json"), fallback: []),
            revision: Int(int64(row, "revision")),
            deletedAt: optionalInt64(row, "deleted_at").map { date(fromMs: $0) },
            syncState: DiarySyncState(rawValue: string(row, "sync_state")) ?? .dirty,
            serverSeq: int64(row, "server_seq")
        )
    }

    // MARK: - Entries CRUD

    func upsertEntry(_ entry: DiaryEntry) throws {
        try write { db in try Self.upsertEntry(entry, in: db) }
    }

    private static func upsertEntry(_ entry: DiaryEntry, in db: Database) throws {
        let previous = try fetchEntry(entry.id, in: db)
            try db.execute(sql: """
            INSERT INTO diary_entries(
                id, day_key, created_at, updated_at, text, raw_text, source,
                mood_json, topics_json, people_json, linked_tx_ids_json,
                revision, deleted_at, sync_state, server_seq, photos_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                day_key = excluded.day_key,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                text = excluded.text,
                raw_text = excluded.raw_text,
                source = excluded.source,
                mood_json = excluded.mood_json,
                topics_json = excluded.topics_json,
                people_json = excluded.people_json,
                linked_tx_ids_json = excluded.linked_tx_ids_json,
                revision = excluded.revision,
                deleted_at = excluded.deleted_at,
                sync_state = excluded.sync_state,
                server_seq = excluded.server_seq,
                photos_json = excluded.photos_json;
            """, arguments: [
                entry.id.uuidString.lowercased(),
                entry.dayKey,
                Self.ms(from: entry.createdAt),
                Self.ms(from: entry.updatedAt),
                entry.text,
                entry.rawText,
                entry.source.rawValue,
                Self.encodeJSON(entry.mood),
                Self.encodeJSON(entry.topics),
                Self.encodeJSON(entry.people),
                Self.encodeJSON(entry.linkedTxIds.map { $0.uuidString.lowercased() }),
                Int64(entry.revision),
                entry.deletedAt.map { Self.ms(from: $0) },
                entry.syncState.rawValue,
                entry.serverSeq,
                Self.encodeJSON(entry.photos),
            ])
        let retained = Set(entry.isDeleted ? [] : entry.photos.map(\.localFileName))
        for photo in previous?.photos ?? [] where !photo.localFileName.isEmpty && !retained.contains(photo.localFileName) {
            try db.execute(sql: "INSERT OR IGNORE INTO diary_photo_cleanup(file_name) VALUES (?)", arguments: [photo.localFileName])
        }
        if let data = try Data.fetchOne(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'entry' AND item_id = ?", arguments: [entry.id.uuidString.lowercased()]) {
            var conflict = try decoder.decode(DiaryConflictItem.self, from: data)
            conflict.local = entry
            try saveConflict(conflict, kind: "entry", id: entry.id.uuidString.lowercased(), in: db)
        }
    }

    func fetchEntry(id: UUID) throws -> DiaryEntry? {
        try read { db in
            let row = try Row.fetchOne(db, sql: """
            SELECT \(Self.entryColumns)
            FROM diary_entries WHERE id = ? LIMIT 1;
            """, arguments: [id.uuidString.lowercased()])
            return row.flatMap { Self.mapEntry($0) }
        }
    }

    func fetchActiveEntries() throws -> [DiaryEntry] {
        try read { db in
            try Row.fetchAll(db, sql: """
            SELECT \(Self.entryColumns)
            FROM diary_entries
            WHERE deleted_at IS NULL
            ORDER BY day_key DESC, created_at DESC;
            """).compactMap { Self.mapEntry($0) }
        }
    }

    func fetchUnsyncedEntries() throws -> [DiaryEntry] {
        try read { db in
            try Row.fetchAll(db, sql: """
            SELECT \(Self.entryColumns)
            FROM diary_entries
            WHERE sync_state IN ('dirty', 'localOnly')
            ORDER BY updated_at ASC;
            """).compactMap { Self.mapEntry($0) }
        }
    }

    func fetchActiveEntries(forDayKey dayKey: String) throws -> [DiaryEntry] {
        try read { db in
            try Row.fetchAll(db, sql: """
            SELECT \(Self.entryColumns)
            FROM diary_entries
            WHERE deleted_at IS NULL AND day_key = ?
            ORDER BY created_at ASC;
            """, arguments: [dayKey]).compactMap { Self.mapEntry($0) }
        }
    }

    @discardableResult
    func markEntriesSynced(snapshots: [DiaryEntry], acceptedIDs: [UUID], serverSeq: Int64) throws -> Int {
        try write { db in try Self.ackEntries(snapshots, accepted: Set(acceptedIDs), seq: serverSeq, in: db) }
    }

    private static func ackEntries(_ snapshots: [DiaryEntry], accepted: Set<UUID>, seq: Int64, in db: Database) throws -> Int {
        var count = 0
        for entry in snapshots where accepted.contains(entry.id) {
            try db.execute(sql: """
            UPDATE diary_entries SET sync_state = 'synced', server_seq = MAX(server_seq, ?)
            WHERE id = ? AND revision = ? AND updated_at = ? AND sync_state IN ('dirty', 'localOnly');
            """, arguments: [seq, entry.id.uuidString.lowercased(), entry.revision, ms(from: entry.updatedAt)])
            count += db.changesCount
        }
        return count
    }

    // MARK: - Analysis Reports

    func upsertReports(_ reports: [DiaryAnalysisReport]) throws {
        try write { db in try Self.upsertReports(reports, in: db) }
    }

    private static func upsertReports(_ reports: [DiaryAnalysisReport], in db: Database) throws {
            for r in reports {
                try db.execute(sql: """
                INSERT INTO analysis_reports(id, period_start, period_end, title, body_markdown, created_at, read_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    period_start = excluded.period_start,
                    period_end = excluded.period_end,
                    title = excluded.title,
                    body_markdown = excluded.body_markdown,
                    created_at = excluded.created_at,
                    read_at = COALESCE(analysis_reports.read_at, excluded.read_at);
                """, arguments: [
                    r.id,
                    r.periodStart,
                    r.periodEnd,
                    r.title,
                    r.bodyMarkdown,
                    Self.ms(from: r.createdAt),
                    r.readAt.map { Self.ms(from: $0) },
                ])
            }
    }

    func fetchReports() throws -> [DiaryAnalysisReport] {
        try read { db in
            try Row.fetchAll(db, sql: """
            SELECT id, period_start, period_end, title, body_markdown, created_at, read_at
            FROM analysis_reports
            ORDER BY period_end DESC, created_at DESC;
            """).map { row in
                DiaryAnalysisReport(
                    id: Self.string(row, "id"),
                    periodStart: Self.string(row, "period_start"),
                    periodEnd: Self.string(row, "period_end"),
                    title: Self.string(row, "title"),
                    bodyMarkdown: Self.string(row, "body_markdown"),
                    createdAt: Self.date(fromMs: Self.int64(row, "created_at")),
                    readAt: Self.optionalInt64(row, "read_at").map { Self.date(fromMs: $0) }
                )
            }
        }
    }

    func markReportRead(id: String, readAt: Date) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE analysis_reports SET read_at = ? WHERE id = ?;",
                arguments: [Self.ms(from: readAt), id]
            )
        }
    }

    // MARK: - Daily Digests CRUD

    private static let digestColumns = """
        logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
        edited_manually, updated_at, revision, sync_state, server_seq
        """

    private static func mapDigest(_ row: Row) -> DiaryDailyDigest {
        let idStrings = decodeJSON([String].self, from: string(row, "source_fragment_ids_json"), fallback: [])
        return DiaryDailyDigest(
            logicalDate: string(row, "logical_date"),
            text: string(row, "text"),
            generatedAt: optionalInt64(row, "generated_at").map { date(fromMs: $0) },
            sourceFragmentIds: idStrings.compactMap { UUID(uuidString: $0) },
            sourceFingerprint: string(row, "source_fingerprint"),
            editedManually: int64(row, "edited_manually") != 0,
            updatedAt: date(fromMs: int64(row, "updated_at")),
            revision: Int(int64(row, "revision")),
            syncState: DiarySyncState(rawValue: string(row, "sync_state")) ?? .dirty,
            serverSeq: int64(row, "server_seq")
        )
    }

    func upsertDigest(_ digest: DiaryDailyDigest) throws {
        try write { db in try Self.upsertDigest(digest, in: db) }
    }

    private static func upsertDigest(_ digest: DiaryDailyDigest, in db: Database) throws {
            try db.execute(sql: """
            INSERT INTO daily_digests(
                logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
                edited_manually, updated_at, revision, sync_state, server_seq
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(logical_date) DO UPDATE SET
                text = excluded.text,
                generated_at = excluded.generated_at,
                source_fragment_ids_json = excluded.source_fragment_ids_json,
                source_fingerprint = excluded.source_fingerprint,
                edited_manually = excluded.edited_manually,
                updated_at = excluded.updated_at,
                revision = excluded.revision,
                sync_state = excluded.sync_state,
                server_seq = excluded.server_seq;
            """, arguments: [
                digest.logicalDate,
                digest.text,
                digest.generatedAt.map { Self.ms(from: $0) },
                Self.encodeJSON(digest.sourceFragmentIds.map { $0.uuidString.lowercased() }),
                digest.sourceFingerprint,
                Int64(digest.editedManually ? 1 : 0),
                Self.ms(from: digest.updatedAt),
                Int64(max(1, digest.revision)),
                digest.syncState.rawValue,
                digest.serverSeq,
            ])
        if let data = try Data.fetchOne(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'digest' AND item_id = ?", arguments: [digest.logicalDate]) {
            var conflict = try decoder.decode(DiaryDigestConflictItem.self, from: data)
            conflict.local = digest
            try saveConflict(conflict, kind: "digest", id: digest.logicalDate, in: db)
        }
    }

    func fetchDigest(logicalDate: String) throws -> DiaryDailyDigest? {
        try read { db in
            let row = try Row.fetchOne(db, sql: """
            SELECT \(Self.digestColumns)
            FROM daily_digests WHERE logical_date = ? LIMIT 1;
            """, arguments: [logicalDate])
            return row.map { Self.mapDigest($0) }
        }
    }

    func fetchAllDigests() throws -> [DiaryDailyDigest] {
        try read { db in
            try Row.fetchAll(db, sql: """
            SELECT \(Self.digestColumns)
            FROM daily_digests
            ORDER BY logical_date DESC;
            """).map { Self.mapDigest($0) }
        }
    }

    func fetchUnsyncedDigests() throws -> [DiaryDailyDigest] {
        try read { db in
            try Row.fetchAll(db, sql: """
            SELECT \(Self.digestColumns)
            FROM daily_digests
            WHERE sync_state IN ('dirty', 'localOnly')
            ORDER BY updated_at ASC;
            """).map { Self.mapDigest($0) }
        }
    }

    @discardableResult
    func markDigestsSynced(snapshots: [DiaryDailyDigest], acceptedDates: [String], serverSeq: Int64) throws -> Int {
        try write { db in try Self.ackDigests(snapshots, accepted: Set(acceptedDates), seq: serverSeq, in: db) }
    }

    private static func ackDigests(_ snapshots: [DiaryDailyDigest], accepted: Set<String>, seq: Int64, in db: Database) throws -> Int {
        var count = 0
        for digest in snapshots where accepted.contains(digest.logicalDate) {
            try db.execute(sql: """
            UPDATE daily_digests SET sync_state = 'synced', server_seq = MAX(server_seq, ?)
            WHERE logical_date = ? AND revision = ? AND updated_at = ? AND sync_state IN ('dirty', 'localOnly');
            """, arguments: [seq, digest.logicalDate, digest.revision, ms(from: digest.updatedAt)])
            count += db.changesCount
        }
        return count
    }

    // MARK: - Sync State

    func fetchSyncState() throws -> DiarySyncStateRecord {
        try read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT last_sync_at, server_cursor, last_reports_since, digest_cursor FROM sync_state WHERE id = 1;") else {
                return DiarySyncStateRecord()
            }
            return DiarySyncStateRecord(
                lastSyncAt: Self.int64(row, "last_sync_at"),
                serverCursor: Self.int64(row, "server_cursor"),
                lastReportsSince: Self.int64(row, "last_reports_since"),
                digestCursor: Self.int64(row, "digest_cursor")
            )
        }
    }

    func saveSyncState(_ state: DiarySyncStateRecord) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE sync_state SET last_sync_at = ?, server_cursor = ?, last_reports_since = ?, digest_cursor = ? WHERE id = 1;",
                arguments: [state.lastSyncAt, state.serverCursor, state.lastReportsSince, state.digestCursor]
            )
        }
    }
    // MARK: - Durable confirmation

    func prepareConfirmation(entry: DiaryEntry, transactions: [Tx], newTransactionIDs: [UUID] = []) throws -> DiaryPendingConfirmation {
        try write { db in
            if let data = try Data.fetchOne(db, sql: "SELECT payload FROM diary_confirmations WHERE entry_id = ?", arguments: [entry.id.uuidString.lowercased()]) {
                return try Self.decoder.decode(DiaryPendingConfirmation.self, from: data)
            }
            let pending = DiaryPendingConfirmation(entry: entry, transactions: transactions, newTransactionIDs: newTransactionIDs)
            let payload = try Self.encoder.encode(pending)
            // Use exactly the decoded durable representation for the first ledger write too.
            let durable = try Self.decoder.decode(DiaryPendingConfirmation.self, from: payload)
            try db.execute(sql: "INSERT INTO diary_confirmations(entry_id, payload) VALUES (?, ?)", arguments: [entry.id.uuidString.lowercased(), payload])
            return durable
        }
    }

    func fetchPendingConfirmations() throws -> [DiaryPendingConfirmation] {
        try read { db in
            try Data.fetchAll(db, sql: "SELECT payload FROM diary_confirmations ORDER BY entry_id")
                .map { try Self.decoder.decode(DiaryPendingConfirmation.self, from: $0) }
        }
    }

    @discardableResult
    func finishConfirmation(entryID: UUID) throws -> DiaryPendingConfirmation? {
        try write { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT payload FROM diary_confirmations WHERE entry_id = ?", arguments: [entryID.uuidString.lowercased()]) else { return nil }
            let pending = try Self.decoder.decode(DiaryPendingConfirmation.self, from: data)
            // A repeated completion never overwrites an already edited confirmed entry.
            if try Self.fetchEntry(entryID, in: db) == nil {
                try Self.upsertEntry(pending.entry, in: db)
            }
            try db.execute(sql: "DELETE FROM diary_confirmations WHERE entry_id = ?", arguments: [entryID.uuidString.lowercased()])
            return pending
        }
    }

    // MARK: - Atomic photo metadata mutations

    func updatePhotoUploadResults(entryID: UUID, expectedPhotos: [DiaryPhoto], uploaded: [UUID: DiaryOSSUploadResult], failed: [UUID: String]) throws -> [DiaryPhoto] {
        try write { db in
            guard var latest = try Self.fetchEntry(entryID, in: db), !latest.isDeleted else { return [] }
            var changed = false
            var metadataChanged = false
            var candidates: [DiaryPhoto] = []
            for index in latest.photos.indices {
                let photo = latest.photos[index]
                guard let expected = expectedPhotos.first(where: { $0.id == photo.id }),
                      expected.localFileName == photo.localFileName,
                      expected.createdAt == photo.createdAt,
                      !photo.hasRemoteURL else { continue }
                if let result = uploaded[photo.id] {
                    latest.photos[index].ossKey = result.ossKey
                    latest.photos[index].ossURL = result.ossURL
                    latest.photos[index].uploadState = .uploaded
                    latest.photos[index].lastUploadError = nil
                    metadataChanged = true
                    changed = true
                    candidates.append(latest.photos[index])
                } else if let error = failed[photo.id] {
                    latest.photos[index].uploadState = .failed
                    latest.photos[index].lastUploadError = error
                    changed = true
                }
            }
            if changed {
                if metadataChanged {
                    latest.revision += 1
                    latest.updatedAt = Date()
                    if latest.syncState != .conflict { latest.syncState = .dirty }
                }
                try Self.upsertEntry(latest, in: db)
            }
            return candidates
        }
    }

    @discardableResult
    func markPhotoSlimmed(entryID: UUID, photoID: UUID, expectedFileName: String) throws -> Bool {
        try write { db in
            guard var latest = try Self.fetchEntry(entryID, in: db), !latest.isDeleted,
                  let index = latest.photos.firstIndex(where: { $0.id == photoID && $0.localFileName == expectedFileName && $0.hasRemoteURL }) else { return false }
            latest.photos[index].isLocalSlimmed = true
            try Self.upsertEntry(latest, in: db)
            return true
        }
    }

    func fetchPendingPhotoDeletions() throws -> [String] {
        try read { db in try String.fetchAll(db, sql: "SELECT file_name FROM diary_photo_cleanup ORDER BY file_name") }
    }

    func finishPhotoDeletion(_ fileName: String) throws {
        try write { db in try db.execute(sql: "DELETE FROM diary_photo_cleanup WHERE file_name = ?", arguments: [fileName]) }
    }

    func isLocalPhotoReferenced(_ fileName: String) throws -> Bool {
        try read { db in
            let entries = try Row.fetchAll(db, sql: "SELECT \(Self.entryColumns) FROM diary_entries WHERE deleted_at IS NULL").compactMap(Self.mapEntry)
            if entries.contains(where: { $0.photos.contains(where: { $0.localFileName == fileName }) }) { return true }
            let conflicts = try Data.fetchAll(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'entry'")
                .map { try Self.decoder.decode(DiaryConflictItem.self, from: $0) }
            if conflicts.contains(where: { conflict in
                (conflict.local.photos + conflict.remote.photos).contains { $0.localFileName == fileName }
            }) { return true }
            let pending = try Data.fetchAll(db, sql: "SELECT payload FROM diary_confirmations").map { try Self.decoder.decode(DiaryPendingConfirmation.self, from: $0) }
            return pending.contains { $0.entry.photos.contains { $0.localFileName == fileName } }
        }
    }

    // MARK: - Atomic response application and persistent conflicts

    private static func fetchEntry(_ id: UUID, in db: Database) throws -> DiaryEntry? {
        try Row.fetchOne(db, sql: "SELECT \(entryColumns) FROM diary_entries WHERE id = ?", arguments: [id.uuidString.lowercased()]).flatMap(mapEntry)
    }

    private static func fetchDigest(_ date: String, in db: Database) throws -> DiaryDailyDigest? {
        try Row.fetchOne(db, sql: "SELECT \(digestColumns) FROM daily_digests WHERE logical_date = ?", arguments: [date]).map(mapDigest)
    }

    private static func saveConflict<T: Encodable>(_ value: T, kind: String, id: String, in db: Database) throws {
        try db.execute(sql: "INSERT INTO diary_conflicts(kind, item_id, payload) VALUES (?, ?, ?) ON CONFLICT(kind, item_id) DO UPDATE SET payload = excluded.payload", arguments: [kind, id, try encoder.encode(value)])
    }

    func fetchPendingConflicts() throws -> DiaryPersistedConflicts {
        try read { db in
            let entries = try Data.fetchAll(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'entry' ORDER BY item_id").map { try Self.decoder.decode(DiaryConflictItem.self, from: $0) }
            let digests = try Data.fetchAll(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'digest' ORDER BY item_id").map { try Self.decoder.decode(DiaryDigestConflictItem.self, from: $0) }
            return DiaryPersistedConflicts(entries: entries, digests: digests)
        }
    }

    func resolveConflict(_ shown: DiaryConflictItem, keepLocal: Bool) throws {
        try write { db in
            guard let local = try Self.fetchEntry(shown.id, in: db),
                  local.revision == shown.local.revision,
                  Self.ms(from: local.updatedAt) == Self.ms(from: shown.local.updatedAt),
                  local.contentEquals(shown.local),
                  let data = try Data.fetchOne(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'entry' AND item_id = ?", arguments: [shown.id.uuidString.lowercased()]),
                  try Self.decoder.decode(DiaryConflictItem.self, from: data) == shown else {
                throw DiaryDBError.stepFailed("冲突内容已更新，请重新查看后选择")
            }
            var resolved = keepLocal ? local : shown.remote
            resolved.revision = max(local.revision, shown.remote.revision) + (keepLocal ? 1 : 0)
            if keepLocal { resolved.updatedAt = Date() }
            resolved.syncState = keepLocal ? .dirty : .synced
            if resolved.isDeleted { resolved.photos = resolved.photos.map { var p = $0; p.localFileName = ""; return p } }
            try Self.upsertEntry(resolved, in: db)
            try db.execute(sql: "DELETE FROM diary_conflicts WHERE kind = 'entry' AND item_id = ?", arguments: [shown.id.uuidString.lowercased()])
        }
    }

    func resolveDigestConflict(_ shown: DiaryDigestConflictItem, keepLocal: Bool) throws {
        try write { db in
            guard let local = try Self.fetchDigest(shown.id, in: db),
                  local.revision == shown.local.revision,
                  Self.ms(from: local.updatedAt) == Self.ms(from: shown.local.updatedAt),
                  local.contentEquals(shown.local),
                  let data = try Data.fetchOne(db, sql: "SELECT payload FROM diary_conflicts WHERE kind = 'digest' AND item_id = ?", arguments: [shown.id]),
                  try Self.decoder.decode(DiaryDigestConflictItem.self, from: data) == shown else {
                throw DiaryDBError.stepFailed("冲突内容已更新，请重新查看后选择")
            }
            var resolved = keepLocal ? local : shown.remote
            resolved.revision = max(local.revision, shown.remote.revision) + (keepLocal ? 1 : 0)
            if keepLocal { resolved.updatedAt = Date() }
            resolved.syncState = keepLocal ? .dirty : .synced
            try Self.upsertDigest(resolved, in: db)
            try db.execute(sql: "DELETE FROM diary_conflicts WHERE kind = 'digest' AND item_id = ?", arguments: [shown.id])
        }
    }

    func applySyncResponse(_ response: DiarySyncResponsePayload, entrySnapshots: [DiaryEntry], digestSnapshots: [DiaryDailyDigest]) throws -> DiarySyncApplicationResult {
        try write { db in
            let explicitEntryIDs = Set(response.conflicts.map { $0.serverEntry.id.lowercased() })
            let explicitDigestDates = Set(response.digestConflicts.map { $0.serverDigest.logicalDate })
            let accepted = Set(response.acceptedIds.compactMap(UUID.init(uuidString:))).subtracting(explicitEntryIDs.compactMap(UUID.init(uuidString:)))
            let acknowledgedEntries = try Self.ackEntries(entrySnapshots, accepted: accepted, seq: response.serverCursor, in: db)
            let acknowledgedDigests = try Self.ackDigests(digestSnapshots, accepted: Set(response.digestAcceptedIds).subtracting(explicitDigestDates), seq: response.digestCursor, in: db)
            var files: [String] = []

            func mergeEntry(_ payload: DiarySyncEntryPayload, explicitReason: String? = nil) throws {
                guard var remote = payload.toDiaryEntry(syncState: .synced),
                      !payload.dayKey.isEmpty,
                      payload.photos.allSatisfy({ UUID(uuidString: $0.id) != nil }),
                      Set(payload.photos.map { $0.id.lowercased() }).count == payload.photos.count,
                      payload.linkedTxIds.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                    throw DiaryDBError.stepFailed("服务器日记 ID 无效，同步游标保持原位")
                }
                let local = try Self.fetchEntry(remote.id, in: db)
                if let local { remote.photos = DiaryPhoto.mergeRemote(local: local.photos, remote: remote.photos) }
                let outcome: DiaryMergeOutcome
                if let local, explicitReason != nil, local.syncState != .synced {
                    outcome = .conflict(local: local, remote: remote)
                } else { outcome = DiaryDraftGuard.resolveRemoteMerge(local: local, remote: remote) }
                switch outcome {
                case .inserted, .updatedFromRemote:
                    if remote.isDeleted {
                        files.append(contentsOf: (local?.photos ?? []).map(\.localFileName).filter { !$0.isEmpty })
                        remote.photos = remote.photos.map { var p = $0; p.localFileName = ""; return p }
                    }
                    try Self.upsertEntry(remote, in: db)
                case .conflict(var local, let remote):
                    local.syncState = .conflict
                    try Self.upsertEntry(local, in: db)
                    try Self.saveConflict(DiaryConflictItem(local: local, remote: remote, reason: explicitReason ?? "local_and_remote_changed"), kind: "entry", id: local.id.uuidString.lowercased(), in: db)
                case .keptLocalNewer, .unchanged: break
                }
            }
            func mergeDigest(_ payload: DiarySyncDigestPayload, explicitReason: String? = nil) throws {
                guard !payload.logicalDate.isEmpty,
                      payload.sourceFragmentIds.allSatisfy({ UUID(uuidString: $0) != nil }) else {
                    throw DiaryDBError.stepFailed("服务器整理稿日期或片段 ID 无效，同步游标保持原位")
                }
                let remote = payload.toDigest(syncState: .synced)
                let local = try Self.fetchDigest(remote.logicalDate, in: db)
                let outcome: DiaryDigestMergeOutcome
                if let local, explicitReason != nil, local.syncState != .synced {
                    outcome = .conflict(local: local, remote: remote)
                } else { outcome = DiaryDigestHelper.resolveRemoteDigestMerge(local: local, remote: remote) }
                switch outcome {
                case .inserted, .updatedFromRemote: try Self.upsertDigest(remote, in: db)
                case .conflict(var local, let remote):
                    local.syncState = .conflict
                    try Self.upsertDigest(local, in: db)
                    try Self.saveConflict(DiaryDigestConflictItem(local: local, remote: remote, reason: explicitReason ?? "local_and_remote_changed"), kind: "digest", id: local.logicalDate, in: db)
                case .keptLocalNewer, .unchanged: break
                }
            }
            // Explicit conflicts take precedence over changes in this same response.
            for conflict in response.conflicts { try mergeEntry(conflict.serverEntry, explicitReason: conflict.reason) }
            for conflict in response.digestConflicts { try mergeDigest(conflict.serverDigest, explicitReason: conflict.reason) }
            for item in response.changes where !explicitEntryIDs.contains(item.id.lowercased()) { try mergeEntry(item) }
            for item in response.digestChanges where !explicitDigestDates.contains(item.logicalDate) { try mergeDigest(item) }
            try Self.upsertReports(response.reports.map { $0.toReport() }, in: db)
            try db.execute(sql: """
            UPDATE sync_state SET last_sync_at = ?, server_cursor = MAX(server_cursor, ?),
                digest_cursor = MAX(digest_cursor, ?), last_reports_since = MAX(last_reports_since, ?) WHERE id = 1
            """, arguments: [response.serverTime > 0 ? response.serverTime : Self.ms(from: Date()), response.serverCursor, response.digestCursor, response.reports.map(\.createdAt).max() ?? 0])
            return DiarySyncApplicationResult(acknowledgedEntries: acknowledgedEntries, acknowledgedDigests: acknowledgedDigests, localFilesToDelete: files)
        }
    }

    // MARK: - Durable Pending Report Reads & Sync Scope State (Packages 4 & 5)

    func markReportReadWithOutbox(id: String, readAt: Date, serverScope: String) throws {
        let ms = Self.ms(from: readAt)
        try write { db in
            try db.execute(sql: """
            UPDATE analysis_reports SET read_at = COALESCE(read_at, ?) WHERE id = ?;
            """, arguments: [ms, id])
            if !serverScope.isEmpty {
                try db.execute(sql: """
                INSERT INTO pending_report_reads(server_scope, report_id, read_at_ms, attempts, last_error, created_at)
                VALUES (?, ?, ?, 0, '', ?)
                ON CONFLICT(server_scope, report_id) DO UPDATE SET
                    read_at_ms = MIN(pending_report_reads.read_at_ms, excluded.read_at_ms);
                """, arguments: [serverScope, id, ms, ms])
            }
        }
    }

    func fetchPendingReportReads(serverScope: String) throws -> [PendingReportReadRecord] {
        try read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT server_scope, report_id, read_at_ms, attempts, last_error, created_at
            FROM pending_report_reads
            WHERE server_scope = ?
            ORDER BY created_at ASC, report_id ASC;
            """, arguments: [serverScope])
            return rows.map {
                PendingReportReadRecord(
                    serverScope: $0["server_scope"],
                    reportId: $0["report_id"],
                    readAtMs: $0["read_at_ms"],
                    attempts: $0["attempts"],
                    lastError: $0["last_error"],
                    createdAtMs: $0["created_at"]
                )
            }
        }
    }

    func removePendingReportRead(serverScope: String, reportId: String) throws {
        try write { db in
            try db.execute(sql: """
            DELETE FROM pending_report_reads WHERE server_scope = ? AND report_id = ?;
            """, arguments: [serverScope, reportId])
        }
    }

    func recordPendingReportReadFailure(serverScope: String, reportId: String, error: String) throws {
        try write { db in
            try db.execute(sql: """
            UPDATE pending_report_reads
            SET attempts = attempts + 1, last_error = ?
            WHERE server_scope = ? AND report_id = ?;
            """, arguments: [error, serverScope, reportId])
        }
    }

    func fetchSyncScopeState(scopeKey: String) throws -> SyncScopeStateRecord? {
        try read { db in
            guard let row = try Row.fetchOne(db, sql: """
            SELECT scope_key, server_instance_id, recovery_generation, entries_cursor, digests_cursor, reports_seq_cursor, updated_at
            FROM sync_scope_state WHERE scope_key = ?;
            """, arguments: [scopeKey]) else { return nil }
            return SyncScopeStateRecord(
                scopeKey: row["scope_key"],
                serverInstanceId: row["server_instance_id"],
                recoveryGeneration: row["recovery_generation"],
                entriesCursor: row["entries_cursor"],
                digestsCursor: row["digests_cursor"],
                reportsSeqCursor: row["reports_seq_cursor"],
                updatedAtMs: row["updated_at"]
            )
        }
    }

    func saveSyncScopeState(_ state: SyncScopeStateRecord) throws {
        try write { db in
            try db.execute(sql: """
            INSERT INTO sync_scope_state(scope_key, server_instance_id, recovery_generation, entries_cursor, digests_cursor, reports_seq_cursor, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(scope_key) DO UPDATE SET
                server_instance_id = excluded.server_instance_id,
                recovery_generation = excluded.recovery_generation,
                entries_cursor = excluded.entries_cursor,
                digests_cursor = excluded.digests_cursor,
                reports_seq_cursor = excluded.reports_seq_cursor,
                updated_at = excluded.updated_at;
            """, arguments: [
                state.scopeKey, state.serverInstanceId, state.recoveryGeneration,
                state.entriesCursor, state.digestsCursor, state.reportsSeqCursor, state.updatedAtMs
            ])
        }
    }

}
