// P0 sync failure regression tests, ASR/feedback dedup tests, and relative date/correction tests (2026-12-22).
// All endpoints/tokens are fictional; requests are intercepted by MockEZURLProtocol.
import Foundation
import Testing
@testable import Bookkeeping

private final class MockEZURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private static var handler: Handler?

    static func setHandler(_ newHandler: Handler?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let activeHandler = Self.handler
        Self.lock.unlock()
        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (response, data) = try activeHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class SyncRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var modifyBodies: [[String: Any]] = []
    var addBodies: [[String: Any]] = []
    var failServerId: String? = nil
    var nothingUpdateServerId: String? = nil
    var serverItems: [[String: Any]] = []

    func appendModify(_ body: [String: Any]) {
        lock.lock()
        modifyBodies.append(body)
        lock.unlock()
    }

    func appendAdd(_ body: [String: Any]) {
        lock.lock()
        addBodies.append(body)
        lock.unlock()
    }

    func snapshotModifyBodies() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return modifyBodies
    }

    func snapshotAddBodies() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return addBodies
    }

    func setFailServerId(_ sid: String?) {
        lock.lock()
        failServerId = sid
        lock.unlock()
    }

    func currentFailServerId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return failServerId
    }

    func currentNothingUpdateServerId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return nothingUpdateServerId
    }
}

@Suite(.serialized)
struct ServerSyncTests {
    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockEZURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private func jsonResponse(url: URL, status: Int = 200, object: [String: Any]) throws -> (HTTPURLResponse, Data) {
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        let data = try JSONSerialization.data(withJSONObject: object)
        return (resp, data)
    }

