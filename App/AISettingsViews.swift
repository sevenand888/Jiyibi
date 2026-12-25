import SwiftUI
import UIKit

// MARK: - AI Provider Settings (Selected-Only Config + Named Custom Profiles + ASR Config + Timeout)

struct ModelPickerRequest: Identifiable {
    let id = UUID()
    let provider: AIProvider
    let customProfileID: UUID?
    let displayName: String
    let purpose: AIModelCatalogPurpose
    let models: [String]
    let currentModel: String
}

/// Single modal presenter hosted outside `Form`/`Group` (at `AISettingsSubpage` root)
/// so SwiftUI never duplicates `.sheet` or `.confirmationDialog` across `Form` sections.
@MainActor
final class AISettingsModalPresenter: ObservableObject {
    struct ModelPickerSession: Identifiable {
        let id = UUID()
        let request: ModelPickerRequest
        let onSelect: (String) -> Void
    }

    struct AddCustomSession: Identifiable {
        let id = UUID()
        let onSave: (String, String, String, String) -> Void
    }

    struct DeleteProfileSession: Identifiable {
        let id = UUID()
        let profileName: String
        let isCurrentlyActive: Bool
        let onConfirm: () -> Void
    }

    @Published var modelPicker: ModelPickerSession? = nil
    @Published var addCustom: AddCustomSession? = nil
    @Published var deleteProfile: DeleteProfileSession? = nil
}

struct AISettingsModalAnchor: ViewModifier {
    @ObservedObject var modals: AISettingsModalPresenter

    func body(content: Content) -> some View {
        content
            .sheet(item: $modals.modelPicker) { session in
                AIModelPickerSheet(request: session.request, onSelect: session.onSelect)
            }
            .sheet(item: $modals.addCustom) { session in
                AddCustomProfileSheet(onSave: session.onSave)
            }
            .confirmationDialog(
                "删除自定义配置「\(modals.deleteProfile?.profileName ?? "")」？",
                isPresented: Binding(
                    get: { modals.deleteProfile != nil },
                    set: { if !$0 { modals.deleteProfile = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除配置与 Key", role: .destructive) {
                    let confirm = modals.deleteProfile?.onConfirm
                    modals.deleteProfile = nil
                    confirm?()
                }
                Button("取消", role: .cancel) {
                    modals.deleteProfile = nil
                }
            } message: {
                if modals.deleteProfile?.isCurrentlyActive == true {
                    Text("删除后将移除该配置的接口地址、模型和钥匙串 Key，并自动切换回通义千问。")
                } else {
                    Text("删除后将移除该配置的接口地址、模型和钥匙串 Key。")
                }
            }
    }
}

private let builtInAIProviders: [AIProvider] = [.deepseek, .qwen]

struct AISettingsSection: View {
    let showToast: (String, Bool) -> Void
    let modals: AISettingsModalPresenter
    var onFocusField: ((String) -> Void)? = nil

    @ObservedObject private var asrStatus = ASRStatusStore.shared

    // Chat provider & custom profile state
    @State private var selectedProvider: AIProvider = .deepseek
    @State private var customProfiles: [CustomAIProfile] = []
    @State private var activeCustomProfileID: UUID? = nil

    // Built-in provider config state (DeepSeek / Qwen)
    @State private var baseURLs: [AIProvider: String] = [:]
    @State private var models: [AIProvider: String] = [:]
    @State private var keyTexts: [AIProvider: String] = [:]
    @State private var savedHasKey: [AIProvider: Bool] = [:]
    @State private var testingProviders: Set<AIProvider> = []
    @State private var testResults: [AIProvider: AITestResult] = [:]
    @State private var fetchedChatModels: [AIProvider: [String]] = [:]
    @State private var fetchingChatProviders: Set<AIProvider> = []
    @State private var chatFetchErrors: [AIProvider: String] = [:]

    // Custom profile state (isolated by profile UUID)
    @State private var customKeyTexts: [UUID: String] = [:]
    @State private var customSavedHasKey: [UUID: Bool] = [:]
    @State private var testingCustomProfileIDs: Set<UUID> = []
    @State private var customTestResults: [UUID: AITestResult] = [:]
    @State private var fetchedCustomChatModels: [UUID: [String]] = [:]
    @State private var fetchingCustomChatProfileIDs: Set<UUID> = []
    @State private var customChatFetchErrors: [UUID: String] = [:]

    // ASR state
    @State private var selectedASRProvider: ASRProvider = .qwen
    @State private var qwenASRModelText: String = AIParser.defaultQwenASRModel
    @State private var customASRValidation = CustomASRValidationGate()
    @State private var customASRSavedHasKey: Bool = false
    @State private var fetchedASRModels: [String] = []
    @State private var fetchingASR = false
    @State private var asrFetchError: String? = nil
    @State private var fetchedCustomASRModels: [String] = []
    @State private var fetchingCustomASR = false
    @State private var customASRFetchError: String? = nil
    @State private var testingASRProviders: Set<AIProvider> = []
    @State private var asrTestResults: [AIProvider: AITestResult] = [:]

    // Timeout state (default 600s, range 30...1800s)
    @State private var timeoutSeconds: Int = AIParser.defaultTimeoutSeconds
    @State private var shortcutTimeoutSeconds: Int = AIParser.defaultShortcutTimeoutSeconds

    // Load-once guard: Form lazily mounts multiple Sections inside Group, so onAppear fires per Section.
    @State private var didLoadSettings = false

    private enum CustomASRField: String, Hashable { case baseURL, model, apiKey }
    @FocusState private var asrModelFocused: Bool
    @FocusState private var customASRFieldFocused: CustomASRField?

    private var activeCustomProfile: CustomAIProfile? {
        guard let activeCustomProfileID else { return customProfiles.first }
        return customProfiles.first(where: { $0.id == activeCustomProfileID }) ?? customProfiles.first
    }

    private var customASRBaseURLText: String {
        get { customASRValidation.draft.baseURL }
        nonmutating set {
            var draft = customASRValidation.draft
            draft.baseURL = newValue
            customASRValidation.edit(draft)
        }
    }
    private var customASRModelText: String {
        get { customASRValidation.draft.model }
        nonmutating set {
            var draft = customASRValidation.draft
            draft.model = newValue
            customASRValidation.edit(draft)
        }
    }
    private var customASRKeyText: String {
        get { customASRValidation.draft.apiKey }
        nonmutating set {
            var draft = customASRValidation.draft
            draft.apiKey = newValue
            customASRValidation.edit(draft)
        }
    }
    private var customASRProtocol: CustomASRProtocol {
        get { customASRValidation.draft.protocolKind }
        nonmutating set {
            var draft = customASRValidation.draft
            draft.protocolKind = newValue
            customASRValidation.edit(draft)
        }
    }

    private var isCustomASRConfigured: Bool {
        customASRValidation.saved?.isConfigured == true
    }

    private var customASRModelDisplay: String {
        let trimmed = customASRModelText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未填模型" : trimmed
    }

    private var customASRMissingParts: [String] {
        var missing: [String] = []
        let trimmedURL = customASRBaseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.isEmpty {
            missing.append("接口地址")
        } else if AIParser.resolveCustomASRURL(baseURLOverride: trimmedURL, protocolKind: customASRProtocol) == nil {
            missing.append("有效接口地址")
        }
        if customASRModelText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            missing.append("转写模型")
        }
        if customASRKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            missing.append("API Key")
        }
        return missing
    }

    private var resolvedASRProvider: AIProvider? {
        if selectedASRProvider == .followAI && selectedProvider == .custom { return .custom }
        return AIParser.effectiveASRProvider(
            asrChoice: selectedASRProvider,
            chatProvider: selectedProvider,
            isCustomASRConfigured: isCustomASRConfigured
        )
    }

