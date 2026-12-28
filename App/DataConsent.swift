import Foundation

// MARK: - Purpose-Scoped Data Sharing Consent (Package 2)

struct DiaryDataPolicy: Codable, Equatable, Sendable {
    var xiaoerImportEnabled: Bool
    var irecorderImportEnabled: Bool
    var analyzeAllowExternal: Bool
    var financeAllowOSS: Bool

    enum CodingKeys: String, CodingKey {
        case xiaoerImportEnabled = "xiaoer_import_enabled"
        case irecorderImportEnabled = "irecorder_import_enabled"
        case analyzeAllowExternal = "analyze_allow_external"
        case financeAllowOSS = "finance_allow_oss"
    }
}

struct DiaryDataConsent: Codable, Equatable, Sendable {
    var syncDailySpending: Bool
    var syncRecentTxs: Bool
    var financeAskAllowOSS: Bool
    var updatedAtMs: Int64

    /// Fresh installs default every optional data share to OFF.
    static let allOff = DiaryDataConsent(
        syncDailySpending: false,
        syncRecentTxs: false,
        financeAskAllowOSS: false,
        updatedAtMs: 0
    )
}

/// Persists data-sharing consent strictly isolated by normalized server URL.
/// Switching servers never carries consent over to the new target.
final class DiaryDataConsentStore {
    private let defaults: UserDefaults
    private let keyPrefix: String

    init(defaults: UserDefaults = .standard, keyPrefix: String = "diaryDataConsent.v2.") {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
    }

    static func normalizedScopeKey(for serverURL: String) -> String? {
        guard let url = DiarySyncClient.normalizedBaseURL(serverURL) else { return nil }
        return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
    }

    private func storageKey(for serverURL: String) -> String? {
        guard let scope = Self.normalizedScopeKey(for: serverURL) else { return nil }
        return keyPrefix + scope
    }

    func consent(for serverURL: String) -> DiaryDataConsent {
        guard let key = storageKey(for: serverURL),
              let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(DiaryDataConsent.self, from: data) else {
            return .allOff
        }
        return decoded
    }

    func save(_ consent: DiaryDataConsent, for serverURL: String, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        guard let key = storageKey(for: serverURL) else { return }
        var copy = consent
        copy.updatedAtMs = nowMs
        if let encoded = try? JSONEncoder().encode(copy) {
            defaults.set(encoded, forKey: key)
        }
    }

    func revokeAll(for serverURL: String, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        save(.allOff, for: serverURL, nowMs: nowMs)
    }

    func hasExplicitDecision(for serverURL: String) -> Bool {
        guard let key = storageKey(for: serverURL) else { return false }
        return defaults.data(forKey: key) != nil
    }
}

enum FinanceAskConsentGate {
    /// Returns a user-facing blocking message when the user requests external OSS
    /// access during Finance Ask, but the connected server cannot guarantee isolation
    /// or forbids it in its deployment policy.
    static func blockingReason(allowOSS: Bool, health: DiaryHealthResponse?) -> String? {
        guard allowOSS else { return nil }
        guard let health, (health.protocolVersion ?? 1) >= 2, health.capabilities?.purposeConsent == true else {
            return "当前日记服务不支持按用途隔离外部 OSS 授权，已阻止本次带 OSS 的问一问请求。请先测试连接确认能力或关闭「问一问允许访问外部 OSS」。"
        }
        if health.dataPolicy?.financeAllowOSS != true {
            return "当前服务端策略已禁止问一问访问外部 OSS 资料，请关闭该选项后重试。"
        }
        return nil
    }
}
