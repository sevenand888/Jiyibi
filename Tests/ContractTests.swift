import Foundation
import Testing
@testable import Bookkeeping

private final class ContractTestBundleToken {}

private func loadContractFixture(_ name: String) throws -> Data {
    let base = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    let bundle = Bundle(for: ContractTestBundleToken.self)
    if let url = bundle.url(forResource: base, withExtension: ext, subdirectory: "contracts") {
        return try Data(contentsOf: url)
    }
    throw DiarySyncError.contractViolation("缺少契约测试资源 contracts/\(name)")
}

@Suite("Shared Contracts & Capability Negotiation")
struct ContractTests {
    @Test func v1AndV2HealthFixturesAndNegotiationMatrix() throws {
        // Old Go -> New App: v1 health has no protocol_version or capabilities, must negotiate .v1
        let v1Health = try JSONDecoder().decode(DiaryHealthResponse.self, from: loadContractFixture("v1_health_response.json"))
        #expect(v1Health.ok)
        #expect(v1Health.protocolVersion == nil)
        let cache = DiaryCapabilityCache()
        let rOld = cache.update(health: v1Health, serverURL: "https://example.test/diary", token: "tok-a")
        #expect(rOld.mode == .v1)
        #expect(!cache.supports(\.purposeConsent, serverURL: "https://example.test/diary", token: "tok-a"))

        // New Go -> New App: v2 health ignores unknown_future_flag and enables advertised capabilities
        let v2Health = try JSONDecoder().decode(DiaryHealthResponse.self, from: loadContractFixture("v2_health_response.json"))
        #expect(v2Health.protocolVersion == 2)
        #expect(v2Health.serverInstanceId == "00000000-0000-4000-8000-000000000001")
        #expect(v2Health.recoveryGeneration == 1)
        let rNew = cache.update(health: v2Health, serverURL: "https://example.test/diary", token: "tok-a")
        #expect(rNew.mode == .v2)
        #expect(cache.supports(\.purposeConsent, serverURL: "https://example.test/diary", token: "tok-a"))
        #expect(cache.supports(\.syncPagination, serverURL: "https://example.test/diary", token: "tok-a"))
        #expect(cache.supports(\.reportSeq, serverURL: "https://example.test/diary", token: "tok-a"))

        // Server version string alone MUST NOT enable capabilities without protocol_version >= 2
        let fakeVersionOnly = DiaryHealthResponse(ok: true, version: "9.9.9", protocolVersion: 1, capabilities: DiaryServerCapabilities(purposeConsent: true))
        let rFake = cache.update(health: fakeVersionOnly, serverURL: "https://example.test/diary", token: "tok-version-only")
        #expect(rFake.mode == .v1)
        #expect(!cache.supports(\.purposeConsent, serverURL: "https://example.test/diary", token: "tok-version-only"))

        // Isolation across server URL and token
        #expect(cache.health(for: "https://other.test/diary", token: "tok-a") == nil)
        #expect(cache.health(for: "https://example.test/diary", token: "tok-b") == nil)

        // Generation / instance change detection
        var bumped = v2Health
        bumped.recoveryGeneration = 2
        let rBump = cache.update(health: bumped, serverURL: "https://example.test/diary", token: "tok-a")
        #expect(rBump.generationChanged)
        #expect(rBump.previousGeneration == 1)

        var replacedInstance = bumped
        replacedInstance.serverInstanceId = "00000000-0000-4000-8000-000000000099"
        let rInst = cache.update(health: replacedInstance, serverURL: "https://example.test/diary", token: "tok-a")
        #expect(rInst.instanceChanged)

        // Explicit invalidation (e.g. on 401/403)
        cache.invalidate(serverURL: "https://example.test/diary", token: "tok-a")
        #expect(cache.health(for: "https://example.test/diary", token: "tok-a") == nil)

        // Downgrade & re-upgrade transition
        let rDown = cache.update(health: v1Health, serverURL: "https://example.test/diary", token: "tok-a")
        #expect(rDown.mode == .v1)
        let rUp = cache.update(health: v2Health, serverURL: "https://example.test/diary", token: "tok-a")
        #expect(rUp.mode == .v2)
    }

