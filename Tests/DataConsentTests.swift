import Foundation
import Testing
@testable import Bookkeeping

@Suite("Purpose-Scoped Data Consent")
struct DataConsentTests {
    @Test func defaultsOffAndServerScopedIsolation() throws {
        let suiteName = "consent-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = DiaryDataConsentStore(defaults: defaults, keyPrefix: "t.")
        let srvA = "https://alpha.example.test/diary"
        let srvB = "https://beta.example.test/diary"

        // Fresh install defaults all off
        #expect(store.consent(for: srvA) == .allOff)
        #expect(!store.hasExplicitDecision(for: srvA))

        // Enabling one item on server A does not affect other fields or server B
        var c = DiaryDataConsent.allOff
        c.syncDailySpending = true
        store.save(c, for: srvA)
        #expect(store.consent(for: srvA).syncDailySpending)
        #expect(!store.consent(for: srvA).syncRecentTxs)
        #expect(!store.consent(for: srvA).financeAskAllowOSS)
        #expect(store.consent(for: srvB) == .allOff)

        // Revoking wipes all flags cleanly while preserving decision timestamp
        store.revokeAll(for: srvA)
        let revoked = store.consent(for: srvA)
        #expect(!revoked.syncDailySpending)
        #expect(!revoked.syncRecentTxs)
        #expect(!revoked.financeAskAllowOSS)
        #expect(revoked.updatedAtMs > 0)
        #expect(store.hasExplicitDecision(for: srvA))
    }

    @Test func syncPayloadOmitsUnconsentedFinanceKeys() throws {
        let payload = DiarySyncRequestPayload(
            cursor: 0,
            entries: [],
            dailySpending: nil,
            recentTxs: nil,
            reportsSince: 0,
            digestCursor: 0,
            digests: []
        )
        let data = try JSONEncoder().encode(payload)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["daily_spending"] == nil)
        #expect(obj?["recent_txs"] == nil)
    }

    @Test func financeAskOSSGateBlocksUnsafeOrDeniedServers() {
        #expect(FinanceAskConsentGate.blockingReason(allowOSS: false, health: nil) == nil)
        #expect(FinanceAskConsentGate.blockingReason(allowOSS: true, health: nil) != nil)

        let v1Health = DiaryHealthResponse(ok: true, version: "1.5.3", protocolVersion: 1)
        #expect(FinanceAskConsentGate.blockingReason(allowOSS: true, health: v1Health) != nil)

        let deniedHealth = DiaryHealthResponse(
            ok: true,
            version: "1.5.3",
            protocolVersion: 2,
            capabilities: DiaryServerCapabilities(purposeConsent: true),
            dataPolicy: DiaryDataPolicy(xiaoerImportEnabled: false, irecorderImportEnabled: false, analyzeAllowExternal: false, financeAllowOSS: false)
        )
        #expect(FinanceAskConsentGate.blockingReason(allowOSS: true, health: deniedHealth) != nil)

        let allowedHealth = DiaryHealthResponse(
            ok: true,
            version: "1.5.3",
            protocolVersion: 2,
            capabilities: DiaryServerCapabilities(purposeConsent: true),
            dataPolicy: DiaryDataPolicy(xiaoerImportEnabled: false, irecorderImportEnabled: false, analyzeAllowExternal: false, financeAllowOSS: true)
        )
        #expect(FinanceAskConsentGate.blockingReason(allowOSS: true, health: allowedHealth) == nil)
    }
}
