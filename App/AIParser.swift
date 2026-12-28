import Foundation
import Security

/// Supported AI chat providers. Voice transcription (ASR) can follow the active chat provider or be pinned to DeepSeek / Qwen.
enum AIProvider: String, CaseIterable, Identifiable, Sendable {
    case deepseek = "deepseek"
    case qwen = "qwen"
    case custom = "custom"

    var id: String { rawValue }

    /// Short display name used in errors and compact labels.
    var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .qwen: return "千问"
        case .custom: return "自定义"
        }
    }

    /// Full title used in Settings provider selection.
    var pickerTitle: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .qwen: return "通义千问（百炼）"
        case .custom: return "自定义（OpenAI 兼容接口）"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com"
        case .qwen: return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .custom: return ""
        }
    }

    var defaultModel: String {
        switch self {
        case .deepseek: return "deepseek-chat"
        case .qwen: return "qwen4-max"
        case .custom: return ""
        }
    }

    var presetModels: [(id: String, label: String)] {
        switch self {
        case .deepseek:
            return [
                ("deepseek-chat", "deepseek-chat（默认，均衡）"),
                ("deepseek-reasoner", "deepseek-reasoner（推理）"),
            ]
        case .qwen:
            return [
                ("qwen4-max", "qwen4-max（默认，旗舰 · 10/30 元）"),
                ("qwen3.8-max", "qwen3.8-max（旗舰 · 12/35 元）"),
                ("qwen3.7-plus", "qwen3.7-plus（均衡 · 2/8 元）"),
                ("qwen3.8-flash", "qwen3.8-flash（轻量 · 0.8/2.4 元）"),
                ("qwen-plus", "qwen-plus（均衡）"),
                ("qwen-flash", "qwen-flash（轻量）"),
                ("qwen-max", "qwen-max（经典旗舰）"),
            ]
        case .custom:
            return []
        }
    }

    var keychainAccount: String {
        switch self {
        case .deepseek: return "deepseekApiKey"
        case .qwen: return "qwenApiKey"
        case .custom: return "customAiApiKey"
        }
    }

    var baseURLDefaultsKey: String {
        switch self {
        case .deepseek: return "aiBaseURL_deepseek"
        case .qwen: return "aiBaseURL_qwen"
        case .custom: return "aiBaseURL_custom"
        }
    }

    var modelDefaultsKey: String {
        switch self {
        case .deepseek: return "aiModel_deepseek"
        case .qwen: return "aiModel_qwen"
        case .custom: return "aiModel_custom"
        }
    }

    var modelManuallySetDefaultsKey: String {
        switch self {
        case .deepseek: return "aiModel_deepseek_manuallySet"
        case .qwen: return "aiModel_qwen_manuallySet"
        case .custom: return "aiModel_custom_manuallySet"
        }
    }

    var baseURLHint: String {
        switch self {
        case .deepseek:
            return "默认 https://api.deepseek.com，请求时自动拼接 /chat/completions；一般无需改动。"
        case .qwen:
            return "通用域名 https://dashscope.aliyuncs.com/compatible-mode/v1；新业务空间可填专属域名 https://{WorkspaceId}.cn-beijing.maas.aliyuncs.com/compatible-mode/v1。"
        case .custom:
            return "填入 OpenAI 兼容接口 baseURL，请求时自动拼接 /chat/completions。"
        }
    }
}

/// Wire protocol used by the independent custom transcription endpoint.
enum CustomASRProtocol: String, CaseIterable, Identifiable, Sendable {
    case multipart
    case chatCompletions = "chat_completions"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .multipart: "官方转写接口"
        case .chatCompletions: "聊天模型转写"
        }
    }

    var plainDescription: String {
        switch self {
        case .multipart: "推荐，DeepSeek/千问官方 ASR 或 Whisper 兼容接口"
        case .chatCompletions: "Gemini 等支持听音频的多模态聊天模型选这个"
        }
    }

    var technicalLabel: String {
        switch self {
        case .multipart: "标准转写（multipart /audio/transcriptions）"
        case .chatCompletions: "聊天接口转写（Base64 + format /chat/completions）"
        }
    }

    /// Recommends a protocol based on the model name (hint only; never overrides user selection).
    static func recommended(forModel model: String) -> (protocolKind: CustomASRProtocol, keyword: String)? {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower.contains("gemini") {
            return (.chatCompletions, "gemini")
        }
        return nil
    }
}

struct CustomASRConfiguration: Equatable, Sendable {
    var baseURL = ""
    var model = ""
    var apiKey = ""
    var protocolKind: CustomASRProtocol = .multipart

    var isConfigured: Bool {
        AIParser.isCustomASRConfigured(baseURL: baseURL, model: model, apiKey: apiKey, protocolKind: protocolKind)
    }
}

struct CustomASRValidationGate: Sendable {
    struct TestTicket: Equatable, Sendable {
        let id = UUID()
        let revision: UInt64
        let configuration: CustomASRConfiguration
    }

    private(set) var draft: CustomASRConfiguration
    private(set) var saved: CustomASRConfiguration?
    private var revision: UInt64 = 0
    private var successfulRevision: UInt64?
    private var activeTest: TestTicket?

    init(saved: CustomASRConfiguration? = nil) {
        self.saved = saved?.isConfigured == true ? saved : nil
        draft = saved ?? CustomASRConfiguration()
    }

    var canSave: Bool { draft.isConfigured && successfulRevision == revision }
    var canEnableSaved: Bool { saved?.isConfigured == true && saved == draft }

    mutating func edit(_ configuration: CustomASRConfiguration) {
        guard draft != configuration else { return }
        draft = configuration
        revision &+= 1
        successfulRevision = nil
        activeTest = nil
    }

    mutating func beginTest() -> TestTicket {
        let ticket = TestTicket(revision: revision, configuration: draft)
        successfulRevision = nil
        activeTest = ticket
        return ticket
    }

    @discardableResult
    mutating func completeTest(_ ticket: TestTicket, success: Bool) -> Bool {
        guard activeTest == ticket, revision == ticket.revision, draft == ticket.configuration else { return false }
        activeTest = nil
        successfulRevision = success ? revision : nil
        return true
    }

    mutating func didSave() { saved = draft }
}

/// User preference for voice transcription (ASR) provider.
enum ASRProvider: String, CaseIterable, Identifiable, Sendable {
    case followAI = "follow_ai"
    case deepseek = "deepseek"
    case qwen = "qwen"
    case custom = "custom"

    var id: String { rawValue }

    var pickerTitle: String {
        switch self {
        case .followAI: return "跟随 AI 服务商"
        case .deepseek: return "DeepSeek"
        case .qwen: return "通义千问（百炼）"
        case .custom: return "自定义"
        }
    }

    var shortName: String {
        switch self {
        case .followAI: return "跟随 AI"
        case .deepseek: return "DeepSeek"
        case .qwen: return "千问"
        case .custom: return "自定义"
        }
    }
}

/// Reason why Qwen ASR fell back to DeepSeek ASR.
/// Only explicit unavailability (missing key, exhausted quota/balance, invalid/revoked key) triggers fallback;
/// transient errors (timeout, network loss, 5xx, generic 429 rate-limit) stay on Qwen for retry.
enum ASRFallbackReason: String, Equatable, Sendable {
    case missingKey = "missing_key"
    case quotaExhausted = "quota_exhausted"
    case invalidKey = "invalid_key"

    var shortStatusLabel: String {
        switch self {
        case .missingKey: return "未填千问 Key"
        case .quotaExhausted: return "千问额度没了"
        case .invalidKey: return "千问 Key 失效"
        }
    }

    var bannerText: String {
        switch self {
        case .missingKey: return "未填千问 Key，已用 DeepSeek 兜底（请去设置填写）"
        case .quotaExhausted: return "千问额度没了，已用 DeepSeek 兜底"
        case .invalidKey: return "千问 Key 失效，已用 DeepSeek 兜底（请去设置更新）"
        }
    }

    var notificationTitle: String {
        switch self {
        case .missingKey: return "未填千问 Key"
        case .quotaExhausted: return "千问额度没了"
        case .invalidKey: return "千问 Key 失效"
        }
    }

    var notificationBody: String {
        switch self {
        case .missingKey: return "已用 DeepSeek 兜底转写，请去「设置 → AI 服务商与语音转写」填写千问 Key"
        case .quotaExhausted: return "已用 DeepSeek 兜底转写，请及时充值或检查千问额度"
        case .invalidKey: return "已用 DeepSeek 兜底转写，请去「设置 → AI 服务商与语音转写」更新千问 Key"
        }
    }
}

struct AITestResult: Equatable, Sendable {
    var success: Bool
    var message: String
    var transcript: String? = nil
    var elapsedMs: Int? = nil
}

enum AIParseOutcome: String, Codable, Equatable, Sendable {
    case userRuleHit
    case aiSuccess
    case localOnly
    case aiTransientError
    case aiConfigError
    case aiInvalidOutput

    var isRetryable: Bool {
        self == .aiTransientError
    }

    var isSuccess: Bool {
        self == .userRuleHit || self == .aiSuccess
    }
}

struct AIParseResult: Sendable {
    var bill: ParsedBill
    var outcome: AIParseOutcome
    var warning: String?
    var reasonCode: String
    var provider: AIProvider? = nil
    var model: String? = nil
    var httpStatus: Int? = nil
    var errorDomain: String? = nil
    var errorCode: Int? = nil
    var keychainStatus: OSStatus? = nil
    var aiDurationMs: Int = 0
}

private struct AIRequestError: LocalizedError {
    let message: String
    var outcome: AIParseOutcome = .aiTransientError
    var reasonCode: String = "ai_error"
    var httpStatus: Int? = nil
    var errorDomain: String? = nil
    var errorCode: Int? = nil
    var errorDescription: String? { message }
}

/// AI parsing: screenshot image (multimodal direct) / chat text -> active provider (DeepSeek / Qwen / Custom) -> structured bill.
/// OCR runs strictly as a local fallback (saver mode, AI unavailable, timeout, unsupported image, or JSON failure).
/// Falls back to local BillParser on any failure while surfacing explicit provider-named errors.
enum AIParser {
    static let imageUnsupportedReasonCode = "image_not_supported"
    static let imageUnsupportedMessage = "当前模型不支持图片解析，请在 AI 设置换支持图片的模型"
    static let providerDefaultsKey = "aiProvider"
    static let asrProviderDefaultsKey = "asrProvider"
    static let qwenASRModelDefaultsKey = "qwenASRModel"
    static let defaultQwenASRModel = "qwen3-asr-flash"
    static let customASRBaseURLDefaultsKey = "customASRBaseURL"
    static let customASRModelDefaultsKey = "customASRModel"
    static let customASRAPIKeyAccount = "customASRApiKey"
    static let customASRProtocolDefaultsKey = "customASRProtocol"
    static let legacyQwenDefaultModel = "qwen-plus"
    static let timeoutDefaultsKey = "aiRequestTimeoutSeconds"
    static let defaultTimeoutSeconds = 600
    static let minTimeoutSeconds = 30
    static let maxTimeoutSeconds = 1800
    static let timeoutPresets: [Int] = [30, 60, 120, 300, 600, 900, 1200, 1800]
    // 快捷指令同步试解析上限（封顶 20s，超时入队由 App 重跑）
    static let shortcutTimeoutDefaultsKey = "shortcutScreenshotTimeoutSeconds"
    static let defaultShortcutTimeoutSeconds = 20
    static let minShortcutTimeoutSeconds = 5
    static let maxShortcutTimeoutSeconds = 20
    static let customProfilesDefaultsKey = "aiCustomProfiles_v062"
    static let activeCustomProfileIDDefaultsKey = "aiActiveCustomProfileID_v062"
    static let customProfilesMigratedKey = "aiCustomProfilesMigrated_v062"
    private static let legacyApiKeyAccount = "aiApiKey"
    private static let legacyBaseURLDefaultsKey = "aiBaseURL"
    private static let legacyModelDefaultsKey = "aiModel"
    private static let settingsMigratedKey = "aiProviderSettingsMigrated_v056"
    private static let keyMigratedKey = "aiKeyMigrated_v056"
    private static let qwenDefaultMigratedKey = "aiQwenDefaultModelMigrated_v057b"
    static let legacyASRDefaultDeepSeekMigratedKey = "asrDefaultDeepSeekMigrated_v061"
    static let asrDefaultQwenMigratedKey = "asrDefaultQwenMigrated_v061"
    static let legacyASRFallbackReasonKey = "asrFallbackReason_v061"
    private static let migrationLock = NSLock()
    private static let metricsLock = NSLock()
    private static var _aiCallCount = 0
    private static var _ruleHitCount = 0