    private func readBody(_ req: URLRequest) -> [String: Any] {
        var data = req.httpBody
        if data == nil, let stream = req.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n > 0 { collected.append(buf, count: n) } else { break }
            }
            data = collected
        }
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    private let sampleExpenseTops: [[String: Any]] = [
        [
            "id": "100",
            "name": "餐饮",
            "hidden": false,
            "subCategories": [
                ["id": "101", "name": "早餐", "hidden": false],
                ["id": "102", "name": "午餐", "hidden": false],
                ["id": "103", "name": "晚餐", "hidden": false],
                ["id": "104", "name": "餐饮", "hidden": false]
            ]
        ],
        [
            "id": "200",
            "name": "购物",
            "hidden": false,
            "subCategories": [
                ["id": "201", "name": "日用", "hidden": false],
                ["id": "202", "name": "数码", "hidden": false],
                ["id": "203", "name": "服饰", "hidden": false]
            ]
        ],
        [
            "id": "300",
            "name": "零食",
            "hidden": false,
            "subCategories": []
        ],
        [
            "id": "900",
            "name": "其他",
            "hidden": false,
            "subCategories": [
                ["id": "901", "name": "其他", "hidden": false]
            ]
        ]
    ]

    @Test func categoryResolutionPreservesSecondaryAndParentMatches() {
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "餐饮·早餐") == "101")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "餐饮·午餐") == "102")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "餐饮·晚餐") == "103")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "餐饮 - 晚餐") == "103")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "餐饮/晚餐") == "103")
        // Exact parent name selects same-name subcategory before first sub
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "餐饮") == "104")
        // Distinct shopping subcategories never collapse to first sub ("日用")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "购物·数码") == "202")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "购物·服饰") == "203")
        // Standalone top category with empty subCategories uses top id
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "零食") == "300")
        // Fallback parent mapping when server lacks "水果"
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "水果") == "104")
        // Unmapped category falls back to "其他" rather than arbitrary first category ("早餐")
        #expect(ServerSync.resolveCategoryId(from: sampleExpenseTops, name: "不存在的新分类") == "901")

        // Server nesting "晚餐" under "饮食" still resolves "餐饮·晚餐" to "晚餐"
        let altTops: [[String: Any]] = [
            [
                "id": "500",
                "name": "饮食",
                "hidden": false,
                "subCategories": [
                    ["id": "501", "name": "午餐", "hidden": false],
                    ["id": "502", "name": "晚餐", "hidden": false]
                ]
            ]
        ]
        #expect(ServerSync.resolveCategoryId(from: altTops, name: "餐饮·晚餐") == "502")

        // Top-level "其他" beats a subcategory named "其他" nested under another top
        let otherCollisionTops: [[String: Any]] = [
            [
                "id": "600",
                "name": "购物",
                "hidden": false,
                "subCategories": [
                    ["id": "601", "name": "其他", "hidden": false]
                ]
            ],
            [
                "id": "900",
                "name": "其他",
                "hidden": false,
                "subCategories": [
                    ["id": "902", "name": "其他", "hidden": false]
                ]
            ]
        ]
        #expect(ServerSync.resolveCategoryId(from: otherCollisionTops, name: "其他") == "902")
    }

    @Test func nothingToUpdateDetectionAndServerItemMatching() {
        let nothingErr = NSError(domain: "ezBookkeeping", code: 1, userInfo: [NSLocalizedDescriptionKey: "更新失败：nothing will be updated (HTTP 400)"])
        let realErr = NSError(domain: "ezBookkeeping", code: 1, userInfo: [NSLocalizedDescriptionKey: "更新失败：invalid transaction category id (HTTP 400)"])
        #expect(ServerSync.isNothingToUpdateError(nothingErr) == true)
        #expect(ServerSync.isNothingToUpdateError(realErr) == false)

        let date = Date(timeIntervalSince1970: 1_766_000_000)
        let offset = TimeZone.current.secondsFromGMT(for: date) / 60
        let tx = Tx(type: .expense, amountCents: 3500, category: "餐饮·晚餐", note: "拉面", merchant: "", platform: "", date: date, source: "server", synced: false, serverId: "srv-1")
        let serverItem: [String: Any] = [
            "id": "srv-1",
            "type": 3,
            "categoryId": "103",
            "sourceAccountId": "acc-2",
            "time": 1_766_000_000,
            "sourceAmount": 3500,
            "comment": "拉面",
            "utcOffset": offset
        ]
        #expect(ServerSync.matchesExistingServerItem(serverItem, tx: tx, accountId: "acc-2", categoryId: "103") == true)
        #expect(ServerSync.matchesExistingServerItem(serverItem, tx: tx, accountId: "acc-2", categoryId: "102") == false)
        #expect(ServerSync.matchesExistingServerItem(serverItem, tx: tx, accountId: "acc-1", categoryId: "103") == false)
    }

    private func runSync(store: LedgerStore, session: URLSession) async -> (String, Bool) {
        await withCheckedContinuation { cont in
            ServerSync.sync(store: store, session: session, tokenOverride: "test-token") { msg, ok in
                cont.resume(returning: (msg, ok))
            }
        }
    }

    @Test func categoryEditUpdatesServerPreservesAccountAndHandlesEmptyUpdate() async throws {
        let store = await MainActor.run { LedgerStore.shared }
        let savedTxs = await MainActor.run { store.txs }
        let savedURL = await MainActor.run { store.serverURL }
        let savedDeletes = await MainActor.run { store.deletedServerIds }
        let savedLastSync = await MainActor.run { store.lastSyncAt }
        let baseTime: Int64 = 1_766_100_000
        let txEdited = Tx(type: .expense, amountCents: 2800, category: "餐饮·晚餐", note: "晚饭", merchant: "", platform: "",
                          date: Date(timeIntervalSince1970: TimeInterval(baseTime)), source: "server", synced: false, serverId: "srv-edit")
        let txSame = Tx(type: .expense, amountCents: 1500, category: "餐饮·早餐", note: "早饭", merchant: "", platform: "",
                        date: Date(timeIntervalSince1970: TimeInterval(baseTime + 60)), source: "server", synced: false, serverId: "srv-same")
        let txServerNothing = Tx(type: .expense, amountCents: 1200, category: "购物·服饰", note: "袜子", merchant: "", platform: "",
                                 date: Date(timeIntervalSince1970: TimeInterval(baseTime + 120)), source: "server", synced: false, serverId: "srv-400-nothing")

        let offset = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(baseTime))) / 60
        let recorder = SyncRecorder()
        recorder.nothingUpdateServerId = "srv-400-nothing"
        recorder.serverItems = [
            ["id": "srv-edit", "type": 3, "categoryId": "101", "sourceAccountId": "acc-2", "time": baseTime, "sourceAmount": 2800, "comment": "晚饭", "utcOffset": offset],
            ["id": "srv-same", "type": 3, "categoryId": "101", "sourceAccountId": "acc-1", "time": baseTime + 60, "sourceAmount": 1500, "comment": "早饭", "utcOffset": offset],
            // Missing utcOffset forces modify POST so we verify HTTP 400 "nothing will be updated" handling directly
            ["id": "srv-400-nothing", "type": 3, "categoryId": "201", "sourceAccountId": "acc-1", "time": baseTime + 120, "sourceAmount": 1200, "comment": "袜子"]
        ]

        MockEZURLProtocol.setHandler { req in
            let url = req.url!
            let path = url.path
            if path.hasSuffix("accounts/list.json") {
                return try self.jsonResponse(url: url, object: ["success": true, "result": [
                    ["id": "acc-1", "type": 1, "hidden": false],
                    ["id": "acc-2", "type": 1, "hidden": false]
                ]])
            }
            if path.hasSuffix("categories/list.json") {
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "type" })?.value ?? "2"
                let res: [String: Any] = q == "1"
                    ? ["1": [["id": "800", "name": "工资", "hidden": false, "subCategories": [["id": "801", "name": "工资", "hidden": false]]]]]
                    : ["2": self.sampleExpenseTops]
                return try self.jsonResponse(url: url, object: ["success": true, "result": res])
            }
            if path.hasSuffix("transactions/list/all.json") {
                return try self.jsonResponse(url: url, object: ["success": true, "result": recorder.serverItems])
            }
            if path.hasSuffix("transactions/modify.json") {
                let body = self.readBody(req)
                recorder.appendModify(body)
                if body["id"] as? String == recorder.currentNothingUpdateServerId() {
                    return try self.jsonResponse(url: url, status: 400, object: ["success": false, "errorMessage": "nothing will be updated"])
                }
                return try self.jsonResponse(url: url, object: ["success": true, "result": ["id": body["id"] ?? ""]])
            }
            return try self.jsonResponse(url: url, status: 404, object: ["success": false, "errorMessage": "not found"])
        }

        await MainActor.run {
            store.serverURL = "https://ez.example.invalid"
            store.deletedServerIds = []
            store.txs = [txEdited, txSame, txServerNothing]
        }

        let (msg, ok) = await runSync(store: store, session: makeMockSession())
        let allSynced = await MainActor.run { store.txs.allSatisfy { $0.synced == true } }
        MockEZURLProtocol.setHandler(nil)
        await MainActor.run {
            store.txs = savedTxs
            store.serverURL = savedURL
            store.deletedServerIds = savedDeletes
            store.lastSyncAt = savedLastSync
        }

        #expect(ok == true, "Expected sync success even with empty updates, got: \(msg)")
        #expect(msg.contains("更新 1 笔"))
        #expect(msg.contains("无变更跳过 2 笔"))

        let mods = recorder.snapshotModifyBodies()
        #expect(mods.count == 2) // txSame proactively skipped; txEdited + txServerNothing sent
        let editedReq = try #require(mods.first { $0["id"] as? String == "srv-edit" })
        #expect(editedReq["categoryId"] as? String == "103") // 餐饮·晚餐
        #expect(editedReq["sourceAccountId"] as? String == "acc-2") // preserved original account
        #expect(allSynced == true)
    }

    @Test func batchOf36IsolatesSingleFailureAndRetriesSuccessfully() async throws {
        let store = await MainActor.run { LedgerStore.shared }
        let savedTxs = await MainActor.run { store.txs }
        let savedURL = await MainActor.run { store.serverURL }
        let savedDeletes = await MainActor.run { store.deletedServerIds }
        let savedLastSync = await MainActor.run { store.lastSyncAt }

        let baseTime: Int64 = 1_766_200_000
        var txs: [Tx] = []
        var serverItems: [[String: Any]] = []
        for idx in 1...36 {
            let sid = "srv-\(idx)"
            txs.append(Tx(
                type: .expense,
                amountCents: 1000 + idx * 10,
                category: idx % 2 == 0 ? "餐饮·晚餐" : "购物·数码",
                note: "tx-\(idx)",
                merchant: "",
                platform: "",
                date: Date(timeIntervalSince1970: TimeInterval(baseTime + Int64(idx * 60))),
                source: "server",
                synced: false,
                serverId: sid
            ))
            serverItems.append([
                "id": sid,
                "type": 3,
                "categoryId": "901",
                "sourceAccountId": "acc-1",
                "time": baseTime + Int64(idx * 60),
                "sourceAmount": 1000 + idx * 10,
                "comment": "tx-\(idx)"
            ])
        }

        let recorder = SyncRecorder()
        recorder.serverItems = serverItems
        recorder.setFailServerId("srv-5")
        recorder.nothingUpdateServerId = "srv-12"

        MockEZURLProtocol.setHandler { req in
            let url = req.url!
            let path = url.path
            if path.hasSuffix("accounts/list.json") {
                return try self.jsonResponse(url: url, object: ["success": true, "result": [["id": "acc-1", "type": 1, "hidden": false]]])
            }
            if path.hasSuffix("categories/list.json") {
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "type" })?.value ?? "2"
                let res: [String: Any] = q == "1"
                    ? ["1": [["id": "800", "name": "工资", "hidden": false, "subCategories": [["id": "801", "name": "工资", "hidden": false]]]]]
                    : ["2": self.sampleExpenseTops]
                return try self.jsonResponse(url: url, object: ["success": true, "result": res])
            }
            if path.hasSuffix("transactions/list/all.json") {
                return try self.jsonResponse(url: url, object: ["success": true, "result": recorder.serverItems])
            }
            if path.hasSuffix("transactions/modify.json") {
                let body = self.readBody(req)
                recorder.appendModify(body)
                let sid = body["id"] as? String
                if sid == recorder.currentFailServerId() {
                    return try self.jsonResponse(url: url, status: 500, object: ["success": false, "errorMessage": "temporary error"])
                }
                if sid == recorder.currentNothingUpdateServerId() {
                    return try self.jsonResponse(url: url, status: 400, object: ["success": false, "errorMessage": "nothing will be updated"])
                }
                return try self.jsonResponse(url: url, object: ["success": true, "result": ["id": sid ?? ""]])
            }
            return try self.jsonResponse(url: url, status: 404, object: ["success": false, "errorMessage": "not found"])
        }

        let initialTxs = txs
        await MainActor.run {
            store.serverURL = "https://ez.example.invalid"
            store.deletedServerIds = []
            store.txs = initialTxs
        }

        let session = makeMockSession()
        let (msg1, ok1) = await runSync(store: store, session: session)
        #expect(ok1 == false)
        #expect(msg1.contains("更新 34 笔"))
        #expect(msg1.contains("无变更跳过 1 笔"))
        #expect(msg1.contains("失败 1 笔（可重试）"))

        let (unsyncedAfter1, failedTxStillUnsynced) = await MainActor.run {
            (store.unsyncedCount, store.txs.first(where: { $0.serverId == "srv-5" })?.synced == false)
        }
        #expect(unsyncedAfter1 == 1)
        #expect(failedTxStillUnsynced == true)

        // Recover srv-5 and retry sync -> only srv-5 retries and batch completes cleanly.
        recorder.setFailServerId(nil)
        let (msg2, ok2) = await runSync(store: store, session: session)
        let unsyncedAfter2 = await MainActor.run { store.unsyncedCount }
        MockEZURLProtocol.setHandler(nil)
        await MainActor.run {
            store.txs = savedTxs
            store.serverURL = savedURL
            store.deletedServerIds = savedDeletes
            store.lastSyncAt = savedLastSync
        }
        #expect(ok2 == true, "Retry sync should succeed: \(msg2)")
        #expect(msg2.contains("更新 1 笔"))
        #expect(unsyncedAfter2 == 0)
    }

    @Test func asrFallbackAndFeedbackDeduplication() async {
        let suiteName = "ServerSyncTests.asr.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let status = ASRStatusStore(defaults: defaults)
        #expect(status.shouldNotifyFallback(.quotaExhausted) == true)
        #expect(status.shouldNotifyFallback(.quotaExhausted) == false)
        #expect(status.shouldShowFallbackToast(.quotaExhausted) == true)
        #expect(status.shouldShowFallbackToast(.quotaExhausted) == false)
        #expect(status.shouldNotifyFallback(.invalidKey) == true)
        status.clearFallback()
        #expect(status.shouldNotifyFallback(.quotaExhausted) == true)
        #expect(status.shouldShowFallbackToast(.quotaExhausted) == true)

        await MainActor.run {
            let diary = DiaryStore.shared
            diary.clearFeedback()
            diary.showFeedback("千问额度没了，已用 DeepSeek 兜底", tone: .warning)
            let firstId = diary.feedback?.id
            #expect(firstId != nil)
            diary.showFeedback("千问额度没了，已用 DeepSeek 兜底", tone: .warning)
            #expect(diary.feedback?.id == firstId)
            diary.clearFeedback()
            // Within 15s dedup window, identical warning does not re-toast
            diary.showFeedback("千问额度没了，已用 DeepSeek 兜底", tone: .warning)
            #expect(diary.feedback == nil)
            // Distinct warning still shows
            diary.showFeedback("另一个提示", tone: .warning)
            #expect(diary.feedback?.message == "另一个提示")
            diary.clearFeedback()
        }
    }

    @Test func timeEditTriggersModifyWithUpdatedTimestamp() async throws {
        let store = await MainActor.run { LedgerStore.shared }
        let savedTxs = await MainActor.run { store.txs }
        let savedURL = await MainActor.run { store.serverURL }
        let savedDeletes = await MainActor.run { store.deletedServerIds }
        let savedLastSync = await MainActor.run { store.lastSyncAt }

        let oldTime: Int64 = 1_766_361_600 // 2026-12-22
        let newTime: Int64 = 1_766_102_400 // 2026-12-19 (Saturday)
        let tx = Tx(
            type: .expense,
            amountCents: 20000,
            category: "人情",
            note: "转给妈妈",
            merchant: "",
            platform: "",
            date: Date(timeIntervalSince1970: TimeInterval(newTime)),
            source: "chat",
            synced: false,
            serverId: "srv-time"
        )
        let offset = TimeZone.current.secondsFromGMT(for: tx.date) / 60
        let recorder = SyncRecorder()
        recorder.serverItems = [
            ["id": "srv-time", "type": 3, "categoryId": "901", "sourceAccountId": "acc-1", "time": oldTime, "sourceAmount": 20000, "comment": "转给妈妈", "utcOffset": offset]
        ]
        #expect(ServerSync.matchesExistingServerItem(recorder.serverItems[0], tx: tx, accountId: "acc-1", categoryId: "901") == false)

        MockEZURLProtocol.setHandler { req in
            let url = req.url!
            let path = url.path
            if path.hasSuffix("accounts/list.json") {
                return try self.jsonResponse(url: url, object: ["success": true, "result": [["id": "acc-1", "type": 1, "hidden": false]]])
            }
            if path.hasSuffix("categories/list.json") {
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "type" })?.value ?? "2"
                let res: [String: Any] = q == "1"
                    ? ["1": [["id": "800", "name": "工资", "hidden": false, "subCategories": [["id": "801", "name": "工资", "hidden": false]]]]]
                    : ["2": self.sampleExpenseTops]
                return try self.jsonResponse(url: url, object: ["success": true, "result": res])
            }
            if path.hasSuffix("transactions/list/all.json") {
                return try self.jsonResponse(url: url, object: ["success": true, "result": recorder.serverItems])
            }
            if path.hasSuffix("transactions/modify.json") {
                let body = self.readBody(req)
                recorder.appendModify(body)
                return try self.jsonResponse(url: url, object: ["success": true, "result": ["id": body["id"] ?? ""]])
            }
            return try self.jsonResponse(url: url, status: 404, object: ["success": false, "errorMessage": "not found"])
        }

        await MainActor.run {
            store.serverURL = "https://ez.example.invalid"
            store.deletedServerIds = []
            store.txs = [tx]
        }

        let (msg, ok) = await runSync(store: store, session: makeMockSession())
        MockEZURLProtocol.setHandler(nil)
        await MainActor.run {
            store.txs = savedTxs
            store.serverURL = savedURL
            store.deletedServerIds = savedDeletes
            store.lastSyncAt = savedLastSync
        }

        #expect(ok == true, "Time edit sync should succeed: \(msg)")
        let mods = recorder.snapshotModifyBodies()
        #expect(mods.count == 1)
        #expect((mods.first?["time"] as? NSNumber)?.int64Value == newTime)
        #expect(mods.first?["comment"] as? String == "转给妈妈")
    }
}