    @Test func syncContractFourWayCompatibilityAndStrictV2Rejection() throws {
        // v1 request & response (old x old)
        let v1Req = try JSONDecoder().decode(DiarySyncRequestPayload.self, from: loadContractFixture("v1_sync_request.json"))
        #expect(v1Req.entries.count == 1)
        #expect(v1Req.dailySpending?.first?.expenseCents == 3500)
        #expect(v1Req.recentTxs?.first?.amountCents == 3500)

        let v1Resp = try JSONDecoder().decode(DiarySyncResponsePayload.self, from: loadContractFixture("v1_sync_response.json"))
        #expect(v1Resp.serverCursor == 15)
        #expect(v1Resp.conflicts.first?.serverEntry.deletedAt != nil)

        // Old App decoder reads New Go v2 response cleanly (ignoring extra fields)
        let oldReadsNew = try JSONDecoder().decode(DiarySyncResponsePayload.self, from: loadContractFixture("v2_sync_response.json"))
        #expect(oldReadsNew.serverCursor == 15)
        #expect(oldReadsNew.acceptedIds == ["11111111-1111-4111-8111-111111111111"])

        // New App strict v2 decoder accepts valid v2 response
        let v2Strict = try DiarySyncV2ResponsePayload.decodeStrict(from: loadContractFixture("v2_sync_response.json"))
        #expect(v2Strict.protocolVersion == 2)
        #expect(v2Strict.entriesPage?.highWater == 15)
        #expect(v2Strict.entriesPage?.hasMore == false)

        // New App strict v2 decoder rejects missing/null arrays and negative cursor
        let invalidData = try loadContractFixture("v2_sync_invalid_missing_required.json")
        #expect(throws: DiarySyncError.self) {
            _ = try DiarySyncV2ResponsePayload.decodeStrict(from: invalidData)
        }

        // Reject top-level null
        #expect(throws: DiarySyncError.self) {
            _ = try DiarySyncV2ResponsePayload.decodeStrict(from: Data("null".utf8))
        }

        // Reject invalid calendar date in v2 response
        let badDateJSON = Data("""
        {
          "protocol_version": 2,
          "server_instance_id": "00000000-0000-4000-8000-000000000001",
          "recovery_generation": 1,
          "server_cursor": 1,
          "server_time": 1766203600000,
          "accepted_ids": [],
          "conflicts": [],
          "changes": [{
            "id": "11111111-1111-4111-8111-111111111111",
            "day_key": "2026-02-30",
            "created_at": 1766200000000,
            "updated_at": 1766200000000
          }],
          "reports": [],
          "digest_cursor": 0,
          "digest_accepted_ids": [],
          "digest_conflicts": [],
          "digest_changes": []
        }
        """.utf8)
        #expect(throws: DiarySyncError.self) {
            _ = try DiarySyncV2ResponsePayload.decodeStrict(from: badDateJSON)
        }

        // Reject out-of-bounds paging state
        let badPageJSON = Data("""
        {
          "protocol_version": 2,
          "server_instance_id": "00000000-0000-4000-8000-000000000001",
          "recovery_generation": 1,
          "server_cursor": 10,
          "server_time": 1766203600000,
          "accepted_ids": [],
          "conflicts": [],
          "changes": [],
          "reports": [],
          "digest_cursor": 0,
          "digest_accepted_ids": [],
          "digest_conflicts": [],
          "digest_changes": [],
          "entries_page": { "cursor": 5, "high_water": 10, "next_cursor": 12, "has_more": false }
        }
        """.utf8)
        #expect(throws: DiarySyncError.self) {
            _ = try DiarySyncV2ResponsePayload.decodeStrict(from: badPageJSON)
        }
    }

    @Test func financeAskAndErrorFixturesDecode() throws {
        let askData = try loadContractFixture("v2_finance_ask_request.json")
        let obj = try JSONSerialization.jsonObject(with: askData) as? [String: Any]
        let snap = obj?["ledger_snapshot"] as? [String: Any]
        #expect(snap?["ledger_timezone"] as? String == "Asia/Shanghai")
        #expect(snap?["budget_yuan"] as? Double == 3000.0)
        #expect((snap?["transactions"] as? [[String: Any]])?.count == 2)

        let errData = try loadContractFixture("error_response.json")
        let errObj = try JSONSerialization.jsonObject(with: errData) as? [String: Any]
        #expect(errObj?["ok"] as? Bool == false)
        #expect((errObj?["error"] as? String)?.isEmpty == false)
    }
}