    private var effectiveQwenASRModelDisplay: String {
        let trimmed = qwenASRModelText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AIParser.defaultQwenASRModel : trimmed
    }

    var body: some View {
        Group {
            providerSection
            asrSection
            timeoutSection
        }
        .onAppear {
            loadAllSettings()
        }
        .onChange(of: asrConfigurationSnapshot) { _, _ in
            if !asrTestResults.isEmpty {
                asrTestResults.removeAll()
            }
        }
        .onChange(of: customASRBaseURLText) { _, _ in
            if !fetchedCustomASRModels.isEmpty {
                fetchedCustomASRModels = []
            }
            if customASRFetchError != nil {
                customASRFetchError = nil
            }
        }
        .onChange(of: customASRProtocol) { _, _ in
            if !fetchedCustomASRModels.isEmpty {
                fetchedCustomASRModels = []
            }
            if customASRFetchError != nil {
                customASRFetchError = nil
            }
        }
        .onChange(of: asrModelFocused) { _, focused in
            if focused {
                onFocusField?("asr-qwen-model")
            }
        }
        .onChange(of: customASRFieldFocused) { _, field in
            if let field {
                onFocusField?("asr-custom-\(field.rawValue)")
            }
        }
    }

    private func presentModelPicker(_ request: ModelPickerRequest) {
        modals.modelPicker = .init(request: request) { chosenID in
            if request.purpose == .asr && request.provider == .custom {
                customASRModelText = chosenID
                showToast("已选择模型，请测试后保存启用", true)
            } else if request.purpose == .asr {
                qwenASRModelText = chosenID
                AIParser.qwenASRModel = chosenID
                showToast("已选择千问转写模型：\(chosenID)", true)
            } else if let profileID = request.customProfileID,
                      let idx = customProfiles.firstIndex(where: { $0.id == profileID }) {
                customProfiles[idx].model = chosenID
                AIParser.updateCustomProfile(customProfiles[idx])
                showToast("已选择 \(customProfiles[idx].displayName) 模型：\(chosenID)", true)
            } else {
                models[request.provider] = chosenID
                AIParser.setModel(chosenID, for: request.provider, markManual: true)
                showToast("已选择 \(request.provider.displayName) 模型：\(chosenID)", true)
            }
        }
    }

    private func presentAddCustomProfile() {
        modals.addCustom = .init { name, baseURL, model, apiKey in
            let result = AIParser.addCustomProfile(
                name: name,
                baseURL: baseURL,
                model: model,
                apiKey: apiKey,
                selectImmediately: true
            )
            let p = result.profile
            customProfiles.append(p)
            activeCustomProfileID = p.id
            selectedProvider = .custom
            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            customKeyTexts[p.id] = trimmedKey
            customSavedHasKey[p.id] = !trimmedKey.isEmpty && result.keySaved
            if !trimmedKey.isEmpty && !result.keySaved {
                showToast("已创建「\(p.displayName)」，但 Key 写入钥匙串失败，请重新保存", false)
            } else {
                showToast("已添加并切换至「\(p.displayName)」", true)
            }
        }
    }

    private func presentDeleteProfile(_ profile: CustomAIProfile) {
        let isActive = selectedProvider == .custom && activeCustomProfile?.id == profile.id
        modals.deleteProfile = .init(
            profileName: profile.displayName,
            isCurrentlyActive: isActive,
            onConfirm: { deleteCustomProfile(profile) }
        )
    }

    // MARK: - Section 1: Chat Provider Selector + Selected-Only Config

    private var providerSection: some View {
        Section("当前服务商") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(builtInAIProviders) { provider in
                    builtInProviderChoiceRow(provider)
                }
                ForEach(customProfiles) { profile in
                    customProfileChoiceRow(profile)
                }
                addCustomProfileButton
            }
            .padding(.vertical, 2)