struct DateAndCorrectionTests {
    private func shanghaiDate(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 9, _ min: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func ymd(_ date: Date) -> (Int, Int, Int, Int, Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return (c.year!, c.month!, c.day!, c.hour!, c.minute!)
    }

    @Test func relativeDateParsingMatchesChineseSemantics() throws {
        // Reference: Tuesday 2026-12-22 09:00 Asia/Shanghai
        let ref = shanghaiDate(2026, 12, 22, 9, 0)

        let sat = try #require(RelativeDateParser.extract(from: "加一笔周六转给妈妈200块", referenceDate: ref))
        #expect(ymd(sat.date) == (2026, 12, 19, 9, 0)) // most recent past Saturday

        let yest = try #require(RelativeDateParser.extract(from: "昨天午饭25元", referenceDate: ref))
        #expect(ymd(yest.date) == (2026, 12, 21, 9, 0))

        let lastFri = try #require(RelativeDateParser.extract(from: "上周五打车30块", referenceDate: ref))
        #expect(ymd(lastFri.date) == (2026, 12, 18, 9, 0))

        let dec20 = try #require(RelativeDateParser.extract(from: "12月20号下午3点半买奶茶18", referenceDate: ref))
        #expect(ymd(dec20.date) == (2026, 12, 20, 15, 30))

        // Year rollover: on 2027-01-05, "12月20号" means 2026-12-20
        let janRef = shanghaiDate(2027, 1, 5, 10, 0)
        let rolled = try #require(RelativeDateParser.extract(from: "12月20号", referenceDate: janRef))
        #expect(ymd(rolled.date) == (2026, 12, 20, 10, 0))

        // Avoid false positives on phrases like "买一点东西"
        #expect(RelativeDateParser.extract(from: "买一点东西花了20块", referenceDate: ref) == nil)
    }

    @Test func chatLocalParsingAndTimeOnlyCorrectionKeepNoteClean() throws {
        let ref = shanghaiDate(2026, 12, 22, 9, 0)
        let (parsed, hasDate) = BillParser.parseChatLocal("加一笔周六转给妈妈200块", referenceDate: ref)
        #expect(hasDate == true)
        #expect(parsed.amountCents == 20000)
        #expect(parsed.product == "转给妈妈")
        #expect(ymd(parsed.date) == (2026, 12, 19, 9, 0))

        let wrongDateBill = ParsedBill(
            amountCents: 20000,
            merchant: "",
            platform: "",
            category: "人情",
            type: .expense,
            date: shanghaiDate(2026, 12, 22, 14, 15),
            paymentMethod: "",
            product: "转给妈妈"
        )

        for utterance in ["应该是周六花费", "把时间改成周六", "时间改成周六", "不是今天是周六", "记错了，是周六", "周六花费", "周六"] {
            let intent = try #require(ChatCorrection.detect(utterance, hasPreviousContext: true, referenceDate: ref, baseDate: wrongDateBill.date), "Should detect: \(utterance)")
            #expect(intent.field == .date, "Expected .date for \(utterance), got \(intent.field)")
            let (updated, _) = ChatCorrection.apply(intent: intent, to: wrongDateBill)
            #expect(ymd(updated.date) == (2026, 12, 19, 14, 15), "Expected Saturday preserving 14:15 for \(utterance)")
            #expect(updated.product == "转给妈妈", "Note must stay 转给妈妈 for \(utterance), got \(updated.product)")
            #expect(updated.merchant == "")
            #expect(updated.amountCents == 20000)
            #expect(updated.category == "人情")
        }

        // Normal new expense containing a date is NOT hijacked as a date-only correction
        #expect(ChatCorrection.detect("昨天吃火锅35块", hasPreviousContext: true, referenceDate: ref, baseDate: wrongDateBill.date) == nil)
    }
}


@Suite(.serialized)
struct LedgerDurabilityTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ledger-durable-\(UUID())").appendingPathComponent("ledger.json")
    }
    private func tx() -> Tx {
        Tx(type: .expense, amountCents: 1250, category: "其他", note: "合成商品", merchant: "合成商户", platform: "",
           date: Date(timeIntervalSince1970: 1_800_000_000), source: "recurring")
    }

    @Test @MainActor func failedCandidateWriteDoesNotPublishOrReplaceLedger() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let initial = tx()
        let seed = LedgerStore(storageURL: url)
        try seed.replaceDurably([initial])
        let before = try Data(contentsOf: url)
        let store = LedgerStore(storageURL: url, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        var different = initial; different.id = UUID()
        #expect(store.addWithResult(different) == .persistenceFailed)
        #expect(throws: (any Error).self) { try store.addBatchDurably([different]) }
        #expect(store.txs == [initial])
        #expect(try Data(contentsOf: url) == before)
        #expect(store.persistenceError != nil)
        store.update(id: initial.id, type: .expense, amountCents: 9000, category: "其他", note: "修改", merchant: "合成商户", date: initial.date)
        #expect(store.txs == [initial])
        store.delete(initial)
        #expect(store.txs == [initial])
    }

    @Test @MainActor func corruptAndUnreadableStorageBlockWritesWhileMissingStartsEmpty() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let missing = LedgerStore(storageURL: url)
        #expect(missing.persistenceError == nil)
        #expect(try missing.addBatchDurably([tx()]) == 1)
        let corrupt = Data("broken-json".utf8)
        try corrupt.write(to: url)
        let blocked = LedgerStore(storageURL: url)
        #expect(blocked.persistenceError != nil)
        #expect(throws: (any Error).self) { try blocked.addBatchDurably([tx()]) }
        #expect(try Data(contentsOf: url) == corrupt)
        let directory = url.deletingLastPathComponent().appendingPathComponent("directory-ledger")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unreadable = LedgerStore(storageURL: directory)
        #expect(unreadable.persistenceError != nil)
        #expect(throws: (any Error).self) { try unreadable.addBatchDurably([tx()]) }
    }

    @Test @MainActor func batchRetryIgnoresOnlySyncMetadataAndRejectsConflictingID() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = LedgerStore(storageURL: url)
        let initial = tx()
        #expect(try store.addBatchDurably([initial, initial]) == 1)
        var synchronized = initial; synchronized.serverId = "synthetic-server"; synchronized.synced = true
        try store.replaceDurably([synchronized])
        #expect(try store.addBatchDurably([initial]) == 0)
        var conflict = initial; conflict.amountCents += 1
        #expect(throws: (any Error).self) { try store.addBatchDurably([conflict]) }
        #expect(store.txs == [synchronized])
        #expect(try JSONDecoder().decode([Tx].self, from: Data(contentsOf: url)) == [synchronized])
    }

    @Test @MainActor func staleAcknowledgementBindsIdentityAndKeepsEditedContentDirty() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = LedgerStore(storageURL: url)
        let uploaded = tx()
        try store.replaceDurably([uploaded])
        try store.prepareCreation(uploaded)
        store.update(id: uploaded.id, type: .income, amountCents: 8800, category: "其他", note: "在途修改", merchant: "新商户", date: uploaded.date)
        try store.acknowledge(uploaded, serverID: "synthetic-server")
        let current = try #require(store.txs.first)
        #expect(current.amountCents == 8800)
        #expect(current.note == "在途修改")
        #expect(current.serverId == "synthetic-server")
        #expect(current.synced == false)
        try store.acknowledge(current, serverID: "synthetic-server")
        #expect(store.txs.first?.synced == true)
    }

    @Test @MainActor func inFlightDeletionSurvivesRestartAndLateCreationReceipt() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = LedgerStore(storageURL: url)
        let uploaded = tx()
        try store.replaceDurably([uploaded])
        try store.prepareCreation(uploaded)
        store.update(id: uploaded.id, type: .expense, amountCents: 8800, category: "其他", note: "在途修改", merchant: "新商户", date: uploaded.date)
        store.delete(try #require(store.txs.first))
        #expect(store.txs.isEmpty)
        let restored = LedgerStore(storageURL: url)
        #expect(restored.txs.isEmpty)
        #expect(restored.deletionIntents.first?.amountCents == uploaded.amountCents)
        try restored.acknowledge(uploaded, serverID: "synthetic-server")
        #expect(restored.deletedServerIds.contains("synthetic-server"))
        let restarted = LedgerStore(storageURL: url)
        #expect(restarted.deletionIntents.first?.serverId == "synthetic-server")
        try restarted.acknowledgeDeletion(serverID: "synthetic-server")
        #expect(restarted.deletionIntents.isEmpty)
        #expect(restarted.txs.isEmpty)
    }

    @Test @MainActor func recurringLedgerFailureAndPeriodWriteFailureCanRetryWithoutDuplication() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let rulesURL = url.deletingLastPathComponent().appendingPathComponent("rules.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rule = RecurringRule(name: "合成固定记录", amountCents: 1200, category: "其他", frequency: .daily, startDate: now)
        let seed = RecurringStore(storageURL: rulesURL)
        seed.add(rule)
        let rules = RecurringStore(storageURL: rulesURL, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        let failingLedger = LedgerStore(storageURL: url, writer: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
        #expect(rules.runDueCheck(ledger: failingLedger, now: now, notify: false) == 0)
        #expect(rules.rules.first?.generatedPeriods.isEmpty == true)
        let ledger = LedgerStore(storageURL: url)
        #expect(rules.runDueCheck(ledger: ledger, now: now, notify: false) == 0)
        #expect(ledger.txs.count == 1)
        #expect(rules.rules.first?.generatedPeriods.isEmpty == true)
        let restoredRules = RecurringStore(storageURL: rulesURL)
        ledger.serverURL = "" // The retry exercises local persistence only.
        #expect(restoredRules.runDueCheck(ledger: ledger, now: now, notify: false) == 0)
        #expect(ledger.txs.count == 1)
        #expect(restoredRules.rules.first?.generatedPeriods.count == 1)
        let key = RecurringEngine.periodKey(for: now, frequency: .daily)
        #expect(ledger.txs.first?.id == RecurringStore.transactionID(ruleID: rule.id, periodKey: key))
    }
}


extension ServerSyncTests {
    @Test(arguments: [false, true], [false, true])
    @MainActor func delayedCreationReceiptPreservesConcurrentEditOrDeletion(deleteDuringUpload: Bool, loseResponse: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ez-delayed-\(UUID())")
        let url = folder.appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LedgerStore(storageURL: url)
        let savedURL = store.serverURL
        let savedDeletes = store.deletedServerIds
        defer { store.serverURL = savedURL; store.deletedServerIds = savedDeletes }
        store.serverURL = "https://ez.example.invalid"
        store.deletedServerIds = []
        let original = Tx(type: .expense, amountCents: 1250, category: "餐饮·早餐", note: "合成早饭", merchant: "", platform: "",
                          date: Date(timeIntervalSince1970: 1_800_000_000), source: "recurring")
        try store.replaceDurably([original])
        let recorder = SyncRecorder()
        MockEZURLProtocol.setHandler { req in
            let requestURL = req.url!
            switch requestURL.lastPathComponent {
            case "list.json" where requestURL.path.contains("accounts"):
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": [["id": "account", "type": 1, "hidden": false]]])
            case "list.json" where requestURL.path.contains("categories"):
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": ["2": self.sampleExpenseTops]])
            case "all.json":
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": recorder.serverItems])
            case "add.json":
                let body = self.readBody(req)
                recorder.appendAdd(body)
                var remote = body; remote["id"] = "created-during-upload"
                recorder.serverItems = [remote]
                DispatchQueue.main.sync {
                    if deleteDuringUpload { store.delete(original) }
                    else {
                        store.update(id: original.id, type: .expense, amountCents: 9988, category: original.category,
                                     note: "上传期间编辑", merchant: original.merchant, date: original.date)
                    }
                }
                if loseResponse { throw URLError(.timedOut) }
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": ["id": "created-during-upload"]])
            case "delete.json":
                recorder.serverItems = []
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": true])
            default:
                return try self.jsonResponse(url: requestURL, status: 404, object: ["success": false])
            }
        }
        defer { MockEZURLProtocol.setHandler(nil) }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        _ = await runSync(store: store, session: session)
        #expect(recorder.snapshotAddBodies().count == 1)
        if deleteDuringUpload {
            #expect(store.txs.isEmpty)
            #expect(store.deletionIntents.first?.serverId == "created-during-upload")
            let restarted = LedgerStore(storageURL: url)
            restarted.serverURL = "https://ez.example.invalid"
            _ = await runSync(store: restarted, session: session)
            #expect(restarted.txs.isEmpty)
            #expect(restarted.deletionIntents.isEmpty)
            #expect(recorder.serverItems.isEmpty)
        } else {
            #expect(store.txs.count == 1)
            #expect(store.txs.first?.amountCents == 9988)
            #expect(store.txs.first?.note == "上传期间编辑")
            #expect(store.txs.first?.synced == false)
            #expect(store.txs.first?.serverId == "created-during-upload")
        }
    }
}


extension ServerSyncTests {
    @Test @MainActor func sameContentRemoteRowsKeepDistinctServerIdentities() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ez-identities-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LedgerStore(storageURL: folder.appendingPathComponent("ledger.json"))
        let savedURL = store.serverURL, savedDeletes = store.deletedServerIds
        defer { store.serverURL = savedURL; store.deletedServerIds = savedDeletes }
        store.serverURL = "https://ez.example.invalid"; store.deletedServerIds = []
        let rows: [[String: Any]] = [
            ["id": "income-id", "type": 2, "time": 1_800_000_000, "sourceAmount": 1250, "comment": "合成同内容"],
            ["id": "expense-id-1", "type": 3, "time": 1_800_000_000, "sourceAmount": 1250, "comment": "合成同内容"],
            ["id": "expense-id-2", "type": 3, "time": 1_800_000_000, "sourceAmount": 1250, "comment": "合成同内容"]
        ]
        MockEZURLProtocol.setHandler { req in
            try self.jsonResponse(url: req.url!, object: ["success": true, "result": rows])
        }
        defer { MockEZURLProtocol.setHandler(nil) }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        _ = await runSync(store: store, session: session)
        #expect(store.txs.count == 3)
        #expect(Set(store.txs.compactMap(\.serverId)).count == 3)
        _ = await runSync(store: store, session: session)
        #expect(store.txs.count == 3)
    }
}