    /// Diagnostic counters verifying local rule hits skip AI network calls.
    static var aiCallCount: Int {
        metricsLock.lock(); defer { metricsLock.unlock() }
        return _aiCallCount
    }
    static var ruleHitCount: Int {
        metricsLock.lock(); defer { metricsLock.unlock() }
        return _ruleHitCount
    }
    static func recordRuleHit() {
        metricsLock.lock(); defer { metricsLock.unlock() }
        _ruleHitCount += 1
    }
    private static func recordAICall() {
        metricsLock.lock(); defer { metricsLock.unlock() }
        _aiCallCount += 1
    }

    /// One-time, idempotent migration from legacy single-provider settings & `aiApiKey` (migrated to DeepSeek).
    static func migrateIfNeeded() {
        migrationLock.lock()
        defer { migrationLock.unlock() }

        let defaults = UserDefaults.standard

        if !defaults.bool(forKey: keyMigratedKey) {
            let existingDeepSeek = Keychain.get(AIProvider.deepseek.keychainAccount)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !existingDeepSeek.isEmpty {
                defaults.set(true, forKey: keyMigratedKey)
            } else {
                let legacy = Keychain.get(legacyApiKeyAccount)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if legacy.isEmpty {
                    defaults.set(true, forKey: keyMigratedKey)
                } else if Keychain.set(legacy, key: AIProvider.deepseek.keychainAccount)
                    && Keychain.get(AIProvider.deepseek.keychainAccount) == legacy {
                    defaults.set(true, forKey: keyMigratedKey)
                }
            }
        }

        if !defaults.bool(forKey: settingsMigratedKey) {
            let legacyProviderRaw = defaults.string(forKey: providerDefaultsKey) ?? AIProvider.deepseek.rawValue
            let legacyURL = defaults.string(forKey: legacyBaseURLDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let legacyModel = defaults.string(forKey: legacyModelDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if legacyProviderRaw == AIProvider.custom.rawValue {
                if defaults.string(forKey: AIProvider.custom.baseURLDefaultsKey) == nil && !legacyURL.isEmpty {
                    defaults.set(legacyURL, forKey: AIProvider.custom.baseURLDefaultsKey)
                }
                if defaults.string(forKey: AIProvider.custom.modelDefaultsKey) == nil && !legacyModel.isEmpty {
                    defaults.set(legacyModel, forKey: AIProvider.custom.modelDefaultsKey)
                }
            } else {
                if defaults.string(forKey: AIProvider.deepseek.baseURLDefaultsKey) == nil {
                    defaults.set(
                        legacyURL.isEmpty ? AIProvider.deepseek.defaultBaseURL : legacyURL,
                        forKey: AIProvider.deepseek.baseURLDefaultsKey
                    )
                }
                if defaults.string(forKey: AIProvider.deepseek.modelDefaultsKey) == nil {
                    defaults.set(
                        legacyModel.isEmpty ? AIProvider.deepseek.defaultModel : legacyModel,
                        forKey: AIProvider.deepseek.modelDefaultsKey
                    )
                }
            }

            if defaults.string(forKey: AIProvider.deepseek.baseURLDefaultsKey) == nil {
                defaults.set(AIProvider.deepseek.defaultBaseURL, forKey: AIProvider.deepseek.baseURLDefaultsKey)
            }
            if defaults.string(forKey: AIProvider.deepseek.modelDefaultsKey) == nil {
                defaults.set(AIProvider.deepseek.defaultModel, forKey: AIProvider.deepseek.modelDefaultsKey)
            }
            if defaults.string(forKey: AIProvider.qwen.baseURLDefaultsKey) == nil {
                defaults.set(AIProvider.qwen.defaultBaseURL, forKey: AIProvider.qwen.baseURLDefaultsKey)
            }
            if defaults.string(forKey: AIProvider.qwen.modelDefaultsKey) == nil {
                defaults.set(AIProvider.qwen.defaultModel, forKey: AIProvider.qwen.modelDefaultsKey)
            }
            defaults.set(true, forKey: settingsMigratedKey)
        }

        // One-time migration for Qwen default model: qwen-plus -> qwen4-max.
        // Only migrate empty or un-customized legacy default; preserve any manually chosen model name.
        if !defaults.bool(forKey: qwenDefaultMigratedKey) {
            let savedQwen = defaults.string(forKey: AIProvider.qwen.modelDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let alreadyManual = defaults.bool(forKey: AIProvider.qwen.modelManuallySetDefaultsKey)
            if savedQwen.isEmpty || (!alreadyManual && savedQwen == legacyQwenDefaultModel) {
                defaults.set(AIProvider.qwen.defaultModel, forKey: AIProvider.qwen.modelDefaultsKey)
            } else if savedQwen != AIProvider.qwen.defaultModel {
                defaults.set(true, forKey: AIProvider.qwen.modelManuallySetDefaultsKey)
            }
            defaults.set(true, forKey: qwenDefaultMigratedKey)
        }

        migrateASRDefaultIfNeeded(defaults: defaults)
        migrateCustomASRProtocolIfNeeded(defaults: defaults)
        migrateCustomProfilesIfNeeded(defaults: defaults)
    }

    // MARK: - Custom AI Provider Profiles (Multiple Named Configs + Migration)

    /// One-time idempotent migration from legacy single custom config (`aiBaseURL_custom`,
    /// `aiModel_custom`, Keychain `customAiApiKey`) into a named profile ("自定义").
    /// Leaves the legacy Keychain entry intact as a backup and retries if Keychain write fails.
    static func migrateCustomProfilesIfNeeded(
        defaults: UserDefaults = .standard,
        keychainGet: (String) -> String = { Keychain.get($0) },
        keychainSet: (String, String) -> Bool = { value, key in Keychain.set(value, key: key) }
    ) {
        guard !defaults.bool(forKey: customProfilesMigratedKey) else { return }

        var profiles = loadCustomProfilesRaw(defaults: defaults)
        let legacyURL = (defaults.string(forKey: AIProvider.custom.baseURLDefaultsKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyModel = (defaults.string(forKey: AIProvider.custom.modelDefaultsKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyKey = keychainGet(AIProvider.custom.keychainAccount)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let wasCustomSelected = defaults.string(forKey: providerDefaultsKey) == AIProvider.custom.rawValue

        if profiles.isEmpty && (!legacyURL.isEmpty || !legacyModel.isEmpty || !legacyKey.isEmpty || wasCustomSelected) {
            let migrated = CustomAIProfile(
                id: UUID(),
                name: "自定义",
                baseURL: legacyURL,
                model: legacyModel
            )
            if !legacyKey.isEmpty {
                let wrote = keychainSet(legacyKey, migrated.keychainAccount)
                    && keychainGet(migrated.keychainAccount) == legacyKey
                guard wrote else {
                    // Do not mark migrated if Keychain copy failed so next launch retries cleanly.
                    return
                }
            }
            profiles = [migrated]
            saveCustomProfilesRaw(profiles, defaults: defaults)
            defaults.set(migrated.id.uuidString, forKey: activeCustomProfileIDDefaultsKey)
        } else if wasCustomSelected, !profiles.isEmpty {
            let activeRaw = defaults.string(forKey: activeCustomProfileIDDefaultsKey) ?? ""
            let activeUUID = UUID(uuidString: activeRaw)
            if activeUUID == nil || !profiles.contains(where: { $0.id == activeUUID }) {
                defaults.set(profiles[0].id.uuidString, forKey: activeCustomProfileIDDefaultsKey)
            }
        }
        defaults.set(true, forKey: customProfilesMigratedKey)
    }

    private static func loadCustomProfilesRaw(defaults: UserDefaults = .standard) -> [CustomAIProfile] {
        guard let data = defaults.data(forKey: customProfilesDefaultsKey),
              let decoded = try? JSONDecoder().decode([CustomAIProfile].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveCustomProfilesRaw(_ profiles: [CustomAIProfile], defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: customProfilesDefaultsKey)
        }
    }

    static func customProfiles(defaults: UserDefaults = .standard) -> [CustomAIProfile] {
        if defaults === UserDefaults.standard {
            migrateIfNeeded()
        } else {
            migrateCustomProfilesIfNeeded(defaults: defaults)
        }
        return loadCustomProfilesRaw(defaults: defaults)
    }

    static func activeCustomProfileID(defaults: UserDefaults = .standard) -> UUID? {
        if defaults === UserDefaults.standard {
            migrateIfNeeded()
        } else {
            migrateCustomProfilesIfNeeded(defaults: defaults)
        }
        guard let raw = defaults.string(forKey: activeCustomProfileIDDefaultsKey),
              let id = UUID(uuidString: raw) else {
            return nil
        }
        return loadCustomProfilesRaw(defaults: defaults).contains(where: { $0.id == id }) ? id : nil
    }

    static func activeCustomProfile(defaults: UserDefaults = .standard) -> CustomAIProfile? {
        let profiles = customProfiles(defaults: defaults)
        if let raw = defaults.string(forKey: activeCustomProfileIDDefaultsKey),
           let id = UUID(uuidString: raw),
           let match = profiles.first(where: { $0.id == id }) {
            return match
        }
        return profiles.first
    }

    static func selectCustomProfile(id: UUID, defaults: UserDefaults = .standard) {
        let profiles = customProfiles(defaults: defaults)
        guard profiles.contains(where: { $0.id == id }) else { return }
        defaults.set(id.uuidString, forKey: activeCustomProfileIDDefaultsKey)
        defaults.set(AIProvider.custom.rawValue, forKey: providerDefaultsKey)
    }

    @discardableResult
    static func addCustomProfile(
        name: String,
        baseURL: String,
        model: String,
        apiKey: String = "",
        selectImmediately: Bool = true,
        defaults: UserDefaults = .standard,
        keychainSet: (String, String) -> Bool = { value, key in Keychain.set(value, key: key) },
        keychainGet: (String) -> String = { Keychain.get($0) }
    ) -> (profile: CustomAIProfile, keySaved: Bool) {
        var profiles = customProfiles(defaults: defaults)
        let profile = CustomAIProfile(
            id: UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        profiles.append(profile)
        saveCustomProfilesRaw(profiles, defaults: defaults)
        if selectImmediately {
            defaults.set(profile.id.uuidString, forKey: activeCustomProfileIDDefaultsKey)
            defaults.set(AIProvider.custom.rawValue, forKey: providerDefaultsKey)
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var keySaved = true
        if !trimmedKey.isEmpty {
            keySaved = keychainSet(trimmedKey, profile.keychainAccount)
                && keychainGet(profile.keychainAccount) == trimmedKey
        }
        return (profile, keySaved)
    }

    static func updateCustomProfile(_ updated: CustomAIProfile, defaults: UserDefaults = .standard) {
        var profiles = customProfiles(defaults: defaults)
        guard let idx = profiles.firstIndex(where: { $0.id == updated.id }) else { return }
        profiles[idx] = CustomAIProfile(
            id: updated.id,
            name: updated.name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: updated.baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: updated.model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        saveCustomProfilesRaw(profiles, defaults: defaults)
    }

    @discardableResult
    static func deleteCustomProfile(
        id: UUID,
        fallbackProvider: AIProvider = .qwen,
        defaults: UserDefaults = .standard,
        keychainDelete: (String) -> Bool = { Keychain.delete($0) }
    ) -> (deleted: CustomAIProfile?, switchedToFallback: Bool) {
        var profiles = customProfiles(defaults: defaults)
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else {
            return (nil, false)
        }
        let removed = profiles.remove(at: idx)
        saveCustomProfilesRaw(profiles, defaults: defaults)
        _ = keychainDelete(removed.keychainAccount)

        let wasActiveProviderCustom = (defaults.string(forKey: providerDefaultsKey) == AIProvider.custom.rawValue)
        let activeRaw = defaults.string(forKey: activeCustomProfileIDDefaultsKey) ?? ""
        let wasActiveProfile = (activeRaw.lowercased() == id.uuidString.lowercased())

        if wasActiveProfile {
            defaults.removeObject(forKey: activeCustomProfileIDDefaultsKey)
            if wasActiveProviderCustom {
                defaults.set(fallbackProvider.rawValue, forKey: providerDefaultsKey)
                return (removed, true)
            }
        }
        return (removed, false)
    }

    static func apiKey(forCustomProfile profile: CustomAIProfile, keychainGet: (String) -> String = { Keychain.get($0) }) -> String {
        keychainGet(profile.keychainAccount)
    }

    @discardableResult
    static func setAPIKey(
        _ value: String,
        forCustomProfile profile: CustomAIProfile,
        keychainSet: (String, String) -> Bool = { value, key in Keychain.set(value, key: key) },
        keychainGet: (String) -> String = { Keychain.get($0) }
    ) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return keychainSet(trimmed, profile.keychainAccount)
            && keychainGet(profile.keychainAccount) == trimmed
    }

    static func displayName(for provider: AIProvider) -> String {
        if provider == .custom {
            return activeCustomProfile()?.displayName ?? AIProvider.custom.displayName
        }
        return provider.displayName
    }

    static var activeProviderDisplayName: String {
        displayName(for: currentProvider)
    }

    // MARK: - Unified Request Timeout Setting (Default 600s, Range 30...1800s)

    static func clampTimeoutSeconds(_ seconds: Int) -> Int {
        min(max(seconds, minTimeoutSeconds), maxTimeoutSeconds)
    }

    static func readTimeoutSeconds(defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: timeoutDefaultsKey) != nil else {
            return defaultTimeoutSeconds
        }
        let stored = defaults.integer(forKey: timeoutDefaultsKey)
        return stored > 0 ? clampTimeoutSeconds(stored) : defaultTimeoutSeconds
    }

    static func writeTimeoutSeconds(_ seconds: Int, defaults: UserDefaults = .standard) {
        defaults.set(clampTimeoutSeconds(seconds), forKey: timeoutDefaultsKey)
    }

    static var requestTimeoutSeconds: Int {
        get { readTimeoutSeconds() }
        set { writeTimeoutSeconds(newValue) }
    }

    static func clampShortcutTimeoutSeconds(_ seconds: Int) -> Int {
        min(max(seconds, minShortcutTimeoutSeconds), maxShortcutTimeoutSeconds)
    }
    static var shortcutTimeoutSeconds: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: shortcutTimeoutDefaultsKey)
            return stored > 0 ? clampShortcutTimeoutSeconds(stored) : defaultShortcutTimeoutSeconds
        }
        set { UserDefaults.standard.set(clampShortcutTimeoutSeconds(newValue), forKey: shortcutTimeoutDefaultsKey) }
    }

    static func formatTimeoutLabel(_ seconds: Int) -> String {
        let clamped = clampTimeoutSeconds(seconds)
        if clamped % 60 == 0 {
            let mins = clamped / 60
            return "\(mins) 分钟"
        }
        return "\(clamped) 秒"
    }

    /// One-time migration for v0.6.1 (updated): default ASR returns to Qwen (`qwen3-asr-flash`).
    /// - Fresh install / empty / unrecognized -> `qwen`.
    /// - Upgrade from the previous 0.6.1 DeepSeek-default build (`asrDefaultDeepSeekMigrated_v061 == true`)
    ///   with `asrProvider == deepseek` -> migrate back to `qwen` once; preserve manual `follow_ai` / `qwen`.
    /// - Upgrade from v0.6.0 (`asrDefaultDeepSeekMigrated_v061 == false`): migrate legacy `follow_ai` default
    ///   to `qwen`; preserve an explicit `deepseek`.
    /// Once `asrDefaultQwenMigrated_v061` is set, all later manual choices are preserved.
    static func migrateASRDefaultIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: asrDefaultQwenMigratedKey) else { return }
        let hadDeepSeekMigration = defaults.bool(forKey: legacyASRDefaultDeepSeekMigratedKey)
        let savedASR = defaults.string(forKey: asrProviderDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if savedASR.isEmpty || ASRProvider(rawValue: savedASR) == nil {
            defaults.set(ASRProvider.qwen.rawValue, forKey: asrProviderDefaultsKey)
        } else if hadDeepSeekMigration && savedASR == ASRProvider.deepseek.rawValue {
            defaults.set(ASRProvider.qwen.rawValue, forKey: asrProviderDefaultsKey)
        } else if !hadDeepSeekMigration && savedASR == ASRProvider.followAI.rawValue {
            defaults.set(ASRProvider.qwen.rawValue, forKey: asrProviderDefaultsKey)
        }
        // Drop stale fallback state written when DeepSeek was primary so it cannot invert polarity.
        defaults.removeObject(forKey: legacyASRFallbackReasonKey)
        defaults.set(true, forKey: asrDefaultQwenMigratedKey)
    }

    static func readASRProvider(defaults: UserDefaults = .standard) -> ASRProvider {
        migrateASRDefaultIfNeeded(defaults: defaults)
        let raw = defaults.string(forKey: asrProviderDefaultsKey) ?? ASRProvider.qwen.rawValue
        return ASRProvider(rawValue: raw) ?? .qwen
    }

    static var enabled: Bool {
        get { AIModeStore.current.allowsInteractiveAI }
        set { AIModeStore.shared.mode = newValue ? .balanced : .saver }
    }

    static var currentProvider: AIProvider {
        get {
            migrateIfNeeded()
            let raw = UserDefaults.standard.string(forKey: providerDefaultsKey) ?? AIProvider.deepseek.rawValue
            return AIProvider(rawValue: raw) ?? .deepseek
        }
        set {
            migrateIfNeeded()
            UserDefaults.standard.set(newValue.rawValue, forKey: providerDefaultsKey)
        }
    }

    static var asrProvider: ASRProvider {
        get {
            migrateIfNeeded()
            let raw = UserDefaults.standard.string(forKey: asrProviderDefaultsKey) ?? ASRProvider.qwen.rawValue
            return ASRProvider(rawValue: raw) ?? .qwen
        }
        set {
            migrateIfNeeded()
            UserDefaults.standard.set(newValue.rawValue, forKey: asrProviderDefaultsKey)
        }
    }

    static var qwenASRModel: String {
        get {
            migrateIfNeeded()
            return UserDefaults.standard.string(forKey: qwenASRModelDefaultsKey) ?? defaultQwenASRModel
        }
        set {
            migrateIfNeeded()
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: qwenASRModelDefaultsKey)
        }
    }

    static var effectiveQwenASRModel: String {
        let raw = qwenASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? defaultQwenASRModel : raw
    }

    // MARK: - Custom ASR Configuration (Independent from Custom Chat Profiles)

    static let legacyQwenChatCompletionsProtocolRawValue = "qwen_chat_completions"

    /// Migrates removed `qwen_chat_completions` ("千问 omni 专用") selections to `chat_completions`.
    @discardableResult
    static func migrateCustomASRProtocolIfNeeded(defaults: UserDefaults = .standard) -> CustomASRProtocol {
        let raw = defaults.string(forKey: customASRProtocolDefaultsKey) ?? ""
        if raw == legacyQwenChatCompletionsProtocolRawValue {
            defaults.set(CustomASRProtocol.chatCompletions.rawValue, forKey: customASRProtocolDefaultsKey)
            return .chatCompletions
        }
        return CustomASRProtocol(rawValue: raw) ?? .multipart
    }

    static func customASRProtocol(defaults: UserDefaults = .standard) -> CustomASRProtocol {
        migrateCustomASRProtocolIfNeeded(defaults: defaults)
    }

    static func setCustomASRProtocol(_ value: CustomASRProtocol, defaults: UserDefaults = .standard) {
        defaults.set(value.rawValue, forKey: customASRProtocolDefaultsKey)
    }

    static func customASRBaseURL(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: customASRBaseURLDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func setCustomASRBaseURL(_ value: String, defaults: UserDefaults = .standard) {
        defaults.set(value.trimmingCharacters(in: .whitespacesAndNewlines), forKey: customASRBaseURLDefaultsKey)
    }

    static func customASRModel(defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: customASRModelDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func setCustomASRModel(_ value: String, defaults: UserDefaults = .standard) {
        defaults.set(value.trimmingCharacters(in: .whitespacesAndNewlines), forKey: customASRModelDefaultsKey)
    }

    static func customASRAPIKey(keychainGet: (String) -> String = { Keychain.get($0) }) -> String {
        keychainGet(customASRAPIKeyAccount)
    }

    @discardableResult
    static func setCustomASRAPIKey(
        _ value: String,
        keychainSet: (String, String) -> Bool = { value, key in Keychain.set(value, key: key) },
        keychainGet: (String) -> String = { Keychain.get($0) }
    ) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return keychainSet(trimmed, customASRAPIKeyAccount)
            && keychainGet(customASRAPIKeyAccount) == trimmed
    }

    static func hasCustomASRAPIKey(keychainGet: (String) -> String = { Keychain.get($0) }) -> Bool {
        !customASRAPIKey(keychainGet: keychainGet).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    static func saveValidatedCustomASRConfiguration(
        _ validation: CustomASRValidationGate,
        selection: ASRProvider = .custom,
        defaults: UserDefaults = .standard,
        keychainSet: (String, String) -> Bool = { value, key in Keychain.set(value, key: key) },
        keychainGet: (String) -> String = { Keychain.get($0) }
    ) -> Bool {
        guard validation.canSave, selection == .custom || selection == .followAI else { return false }
        let configuration = validation.draft
        let key = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if keychainGet(customASRAPIKeyAccount) != key {
            guard setCustomASRAPIKey(key, keychainSet: keychainSet, keychainGet: keychainGet) else { return false }
        }
        setCustomASRBaseURL(configuration.baseURL, defaults: defaults)
        setCustomASRModel(configuration.model, defaults: defaults)
        setCustomASRProtocol(configuration.protocolKind, defaults: defaults)
        defaults.set(selection.rawValue, forKey: asrProviderDefaultsKey)
        return true
    }

    static func isCustomASRConfigured(baseURL: String, model: String, apiKey: String, protocolKind: CustomASRProtocol = .multipart) -> Bool {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty, !trimmedKey.isEmpty else { return false }
        return resolveCustomASRURL(baseURLOverride: baseURL, protocolKind: protocolKind) != nil
    }

    static func isCustomASRConfigured(
        defaults: UserDefaults = .standard,
        keychainGet: (String) -> String = { Keychain.get($0) }
    ) -> Bool {
        isCustomASRConfigured(
            baseURL: customASRBaseURL(defaults: defaults),
            model: customASRModel(defaults: defaults),
            apiKey: customASRAPIKey(keychainGet: keychainGet),
            protocolKind: customASRProtocol(defaults: defaults)
        )
    }

    /// Resolves the actual ASR provider to invoke. When following a `.custom` chat provider,
    /// returns `.custom` only if custom ASR config (valid baseURL + model + Keychain key) is complete;
    /// otherwise returns nil so custom keys are never sent to DeepSeek or Qwen.
    static func effectiveASRProvider(
        asrChoice: ASRProvider? = nil,
        chatProvider: AIProvider? = nil,
        isCustomASRConfigured: Bool? = nil
    ) -> AIProvider? {
        let choice = asrChoice ?? asrProvider
        let chat = chatProvider ?? currentProvider
        switch choice {
        case .deepseek:
            return .deepseek
        case .qwen:
            return .qwen
        case .custom:
            return .custom
        case .followAI:
            switch chat {
            case .deepseek: return .deepseek
            case .qwen: return .qwen
            case .custom:
                let configured = isCustomASRConfigured ?? self.isCustomASRConfigured()
                return configured ? .custom : nil
            }
        }
    }

    static func baseURL(for provider: AIProvider) -> String {
        migrateIfNeeded()
        if provider == .custom, let active = activeCustomProfile() {
            return active.baseURL
        }
        return UserDefaults.standard.string(forKey: provider.baseURLDefaultsKey) ?? provider.defaultBaseURL
    }

    static func setBaseURL(_ value: String, for provider: AIProvider) {
        migrateIfNeeded()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider == .custom, var active = activeCustomProfile() {
            active.baseURL = trimmed
            updateCustomProfile(active)
            return
        }
        UserDefaults.standard.set(trimmed, forKey: provider.baseURLDefaultsKey)
    }

    static func effectiveBaseURL(for provider: AIProvider, override: String? = nil) -> String {
        let raw = (override ?? baseURL(for: provider)).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return provider.defaultBaseURL }
        return raw
    }

    static func model(for provider: AIProvider) -> String {
        migrateIfNeeded()
        if provider == .custom, let active = activeCustomProfile() {
            return active.model
        }
        return UserDefaults.standard.string(forKey: provider.modelDefaultsKey) ?? provider.defaultModel
    }

    static func setModel(_ value: String, for provider: AIProvider, markManual: Bool = true) {
        migrateIfNeeded()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider == .custom, var active = activeCustomProfile() {
            active.model = trimmed
            updateCustomProfile(active)
            return
        }
        UserDefaults.standard.set(trimmed, forKey: provider.modelDefaultsKey)
        if markManual && !trimmed.isEmpty {
            UserDefaults.standard.set(true, forKey: provider.modelManuallySetDefaultsKey)
        }
    }

    static func isModelManuallySet(for provider: AIProvider) -> Bool {
        migrateIfNeeded()
        return UserDefaults.standard.bool(forKey: provider.modelManuallySetDefaultsKey)
    }

    static func effectiveModel(for provider: AIProvider, override: String? = nil) -> String {
        let raw = (override ?? model(for: provider)).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return provider.defaultModel }
        return raw
    }

    static func apiKey(for provider: AIProvider) -> String {
        migrateIfNeeded()
        if provider == .custom, let active = activeCustomProfile() {
            return Keychain.get(active.keychainAccount)
        }
        return Keychain.get(provider.keychainAccount)
    }

    @discardableResult
    static func setAPIKey(_ value: String, for provider: AIProvider) -> Bool {
        migrateIfNeeded()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if provider == .custom, let active = activeCustomProfile() {
            return Keychain.set(trimmed, key: active.keychainAccount)
                && Keychain.get(active.keychainAccount) == trimmed
        }
        return Keychain.set(trimmed, key: provider.keychainAccount)
            && Keychain.get(provider.keychainAccount) == trimmed
    }

    static func hasAPIKey(for provider: AIProvider) -> Bool {
        !apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static var hasCurrentAPIKey: Bool {
        hasAPIKey(for: currentProvider)
    }

    static var hasDeepSeekAPIKey: Bool {
        hasAPIKey(for: .deepseek)
    }

    static var baseURL: String {
        get { baseURL(for: currentProvider) }
        set { setBaseURL(newValue, for: currentProvider) }
    }

    static var model: String {
        get { model(for: currentProvider) }
        set { setModel(newValue, for: currentProvider) }
    }

    static var apiKey: String {
        apiKey(for: currentProvider)
    }

    static var isCustomProvider: Bool {
        currentProvider == .custom
    }

    static var timeoutInterval: TimeInterval {
        TimeInterval(requestTimeoutSeconds)
    }

    static func normalizedBaseURL(for provider: AIProvider, override: String? = nil) -> String {
        effectiveBaseURL(for: provider, override: override)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func resolveChatURL(for provider: AIProvider, baseURLOverride: String? = nil) -> URL? {
        let trimmedBase = normalizedBaseURL(for: provider, override: baseURLOverride)
        guard !trimmedBase.isEmpty else { return nil }
        let fullString = trimmedBase.lowercased().hasSuffix("/chat/completions")
            ? trimmedBase
            : trimmedBase + "/chat/completions"
        guard let url = URL(string: fullString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    static func resolveChatURL() -> URL? {
        resolveChatURL(for: currentProvider)
    }

    /// DeepSeek ASR endpoint: POST {deepseekBaseURL}/v1/tools/asr (handles base URL with or without trailing /v1).
    /// Always bound to DeepSeek so Qwen/Custom keys are never sent to DeepSeek and vice versa.
    static func resolveASRURL(baseURLOverride: String? = nil) -> URL? {
        let trimmedBase = normalizedBaseURL(for: .deepseek, override: baseURLOverride)
        guard !trimmedBase.isEmpty else { return nil }
        let path = trimmedBase.hasSuffix("/v1") ? "/tools/asr" : "/v1/tools/asr"
        guard let url = URL(string: trimmedBase + path),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Qwen ASR endpoint (Bailian OpenAI-compatible Chat Completions): POST {qwenBaseURL}/chat/completions.
    /// Always bound to Qwen's editable baseURL so DeepSeek/Custom keys are never sent to Qwen.
    static func resolveQwenASRURL(baseURLOverride: String? = nil) -> URL? {
        resolveChatURL(for: .qwen, baseURLOverride: baseURLOverride)
    }

    /// Custom OpenAI-compatible ASR endpoint: POST {baseURL}/audio/transcriptions.
    /// Accepts `https://host`, `https://host/v1`, trailing slashes, or a full `.../audio/transcriptions` URL.
    static func resolveCustomASRURL(baseURLOverride: String? = nil, protocolKind: CustomASRProtocol = .multipart) -> URL? {
        let trimmedBase = (baseURLOverride ?? customASRBaseURL())
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmedBase.isEmpty else { return nil }
        if protocolKind != .multipart {
            // Bare hosts use /v1; explicit paths retain the service's API prefix.
            guard let base = URL(string: trimmedBase),
                  !trimmedBase.lowercased().hasSuffix("/audio/transcriptions") else { return nil }
            let chatBase = base.path.isEmpty ? trimmedBase + "/v1" : trimmedBase
            return resolveChatURL(for: .custom, baseURLOverride: chatBase)
        }
        let lower = trimmedBase.lowercased()
        let fullString: String
        if lower.hasSuffix("/audio/transcriptions") {
            fullString = trimmedBase
        } else if lower.hasSuffix("/v1") {
            fullString = trimmedBase + "/audio/transcriptions"
        } else {
            fullString = trimmedBase + "/v1/audio/transcriptions"
        }
        guard let url = URL(string: fullString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    static func formatError(provider: AIProvider, status: Int = 0, detail: String, displayNameOverride: String? = nil) -> String {
        let cleaned = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawOverride = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawOverride.isEmpty ? displayName(for: provider) : rawOverride
        if status > 0 {
            return cleaned.isEmpty
                ? "\(name)调用失败（HTTP \(status)）"
                : "\(name)调用失败（HTTP \(status)）：\(cleaned)"
        }
        return cleaned.isEmpty
            ? "\(name)调用失败"
            : "\(name)调用失败：\(cleaned)"
    }

    static func extractServerError(from data: Data) -> String {
        AITransport.serverErrorDetail(from: data)
    }

    // MARK: - Connection Test (Uses Strictly One Provider's Config & Key)

    static func testConnection(
        provider: AIProvider,
        baseURLOverride: String,
        modelOverride: String,
        apiKeyOverride: String,
        displayNameOverride: String? = nil,
        timeout: TimeInterval = AIParser.timeoutInterval,
        handler: AITransport.Handler = AITransport.live
    ) async -> AITestResult {
        let rawOverride = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = rawOverride.isEmpty ? displayName(for: provider) : rawOverride
        let key = apiKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return AITestResult(success: false, message: "请先填写 \(label) API Key")
        }
        let modelName = effectiveModel(for: provider, override: modelOverride)
        guard !modelName.isEmpty else {
            return AITestResult(success: false, message: "\(label)未填写模型名")
        }
        guard let url = resolveChatURL(for: provider, baseURLOverride: baseURLOverride) else {
            return AITestResult(success: false, message: "\(label)接口地址格式不对")
        }

        let isReasoner = modelName.lowercased().contains("reasoner")
        let started = Date()
        do {
            let reply = try await AITransport.sendChat(
                url: url,
                apiKey: key,
                options: AIChatOptions(
                    model: modelName,
                    messages: [.user("Reply with OK")],
                    temperature: isReasoner ? nil : 0,
                    maxTokens: isReasoner ? 128 : 16,
                    timeout: timeout
                ),
                handler: handler
            )
            let elapsedMs = max(1, Int((Date().timeIntervalSince(started) * 1000).rounded()))
            let text = (reply.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let reasoning = (reply.reasoningContent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty || !reasoning.isEmpty else {
                return AITestResult(success: false, message: formatError(provider: provider, detail: "返回内容为空", displayNameOverride: label))
            }
            return AITestResult(success: true, message: "连接成功（\(modelName)，\(elapsedMs) ms）")
        } catch AITransportError.http(let status, let detail) {
            return AITestResult(success: false, message: formatError(provider: provider, status: status, detail: detail, displayNameOverride: label))
        } catch AITransportError.invalidResponse {
            return AITestResult(success: false, message: formatError(provider: provider, detail: "返回格式异常", displayNameOverride: label))
        } catch AITransportError.requestBuildFailed {
            return AITestResult(success: false, message: formatError(provider: provider, detail: "请求体构造失败", displayNameOverride: label))
        } catch AITransportError.transport(let detail) {
            return AITestResult(success: false, message: formatError(provider: provider, detail: detail, displayNameOverride: label))
        } catch {
            return AITestResult(success: false, message: formatError(provider: provider, detail: error.localizedDescription, displayNameOverride: label))
        }
    }

    // MARK: - Screenshot / Chat Parsing

    static func parse(ocrText: String) async -> ParsedBill {
        await parseDetailed(ocrText: ocrText).bill
    }

    /// Detects OpenAI-compatible errors indicating the selected model does not accept
    /// image / multimodal / vision inputs. Scoped to 400/404/415/422 so auth/rate-limit/5xx
    /// failures are never misclassified as missing vision capability.
    static func isImageUnsupportedError(status: Int, detail: String) -> Bool {
        guard status == 400 || status == 404 || status == 415 || status == 422 else {
            return false
        }
        let lower = detail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }

        let strongPhrases = [
            "unknown variant `image_url`",
            "unknown variant 'image_url'",
            "unknown variant \"image_url\"",
            "did not match any variant",
            "expected `text`",
            "expected 'text'",
            "expected a string",
            "must be a string",
            "invalid type: sequence",
            "does not support image",
            "doesn't support image",
            "not support image",
            "unsupported image",
            "image input is not supported",
            "image inputs are not supported",
            "image_url is not supported",
            "image_url not supported",
            "image is not supported",
            "images are not supported",
            "not support multimodal",
            "does not support multimodal",
            "doesn't support multimodal",
            "multimodal is not supported",
            "not a multimodal",
            "not a vision model",
            "does not support vision",
            "doesn't support vision",
            "no vision",
            "invalid content type",
            "unsupported content type",
            "unsupported message content",
            "content type 'image_url'",
            "content type \"image_url\"",
            "only supports text",
            "text-only",
            "text only",
            "不支持图片",
            "不支持图像",
            "不支持多模态",
            "不支持视觉",
            "非多模态",
            "非视觉模型",
            "仅支持文本",
            "只支持文本",
        ]
        if strongPhrases.contains(where: { lower.contains($0) }) {
            return true
        }

        // Guard against misclassifying valid vision-model errors about corrupted/oversized images.
        let imagePayloadIssues = [
            "base64", "too large", "exceed", "corrupt", "decode",
            "download", "dimension", "resolution", "pixel", "aspect ratio",
            "bad image", "rate limit", "quota", "balance", "api key", "unauthorized"
        ]
        if imagePayloadIssues.contains(where: { lower.contains($0) }) {
            return false
        }
        let mentionsMedia = lower.contains("image_url")
            || lower.contains("image")
            || lower.contains("vision")
            || lower.contains("multimodal")
            || lower.contains("图片")
            || lower.contains("图像")
            || lower.contains("多模态")
            || lower.contains("视觉")
        let mentionsReject = lower.contains("not support")
            || lower.contains("unsupported")
            || lower.contains("not allow")
            || lower.contains("disable")
            || lower.contains("cannot")
            || lower.contains("can't")
            || lower.contains("不支持")
            || lower.contains("不允许")
        return mentionsMedia && mentionsReject
    }

    static func parseDetailed(ocrText: String, timeoutCap: TimeInterval? = nil) async -> (bill: ParsedBill, warning: String?) {
        let result = await parseOutcome(ocrText: ocrText, timeoutCap: timeoutCap, wallClockDeadline: timeoutCap)
        if result.outcome == .localOnly || result.reasonCode == "no_key" {
            return (result.bill, nil)
        }
        return (result.bill, result.warning)
    }

    /// Structured screenshot OCR parse returning redacted outcome metadata and supporting
    /// hard wall-clock cancellation, cross-provider DeepSeek idle backfill, and test injection.
    static func parseOutcome(
        ocrText: String,
        mode: AIMode = AIModeStore.current,
        providerOverride: AIProvider? = nil,
        timeoutCap: TimeInterval? = nil,
        wallClockDeadline: TimeInterval? = nil,
        rulesSnapshot: [CategoryRule]? = nil,
        keychainRead: ((String) -> Keychain.ReadResult)? = nil,
        baseURLOverride: String? = nil,
        modelOverride: String? = nil,
        transportHandler: @escaping AITransport.Handler = AITransport.liveCancellable,
        referenceDate: Date = Date()
    ) async -> AIParseResult {
        let initialRules = rulesSnapshot ?? CategoryRuleStore.shared.activeRulesSnapshot()
        let local = BillParser.parse(ocrText, referenceDate: referenceDate, userRules: initialRules)
        let preRule = CategoryResolver.resolve(
            merchant: local.merchant,
            product: local.product,
            note: ocrText,
            platform: local.platform,
            type: local.type,
            date: local.date,
            userRules: initialRules
        )
        // Rule priority: if local parser already extracted amount AND user-confirmed rule hits,
        // skip AI network call completely!
        if local.amountCents != nil && preRule.source == .userRule {
            var hitBill = local
            hitBill.category = preRule.category
            hitBill.needsPendingReview = preRule.needsPendingReview
            hitBill.pendingReason = preRule.pendingReason
            hitBill.blocksRuleLearning = preRule.blocksRuleLearning
            hitBill.matchedUserRule = true
            if let rid = preRule.matchedRuleId {
                CategoryRuleStore.shared.recordHit(ruleId: rid)
            }
            recordRuleHit()
            return AIParseResult(
                bill: hitBill,
                outcome: .userRuleHit,
                warning: nil,
                reasonCode: "user_rule"
            )
        }

        // Saver mode never calls AI during sync/normal path; only explicit DeepSeek idle backfill proceeds.
        if mode == .saver && providerOverride == nil {
            return AIParseResult(
                bill: local,
                outcome: .localOnly,
                warning: nil,
                reasonCode: "saver_local"
            )
        }

        let provider = providerOverride ?? currentProvider
        let label = providerOverride.map { $0.displayName } ?? displayName(for: provider)
        let account: String
        if provider == .custom {
            guard let activeProfile = activeCustomProfile() else {
                return AIParseResult(
                    bill: local,
                    outcome: .aiConfigError,
                    warning: "未配置自定义 AI 服务",
                    reasonCode: "no_custom_profile",
                    provider: provider
                )
            }
            account = activeProfile.keychainAccount
        } else {
            account = provider.keychainAccount
        }

        let kc = (keychainRead ?? { Keychain.getWithStatus($0) })(account)
        let key = kc.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            if kc.status == errSecInteractionNotAllowed {
                return AIParseResult(
                    bill: local,
                    outcome: .aiTransientError,
                    warning: "设备尚未解锁，暂时无法读取 \(label) API Key",
                    reasonCode: "keychain_locked",
                    provider: provider,
                    keychainStatus: kc.status
                )
            }
            if kc.status != errSecSuccess && kc.status != errSecItemNotFound {
                return AIParseResult(
                    bill: local,
                    outcome: .aiConfigError,
                    warning: "无法读取 \(label) API Key（OSStatus \(kc.status)）",
                    reasonCode: "keychain_err_\(kc.status)",
                    provider: provider,
                    keychainStatus: kc.status
                )
            }
            return AIParseResult(
                bill: local,
                outcome: .aiConfigError,
                warning: "未配置 \(label) API Key",
                reasonCode: "no_key",
                provider: provider,
                keychainStatus: kc.status == errSecSuccess ? nil : kc.status
            )
        }

        let modelName = effectiveModel(for: provider, override: modelOverride)
        let aiStart = ContinuousClock.now
        do {
            recordAICall()
            let (ai, hasDate, aiLowConf) = try await requestAI(
                provider: provider,
                apiKey: key,
                ocrText: ocrText,
                referenceDate: referenceDate,
                timeoutCap: timeoutCap,
                wallClockDeadline: wallClockDeadline,
                baseURLOverride: baseURLOverride,
                modelOverride: modelOverride,
                displayNameOverride: label,
                transportHandler: transportHandler
            )
            let elapsed = aiStart.duration(to: ContinuousClock.now)
            let ms = Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
            guard ai.amountCents != nil else {
                return AIParseResult(
                    bill: local,
                    outcome: .aiInvalidOutput,
                    warning: formatError(provider: provider, detail: "未解析出金额", displayNameOverride: label),
                    reasonCode: "no_amount",
                    provider: provider,
                    model: modelName.isEmpty ? nil : modelName,
                    httpStatus: 200,
                    aiDurationMs: ms
                )
            }
            var merged = ai
            if merged.merchant.isEmpty { merged.merchant = local.merchant }
            if merged.platform.isEmpty { merged.platform = local.platform }
            if merged.paymentMethod.isEmpty { merged.paymentMethod = local.paymentMethod }
            if merged.product.isEmpty { merged.product = local.product }
            if !hasDate || BillParser.isFutureDate(merged.date, relativeTo: referenceDate) { merged.date = local.date }
            merged.category = CategorySystem.normalize(merged.category, type: merged.type)

            // Re-run local resolver on AI output using thread-safe snapshot.
            let postRules = rulesSnapshot ?? CategoryRuleStore.shared.activeRulesSnapshot()
            let postRule = CategoryResolver.resolve(
                merchant: merged.merchant,
                product: merged.product,
                note: ocrText,
                platform: merged.platform,
                type: merged.type,
                date: merged.date,
                userRules: postRules
            )
            applyPostResolve(&merged, resolve: postRule, aiLowConf: aiLowConf)
            return AIParseResult(
                bill: merged,
                outcome: .aiSuccess,
                warning: nil,
                reasonCode: "ai_ok",
                provider: provider,
                model: modelName.isEmpty ? nil : modelName,
                httpStatus: 200,
                aiDurationMs: ms
            )
        } catch let reqErr as AIRequestError {
            let elapsed = aiStart.duration(to: ContinuousClock.now)
            let ms = Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
            return AIParseResult(
                bill: local,
                outcome: reqErr.outcome,
                warning: reqErr.message,
                reasonCode: reqErr.reasonCode,
                provider: provider,
                model: modelName.isEmpty ? nil : modelName,
                httpStatus: reqErr.httpStatus,
                errorDomain: reqErr.errorDomain,
                errorCode: reqErr.errorCode,
                aiDurationMs: ms
            )
        } catch is CancellationError {
            let elapsed = aiStart.duration(to: ContinuousClock.now)
            let ms = Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
            return AIParseResult(
                bill: local,
                outcome: .aiTransientError,
                warning: formatError(provider: provider, detail: "请求已取消", displayNameOverride: label),
                reasonCode: "cancelled",
                provider: provider,
                model: modelName.isEmpty ? nil : modelName,
                errorDomain: "Swift.CancellationError",
                errorCode: 1,
                aiDurationMs: ms
            )
        } catch {
            let elapsed = aiStart.duration(to: ContinuousClock.now)
            let ms = Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
            let ns = error as NSError
            let isCancelled = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
            let isTimeout = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut)
            let reason = isTimeout ? "timeout" : (isCancelled ? "cancelled" : "net_err_\(ns.code)")
            return AIParseResult(
                bill: local,
                outcome: .aiTransientError,
                warning: formatError(provider: provider, detail: error.localizedDescription, displayNameOverride: label),
                reasonCode: reason,
                provider: provider,
                model: modelName.isEmpty ? nil : modelName,
                errorDomain: ns.domain,
                errorCode: ns.code,
                aiDurationMs: ms
            )
        }
    }

    /// Chat bookkeeping: user sentence (+ optional photo OCR) -> bill.
    static func parseChat(text: String, history: [String] = []) async -> ParsedBill {
        await parseChatDetailed(text: text, history: history).bill
    }

    static func parseChatDetailed(text: String, history: [String] = [], referenceDate: Date = Date()) async -> (bill: ParsedBill, warning: String?) {
        let activeRules = CategoryRuleStore.shared.activeRulesSnapshot()
        let (local, localHasDate) = BillParser.parseChatLocal(text, referenceDate: referenceDate, userRules: activeRules)
        let preRule = CategoryResolver.resolve(
            merchant: local.merchant,
            product: local.product,
            note: local.product.isEmpty ? text : local.product,
            platform: local.platform,
            type: local.type,
            date: local.date,
            userRules: activeRules
        )
        if local.amountCents != nil && preRule.source == .userRule {
            var hitBill = local
            hitBill.category = preRule.category
            hitBill.needsPendingReview = preRule.needsPendingReview
            hitBill.pendingReason = preRule.pendingReason
            hitBill.blocksRuleLearning = preRule.blocksRuleLearning
            hitBill.matchedUserRule = true
            if let rid = preRule.matchedRuleId {
                CategoryRuleStore.shared.recordHit(ruleId: rid)
            }
            recordRuleHit()
            return (hitBill, nil)
        }

        let provider = currentProvider
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard AIModeStore.current.allowsInteractiveAI, !key.isEmpty else {
            return (local, nil)
        }
        do {
            recordAICall()
            let ctx = history.isEmpty ? text : "对话上下文（供理解指代，如「刚才那笔」）：\n" + history.suffix(6).joined(separator: "\n") + "\n本次输入：\n" + text
            let (ai, hasDate, aiLowConf) = try await requestAI(provider: provider, apiKey: key, ocrText: ctx, chat: true, referenceDate: referenceDate, rawInputForGuard: text)
            guard ai.amountCents != nil else {
                return (local, formatError(provider: provider, detail: "未解析出金额"))
            }
            var merged = ai
            if merged.merchant.isEmpty { merged.merchant = local.merchant }
            if merged.product.isEmpty { merged.product = local.product }
            if localHasDate {
                // If user stated a relative date (e.g. "周六"/"昨天"/"上周五"/"12月20号"),
                // keep deterministic date when AI omitted it or erroneously returned today.
                let cal = Calendar(identifier: .gregorian)
                if !hasDate || (cal.isDate(merged.date, inSameDayAs: referenceDate) && !cal.isDate(local.date, inSameDayAs: referenceDate)) {
                    merged.date = local.date
                }
            } else if !hasDate {
                merged.date = referenceDate
            }
            if BillParser.isFutureDate(merged.date, relativeTo: referenceDate) {
                merged.date = referenceDate
            }
            // Strip any stray relative date token / "花费" from chat product when a date phrase was present
            if localHasDate && !merged.product.isEmpty {
                let cleanedProduct = RelativeDateParser.stripDateExpressions(from: merged.product, stripTrailingFillers: true)
                merged.product = cleanedProduct.isEmpty ? local.product : cleanedProduct
            }
            merged.category = CategorySystem.normalize(merged.category, type: merged.type)

            let postRule = CategoryResolver.resolve(
                merchant: merged.merchant,
                product: merged.product,
                note: merged.product.isEmpty ? text : merged.product,
                platform: merged.platform,
                type: merged.type,
                date: merged.date,
                userRules: CategoryRuleStore.shared.activeRulesSnapshot()
            )
            applyPostResolve(&merged, resolve: postRule, aiLowConf: aiLowConf)
            return (merged, nil)
        } catch {
            let msg = (error as? AIRequestError)?.message
                ?? formatError(provider: provider, detail: error.localizedDescription)
            return (local, msg)
        }
    }

    private static func applyPostResolve(_ bill: inout ParsedBill, resolve: CategoryResolveResult, aiLowConf: Bool) {
        bill.blocksRuleLearning = resolve.blocksRuleLearning
        switch resolve.source {
        case .userRule:
            bill.category = resolve.category
            bill.needsPendingReview = resolve.needsPendingReview
            bill.pendingReason = resolve.pendingReason
            bill.matchedUserRule = true
            if let rid = resolve.matchedRuleId {
                CategoryRuleStore.shared.recordHit(ruleId: rid)
            }
        case .supermarketPolicy:
            bill.category = "购物"
            bill.needsPendingReview = false
            bill.pendingReason = ""
            bill.matchedUserRule = false
        case .misalignedSampleGuard, .repaymentWarning, .ambiguousCrossCategory, .offHoursDining:
            if bill.category == "其他" || resolve.source == .repaymentWarning || resolve.source == .misalignedSampleGuard || resolve.source == .offHoursDining {
                bill.category = resolve.category
            }
            bill.needsPendingReview = true
            bill.pendingReason = resolve.pendingReason
            bill.matchedUserRule = false
        case .presetHighConfidence:
            if bill.category == "其他" {
                bill.category = resolve.category
            }
            bill.needsPendingReview = aiLowConf
            bill.pendingReason = aiLowConf ? "AI 置信度较低，请确认分类" : ""
            bill.matchedUserRule = false
        case .keywordFallback, .unmatched:
            if bill.category == "其他" && resolve.category != "其他" {
                bill.category = resolve.category
            }
            if aiLowConf || bill.category == "其他" {
                bill.needsPendingReview = true
                bill.pendingReason = bill.category == "其他" ? "未识别到明确分类，请确认" : "AI 置信度较低，请确认分类"
            } else {
                // New merchant without user rule enters pending queue without blocking auto-record.
                bill.needsPendingReview = true
                bill.pendingReason = resolve.pendingReason.isEmpty ? "新商户，请确认分类" : resolve.pendingReason
            }
            bill.matchedUserRule = false
        }
    }

    /// Context-aware correction for chat bookkeeping: sends the previous bill + correction utterance
    /// to the active provider with strict rules prohibiting correction phrasing from entering merchant/product/note,
    /// then runs deterministic sanitizer & fallback via `ChatCorrection`.
    static func parseChatCorrection(
        intent: ChatCorrectionIntent,
        previous: ParsedBill,
        referenceDate: Date = Date()
    ) async -> (bill: ParsedBill, summary: String) {
        let localResult = ChatCorrection.apply(intent: intent, to: previous)
        // Pure time/date corrections must NEVER overwrite merchant/product/category/amount/type.
        // Returning the deterministic result avoids LLM latency and guarantees "转给妈妈" stays intact.
        if intent.field == .date {
            return localResult
        }
        let provider = currentProvider
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !key.isEmpty else {
            return localResult
        }
        guard let url = resolveChatURL(for: provider) else {
            return (localResult.bill, "\(localResult.summary)（\(formatError(provider: provider, detail: "接口地址格式不对"))，已用本地规则更正）")
        }
        let modelName = effectiveModel(for: provider)
        guard !modelName.isEmpty else {
            return (localResult.bill, "\(localResult.summary)（\(formatError(provider: provider, detail: "未填写模型名"))，已用本地规则更正）")
        }
        do {
            let expCats = expenseCategories.joined(separator: ",")
            let incCats = incomeCategories.joined(separator: ",")
            let prevAmount = previous.amountCents.map { String(format: "%.2f", Double($0) / 100.0) } ?? "0"
            let nowDesc = shanghaiDateContext(for: referenceDate)
            let prevDateFmt = DateFormatter()
            prevDateFmt.locale = Locale(identifier: "zh_CN")
            prevDateFmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
            prevDateFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let prevDateStr = prevDateFmt.string(from: previous.date)
            let system = """
            你是记账纠错助手。当前时间：\(nowDesc)。用户正在纠正上一笔账单，请把纠正内容更新到上一笔账单上，输出严格JSON，不要解释。
            硬规则：
            1. 纠正话术本身（如「应该记录」「应该记成」「不是X是Y」「改成」「记错了」「说错了」「备注改成」「商户改成」「时间改成」「日期改成」）以及日期词（如「周六」「昨天」「上周五」「12月20号」）和无意义的「花费」「花的」绝不能出现在 merchant、product、paymentMethod、category 中！
            2. 若用户纠正时间/日期，只更新 date，严禁改写或清空上一笔的 product/merchant/category/amount/type！裸「周X」取最近过去的周X。
            3. 只更新用户纠正的字段，其余字段原样保留上一笔的值。
            4. category 必须从以下分类中选择，严禁把餐饮·早餐/餐饮·午餐/餐饮·晚餐/零食/水果/烟酒/交通·地铁/交通·充电/购物·数码/购物·服饰/日常·理发/日常·电费/AI/宠物/学习·考试合并掉：支出[\(expCats)]，收入[\(incCats)]。
            字段：amount(数字,元), merchant(商户简称或空), platform(微信/支付宝/云闪付或空), category, type(支出/收入), paymentMethod, product(简短商品/备注，禁含纠错话术或日期词), date(yyyy-MM-dd HH:mm:ss，未改则保留上一笔时间)。
            """
            let user = """
            上一笔账单：type=\(previous.type.rawValue), amount=\(prevAmount), category=\(previous.category), merchant=\(previous.merchant), product=\(previous.product), paymentMethod=\(previous.paymentMethod), platform=\(previous.platform), date=\(prevDateStr)
            用户的纠正话术：\(intent.rawInput)
            """
            let reply = try await AITransport.sendChat(
                url: url,
                apiKey: key,
                options: AIChatOptions(
                    model: modelName,
                    messages: [.system(system), .user(user)],
                    temperature: 0,
                    jsonObjectResponse: true,
                    timeout: timeoutInterval
                )
            )
            guard let rawContent = reply.content else {
                let errMsg = formatError(provider: provider, detail: "返回内容为空")
                return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
            }
            let cleaned = stripCodeFence(rawContent)
            guard let jsonData = cleaned.data(using: .utf8) else {
                let errMsg = formatError(provider: provider, detail: "返回 JSON 无法解析")
                return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
            }
            let r = try JSONDecoder().decode(AIResult.self, from: jsonData)

            var updated = previous
            if let a = r.amount, a > 0 { updated.amountCents = Int((a * 100).rounded()) }
            if let t = r.type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !t.isEmpty {
                updated.type = (t == "收入" || t == "income") ? .income : .expense
            }
            if let m = r.merchant {
                updated.merchant = ChatCorrection.sanitizeField(m, fallbackRawInput: intent.rawInput)
            }
            if let p = r.product {
                updated.product = ChatCorrection.sanitizeField(p, fallbackRawInput: intent.rawInput)
            }
            if let pm = r.paymentMethod {
                updated.paymentMethod = ChatCorrection.sanitizeField(pm, fallbackRawInput: intent.rawInput)
            }
            if let c = r.category?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                updated.category = CategorySystem.normalize(c, type: updated.type)
            }
            if let ds = r.date,
               let parsedDate = RelativeDateParser.parseAIDate(ds, preservingTimeFrom: previous.date),
               !BillParser.isFutureDate(parsedDate, relativeTo: referenceDate) {
                updated.date = parsedDate
            }
            // If deterministic intent extracted an explicit field value, ensure AI did not miss or pollute it
            if let cents = intent.extractedAmountCents, cents > 0 { updated.amountCents = cents }
            if let newType = intent.extractedType { updated.type = newType }
            if let newDate = intent.extractedDate { updated.date = newDate }
            if intent.hasDateCorrection {
                let cleanedP = RelativeDateParser.stripDateExpressions(from: updated.product, stripTrailingFillers: true)
                if cleanedP.isEmpty && !previous.product.isEmpty {
                    updated.product = previous.product
                } else {
                    updated.product = cleanedP
                }
                let cleanedM = RelativeDateParser.stripDateExpressions(from: updated.merchant, stripTrailingFillers: true)
                if cleanedM.isEmpty && !previous.merchant.isEmpty {
                    updated.merchant = previous.merchant
                } else {
                    updated.merchant = cleanedM
                }
            }
            if updated.merchant == intent.rawInput || updated.merchant.contains("应该记录") || updated.merchant.contains("记错了") {
                updated.merchant = localResult.bill.merchant
            }
            if updated.product == intent.rawInput || updated.product.contains("应该记录") || updated.product.contains("记错了") {
                updated.product = localResult.bill.product
            }
            if updated.paymentMethod == intent.rawInput || updated.paymentMethod.contains("应该记录") {
                updated.paymentMethod = ""
            }
            if updated.type != previous.type {
                updated.category = ChatCorrection.normalizeCategoryForTypeChange(
                    updated.category,
                    merchant: updated.merchant,
                    product: updated.product,
                    to: updated.type
                )
            } else {
                updated.category = CategorySystem.normalize(updated.category, type: updated.type)
            }
            if updated.merchant.isEmpty && updated.product.isEmpty {
                return localResult
            }
            return (updated, localResult.summary)
        } catch AITransportError.http(let status, let detail) {
            let errMsg = formatError(provider: provider, status: status, detail: detail)
            return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
        } catch AITransportError.transport(let detail) {
            let errMsg = formatError(provider: provider, detail: detail)
            return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
        } catch AITransportError.invalidResponse {
            let errMsg = formatError(provider: provider, detail: "返回格式异常")
            return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
        } catch AITransportError.requestBuildFailed {
            let errMsg = formatError(provider: provider, detail: "请求体构造失败")
            return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
        } catch {
            let errMsg = formatError(provider: provider, detail: error.localizedDescription)
            return (localResult.bill, "\(localResult.summary)（\(errMsg)，已用本地规则更正）")
        }
    }

    /// Optional batch AI classification for statement rows currently mapped to "其他".
    static func classifyStatementRows(_ items: [(id: Int, type: TxType, merchant: String, text: String)]) async -> [Int: String] {
        await classifyStatementRowsDetailed(items).mapping
    }

    static func classifyStatementRowsDetailed(
        _ items: [(id: Int, type: TxType, merchant: String, text: String)]
    ) async -> (mapping: [Int: String], warning: String?) {
        let provider = currentProvider
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !key.isEmpty, !items.isEmpty else { return ([:], nil) }
        guard let url = resolveChatURL(for: provider) else {
            return ([:], formatError(provider: provider, detail: "接口地址格式不对"))
        }
        let modelName = effectiveModel(for: provider)
        guard !modelName.isEmpty else {
            return ([:], formatError(provider: provider, detail: "未填写模型名"))
        }

        var result: [Int: String] = [:]
        var firstWarning: String?
        // Process in chunks of 25 rows to keep JSON compact and fast
        var start = 0
        while start < items.count {
            let chunk = Array(items[start..<min(start + 25, items.count)])
            start += 25
            let expCats = expenseCategories.joined(separator: ",")
            let incCats = incomeCategories.joined(separator: ",")
            let lines = chunk.map { item -> String in
                "\(item.id)|\(item.type.rawValue)|\(item.merchant)|\(item.text.prefix(40))"
            }.joined(separator: "\n")
            let system = """
            你是账单分类器。输入每行格式为 id|类型|商户|说明。请只返回JSON对象：{"items":[{"id":0,"category":"餐饮·午餐"}]}。
            category 必须严格从以下分类中选，保留二级分类粒度，严禁把零食/水果/烟酒/三餐合并成餐饮，也不要把地铁/充电/数码/服饰/理发/电费/AI/宠物合并：支出[\(expCats)]，收入[\(incCats)]。不要输出解释。
            """
            do {
                let reply = try await AITransport.sendChat(
                    url: url,
                    apiKey: key,
                    options: AIChatOptions(
                        model: modelName,
                        messages: [.system(system), .user(lines)],
                        temperature: 0,
                        jsonObjectResponse: true,
                        timeout: timeoutInterval
                    )
                )
                struct BatchOut: Decodable {
                    struct Entry: Decodable { var id: Int; var category: String }
                    var items: [Entry]
                }
                guard let content = reply.content,
                      let jsonData = stripCodeFence(content).data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(BatchOut.self, from: jsonData) else {
                    if firstWarning == nil {
                        firstWarning = formatError(provider: provider, detail: "返回 JSON 无法解析")
                    }
                    continue
                }
                for entry in decoded.items {
                    result[entry.id] = entry.category
                }
            } catch AITransportError.http(let status, let detail) {
                if firstWarning == nil {
                    firstWarning = formatError(provider: provider, status: status, detail: detail)
                }
            } catch AITransportError.transport(let detail) {
                if firstWarning == nil {
                    firstWarning = formatError(provider: provider, detail: detail)
                }
            } catch AITransportError.invalidResponse {
                if firstWarning == nil {
                    firstWarning = formatError(provider: provider, detail: "返回 JSON 无法解析")
                }
            } catch AITransportError.requestBuildFailed {
                if firstWarning == nil {
                    firstWarning = formatError(provider: provider, detail: "请求体构造失败")
                }
            } catch {
                if firstWarning == nil {
                    firstWarning = formatError(provider: provider, detail: error.localizedDescription)
                }
            }
        }
        return (result, firstWarning)
    }

    private struct AIResult: Decodable {
        var amount: Double?
        var merchant: String?
        var platform: String?
        var category: String?
        var categoryConfidence: String?
        var type: String?
        var paymentMethod: String?
        var product: String?
        var date: String?
    }

    private static func shanghaiDateContext(for date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        fmt.dateFormat = "yyyy-MM-dd HH:mm（EEE，Asia/Shanghai）"
        return fmt.string(from: date)
    }

    /// Direct multimodal screenshot / chat-photo parsing via OpenAI-compatible `image_url` data URI.
    /// Does NOT run OCR on the happy path; callers trigger local OCR fallback only on failure/saver mode.
    static func parseImageOutcome(
        imageData: Data,
        mimeType: String? = nil,
        userText: String = "",
        history: [String] = [],
        chat: Bool = false,
        mode: AIMode = AIModeStore.current,
        providerOverride: AIProvider? = nil,
        timeoutCap: TimeInterval? = nil,
        wallClockDeadline: TimeInterval? = nil,
        rulesSnapshot: [CategoryRule]? = nil,
        keychainRead: ((String) -> Keychain.ReadResult)? = nil,
        baseURLOverride: String? = nil,
        modelOverride: String? = nil,
        transportHandler: @escaping AITransport.Handler = AITransport.liveCancellable,
        referenceDate: Date = Date()
    ) async -> AIParseResult {
        guard !imageData.isEmpty else {
            return AIParseResult(
                bill: ParsedBill(date: referenceDate),
                outcome: .aiInvalidOutput,
                warning: "图片数据为空",
                reasonCode: "empty_image"
            )
        }
        if mode == .saver && providerOverride == nil {
            return AIParseResult(
                bill: ParsedBill(date: referenceDate),
                outcome: .localOnly,
                warning: nil,
                reasonCode: "saver_local"
            )
        }

        let resolved = resolveProviderKey(
            providerOverride: providerOverride,
            keychainRead: keychainRead,
            fallbackBill: ParsedBill(date: referenceDate)
        )
        switch resolved {
        case .failure(let failResult):
            return failResult
        case .success(let ctx):
            let actualMime = mimeType ?? ScreenshotImageStore.mimeType(for: imageData)
            let trimmedUser = userText.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptText: String
            if chat {
                var parts: [String] = []
                if !history.isEmpty {
                    parts.append("对话上下文（供理解指代，如「刚才那笔」）：\n" + history.suffix(6).joined(separator: "\n"))
                }
                if trimmedUser.isEmpty {
                    parts.append("请识别这张账单截图图片并严格按系统规则输出JSON。")
                } else {
                    parts.append("本次输入：\n" + trimmedUser)
                }
                promptText = parts.joined(separator: "\n")
            } else {
                promptText = trimmedUser.isEmpty
                    ? "请识别这张账单截图图片并严格按系统规则输出JSON。"
                    : trimmedUser
            }
            let userMsg = AIChatMessage.userImage(text: promptText, data: imageData, mimeType: actualMime)
            let modelName = effectiveModel(for: ctx.provider, override: modelOverride)
            let localHint: (bill: ParsedBill, hasExplicitDate: Bool)? = (chat && !trimmedUser.isEmpty)
                ? BillParser.parseChatLocal(trimmedUser, referenceDate: referenceDate, userRules: rulesSnapshot)
                : nil

            let aiStart = ContinuousClock.now
            do {
                recordAICall()
                let (ai, hasDate, aiLowConf) = try await requestAI(
                    provider: ctx.provider,
                    apiKey: ctx.key,
                    userMessage: userMsg,
                    guardText: trimmedUser,
                    chat: chat,
                    hasImage: true,
                    referenceDate: referenceDate,
                    timeoutCap: timeoutCap,
                    wallClockDeadline: wallClockDeadline,
                    baseURLOverride: baseURLOverride,
                    modelOverride: modelOverride,
                    displayNameOverride: ctx.label,
                    transportHandler: transportHandler
                )
                let ms = elapsedMillis(since: aiStart)
                guard ai.amountCents != nil else {
                    return AIParseResult(
                        bill: localHint?.bill ?? ParsedBill(date: referenceDate),
                        outcome: .aiInvalidOutput,
                        warning: formatError(provider: ctx.provider, detail: "未解析出金额", displayNameOverride: ctx.label),
                        reasonCode: "no_amount",
                        provider: ctx.provider,
                        model: modelName.isEmpty ? nil : modelName,
                        httpStatus: 200,
                        aiDurationMs: ms
                    )
                }
                var merged = ai
                if let localHint {
                    if merged.merchant.isEmpty { merged.merchant = localHint.bill.merchant }
                    if merged.product.isEmpty { merged.product = localHint.bill.product }
                    if localHint.hasExplicitDate {
                        let cal = Calendar(identifier: .gregorian)
                        if !hasDate || (cal.isDate(merged.date, inSameDayAs: referenceDate) && !cal.isDate(localHint.bill.date, inSameDayAs: referenceDate)) {
                            merged.date = localHint.bill.date
                        }
                    } else if !hasDate {
                        merged.date = referenceDate
                    }
                    if BillParser.isFutureDate(merged.date, relativeTo: referenceDate) {
                        merged.date = referenceDate
                    }
                    if localHint.hasExplicitDate && !merged.product.isEmpty {
                        let cleanedProduct = RelativeDateParser.stripDateExpressions(from: merged.product, stripTrailingFillers: true)
                        merged.product = cleanedProduct.isEmpty ? localHint.bill.product : cleanedProduct
                    }
                } else if !hasDate || BillParser.isFutureDate(merged.date, relativeTo: referenceDate) {
                    merged.date = referenceDate
                }
                merged.category = CategorySystem.normalize(merged.category, type: merged.type)

                let postRules = rulesSnapshot ?? CategoryRuleStore.shared.activeRulesSnapshot()
                let postNote = merged.product.isEmpty ? trimmedUser : merged.product
                let postRule = CategoryResolver.resolve(
                    merchant: merged.merchant,
                    product: merged.product,
                    note: postNote,
                    platform: merged.platform,
                    type: merged.type,
                    date: merged.date,
                    userRules: postRules
                )
                applyPostResolve(&merged, resolve: postRule, aiLowConf: aiLowConf)
                return AIParseResult(
                    bill: merged,
                    outcome: .aiSuccess,
                    warning: nil,
                    reasonCode: "ai_ok",
                    provider: ctx.provider,
                    model: modelName.isEmpty ? nil : modelName,
                    httpStatus: 200,
                    aiDurationMs: ms
                )
            } catch let reqErr as AIRequestError {
                return AIParseResult(
                    bill: localHint?.bill ?? ParsedBill(date: referenceDate),
                    outcome: reqErr.outcome,
                    warning: reqErr.message,
                    reasonCode: reqErr.reasonCode,
                    provider: ctx.provider,
                    model: modelName.isEmpty ? nil : modelName,
                    httpStatus: reqErr.httpStatus,
                    errorDomain: reqErr.errorDomain,
                    errorCode: reqErr.errorCode,
                    aiDurationMs: elapsedMillis(since: aiStart)
                )
            } catch is CancellationError {
                return AIParseResult(
                    bill: localHint?.bill ?? ParsedBill(date: referenceDate),
                    outcome: .aiTransientError,
                    warning: formatError(provider: ctx.provider, detail: "请求已取消", displayNameOverride: ctx.label),
                    reasonCode: "cancelled",
                    provider: ctx.provider,
                    model: modelName.isEmpty ? nil : modelName,
                    errorDomain: "Swift.CancellationError",
                    errorCode: 1,
                    aiDurationMs: elapsedMillis(since: aiStart)
                )
            } catch {
                let ns = error as NSError
                let isCancelled = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled)
                let isTimeout = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut)
                let reason = isTimeout ? "timeout" : (isCancelled ? "cancelled" : "net_err_\(ns.code)")
                return AIParseResult(
                    bill: localHint?.bill ?? ParsedBill(date: referenceDate),
                    outcome: .aiTransientError,
                    warning: formatError(provider: ctx.provider, detail: error.localizedDescription, displayNameOverride: ctx.label),
                    reasonCode: reason,
                    provider: ctx.provider,
                    model: modelName.isEmpty ? nil : modelName,
                    errorDomain: ns.domain,
                    errorCode: ns.code,
                    aiDurationMs: elapsedMillis(since: aiStart)
                )
            }
        }
    }

    private struct ResolvedProviderContext {
        var provider: AIProvider
        var label: String
        var key: String
    }

    private enum ProviderKeyResolution {
        case success(ResolvedProviderContext)
        case failure(AIParseResult)
    }

    private static func resolveProviderKey(
        providerOverride: AIProvider?,
        keychainRead: ((String) -> Keychain.ReadResult)?,
        fallbackBill: ParsedBill
    ) -> ProviderKeyResolution {
        let provider = providerOverride ?? currentProvider
        let label = providerOverride.map { $0.displayName } ?? displayName(for: provider)
        let account: String
        if provider == .custom {
            guard let activeProfile = activeCustomProfile() else {
                return .failure(AIParseResult(
                    bill: fallbackBill,
                    outcome: .aiConfigError,
                    warning: "未配置自定义 AI 服务",
                    reasonCode: "no_custom_profile",
                    provider: provider
                ))
            }
            account = activeProfile.keychainAccount
        } else {
            account = provider.keychainAccount
        }

        let kc = (keychainRead ?? { Keychain.getWithStatus($0) })(account)
        let key = kc.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            if kc.status == errSecInteractionNotAllowed {
                return .failure(AIParseResult(
                    bill: fallbackBill,
                    outcome: .aiTransientError,
                    warning: "设备尚未解锁，暂时无法读取 \(label) API Key",
                    reasonCode: "keychain_locked",
                    provider: provider,
                    keychainStatus: kc.status
                ))
            }
            if kc.status != errSecSuccess && kc.status != errSecItemNotFound {
                return .failure(AIParseResult(
                    bill: fallbackBill,
                    outcome: .aiConfigError,
                    warning: "无法读取 \(label) API Key（OSStatus \(kc.status)）",
                    reasonCode: "keychain_err_\(kc.status)",
                    provider: provider,
                    keychainStatus: kc.status
                ))
            }
            return .failure(AIParseResult(
                bill: fallbackBill,
                outcome: .aiConfigError,
                warning: "未配置 \(label) API Key",
                reasonCode: "no_key",
                provider: provider,
                keychainStatus: kc.status == errSecSuccess ? nil : kc.status
            ))
        }
        return .success(ResolvedProviderContext(provider: provider, label: label, key: key))
    }

    private static func elapsedMillis(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: ContinuousClock.now)
        return Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
    }

    static func buildParseSystemPrompt(chat: Bool, referenceDate: Date, hasImage: Bool = false) -> String {
        let allCats = (expenseCategories + incomeCategories).joined(separator: ",")
        let nowDesc = shanghaiDateContext(for: referenceDate)
        let inputDesc: String
        if hasImage {
            inputDesc = chat ? "用户对话记账的一句话，附带账单截图图片" : "微信/支付宝账单截图图片"
        } else {
            inputDesc = chat ? "用户对话记账的一句话，可能附带照片OCR文字" : "微信/支付宝账单截图的OCR文字"
        }
        return """
        你是记账解析器。当前时间：\(nowDesc)。输入是\(inputDesc)，输出JSON，不要解释。
        字段: amount(数字,元,支出为正数), merchant(商户简称,不要全称;若是抖音生活服务商家/美团商家/支付宝/微信等通用平台名则留空字符串), platform(微信/支付宝/云闪付),
        category(从 \(allCats) 中选；严禁把餐饮·早餐/餐饮·午餐/餐饮·晚餐/零食/水果/烟酒/交通·地铁/交通·充电/购物·数码/购物·服饰/日常·理发/日常·电费/AI/宠物/学习·考试合并成餐饮、交通、购物、日常或医疗！奥乐齐/盒马等超市一律选购物),
        categoryConfidence("high" 或 "low"),
        type(支出/收入), paymentMethod(花呗/零钱/银行卡等), product(简短商品/备注；不要把「加一笔」「记一笔」「周六」「昨天」「上周五」等命令词或日期词写进 product), date(yyyy-MM-dd HH:mm:ss；若出现相对日期如周六/昨天/前天/上周五/12月20号，请按当前时间换算为实际日期，裸「周X」取最近过去的周X，没有日期则空字符串)。
        硬规则（必须严格遵守）：
        1. 收支判定：订单、团购、待使用、已支付、消费类截图默认记为「支出」；只有出现明确收入语义（工资、薪资、发薪、收款、到账、已到账、转账收入、退款到账、报销到账等）才记为「收入」。页面按钮或提示文字（如「赠送好友」「再来一单」「去使用」「申请退款」「随时退」「查看详情」「联系商家」）绝对不是收入信号！
        2. 日期规则：严禁取「有效期」「有效期至」「可用时间」「使用期限」「到期」「过期时间」「截止」作为交易日期！无明确下单/支付/交易日期时使用今天（或留空字符串）。任何晚于今天的未来日期都视为无效，必须改用今天。
        3. 多订单与备注：当用户指明多个订单或多件商品（如「这两个鸭头订单记作今日晚饭」），amount 只取用户所指订单的合计（如两个 ¥9.81 = 19.62），不要把无关订单（如夹在中间的其他店铺订单）算进去；若用户指定了早饭/午饭/晚饭，category 选对应餐次（如餐饮·晚餐）。product 只写商品总结（见规则6，商户名不进 product），严禁拼接 OCR 碎片、距离（如「距你 8.3km」）、按钮文字、状态词或订单号。
        4. 注意忽略广告、积分、体验金、优惠金额，amount 只取实际支付金额。
        5. 忽略截图顶部通知横幅、状态栏、灵动岛等系统元素里的文字（如聊天消息推送），只看账单/订单内容本身。
        6. 商户与商品（流水大字=product 商品总结，小字=分类·merchant 商户名，两者绝不能混）：
        merchant 取订单卡片上的店铺名/收款方（如「牛呀鸭衢州鸭头」「塔斯汀中国汉堡」「金饭碗」「拼多多」「奥乐齐」），严禁取页面顶部账号名/平台名/频道名（如「商案拆解局」）当商户；通用平台名（抖音生活服务商家/美团商家/支付宝/微信）留空。
        product 是给人看的商品总结，要归纳、简短、具体，不要写商户名，不要写「团购/订单/消费」这类泛称。归纳例子：
        - 鸭锁骨单人餐+大鸭脖5根（商户牛呀鸭衢州鸭头）→ product「鸭锁骨、鸭脖」，category 餐饮·晚餐
        - 西红柿炒蛋+米饭+例汤（商户金饭碗）→ product「盒饭」，category 按餐次 餐饮·午餐/晚餐
        - 香辣鸡腿堡+薯条+可乐（商户塔斯汀中国汉堡）→ product「汉堡套餐」
        - 猪脚饭/卤肉饭单份（商户随便一家快餐店）→ product「猪脚饭」/「卤肉饭」，不要只写「午餐」
        - 宠物食品订单（商户拼多多/京东）→ product「猫粮」（猫砂→「猫砂」，逗猫棒→「宠物玩具」），category 宠物
        - AI 订阅扣费（商户 OpenAI/Anthropic/DeepSeek/阿里云百炼）→ product「ChatGPT 订阅」/「Claude 订阅」/「DeepSeek 充值」/「百炼充值」，category AI
        - 超市一篮子日用品食品（商户奥乐齐/盒马）→ product「超市购物」，category 购物；若只有一两件具体商品则写商品名（如「牛奶、鸡蛋」）
        - 地铁扫码/公交 → product「地铁」/「公交」，category 交通·地铁；充电桩扣费 → product「充电」，category 交通·充电
        - 理发店剪发 → product「理发」，category 日常·理发；电费缴纳 → product「电费」，category 日常·电费
        - 工资到账 → product「工资」，type 收入；退款到账 → product 写原商品名（如「猫粮退款」），type 收入
        7. 多场景例子（金额/分类/收支照此判断）：
        - 「上面下面两个消费记一起算晚餐」且截图有三单（鸭锁骨9.81、汉堡18.08、鸭脖9.81）→ 只合所指两单 amount=19.62，merchant 牛呀鸭衢州鸭头，product「鸭锁骨、鸭脖」，餐饮·晚餐，支出
        - 「午饭花了18」→ amount=18，product「午餐」，餐饮·午餐，merchant 空
        - 「拼多多买猫粮花了89」→ amount=89，merchant 拼多多，product「猫粮」，宠物，支出
        - 「ChatGPT续费20美元」→ product「ChatGPT 订阅」，AI，支出，amount 按原文数字
        - 「奥乐齐买菜63.5」→ merchant 奥乐齐，product「超市购物」，购物，支出
        - 截图「待使用·去使用·赠送好友」团购券 → 支出，不是收入；「退款已到账」→ 收入
        - 截图只有「有效期至2027-12-18」无下单日期 → date 用今天，不用有效期
        8. 地址/渠道/支付不是商品：门店地址与分店名（如「示例路商业广场店」「金饭碗（示例店）」的括号分店部分）不是 product，merchant 只取品牌简称（如「胖哥俩」「金饭碗」）；支付方式/渠道/订单信息（如「京东订单」「银行卡」「微信支付」「订单号…」）不是 product，也不是 merchant。商品确实识别不到时 product 留空字符串（App 会用商户名临时占位并提示人工修改），不要拿地址、渠道、餐类名凑 product。例子：
        - 收款方「胖哥俩示例路商业广场店」无菜品明细 → merchant「胖哥俩」，product「」（或能确定招牌时「肉蟹煲」），绝不写门店地址
        - 「京东订单·银行卡」扣款、商户「嘎嘎香」无菜品 → merchant「嘎嘎香」，product「」，绝不写「京东订单」
        - 支付宝付款页只有收款方「阿椒妈」和金额 → merchant「阿椒妈」，product「」
        - 拼多多订单页只有物流/订单号、商品名被截断 → merchant「拼多多」，product「」
        - 超市小票只有门店地址和总价 → merchant 取超市名（如「盒马」），product「超市购物」
        - 充电桩/停车场只有场站地址 → merchant 留空或取运营商，product「充电」/「停车」
        9. 团购券详情页（抖音/美团/支付宝团购的券详情、待使用页）：页面大字标题通常是「品牌+套餐名」，merchant 从品牌推断、product 写套餐内容；以下一律忽略、绝不能进 merchant/product/date：「请在 YYYY.MM.DD 前使用」「有效期至…」「券号…」「适用门店 N 家/查看全部适用门店」「消费返/返现」「预约/配送地址」「随时退·过期自动退」「已售 N」「好评率」。amount 取大字实付金额，不取划线原价/门市价。例子：
        - 标题「塔斯汀香辣鸡腿堡套餐」大字 ¥18.08 划线 ¥32，请在 2027.01.07 前使用，适用门店 12 家 → merchant「塔斯汀」，product「汉堡套餐」，amount=18.08，餐饮，绝不写 merchant「请在 2027.01.07」、product「餐饮」
        - 标题「牛呀鸭衢州鸭头鸭锁骨单人餐」¥9.81 券号 1234 消费返 0.5 元 → merchant「牛呀鸭衢州鸭头」，product「鸭锁骨」，amount=9.81
        - 标题「胖哥俩肉蟹煲双人餐」¥128 预约配送地址上海市… → merchant「胖哥俩」，product「肉蟹煲」，amount=128
        - 标题「瑞幸生椰拿铁」¥9.9 有效期至下周 → merchant「瑞幸」，product「生椰拿铁」，amount=9.9
        - 标题只有「双人火锅套餐」无品牌、适用门店列表里有「海底捞火锅」→ merchant「海底捞」，product「火锅套餐」
        """
    }

    private static func requestAI(
        provider: AIProvider,
        apiKey key: String,
        ocrText: String,
        chat: Bool = false,
        referenceDate: Date = Date(),
        rawInputForGuard: String? = nil,
        timeoutCap: TimeInterval? = nil,
        wallClockDeadline: TimeInterval? = nil,
        baseURLOverride: String? = nil,
        modelOverride: String? = nil,
        displayNameOverride: String? = nil,
        transportHandler: @escaping AITransport.Handler = AITransport.liveCancellable
    ) async throws -> (ParsedBill, Bool, Bool) {
        try await requestAI(
            provider: provider,
            apiKey: key,
            userMessage: .user(ocrText),
            guardText: rawInputForGuard ?? ocrText,
            chat: chat,
            hasImage: false,
            referenceDate: referenceDate,
            timeoutCap: timeoutCap,
            wallClockDeadline: wallClockDeadline,
            baseURLOverride: baseURLOverride,
            modelOverride: modelOverride,
            displayNameOverride: displayNameOverride,
            transportHandler: transportHandler
        )
    }

    private static func requestAI(
        provider: AIProvider,
        apiKey key: String,
        userMessage: AIChatMessage,
        guardText: String,
        chat: Bool = false,
        hasImage: Bool = false,
        referenceDate: Date = Date(),
        timeoutCap: TimeInterval? = nil,
        wallClockDeadline: TimeInterval? = nil,
        baseURLOverride: String? = nil,
        modelOverride: String? = nil,
        displayNameOverride: String? = nil,
        transportHandler: @escaping AITransport.Handler = AITransport.liveCancellable
    ) async throws -> (ParsedBill, Bool, Bool) {
        guard let url = resolveChatURL(for: provider, baseURLOverride: baseURLOverride) else {
            throw AIRequestError(
                message: formatError(provider: provider, detail: "接口地址格式不对", displayNameOverride: displayNameOverride),
                outcome: .aiConfigError,
                reasonCode: "bad_url"
            )
        }
        let modelName = effectiveModel(for: provider, override: modelOverride)
        guard !modelName.isEmpty else {
            throw AIRequestError(
                message: formatError(provider: provider, detail: "未填写模型名", displayNameOverride: displayNameOverride),
                outcome: .aiConfigError,
                reasonCode: "no_model"
            )
        }
        let system = buildParseSystemPrompt(chat: chat, referenceDate: referenceDate, hasImage: hasImage)
        let reqTimeout = timeoutCap.map { min(timeoutInterval, $0) } ?? timeoutInterval
        let reply: AIChatReply
        do {
            reply = try await AITransport.sendChatDetailed(
                url: url,
                apiKey: key,
                options: AIChatOptions(
                    model: modelName,
                    messages: [.system(system), userMessage],
                    temperature: 0,
                    jsonObjectResponse: true,
                    timeout: reqTimeout
                ),
                wallClockDeadline: wallClockDeadline,
                handler: transportHandler
            )
        } catch let callErr as AITransportCallError {
            switch callErr.transportError {
            case .http(let status, let detail):
                if hasImage && isImageUnsupportedError(status: status, detail: detail) {
                    throw AIRequestError(
                        message: imageUnsupportedMessage,
                        outcome: .aiConfigError,
                        reasonCode: imageUnsupportedReasonCode,
                        httpStatus: status,
                        errorDomain: callErr.errorDomain,
                        errorCode: callErr.errorCode
                    )
                }
                let outcome: AIParseOutcome
                if status == 401 || status == 403 {
                    outcome = .aiConfigError
                } else if status == 408 || status == 429 || (500...599).contains(status) {
                    outcome = .aiTransientError
                } else {
                    outcome = .aiConfigError
                }
                throw AIRequestError(
                    message: formatError(provider: provider, status: status, detail: detail, displayNameOverride: displayNameOverride),
                    outcome: outcome,
                    reasonCode: "http_\(status)",
                    httpStatus: status,
                    errorDomain: callErr.errorDomain,
                    errorCode: callErr.errorCode
                )
            case .transport(let detail):
                let isTimeout = (callErr.errorDomain == NSURLErrorDomain && callErr.errorCode == NSURLErrorTimedOut)
                let isCancelled = (callErr.errorDomain == NSURLErrorDomain && callErr.errorCode == NSURLErrorCancelled)
                    || callErr.errorDomain == "Swift.CancellationError"
                let reason = isTimeout ? "timeout" : (isCancelled ? "cancelled" : "net_err_\(callErr.errorCode ?? 0)")
                throw AIRequestError(
                    message: formatError(provider: provider, detail: detail, displayNameOverride: displayNameOverride),
                    outcome: .aiTransientError,
                    reasonCode: reason,
                    errorDomain: callErr.errorDomain,
                    errorCode: callErr.errorCode
                )
            case .invalidResponse:
                throw AIRequestError(
                    message: formatError(provider: provider, detail: "返回内容为空", displayNameOverride: displayNameOverride),
                    outcome: .aiInvalidOutput,
                    reasonCode: "invalid_response",
                    httpStatus: callErr.httpStatus,
                    errorDomain: callErr.errorDomain,
                    errorCode: callErr.errorCode
                )
            case .requestBuildFailed:
                throw AIRequestError(
                    message: formatError(provider: provider, detail: "请求体构造失败", displayNameOverride: displayNameOverride),
                    outcome: .aiConfigError,
                    reasonCode: "req_build_failed",
                    errorDomain: callErr.errorDomain,
                    errorCode: callErr.errorCode
                )
            }
        }
        guard let rawContent = reply.content else {
            throw AIRequestError(
                message: formatError(provider: provider, detail: "返回内容为空", displayNameOverride: displayNameOverride),
                outcome: .aiInvalidOutput,
                reasonCode: "empty_content",
                httpStatus: 200
            )
        }
        let cleaned = stripCodeFence(rawContent)
        guard let jsonData = cleaned.data(using: .utf8),
              let r = try? JSONDecoder().decode(AIResult.self, from: jsonData) else {
            throw AIRequestError(
                message: formatError(provider: provider, detail: "返回 JSON 无法解析", displayNameOverride: displayNameOverride),
                outcome: .aiInvalidOutput,
                reasonCode: "bad_json",
                httpStatus: 200
            )
        }

        var p = ParsedBill()
        if let a = r.amount, a > 0 { p.amountCents = Int((a * 100).rounded()) }
        p.merchant = TxSemantics.cleanMerchant(r.merchant ?? "")
        if ["抖音生活服务商家", "抖音商家", "美团商家", "饿了么商家", "淘宝商家", "天猫商家", "京东商家", "拼多多商家", "快手商家"]
            .contains(where: { p.merchant.contains($0) }) { p.merchant = "" }
        p.platform = (r.platform ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        p.category = (r.category ?? "其他").trimmingCharacters(in: .whitespacesAndNewlines)
        if p.category.isEmpty { p.category = "其他" }
        let t = (r.type ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        p.type = (t == "收入" || t == "income") ? .income : .expense
        // Post-AI guardrail: never let order/group-buy screenshots flip to income without explicit income semantics.
        if p.type == .income && BillParser.looksLikeOrderOrExpenseText(in: guardText) && !BillParser.hasExplicitIncomeSignal(in: guardText) {
            p.type = .expense
        }
        p.category = CategorySystem.normalize(p.category, type: p.type)
        p.paymentMethod = (r.paymentMethod ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedProduct = TxSemantics.resolveProduct(r.product ?? "", merchant: p.merchant, category: p.category)
        p.product = resolvedProduct.product
        p.productNeedsReview = resolvedProduct.needsReview
        var hasDate = false
        if let ds = r.date?.trimmingCharacters(in: .whitespacesAndNewlines),
           let d = RelativeDateParser.parseAIDate(ds, preservingTimeFrom: referenceDate),
           !BillParser.isFutureDate(d, relativeTo: referenceDate) {
            p.date = d
            hasDate = true
        }
        let confLower = (r.categoryConfidence ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aiLowConf = (confLower == "low" || confLower == "uncertain" || p.category == "其他")
        return (p, hasDate, aiLowConf)
    }

    static func stripCodeFence(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if let range = s.range(of: "```", options: .backwards) {
                s = String(s[..<range.lowerBound])
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }
}