            selectedProviderConfigView
        }
    }

    @ViewBuilder
    private var selectedProviderConfigView: some View {
        switch selectedProvider {
        case .deepseek, .qwen:
            let provider = selectedProvider
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("\(provider.pickerTitle) 配置")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text((savedHasKey[provider] ?? false) ? "已配 Key" : "未配 Key")
                        .font(.caption2)
                        .foregroundStyle((savedHasKey[provider] ?? false) ? Color.green : Color.secondary)
                }
                AIProviderConfigFields(
                    provider: provider,
                    baseURL: Binding(
                        get: { baseURLs[provider] ?? provider.defaultBaseURL },
                        set: { newValue in
                            baseURLs[provider] = newValue
                            AIParser.setBaseURL(newValue, for: provider)
                        }
                    ),
                    model: Binding(
                        get: { models[provider] ?? provider.defaultModel },
                        set: { newValue in
                            models[provider] = newValue
                            AIParser.setModel(newValue, for: provider, markManual: true)
                        }
                    ),
                    apiKeyText: Binding(
                        get: { keyTexts[provider] ?? "" },
                        set: { keyTexts[provider] = $0 }
                    ),
                    isTesting: testingProviders.contains(provider),
                    testResult: testResults[provider],
                    fetchedChatModelCount: (fetchedChatModels[provider] ?? []).count,
                    isFetchingChatModels: fetchingChatProviders.contains(provider),
                    chatFetchError: chatFetchErrors[provider],
                    onSaveKey: { saveKey(for: provider) },
                    onTestConnection: { testConnection(for: provider) },
                    onFetchChatModels: { fetchModels(for: provider, purpose: .chat) },
                    onOpenFetchedChatModels: { openFetchedModels(for: provider, purpose: .chat) },
                    onFocusField: onFocusField
                )
            }
            .padding(.top, 4)

        case .custom:
            if let profile = activeCustomProfile {
                CustomProfileConfigFields(
                    profile: profile,
                    name: customProfileBinding(profileID: profile.id, keyPath: \.name),
                    baseURL: customProfileBinding(profileID: profile.id, keyPath: \.baseURL),
                    model: customProfileBinding(profileID: profile.id, keyPath: \.model),
                    apiKeyText: Binding(
                        get: { customKeyTexts[profile.id] ?? "" },
                        set: { customKeyTexts[profile.id] = $0 }
                    ),
                    hasSavedKey: customSavedHasKey[profile.id] ?? false,
                    isTesting: testingCustomProfileIDs.contains(profile.id),
                    testResult: customTestResults[profile.id],
                    fetchedChatModelCount: (fetchedCustomChatModels[profile.id] ?? []).count,
                    isFetchingChatModels: fetchingCustomChatProfileIDs.contains(profile.id),
                    chatFetchError: customChatFetchErrors[profile.id],
                    onSaveKey: { saveKey(forCustomProfileID: profile.id) },
                    onTestConnection: { testConnection(forCustomProfileID: profile.id) },
                    onFetchChatModels: { fetchCustomChatModels(for: profile.id) },
                    onOpenFetchedChatModels: { openFetchedCustomChatModels(for: profile.id) },
                    onRequestDelete: { presentDeleteProfile(profile) },
                    onFocusField: onFocusField
                )
                .id(profile.id)
                .padding(.top, 4)
            } else {
                Text("暂无自定义配置，点上方「添加自定义配置」创建。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Section 2: Voice Transcription (ASR) Selector + Selected-Only Config

    private var asrSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("选择转写服务")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(asrStatusDisplay.text)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(asrStatusDisplay.color)
                }
                ForEach(ASRProvider.allCases) { option in
                    asrProviderChoiceRow(option)
                }
                Text("千问 0.79 元/小时 · DeepSeek 0.78 元/小时")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
            .padding(.vertical, 2)

            if AIModeStore.current != .saver {
                asrWarningBanner
            }
            selectedASRConfigView
        } header: {
            Text("语音转写")
        }
    }

    @ViewBuilder
    private var selectedASRConfigView: some View {
        switch resolvedASRProvider {
        case .qwen:
            qwenASRConfigView(isFollowing: selectedASRProvider == .followAI)
        case .deepseek:
            deepSeekASRConfigView(isFollowing: selectedASRProvider == .followAI)
        case .custom:
            customASRConfigView(isFollowing: selectedASRProvider == .followAI)
        case nil:
            EmptyView()
        }
    }

    private func qwenASRConfigView(isFollowing: Bool) -> some View {
        let hasKey = savedHasKey[.qwen] ?? false
        let isTesting = testingASRProviders.contains(.qwen)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(isFollowing ? "跟随千问 · 转写配置" : "千问转写配置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(hasKey ? "已存 Key" : "未存 Key")
                    .font(.caption2)
                    .foregroundStyle(hasKey ? Color.green : Color.orange)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("转写模型（ASR）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("默认 \(AIParser.defaultQwenASRModel)（可手填）", text: Binding(
                    get: { qwenASRModelText },
                    set: { newValue in
                        qwenASRModelText = newValue
                        AIParser.qwenASRModel = newValue
                    }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($asrModelFocused)
                .id("asr-qwen-model")
            }

            modelFetchRow(
                title: "拉取转写模型列表",
                isFetching: fetchingASR,
                cachedCount: fetchedASRModels.count,
                errorMessage: asrFetchError,
                onFetch: { fetchModels(for: .qwen, purpose: .asr) },
                onOpenCached: { openFetchedModels(for: .qwen, purpose: .asr) }
            )

            asrTestControls(provider: .qwen, isTesting: isTesting, hasSavedKey: hasKey)
        }
        .padding(.vertical, 4)
    }

    private func deepSeekASRConfigView(isFollowing: Bool) -> some View {
        let hasKey = savedHasKey[.deepseek] ?? false
        let isTesting = testingASRProviders.contains(.deepseek)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(isFollowing ? "跟随 DeepSeek · 转写配置" : "DeepSeek 转写配置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(hasKey ? "已存 Key" : "未存 Key")
                    .font(.caption2)
                    .foregroundStyle(hasKey ? Color.green : Color.orange)
            }

            Text("DeepSeek 转写接口固定，无模型可选")
                .font(.caption)
                .foregroundStyle(.secondary)

            asrTestControls(provider: .deepseek, isTesting: isTesting, hasSavedKey: hasKey)
        }
        .padding(.vertical, 4)
    }

    private func customASRConfigView(isFollowing: Bool) -> some View {
        let isTesting = testingASRProviders.contains(.custom)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(isFollowing ? "跟随自定义 · 转写配置" : "自定义转写配置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(customASRSavedHasKey ? "已存 Key" : "未存 Key")
                    .font(.caption2)
                    .foregroundStyle(customASRSavedHasKey ? Color.green : Color.orange)
            }

            let recommendedProtocol = CustomASRProtocol.recommended(forModel: customASRModelText)
            VStack(alignment: .leading, spacing: 6) {
                Text("转写协议")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(CustomASRProtocol.allCases) { kind in
                    asrProtocolChoiceRow(kind, recommended: recommendedProtocol?.protocolKind)
                }
                if let rec = recommendedProtocol, rec.protocolKind != customASRProtocol {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "lightbulb")
                            .font(.caption2)
                        Text("模型名含「\(rec.keyword)」，建议选择「\(rec.protocolKind.title)」（仅提示，不会自动修改你的选择）")
                            .font(.caption2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("接口地址（baseURL）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    "",
                    text: Binding(
                        get: { customASRBaseURLText },
                        set: { newValue in
                            customASRBaseURLText = newValue
                        }
                    ),
                    prompt: Text(verbatim: "https://你的接口地址/v1")
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($customASRFieldFocused, equals: .baseURL)
                .id("asr-custom-baseURL")

                Text(customASRProtocol == .multipart
                     ? "支持填写 https://host、https://host/v1 或完整 /audio/transcriptions 地址。"
                     : "支持填写 https://host、https://host/v1 或完整 /chat/completions 地址。所选模型需支持音频输入。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("转写模型（ASR）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("如：whisper-1、gpt-4o-transcribe", text: Binding(
                    get: { customASRModelText },
                    set: { newValue in
                        customASRModelText = newValue
                    }
                ))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($customASRFieldFocused, equals: .model)
                .id("asr-custom-model")

                modelFetchRow(
                    title: "拉取转写模型列表",
                    isFetching: fetchingCustomASR,
                    cachedCount: fetchedCustomASRModels.count,
                    errorMessage: customASRFetchError,
                    onFetch: { fetchCustomASRModels() },
                    onOpenCached: { openFetchedCustomASRModels() }
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("自定义转写 API Key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("API Key（存钥匙串）", text: Binding(get: { customASRKeyText }, set: { customASRKeyText = $0 }))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($customASRFieldFocused, equals: .apiKey)
                    .id("asr-custom-apiKey")
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Button("保存并启用", action: saveCustomASRConfiguration)
                        .appGlassProminentButton()
                        .controlSize(.small)
                        .disabled(!customASRValidation.canSave || isTesting)

                    Button {
                        testCustomASRConnection()
                    } label: {
                        HStack(spacing: 5) {
                            if isTesting {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "waveform")
                            }
                            Text(isTesting ? "测试中…" : "测试转写")
                        }
                    }
                    .appGlassButton()
                    .controlSize(.small)
                    .disabled(isTesting)

                    Spacer()
                }

                Text("发送内置中文测试音频（约 5 秒），验证是否真能转出文字；不录音、不弹麦克风权限。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Text("修改接口、模型、协议或 Key 后，测试成功才能保存并启用。保存前继续使用已保存配置。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if let result = asrTestResults[.custom] {
                    asrTestResultView(result)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func asrTestControls(provider: AIProvider, isTesting: Bool, hasSavedKey: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button {
                    testASRConnection(for: provider)
                } label: {
                    HStack(spacing: 5) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "waveform")
                        }
                        Text(isTesting ? "测试中…" : "测试转写")
                    }
                }
                .appGlassButton()
                .controlSize(.small)
                .disabled(isTesting)

                Spacer()
            }

            Text("发送内置中文测试音频（约 5 秒），验证是否真能转出文字；不录音、不弹麦克风权限。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if !hasSavedKey && selectedProvider != provider {
                Text("尚未保存 \(provider.displayName) Key；切到上方「\(provider.pickerTitle)」填写保存后再测。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if let result = asrTestResults[provider] {
                asrTestResultView(result)
            }
        }
    }

    // MARK: - Section 3: Unified Request Timeout Setting

    private var timeoutSection: some View {
        Section("请求超时") {
            Picker("超时时间", selection: Binding(
                get: { timeoutSeconds },
                set: { newValue in
                    let clamped = AIParser.clampTimeoutSeconds(newValue)
                    timeoutSeconds = clamped
                    AIParser.writeTimeoutSeconds(clamped)
                }
            )) {
                ForEach(AIParser.timeoutPresets, id: \.self) { seconds in
                    let suffix = seconds == AIParser.defaultTimeoutSeconds ? "（默认）" : ""
                    Text("\(AIParser.formatTimeoutLabel(seconds))\(suffix)").tag(seconds)
                }
                if !AIParser.timeoutPresets.contains(timeoutSeconds) {
                    Text("\(AIParser.formatTimeoutLabel(timeoutSeconds))（自定义）").tag(timeoutSeconds)
                }
            }

            Stepper(
                value: Binding(
                    get: { timeoutSeconds },
                    set: { newValue in
                        let clamped = AIParser.clampTimeoutSeconds(newValue)
                        timeoutSeconds = clamped
                        AIParser.writeTimeoutSeconds(clamped)
                    }
                ),
                in: AIParser.minTimeoutSeconds...AIParser.maxTimeoutSeconds,
                step: 30
            ) {
                HStack {
                    Text("微调")
                    Spacer()
                    Text("\(timeoutSeconds) 秒")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Text("范围 30–1800 秒，默认 600 秒（10 分钟）。解析、纠错、日记、转写、拉取模型与连接测试统一使用。")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Stepper(
                value: Binding(
                    get: { shortcutTimeoutSeconds },
                    set: { newValue in
                        let clamped = AIParser.clampShortcutTimeoutSeconds(newValue)
                        shortcutTimeoutSeconds = clamped
                        AIParser.shortcutTimeoutSeconds = clamped
                    }
                ),
                in: AIParser.minShortcutTimeoutSeconds...AIParser.maxShortcutTimeoutSeconds,
                step: 5
            ) {
                HStack {
                    Text("快捷指令同步等待")
                    Spacer()
                    Text("\(shortcutTimeoutSeconds) 秒")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Text("快捷指令截图压缩后直接发当前聊天模型解析并立即结束，不等结果；后台异步解析成功后直接记账，分类或商品提示不另行要求确认。省钱模式、AI 不可用、超时、JSON 失败或模型不支持图片时走本地 OCR 兜底，无法形成有效账单时进入人工确认。上方设置保留作兼容性封顶。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Rows & Banners

    private var asrStatusDisplay: (text: String, color: Color) {
        if AIModeStore.current == .saver {
            return ("设备端识别", .blue)
        }
        if selectedASRProvider == .deepseek {
            return ("手动 DeepSeek", .blue)
        }
        if selectedASRProvider == .custom {
            if !customASRValidation.canEnableSaved { return ("自定义草稿", .orange) }
            return ("手动 自定义", isCustomASRConfigured ? .green : .orange)
        }
        guard let resolved = resolvedASRProvider else {
            return ("无法跟随", .orange)
        }
        if resolved == .deepseek {
            return ("跟随 DeepSeek", .blue)
        }
        if resolved == .custom {
            if !customASRValidation.canEnableSaved { return ("自定义草稿", .orange) }
            return ("跟随 自定义", .green)
        }
        if asrStatus.activeFallbackReason != nil {
            return ("兜底中 DeepSeek", .orange)
        }
        let hasQwenKey = savedHasKey[.qwen] ?? false
        if selectedASRProvider == .followAI {
            return ("跟随千问", hasQwenKey ? .green : .orange)
        }
        return ("默认千问", hasQwenKey ? .green : .orange)
    }

    @ViewBuilder
    private var asrWarningBanner: some View {
        if let resolved = resolvedASRProvider {
            if resolved == .qwen, let reason = asrStatus.activeFallbackReason {
                Text(reason.bannerText)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if resolved == .qwen, !(savedHasKey[.qwen] ?? false) {
                let hasDSKey = savedHasKey[.deepseek] ?? false
                Text(hasDSKey
                     ? "未填千问 Key：将用 DeepSeek 兜底并提醒，请填写千问 Key。"
                     : "未填千问 Key（也未填 DeepSeek Key），请先去填写千问 Key。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if resolved == .deepseek, !(savedHasKey[.deepseek] ?? false) {
                Text("未填 DeepSeek Key：录音会保留草稿，请填写 Key 或切换千问。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if resolved == .custom, !customASRMissingParts.isEmpty {
                Text("自定义转写草稿缺少\(customASRMissingParts.joined(separator: "、"))，请补全并测试后保存启用。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } else {
            Text("自定义 AI 无法自动跟随转写，请单独选通义千问或 DeepSeek。")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func builtInProviderChoiceRow(_ provider: AIProvider) -> some View {
        let isSelected = selectedProvider == provider
        let hasKey = savedHasKey[provider] ?? false
        let rawModel = (models[provider] ?? provider.defaultModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let modelDisplay = rawModel.isEmpty ? provider.defaultModel : rawModel
        let subtitle = "\(hasKey ? "已存 Key" : "未存 Key") · \(modelDisplay)"
        return providerRowChrome(
            title: provider.pickerTitle,
            subtitle: subtitle,
            subtitleColor: hasKey ? .green : .secondary,
            isSelected: isSelected,
            badge: "当前使用"
        ) {
            selectedProvider = provider
            AIParser.currentProvider = provider
        }
    }

    private func customProfileChoiceRow(_ profile: CustomAIProfile) -> some View {
        let isSelected = selectedProvider == .custom && activeCustomProfile?.id == profile.id
        let hasKey = customSavedHasKey[profile.id] ?? false
        let modelDisplay = profile.trimmedModel.isEmpty ? "未填模型" : profile.trimmedModel
        let subtitle = "\(hasKey ? "已存 Key" : "未存 Key") · \(modelDisplay)"
        return providerRowChrome(
            title: profile.displayName,
            subtitle: subtitle,
            subtitleColor: hasKey ? .green : .secondary,
            isSelected: isSelected,
            badge: "当前使用"
        ) {
            activeCustomProfileID = profile.id
            selectedProvider = .custom
            AIParser.selectCustomProfile(id: profile.id)
        }
    }

    private var addCustomProfileButton: some View {
        Button {
            dismissKeyboard()
            presentAddCustomProfile()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.body)
                    .foregroundStyle(AppGlassTheme.centerAccent)
                Text("添加自定义配置")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AppGlassTheme.centerAccent)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .appGlassSurface(
                cornerRadius: 12,
                tint: nil,
                borderTint: AppGlassTheme.centerAccent.opacity(0.45),
                borderWidth: 0.7
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func asrProviderChoiceRow(_ option: ASRProvider) -> some View {
        let isSelected = selectedASRProvider == option
        let subtitle: String
        let subtitleColor: Color
        switch option {
        case .followAI:
            if let resolved = AIParser.effectiveASRProvider(
                asrChoice: .followAI,
                chatProvider: selectedProvider,
                isCustomASRConfigured: isCustomASRConfigured
            ) {
                switch resolved {
                case .qwen:
                    let hasKey = savedHasKey[.qwen] ?? false
                    subtitle = "当前将使用：\(resolved.displayName) · \(effectiveQwenASRModelDisplay)（\(hasKey ? "已存 Key" : "未存 Key")）· 0.79 元/小时"
                    subtitleColor = hasKey ? .green : .orange
                case .deepseek:
                    let hasKey = savedHasKey[.deepseek] ?? false
                    subtitle = "当前将使用：\(resolved.displayName) · DeepSeek ASR（\(hasKey ? "已存 Key" : "未存 Key")）· 0.78 元/小时"
                    subtitleColor = hasKey ? .green : .orange
                case .custom:
                    subtitle = "当前将使用：自定义 · \(customASRModelDisplay)（已存 Key）"
                    subtitleColor = .green
                }
            } else {
                let customName = activeCustomProfile?.displayName ?? "自定义"
                subtitle = "当前 AI 为「\(customName)」，请单独选通义千问或 DeepSeek"
                subtitleColor = .orange
            }
        case .deepseek:
            let hasKey = savedHasKey[.deepseek] ?? false
            subtitle = "\(hasKey ? "已存 Key" : "未存 Key") · DeepSeek ASR · 0.78 元/小时"
            subtitleColor = hasKey ? .green : .secondary
        case .qwen:
            let hasKey = savedHasKey[.qwen] ?? false
            subtitle = "\(hasKey ? "已存 Key" : "未存 Key") · \(effectiveQwenASRModelDisplay) · 0.79 元/小时"
            subtitleColor = hasKey ? .green : .secondary
        case .custom:
            subtitle = "\(customASRValidation.canEnableSaved ? "已保存" : "草稿") · \(customASRModelDisplay)"
            subtitleColor = customASRValidation.canEnableSaved ? .green : .orange
        }
        return providerRowChrome(
            title: option.pickerTitle,
            subtitle: subtitle,
            subtitleColor: subtitleColor,
            isSelected: isSelected,
            badge: AIParser.asrProvider == option ? "当前转写" : "编辑中"
        ) {
            selectedASRProvider = option
            if option == .custom || (option == .followAI && selectedProvider == .custom) {
                guard customASRValidation.canEnableSaved else {
                    showToast("请测试自定义转写，成功后保存并启用", false)
                    return
                }
            }
            AIParser.asrProvider = option
        }
    }

    private func asrProtocolChoiceRow(_ kind: CustomASRProtocol, recommended: CustomASRProtocol?) -> some View {
        let isSelected = customASRProtocol == kind
        let isRecommended = recommended == kind
        return Button {
            customASRProtocol = kind
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(kind.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        if isRecommended {
                            Text("推荐")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(kind.plainDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(kind.technicalLabel)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .appGlassSurface(
                cornerRadius: 12,
                tint: isSelected ? Color.accentColor.opacity(0.08) : nil,
                borderTint: isSelected ? Color.accentColor.opacity(0.45) : nil,
                borderWidth: isSelected ? 1.0 : 0.5
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func asrTestResultView(_ result: AITestResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: result.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                Text(result.message)
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(result.success ? Color.green : Color.red)

            if let transcript = result.transcript {
                let comparison = DiaryAI.asrTestComparisonLines(transcript: transcript)
                let actualText: AttributedString = {
                    var label = AttributedString("转写结果：")
                    label.foregroundColor = .secondary
                    var value = AttributedString(transcript.isEmpty ? "（空文本）" : transcript)
                    value.foregroundColor = transcript.isEmpty ? .secondary : .primary
                    label.append(value)
                    return label
                }()
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("参考对照")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let ms = result.elapsedMs {
                            Text("\(ms) ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(comparison.expected)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(actualText)
                        .font(.caption)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.top, 2)
    }

    private func providerRowChrome(
        title: String,
        subtitle: String,
        subtitleColor: Color,
        isSelected: Bool,
        badge: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(subtitleColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if isSelected {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .appGlassSurface(
                cornerRadius: 12,
                tint: isSelected ? AppGlassTheme.centerAccent : nil,
                borderTint: isSelected ? AppGlassTheme.centerAccent : nil,
                borderWidth: isSelected ? 1.0 : 0.6
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    // MARK: - State Loading & Persistence

    private func loadAllSettings() {
        guard !didLoadSettings else { return }
        didLoadSettings = true
        AIParser.migrateIfNeeded()
        selectedProvider = AIParser.currentProvider
        selectedASRProvider = AIParser.asrProvider
        qwenASRModelText = AIParser.qwenASRModel
        let customASRKey = AIParser.customASRAPIKey()
        customASRValidation = CustomASRValidationGate(saved: CustomASRConfiguration(
            baseURL: AIParser.customASRBaseURL(), model: AIParser.customASRModel(),
            apiKey: customASRKey, protocolKind: AIParser.customASRProtocol()
        ))
        customASRSavedHasKey = !customASRKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        timeoutSeconds = AIParser.requestTimeoutSeconds
        shortcutTimeoutSeconds = AIParser.shortcutTimeoutSeconds

        for provider in builtInAIProviders {
            baseURLs[provider] = AIParser.baseURL(for: provider)
            models[provider] = AIParser.model(for: provider)
            let key = AIParser.apiKey(for: provider)
            keyTexts[provider] = key
            savedHasKey[provider] = !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let loadedProfiles = AIParser.customProfiles()
        customProfiles = loadedProfiles
        activeCustomProfileID = AIParser.activeCustomProfileID() ?? loadedProfiles.first?.id
        for profile in loadedProfiles {
            let key = AIParser.apiKey(forCustomProfile: profile)
            customKeyTexts[profile.id] = key
            customSavedHasKey[profile.id] = !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if selectedProvider == .custom && loadedProfiles.isEmpty {
            selectedProvider = .qwen
            AIParser.currentProvider = .qwen
        }
    }

    private func customProfileBinding(profileID: UUID, keyPath: WritableKeyPath<CustomAIProfile, String>) -> Binding<String> {
        Binding(
            get: {
                customProfiles.first(where: { $0.id == profileID })?[keyPath: keyPath] ?? ""
            },
            set: { newValue in
                guard let idx = customProfiles.firstIndex(where: { $0.id == profileID }) else { return }
                customProfiles[idx][keyPath: keyPath] = newValue
                AIParser.updateCustomProfile(customProfiles[idx])
            }
        )
    }

    private func deleteCustomProfile(_ profile: CustomAIProfile) {
        dismissKeyboard()
        let result = AIParser.deleteCustomProfile(id: profile.id, fallbackProvider: .qwen)
        customProfiles.removeAll(where: { $0.id == profile.id })
        customKeyTexts.removeValue(forKey: profile.id)
        customSavedHasKey.removeValue(forKey: profile.id)
        customTestResults.removeValue(forKey: profile.id)
        fetchedCustomChatModels.removeValue(forKey: profile.id)
        customChatFetchErrors.removeValue(forKey: profile.id)
        testingCustomProfileIDs.remove(profile.id)
        fetchingCustomChatProfileIDs.remove(profile.id)
        if activeCustomProfileID == profile.id {
            activeCustomProfileID = customProfiles.first?.id
        }
        if result.switchedToFallback {
            selectedProvider = .qwen
            showToast("已删除「\(profile.displayName)」，已切换回通义千问", true)
        } else {
            showToast("已删除「\(profile.displayName)」", true)
        }
    }

    // MARK: - Keychain Save

    private func saveKey(for provider: AIProvider) {
        dismissKeyboard()
        let trimmed = (keyTexts[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("\(provider.displayName) Key 为空，未修改原钥匙串内容", false)
            return
        }
        if AIParser.setAPIKey(trimmed, for: provider) {
            keyTexts[provider] = trimmed
            savedHasKey[provider] = true
            if provider == .qwen,
               let reason = asrStatus.activeFallbackReason,
               reason == .missingKey || reason == .invalidKey {
                asrStatus.clearFallback()
            }
            showToast("\(provider.displayName) Key 已保存到钥匙串 ✓", true)
        } else {
            showToast("保存失败：\(provider.displayName) 钥匙串写入没成功", false)
        }
    }

    private func saveKey(forCustomProfileID profileID: UUID) {
        dismissKeyboard()
        guard let profile = customProfiles.first(where: { $0.id == profileID }) else { return }
        let trimmed = (customKeyTexts[profileID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("\(profile.displayName) Key 为空，未修改原钥匙串内容", false)
            return
        }
        if AIParser.setAPIKey(trimmed, forCustomProfile: profile) {
            customKeyTexts[profileID] = trimmed
            customSavedHasKey[profileID] = true
            showToast("\(profile.displayName) Key 已保存到钥匙串 ✓", true)
        } else {
            showToast("保存失败：\(profile.displayName) 钥匙串写入没成功", false)
        }
    }

    private func saveCustomASRConfiguration() {
        dismissKeyboard()
        guard customASRValidation.canSave else {
            showToast("请先测试当前自定义转写配置", false)
            return
        }
        let selection: ASRProvider = selectedASRProvider == .followAI && selectedProvider == .custom ? .followAI : .custom
        if AIParser.saveValidatedCustomASRConfiguration(customASRValidation, selection: selection) {
            customASRValidation.didSave()
            customASRSavedHasKey = true
            selectedASRProvider = selection
            showToast("自定义转写已保存并启用 ✓", true)
        } else {
            showToast("保存失败：自定义转写钥匙串写入没成功", false)
        }
    }

    // MARK: - Chat Connection Test

    private func testConnection(for provider: AIProvider) {
        dismissKeyboard()
        guard !testingProviders.contains(provider) else { return }
        let inputKey = (keyTexts[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedKey = AIParser.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = inputKey.isEmpty ? savedKey : inputKey
        let unsavedChange = !inputKey.isEmpty && inputKey != savedKey
        let urlText = baseURLs[provider] ?? provider.defaultBaseURL
        let modelText = models[provider] ?? provider.defaultModel

        testingProviders.insert(provider)
        testResults.removeValue(forKey: provider)
        Task {
            let res = await AIParser.testConnection(
                provider: provider,
                baseURLOverride: urlText,
                modelOverride: modelText,
                apiKeyOverride: effectiveKey,
                timeout: TimeInterval(timeoutSeconds)
            )
            await MainActor.run {
                testingProviders.remove(provider)
                let finalMsg = (res.success && unsavedChange)
                    ? "\(res.message)（尚未保存 Key，请点保存）"
                    : res.message
                testResults[provider] = AITestResult(success: res.success, message: finalMsg)
                showToast("\(provider.displayName)：\(finalMsg)", res.success)
            }
        }
    }

    private func testConnection(forCustomProfileID profileID: UUID) {
        dismissKeyboard()
        guard !testingCustomProfileIDs.contains(profileID),
              let profile = customProfiles.first(where: { $0.id == profileID }) else { return }
        let inputKey = (customKeyTexts[profileID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedKey = AIParser.apiKey(forCustomProfile: profile).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = inputKey.isEmpty ? savedKey : inputKey
        let unsavedChange = !inputKey.isEmpty && inputKey != savedKey
        let label = profile.displayName
        let urlText = profile.baseURL
        let modelText = profile.model

        testingCustomProfileIDs.insert(profileID)
        customTestResults.removeValue(forKey: profileID)
        Task {
            let res = await AIParser.testConnection(
                provider: .custom,
                baseURLOverride: urlText,
                modelOverride: modelText,
                apiKeyOverride: effectiveKey,
                displayNameOverride: label,
                timeout: TimeInterval(timeoutSeconds)
            )
            await MainActor.run {
                testingCustomProfileIDs.remove(profileID)
                let finalMsg = (res.success && unsavedChange)
                    ? "\(res.message)（尚未保存 Key，请点保存）"
                    : res.message
                customTestResults[profileID] = AITestResult(success: res.success, message: finalMsg)
                showToast("\(label)：\(finalMsg)", res.success)
            }
        }
    }

    // MARK: - ASR Silent WAV Connection Test

    // Includes only in-memory settings; changes discard capability results for the old configuration.
    private var asrConfigurationSnapshot: [String] {
        [selectedASRProvider.rawValue, selectedProvider.rawValue, customASRProtocol.rawValue,
         customASRBaseURLText, customASRModelText, customASRKeyText, qwenASRModelText,
         baseURLs[.qwen] ?? "", baseURLs[.deepseek] ?? "",
         keyTexts[.qwen] ?? "", keyTexts[.deepseek] ?? "", String(timeoutSeconds)]
    }

    private func testASRConnection(for provider: AIProvider) {
        dismissKeyboard()
        guard !testingASRProviders.contains(provider) else { return }
        let inputKey = (keyTexts[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedKey = AIParser.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = inputKey.isEmpty ? savedKey : inputKey
        let unsavedChange = !inputKey.isEmpty && inputKey != savedKey
        let urlText = baseURLs[provider] ?? provider.defaultBaseURL
        let modelText = provider == .qwen ? effectiveQwenASRModelDisplay : "DeepSeek ASR"
        let configuration = asrConfigurationSnapshot

        testingASRProviders.insert(provider)
        asrTestResults.removeValue(forKey: provider)
        Task {
            let res = await DiaryAI.testASRConnection(
                provider: provider,
                baseURLOverride: urlText,
                modelOverride: modelText,
                apiKeyOverride: effectiveKey,
                timeout: TimeInterval(timeoutSeconds)
            )
            await MainActor.run {
                testingASRProviders.remove(provider)
                guard configuration == asrConfigurationSnapshot else { return }
                let finalMsg = (res.success && unsavedChange)
                    ? "\(res.message)（尚未保存 Key，请点保存）"
                    : res.message
                asrTestResults[provider] = AITestResult(
                    success: res.success,
                    message: finalMsg,
                    transcript: res.transcript,
                    elapsedMs: res.elapsedMs
                )
                showToast("\(provider.displayName) 转写：\(finalMsg)", res.success)
            }
        }
    }

    private func testCustomASRConnection() {
        dismissKeyboard()
        guard !testingASRProviders.contains(.custom) else { return }
        let inputKey = customASRKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlText = customASRBaseURLText
        let modelText = customASRModelText
        let protocolKind = customASRProtocol
        let configuration = asrConfigurationSnapshot
        let ticket = customASRValidation.beginTest()

        testingASRProviders.insert(.custom)
        asrTestResults.removeValue(forKey: .custom)
        Task {
            let res = await DiaryAI.testASRConnection(
                provider: .custom,
                baseURLOverride: urlText,
                modelOverride: modelText,
                apiKeyOverride: inputKey,
                customASRProtocol: protocolKind,
                timeout: TimeInterval(timeoutSeconds)
            )
            await MainActor.run {
                testingASRProviders.remove(.custom)
                guard configuration == asrConfigurationSnapshot,
                      customASRValidation.completeTest(ticket, success: res.success) else { return }
                let finalMsg = res.success
                    ? "\(res.message)（可保存并启用）"
                    : res.message
                asrTestResults[.custom] = AITestResult(
                    success: res.success,
                    message: finalMsg,
                    transcript: res.transcript,
                    elapsedMs: res.elapsedMs
                )
                showToast("自定义转写：\(finalMsg)", res.success)
            }
        }
    }

    // MARK: - Model List Fetch & Picker

    private func fetchModels(for provider: AIProvider, purpose: AIModelCatalogPurpose) {
        dismissKeyboard()
        if purpose == .asr {
            guard !fetchingASR else { return }
        } else {
            guard !fetchingChatProviders.contains(provider) else { return }
        }

        let inputKey = (keyTexts[provider] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedKey = AIParser.apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = inputKey.isEmpty ? savedKey : inputKey
        let urlText = baseURLs[provider] ?? provider.defaultBaseURL

        if purpose == .asr {
            fetchingASR = true
            asrFetchError = nil
        } else {
            fetchingChatProviders.insert(provider)
            chatFetchErrors.removeValue(forKey: provider)
        }

        Task {
            let res = await AIModelCatalog.fetchModels(
                provider: provider,
                baseURLOverride: urlText,
                apiKeyOverride: effectiveKey,
                timeout: TimeInterval(timeoutSeconds)
            )
            await MainActor.run {
                if purpose == .asr {
                    fetchingASR = false
                    if res.success {
                        fetchedASRModels = res.models
                        asrFetchError = nil
                        presentModelPicker(ModelPickerRequest(
                            provider: .qwen,
                            customProfileID: nil,
                            displayName: AIProvider.qwen.displayName,
                            purpose: .asr,
                            models: res.models,
                            currentModel: effectiveQwenASRModelDisplay
                        ))
                    } else {
                        asrFetchError = res.message
                        showToast(res.message, false)
                    }
                } else {
                    fetchingChatProviders.remove(provider)
                    if res.success {
                        fetchedChatModels[provider] = res.models
                        chatFetchErrors.removeValue(forKey: provider)
                        let current = (models[provider] ?? provider.defaultModel).trimmingCharacters(in: .whitespacesAndNewlines)
                        presentModelPicker(ModelPickerRequest(
                            provider: provider,
                            customProfileID: nil,
                            displayName: provider.displayName,
                            purpose: .chat,
                            models: res.models,
                            currentModel: current.isEmpty ? provider.defaultModel : current
                        ))
                    } else {
                        chatFetchErrors[provider] = res.message
                        showToast(res.message, false)
                    }
                }
            }
        }
    }

    private func openFetchedModels(for provider: AIProvider, purpose: AIModelCatalogPurpose) {
        dismissKeyboard()
        if purpose == .asr {
            guard !fetchedASRModels.isEmpty else { return }
            presentModelPicker(ModelPickerRequest(
                provider: .qwen,
                customProfileID: nil,
                displayName: AIProvider.qwen.displayName,
                purpose: .asr,
                models: fetchedASRModels,
                currentModel: effectiveQwenASRModelDisplay
            ))
        } else {
            let cached = fetchedChatModels[provider] ?? []
            guard !cached.isEmpty else { return }
            let current = (models[provider] ?? provider.defaultModel).trimmingCharacters(in: .whitespacesAndNewlines)
            presentModelPicker(ModelPickerRequest(
                provider: provider,
                customProfileID: nil,
                displayName: provider.displayName,
                purpose: .chat,
                models: cached,
                currentModel: current.isEmpty ? provider.defaultModel : current
            ))
        }
    }

    private func fetchCustomChatModels(for profileID: UUID) {
        dismissKeyboard()
        guard !fetchingCustomChatProfileIDs.contains(profileID),
              let profile = customProfiles.first(where: { $0.id == profileID }) else { return }
        let inputKey = (customKeyTexts[profileID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedKey = AIParser.apiKey(forCustomProfile: profile).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKey = inputKey.isEmpty ? savedKey : inputKey
        let urlText = profile.baseURL
        let label = profile.displayName
        let currentModel = profile.trimmedModel

        fetchingCustomChatProfileIDs.insert(profileID)
        customChatFetchErrors.removeValue(forKey: profileID)
        Task {
            let res = await AIModelCatalog.fetchModels(
                provider: .custom,
                baseURLOverride: urlText,
                apiKeyOverride: effectiveKey,
                displayNameOverride: label,
                timeout: TimeInterval(timeoutSeconds)
            )
            await MainActor.run {
                fetchingCustomChatProfileIDs.remove(profileID)
                if res.success {
                    fetchedCustomChatModels[profileID] = res.models
                    customChatFetchErrors.removeValue(forKey: profileID)
                    presentModelPicker(ModelPickerRequest(
                        provider: .custom,
                        customProfileID: profileID,
                        displayName: label,
                        purpose: .chat,
                        models: res.models,
                        currentModel: currentModel
                    ))
                } else {
                    customChatFetchErrors[profileID] = res.message
                    showToast(res.message, false)
                }
            }
        }
    }

    private func openFetchedCustomChatModels(for profileID: UUID) {
        dismissKeyboard()
        guard let profile = customProfiles.first(where: { $0.id == profileID }),
              let cached = fetchedCustomChatModels[profileID], !cached.isEmpty else { return }
        presentModelPicker(ModelPickerRequest(
            provider: .custom,
            customProfileID: profileID,
            displayName: profile.displayName,
            purpose: .chat,
            models: cached,
            currentModel: profile.trimmedModel
        ))
    }

    private func fetchCustomASRModels() {
        dismissKeyboard()
        guard !fetchingCustomASR else { return }
        let inputKey = customASRKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlText = customASRBaseURLText
        let currentModel = customASRModelText.trimmingCharacters(in: .whitespacesAndNewlines)
        let configuration = asrConfigurationSnapshot

        fetchingCustomASR = true
        customASRFetchError = nil
        Task {
            let res = await AIModelCatalog.fetchModels(
                provider: .custom,
                baseURLOverride: urlText,
                apiKeyOverride: inputKey,
                displayNameOverride: "自定义转写",
                timeout: TimeInterval(timeoutSeconds),
                assumeV1Base: true
            )
            await MainActor.run {
                fetchingCustomASR = false
                guard configuration == asrConfigurationSnapshot else { return }
                if res.success {
                    fetchedCustomASRModels = res.models
                    customASRFetchError = nil
                    presentModelPicker(ModelPickerRequest(
                        provider: .custom,
                        customProfileID: nil,
                        displayName: "自定义",
                        purpose: .asr,
                        models: res.models,
                        currentModel: currentModel
                    ))
                } else {
                    customASRFetchError = res.message
                    showToast(res.message, false)
                }
            }
        }
    }

    private func openFetchedCustomASRModels() {
        dismissKeyboard()
        guard !fetchedCustomASRModels.isEmpty else { return }
        presentModelPicker(ModelPickerRequest(
            provider: .custom,
            customProfileID: nil,
            displayName: "自定义",
            purpose: .asr,
            models: fetchedCustomASRModels,
            currentModel: customASRModelText.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
    }
}

// MARK: - Shared Model Fetch Row

private func modelFetchRow(
    title: String,
    isFetching: Bool,
    cachedCount: Int,
    errorMessage: String?,
    onFetch: @escaping () -> Void,
    onOpenCached: @escaping () -> Void
) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
            Button(action: onFetch) {
                HStack(spacing: 5) {
                    if isFetching {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(isFetching ? "拉取中…" : title)
                }
            }
            .appGlassButton()
            .controlSize(.small)
            .disabled(isFetching)

            if cachedCount > 0 {
                Button("选择（\(cachedCount)）", action: onOpenCached)
                    .appGlassButton()
                    .controlSize(.small)
            }

            Spacer()
        }

        if let errorMessage, !errorMessage.isEmpty {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Built-In Provider Config Editor (DeepSeek / Qwen)

private struct AIProviderConfigFields: View {
    let provider: AIProvider
    @Binding var baseURL: String
    @Binding var model: String
    @Binding var apiKeyText: String
    let isTesting: Bool
    let testResult: AITestResult?
    let fetchedChatModelCount: Int
    let isFetchingChatModels: Bool
    let chatFetchError: String?
    let onSaveKey: () -> Void
    let onTestConnection: () -> Void
    let onFetchChatModels: () -> Void
    let onOpenFetchedChatModels: () -> Void
    var onFocusField: ((String) -> Void)? = nil

    private enum Field: String, Hashable { case baseURL, model, apiKey }
    @FocusState private var focusedField: Field?

    private func fieldId(_ f: Field) -> String {
        "ai-\(provider.rawValue)-\(f.rawValue)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("接口地址（baseURL）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(provider.defaultBaseURL, text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focusedField, equals: .baseURL)
                    .id(fieldId(.baseURL))
            }

            modelSection

            VStack(alignment: .leading, spacing: 4) {
                Text("\(provider.displayName) API Key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("\(provider.displayName) API Key", text: $apiKeyText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .apiKey)
                    .id(fieldId(.apiKey))
            }

            HStack(spacing: 10) {
                Button("保存 Key", action: onSaveKey)
                    .appGlassProminentButton()
                    .controlSize(.small)

                Button(action: onTestConnection) {
                    HStack(spacing: 5) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        }
                        Text(isTesting ? "测试中…" : "测试连接")
                    }
                }
                .appGlassButton()
                .controlSize(.small)
                .disabled(isTesting)

                Spacer()
            }

            if let testResult {
                Label(
                    testResult.message,
                    systemImage: testResult.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(testResult.success ? Color.green : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 4)
        .onChange(of: focusedField) { _, field in
            if let field {
                onFocusField?(fieldId(field))
            }
        }
    }

    @ViewBuilder
    private var modelSection: some View {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let placeholder = provider == .deepseek
            ? "模型名（默认 deepseek-chat，可手填）"
            : "模型名（默认 qwen4-max，可手填）"
        VStack(alignment: .leading, spacing: 6) {
            Picker("预设模型", selection: Binding(
                get: {
                    if provider.presetModels.contains(where: { $0.id == trimmedModel }) {
                        return trimmedModel
                    }
                    return "__manual__"
                },
                set: { picked in
                    if picked != "__manual__" {
                        model = picked
                    }
                }
            )) {
                ForEach(provider.presetModels, id: \.id) { preset in
                    Text(preset.label).tag(preset.id)
                }
                Text("手动输入").tag("__manual__")
            }
            .pickerStyle(.menu)

            TextField(placeholder, text: $model)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .model)
                .id(fieldId(.model))

            modelFetchRow(
                title: "拉取模型列表",
                isFetching: isFetchingChatModels,
                cachedCount: fetchedChatModelCount,
                errorMessage: chatFetchError,
                onFetch: onFetchChatModels,
                onOpenCached: onOpenFetchedChatModels
            )
        }
    }
}

// MARK: - Custom Profile Config Editor (Remark + URL + Model Fetch + Key + Test + Delete)

private struct CustomProfileConfigFields: View {
    let profile: CustomAIProfile
    @Binding var name: String
    @Binding var baseURL: String
    @Binding var model: String
    @Binding var apiKeyText: String
    let hasSavedKey: Bool
    let isTesting: Bool
    let testResult: AITestResult?
    let fetchedChatModelCount: Int
    let isFetchingChatModels: Bool
    let chatFetchError: String?
    let onSaveKey: () -> Void
    let onTestConnection: () -> Void
    let onFetchChatModels: () -> Void
    let onOpenFetchedChatModels: () -> Void
    let onRequestDelete: () -> Void
    var onFocusField: ((String) -> Void)? = nil

    private enum Field: String, Hashable { case name, baseURL, model, apiKey }
    @FocusState private var focusedField: Field?

    private func fieldId(_ f: Field) -> String {
        "ai-custom-\(profile.id.uuidString)-\(f.rawValue)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("\(profile.displayName) 配置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(hasSavedKey ? "已配 Key" : "未配 Key")
                    .font(.caption2)
                    .foregroundStyle(hasSavedKey ? Color.green : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("备注名")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("如：公司中转 / 便宜 flash", text: $name)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .name)
                    .id(fieldId(.name))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("接口地址（baseURL）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("https://你的接口地址/v1", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($focusedField, equals: .baseURL)
                    .id(fieldId(.baseURL))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("聊天模型")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("输入模型名", text: $model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .model)
                    .id(fieldId(.model))

                modelFetchRow(
                    title: "拉取模型列表",
                    isFetching: isFetchingChatModels,
                    cachedCount: fetchedChatModelCount,
                    errorMessage: chatFetchError,
                    onFetch: onFetchChatModels,
                    onOpenCached: onOpenFetchedChatModels
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("\(profile.displayName) API Key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("API Key", text: $apiKeyText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .apiKey)
                    .id(fieldId(.apiKey))
            }

            HStack(spacing: 10) {
                Button("保存 Key", action: onSaveKey)
                    .appGlassProminentButton()
                    .controlSize(.small)

                Button(action: onTestConnection) {
                    HStack(spacing: 5) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        }
                        Text(isTesting ? "测试中…" : "测试连接")
                    }
                }
                .appGlassButton()
                .controlSize(.small)
                .disabled(isTesting)

                Spacer()

                Button(role: .destructive, action: onRequestDelete) {
                    Label("删除", systemImage: "trash")
                }
                .appGlassButton()
                .controlSize(.small)
            }

            if let testResult {
                Label(
                    testResult.message,
                    systemImage: testResult.success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(testResult.success ? Color.green : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, 4)
        .onChange(of: focusedField) { _, field in
            if let field {
                onFocusField?(fieldId(field))
            }
        }
    }
}

// MARK: - Add Custom Profile Sheet

private struct AddCustomProfileSheet: View {
    let onSave: (String, String, String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var baseURL = ""
    @State private var model = ""
    @State private var apiKey = ""
    private enum Field: Hashable { case name, baseURL, model, apiKey }
    @FocusState private var focusedField: Field?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    Section {
                        TextField("备注名（如：公司中转、便宜 flash）", text: $name)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .name)
                            .id(Field.name)
                        TextField("接口地址（如：https://example.com/v1）", text: $baseURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .focused($focusedField, equals: .baseURL)
                            .id(Field.baseURL)
                        TextField("聊天模型名", text: $model)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .model)
                            .id(Field.model)
                        SecureField("API Key（可选，存钥匙串）", text: $apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .apiKey)
                            .id(Field.apiKey)
                    } footer: {
                        Text("备注名留空时默认显示「自定义」；Key 只存入系统钥匙串，不会写入 UserDefaults。")
                            .font(.caption2)
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: focusedField) { _, field in
                    guard let field else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(field, anchor: .center)
                        }
                    }
                }
            }
            .background(KeyboardDismissOnTap())
            .navigationTitle("添加自定义配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(finalName.isEmpty ? "自定义" : finalName, baseURL, model, apiKey)
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Model Picker Sheet

private struct AIModelPickerSheet: View {
    let request: ModelPickerRequest
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""
    @State private var showAllModels = false

    private var hasDetectedASRModels: Bool {
        request.models.contains { AIModelCatalog.isASRModel($0) }
    }

    private var baseEntries: [AIModelEntry] {
        AIModelCatalog.buildEntries(
            from: request.models,
            provider: request.provider,
            purpose: request.purpose,
            includeFiltered: showAllModels
        )
    }

    private var displayedEntries: [AIModelEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return baseEntries }
        return baseEntries.filter { entry in
            entry.id.lowercased().contains(q)
                || (entry.badge?.lowercased().contains(q) ?? false)
        }
    }

    private var navTitle: String {
        request.purpose == .asr
            ? "\(request.displayName) 转写模型"
            : "\(request.displayName) 聊天模型"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("共拉取 \(request.models.count) 个模型，当前显示 \(displayedEntries.count) 个")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    Toggle(
                        request.purpose == .asr ? "显示全部（含非 ASR 模型）" : "显示全部（含非聊天模型）",
                        isOn: $showAllModels
                    )
                    .font(.subheadline)

                    if request.purpose == .asr && !hasDetectedASRModels {
                        Text("接口未返回明显 ASR 类模型，已显示全部，请核对或返回手填。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else if request.purpose == .chat && baseEntries.isEmpty && !showAllModels {
                        Text("过滤非聊天类模型后为空，可打开「显示全部」或返回手填模型名。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(request.provider == .custom
                         ? "按字母序排列（ASR 模型优先）；自建接口无预设价格。"
                         : "按档位排序，未收录按字母序；价格为参考简标，以控制台为准。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if request.purpose == .asr,
                   request.provider == .qwen,
                   searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !request.models.contains(where: { $0.lowercased() == AIParser.defaultQwenASRModel }) {
                    Section("常用默认") {
                        modelRow(
                            id: AIParser.defaultQwenASRModel,
                            badge: "默认 · 0.79 元/小时（列表未返回，可直接选用）",
                            isDefault: true
                        )
                    }
                }

                Section(request.purpose == .asr ? "可选模型（ASR 优先）" : "可选模型（旗舰优先）") {
                    if displayedEntries.isEmpty {
                        Text("没有匹配的模型")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(displayedEntries) { entry in
                            modelRow(id: entry.id, badge: entry.badge, isDefault: entry.isDefault)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(KeyboardDismissOnTap())
            .searchable(text: $searchText, prompt: "搜索模型 ID")
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func modelRow(id: String, badge: String?, isDefault: Bool) -> some View {
        let isSelected = request.currentModel.trimmingCharacters(in: .whitespacesAndNewlines) == id
        return Button {
            onSelect(id)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(id)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.caption2)
                            .foregroundStyle(isDefault ? Color.accentColor : Color.secondary)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