extension ServerSyncTests {
    @Test(arguments: [1, 2]) @MainActor func adoptionRequiresOneLocalOwner(localCount: Int) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ez-adoption-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LedgerStore(storageURL: folder.appendingPathComponent("ledger.json"))
        let savedURL = store.serverURL, savedDeletes = store.deletedServerIds
        defer { store.serverURL = savedURL; store.deletedServerIds = savedDeletes }
        store.serverURL = "https://ez.example.invalid"; store.deletedServerIds = []
        let original = Tx(type: .expense, amountCents: 1250, category: "餐饮·早餐", note: "合成早饭", merchant: "", platform: "",
                          date: Date(timeIntervalSince1970: 1_800_000_000), source: "recurring")
        var local = [original]
        if localCount == 2 { var another = original; another.id = UUID(); local.append(another) }
        try store.replaceDurably(local)
        let recorder = SyncRecorder()
        recorder.serverItems = [["id": "existing-server-id", "type": 3, "time": 1_800_000_000, "sourceAmount": 1250, "comment": "合成早饭"]]
        MockEZURLProtocol.setHandler { req in
            let requestURL = req.url!
            if requestURL.path.contains("accounts") {
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": [["id": "account", "type": 1, "hidden": false]]])
            }
            if requestURL.path.contains("categories") {
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": ["2": self.sampleExpenseTops]])
            }
            if requestURL.lastPathComponent == "all.json" {
                return try self.jsonResponse(url: requestURL, object: ["success": true, "result": recorder.serverItems])
            }
            if requestURL.lastPathComponent == "add.json" { recorder.appendAdd(self.readBody(req)) }
            return try self.jsonResponse(url: requestURL, status: 500, object: ["success": false])
        }
        defer { MockEZURLProtocol.setHandler(nil) }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        _ = await runSync(store: store, session: session)
        #expect(recorder.snapshotAddBodies().isEmpty)
        let originalIDs = Set(local.map(\.id))
        let originals = store.txs.filter { originalIDs.contains($0.id) }
        #expect(originals.count == localCount)
        #expect(originals.filter { $0.serverId == "existing-server-id" }.count == (localCount == 1 ? 1 : 0))
        #expect(store.txs.filter { $0.serverId == "existing-server-id" }.count == 1)
    }
}


@Suite(.serialized)
struct FinanceSnapshotTests {
    private func transaction(type: TxType = .expense, cents: Int, date: Date) -> Tx {
        Tx(type: type, amountCents: cents, category: "其他", note: "合成快照记录", merchant: "", platform: "", date: date, source: "recurring")
    }

    @Test(arguments: [0, 1999, 2000, 2001])
    @MainActor func payloadLimitPreservesCompleteCycleTotalsAndActualLedgerCount(count: Int) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("finance-snapshot-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LedgerStore(storageURL: folder.appendingPathComponent("ledger.json"))
        let savedBudget = store.budgetYuan, savedCycle = store.cycleStartDay
        defer { store.budgetYuan = savedBudget; store.cycleStartDay = savedCycle }
        store.budgetYuan = 4321.25
        store.cycleStartDay = 11
        let calendar = Calendar.current
        let range = store.cycleRange(offset: 0)
        let nextStart = try #require(calendar.date(byAdding: .day, value: 1, to: range.end))
        let lastMinute = try #require(calendar.date(byAdding: .minute, value: -1, to: nextStart))
        let oldestCycleExpense = transaction(cents: 101, date: range.start)
        var transactions: [Tx] = []
        if count > 0 {
            transactions = [oldestCycleExpense,
                            transaction(cents: 202, date: lastMinute),
                            transaction(type: .income, cents: 303, date: lastMinute),
                            transaction(cents: 9000, date: nextStart)]
            for index in 0..<(count - 4) {
                transactions.append(transaction(cents: 17, date: range.start.addingTimeInterval(Double(index + 1))))
            }
        }
        try store.replaceDurably(transactions)
        let snapshot = FinanceAgentClient.buildSnapshot(from: store)
        #expect(snapshot.transactions.count == min(count, 2000))
        #expect(snapshot.totalTransactions == count)
        #expect(snapshot.cycleExpenseCents == (count == 0 ? 0 : 303 + (count - 4) * 17))
        #expect(snapshot.cycleIncomeCents == (count == 0 ? 0 : 303))
        #expect(snapshot.budgetYuan == 4321.25)
        #expect(snapshot.ledgerTimezone == calendar.timeZone.identifier)
        if count == 2001 {
            #expect(!snapshot.transactions.contains { $0.id == oldestCycleExpense.id.uuidString.lowercased() })
            let visibleCycleExpense = snapshot.transactions.filter {
                $0.type == TxType.expense.rawValue && $0.txTime < Int64(nextStart.timeIntervalSince1970 * 1000)
            }.reduce(0) { $0 + $1.amountCents }
            #expect(snapshot.cycleExpenseCents == visibleCycleExpense + 101)
        }
        let encoded = try JSONEncoder().encode(snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect((object["transactions"] as? [[String: Any]])?.count == min(count, 2000))
        #expect(object["total_transactions"] as? Int == count)
        #expect(object["ledger_timezone"] as? String == calendar.timeZone.identifier)
    }

    @Test @MainActor func cycleUsesLocalCalendarWithInclusiveFinalMinuteAndExclusiveNextStart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("finance-cycle-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LedgerStore(storageURL: folder.appendingPathComponent("ledger.json"))
        let savedCycle = store.cycleStartDay
        defer { store.cycleStartDay = savedCycle }
        store.cycleStartDay = 11
        let calendar = Calendar.current
        let range = store.cycleRange(offset: 0)
        let nextStart = try #require(calendar.date(byAdding: .day, value: 1, to: range.end))
        try store.replaceDurably([
            transaction(cents: 9000, date: range.start.addingTimeInterval(-1)),
            transaction(cents: 101, date: range.start),
            transaction(cents: 202, date: nextStart.addingTimeInterval(-1)),
            transaction(type: .income, cents: 404, date: nextStart.addingTimeInterval(-60)),
            transaction(cents: 8000, date: nextStart)
        ])
        let snapshot = FinanceAgentClient.buildSnapshot(from: store)
        #expect(snapshot.cycleExpenseCents == 303)
        #expect(snapshot.cycleIncomeCents == 404)
        #expect(snapshot.totalTransactions == 5)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        #expect(snapshot.cycleStart == formatter.string(from: range.start))
        #expect(snapshot.cycleEnd == formatter.string(from: range.end))
        #expect(snapshot.ledgerTimezone == calendar.timeZone.identifier)
    }

    @Test @MainActor func unreadableLedgerRefusesFinanceSnapshot() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("finance-unreadable-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ledger.json")
        try Data("{corrupted-json".utf8).write(to: url)
        let store = LedgerStore(storageURL: url)
        #expect(!store.canReadStorage)
        #expect(FinanceAgentClient.buildSnapshotIfReadable(from: store) == nil)
    }

    @Test @MainActor func snapshotMidDayTruncationExcludesSplitDay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("finance-trunc-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LedgerStore(storageURL: folder.appendingPathComponent("ledger.json"))
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = cal.timeZone
        fmt.dateFormat = "yyyy-MM-dd"
        let newerDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12))!
        let splitDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 12))!

        var list: [Tx] = []
        for i in 0..<1999 {
            list.append(Tx(id: UUID(), type: .expense, amountCents: 100, category: "餐饮", note: "", merchant: "", platform: "", date: newerDate.addingTimeInterval(Double(-i)), source: "test"))
        }
        list.append(Tx(id: UUID(), type: .expense, amountCents: 100, category: "餐饮", note: "", merchant: "", platform: "", date: splitDate, source: "test"))
        list.append(Tx(id: UUID(), type: .expense, amountCents: 100, category: "餐饮", note: "", merchant: "", platform: "", date: splitDate.addingTimeInterval(-60), source: "test"))
        store.txs = list

        let snap = FinanceAgentClient.buildSnapshot(from: store)
        #expect(snap.totalTransactions == 2001)
        #expect(snap.includedTransactions == 2000)
        #expect(snap.truncated == true)
        #expect(snap.completeness == "partial")
        #expect(snap.completeStartDay == "2026-12-11")
        #expect(snap.completeEndDay == "2026-12-15")
    }
}


extension ServerSyncTests {
    @Test @MainActor func lostDeletionResponseCompletesOnlyAfterTypedListProvesAbsence() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ez-lost-delete-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("ledger.json")
        let store = LedgerStore(storageURL: url)
        let savedURL = store.serverURL, savedDeletes = store.deletedServerIds
        defer { store.serverURL = savedURL; store.deletedServerIds = savedDeletes }
        store.serverURL = "https://ez.example.invalid"; store.deletedServerIds = []
        let original = Tx(type: .expense, amountCents: 1250, category: "其他", note: "合成删除", merchant: "", platform: "",
                          date: Date(timeIntervalSince1970: 1_800_000_000), source: "recurring", synced: true, serverId: "deleted-id")
        try store.replaceDurably([original])
        #expect(store.delete(original))
        let recorder = SyncRecorder()
        MockEZURLProtocol.setHandler { req in
            if req.url!.lastPathComponent == "delete.json" {
                recorder.appendModify([:])
                if recorder.snapshotModifyBodies().count == 1 { throw URLError(.timedOut) }
                return try self.jsonResponse(url: req.url!, status: 404, object: ["success": false, "errorMessage": "not found"])
            }
            // Invalid result type must not be interpreted as an empty server ledger.
            return try self.jsonResponse(url: req.url!, object: ["success": true, "result": [:]])
        }
        defer { MockEZURLProtocol.setHandler(nil) }
        let session = makeMockSession()
        defer { session.invalidateAndCancel() }
        let first = await runSync(store: store, session: session)
        #expect(!first.1)
        #expect(store.deletedServerIds.contains("deleted-id"))
        #expect(store.deletionIntents.count == 1)
        let restarted = LedgerStore(storageURL: url)
        restarted.serverURL = "https://ez.example.invalid"
        MockEZURLProtocol.setHandler { req in
            if req.url!.lastPathComponent == "delete.json" {
                return try self.jsonResponse(url: req.url!, status: 404, object: ["success": false, "errorMessage": "not found"])
            }
            return try self.jsonResponse(url: req.url!, object: ["success": true, "result": []])
        }
        let second = await runSync(store: restarted, session: session)
        #expect(second.1)
        #expect(!restarted.deletedServerIds.contains("deleted-id"))
        #expect(restarted.deletionIntents.isEmpty)
        #expect(restarted.txs.isEmpty)
    }
}
