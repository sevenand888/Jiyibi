import Foundation

/// Purpose of a model picker list: chat completions or speech-to-text (ASR).
enum AIModelCatalogPurpose: String, Equatable, Sendable {
    case chat
    case asr
}

/// Curated ranking & lightweight reference label for a known model ID.
/// Unknown models stay unbadged and sort alphabetically after curated models.
struct AIModelMeta: Equatable, Sendable {
    var rank: Int
    var badge: String?
    var isDefault: Bool
}

struct AIModelEntry: Identifiable, Equatable, Sendable {
    var id: String
    var badge: String?
    var isCurated: Bool
    var isASR: Bool
    var isChatCandidate: Bool
    var isDefault: Bool
}

struct AIModelFetchResult: Equatable, Sendable {
    var success: Bool
    var models: [String]
    var message: String
}

/// OpenAI-compatible `/models` fetcher, non-chat/ASR classifier, curated ranker, and reference badge table.
/// No background price lookups or network calls beyond the user-triggered GET `{baseURL}/models`.
enum AIModelCatalog {
    // MARK: - Curated Rank & Reference Label Tables
    // Reference prices are per 1M tokens (input/output CNY) for chat models, or per second CNY for ASR.
    // Models without verified pricing only carry a tier label; unlisted models carry no badge.

    private static let qwenChatRanking: [(id: String, meta: AIModelMeta)] = [
        ("qwen4-max", AIModelMeta(rank: 10, badge: "默认 · 旗舰 · 10/30 元", isDefault: true)),
        ("qwen3.8-max", AIModelMeta(rank: 20, badge: "旗舰 · 12/35 元", isDefault: false)),
        ("qwen3.7-max", AIModelMeta(rank: 40, badge: "旗舰", isDefault: false)),
        ("qwen3.7-plus", AIModelMeta(rank: 30, badge: "均衡 · 2/8 元", isDefault: false)),
        ("qwen3.5-max", AIModelMeta(rank: 55, badge: "旗舰", isDefault: false)),
        ("qwen3.5-plus", AIModelMeta(rank: 60, badge: "均衡", isDefault: false)),
        ("qwen3-max", AIModelMeta(rank: 65, badge: "旗舰", isDefault: false)),
        ("qwen-max", AIModelMeta(rank: 70, badge: "旗舰", isDefault: false)),
        ("qwen-max-latest", AIModelMeta(rank: 72, badge: "旗舰", isDefault: false)),
        ("qwq-plus", AIModelMeta(rank: 75, badge: "推理", isDefault: false)),
        ("qwen3-coder-plus", AIModelMeta(rank: 78, badge: "代码", isDefault: false)),
        ("qwen-plus", AIModelMeta(rank: 80, badge: "均衡", isDefault: false)),
        ("qwen-plus-latest", AIModelMeta(rank: 82, badge: "均衡", isDefault: false)),
        ("qwen3.8-flash", AIModelMeta(rank: 85, badge: "轻量 · 0.8/2.4 元", isDefault: false)),
        ("qwen3.5-flash", AIModelMeta(rank: 88, badge: "轻量", isDefault: false)),
        ("qwen-flash", AIModelMeta(rank: 90, badge: "轻量", isDefault: false)),
        ("qwen-flash-latest", AIModelMeta(rank: 92, badge: "轻量", isDefault: false)),
        ("qwen-turbo", AIModelMeta(rank: 100, badge: "轻量", isDefault: false)),
        ("qwen-turbo-latest", AIModelMeta(rank: 102, badge: "轻量", isDefault: false)),
        ("qwen-long", AIModelMeta(rank: 110, badge: "长文本", isDefault: false)),
        ("qwen-vl-max", AIModelMeta(rank: 120, badge: "多模态旗舰", isDefault: false)),
        ("qwen-vl-plus", AIModelMeta(rank: 125, badge: "多模态均衡", isDefault: false)),
    ]

    private static let deepseekChatRanking: [(id: String, meta: AIModelMeta)] = [
        ("deepseek-v4-pro", AIModelMeta(rank: 10, badge: "旗舰 · 4.5/13.5 元起", isDefault: false)),
        ("deepseek-reasoner", AIModelMeta(rank: 20, badge: "推理", isDefault: false)),
        ("deepseek-r1", AIModelMeta(rank: 25, badge: "推理", isDefault: false)),
        ("deepseek-chat", AIModelMeta(rank: 30, badge: "默认 · 均衡", isDefault: true)),
        ("deepseek-v3", AIModelMeta(rank: 35, badge: "均衡", isDefault: false)),
        ("deepseek-flash", AIModelMeta(rank: 40, badge: "轻量 · 1/4 元起", isDefault: false)),
    ]

    private static let qwenASRRanking: [(id: String, meta: AIModelMeta)] = [
        ("qwen3-asr-flash", AIModelMeta(rank: 10, badge: "默认 · 0.79 元/小时", isDefault: true)),
        ("qwen3-asr-flash-filetrans", AIModelMeta(rank: 20, badge: "长音频文件", isDefault: false)),
        ("qwen-audio-asr", AIModelMeta(rank: 30, badge: "转写", isDefault: false)),
        ("paraformer-v2", AIModelMeta(rank: 40, badge: "转写", isDefault: false)),
        ("sensevoice-v1", AIModelMeta(rank: 50, badge: "转写", isDefault: false)),
        ("qwen3-asr-flash-realtime", AIModelMeta(rank: 80, badge: "实时（非同步 HTTP）", isDefault: false)),
    ]

    // MARK: - Filtering Keywords

    private static let nonChatSubstrings: [String] = [
        "embedding", "rerank", "whisper", "paraformer", "sensevoice", "funasr",
        "cosyvoice", "sambert", "transcribe", "moderation", "inpaint", "outpaint",
        "stable-diffusion", "qwen-image", "z-image", "text-to-image", "text-to-video",
        "image-to-video", "qwen-mt", "qwen-audio", "qwen-asr", "qwen-tts",
        "qwen3-asr", "qwen3-tts", "qwen3-livetranslate", "livetranslate", "wanx",
    ]

    private static let nonChatTokens: Set<String> = [
        "embed", "embeddings", "bge", "gte", "asr", "tts", "stt",
        "audio", "voice", "speech", "realtime", "image", "images", "img",
        "imagen", "video", "t2i", "i2i", "t2v", "i2v", "v2v", "s2v", "kf2v",
        "wan", "flux", "sd", "sdxl", "ocr", "mt", "guard", "gummy",
    ]

    private static let asrSubstrings: [String] = [
        "asr", "whisper", "paraformer", "sensevoice", "funasr", "transcribe", "gummy",
    ]

    private static let asrTokens: Set<String> = [
        "asr", "stt", "whisper", "paraformer", "sensevoice", "funasr",
        "transcribe", "transcription", "gummy",
    ]

    private static func tokenized(_ lower: String) -> Set<String> {
        let parts = lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return Set(parts)
    }

    static func isASRModel(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if asrSubstrings.contains(where: { lower.contains($0) }) { return true }
        return !tokenized(lower).isDisjoint(with: asrTokens)
    }

    static func isNonChatModel(_ modelID: String) -> Bool {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if nonChatSubstrings.contains(where: { lower.contains($0) }) { return true }
        return !tokenized(lower).isDisjoint(with: nonChatTokens)
    }

    static func isChatCandidate(_ modelID: String) -> Bool {
        !isNonChatModel(modelID)
    }

    // MARK: - Metadata Lookup (Exact match first, then longest `baseID-` snapshot prefix)

    static func meta(for modelID: String, provider: AIProvider, purpose: AIModelCatalogPurpose) -> AIModelMeta? {
        let lower = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        let table: [(id: String, meta: AIModelMeta)]
        switch purpose {
        case .asr:
            switch provider {
            case .qwen: table = qwenASRRanking
            case .deepseek, .custom: table = []
            }
        case .chat:
            switch provider {
            case .qwen: table = qwenChatRanking
            case .deepseek: table = deepseekChatRanking
            case .custom: table = []
            }
        }

        if let exact = table.first(where: { $0.id == lower }) {
            return exact.meta
        }

        let prefixMatches = table
            .filter { lower.hasPrefix($0.id + "-") }
            .sorted { $0.id.count > $1.id.count }
        if let best = prefixMatches.first {
            // Snapshot variants (e.g., qwen3.8-max-0902) keep rank adjacency & tier label without "默认 · "
            let cleanedBadge = best.meta.badge?.replacingOccurrences(of: "默认 · ", with: "")
            return AIModelMeta(rank: best.meta.rank + 1, badge: cleanedBadge, isDefault: false)
        }
        return nil
    }

    // MARK: - Sorting & Entry Construction

    static func buildEntries(
        from rawIDs: [String],
        provider: AIProvider,
        purpose: AIModelCatalogPurpose,
        includeFiltered: Bool
    ) -> [AIModelEntry] {
        var seen = Set<String>()
        var entries: [AIModelEntry] = []

        for raw in rawIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            let isASR = isASRModel(trimmed)
            let isChat = isChatCandidate(trimmed)
            let modelMeta = meta(for: trimmed, provider: provider, purpose: purpose)
            entries.append(
                AIModelEntry(
                    id: trimmed,
                    badge: modelMeta?.badge,
                    isCurated: modelMeta != nil,
                    isASR: isASR,
                    isChatCandidate: isChat,
                    isDefault: modelMeta?.isDefault ?? false
                )
            )
        }

        let filtered: [AIModelEntry]
        if includeFiltered {
            filtered = entries
        } else {
            switch purpose {
            case .chat:
                filtered = entries.filter(\.isChatCandidate)
            case .asr:
                let asrOnly = entries.filter(\.isASR)
                filtered = asrOnly.isEmpty ? entries : asrOnly
            }
        }

        return filtered.sorted { lhs, rhs in
            if purpose == .asr, lhs.isASR != rhs.isASR {
                return lhs.isASR && !rhs.isASR
            }

            let lMeta = meta(for: lhs.id, provider: provider, purpose: purpose)
            let rMeta = meta(for: rhs.id, provider: provider, purpose: purpose)
            let lRank = lMeta?.rank ?? (purpose == .asr && lhs.id.lowercased().contains("realtime") ? Int.max - 1 : Int.max)
            let rRank = rMeta?.rank ?? (purpose == .asr && rhs.id.lowercased().contains("realtime") ? Int.max - 1 : Int.max)

            if lRank != rRank {
                return lRank < rRank
            }
            let cmp = lhs.id.localizedCaseInsensitiveCompare(rhs.id)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    // MARK: - OpenAI-compatible GET {baseURL}/models

    /// `assumeV1Base` aligns with custom ASR endpoint resolution: a bare
    /// `https://host` base means `https://host/v1/...`, so models live at `/v1/models`.
    static func resolveModelsURL(for provider: AIProvider, baseURLOverride: String? = nil, assumeV1Base: Bool = false) -> URL? {
        var trimmedBase = AIParser.normalizedBaseURL(for: provider, override: baseURLOverride)
        guard !trimmedBase.isEmpty else { return nil }

        let lower = trimmedBase.lowercased()
        let fullString: String
        if lower.hasSuffix("/chat/completions") {
            let endIdx = trimmedBase.index(trimmedBase.endIndex, offsetBy: -"/chat/completions".count)
            trimmedBase = String(trimmedBase[..<endIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            fullString = trimmedBase + "/models"
        } else if lower.hasSuffix("/audio/transcriptions") {
            let endIdx = trimmedBase.index(trimmedBase.endIndex, offsetBy: -"/audio/transcriptions".count)
            trimmedBase = String(trimmedBase[..<endIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            fullString = trimmedBase + "/models"
        } else if lower.hasSuffix("/models") {
            fullString = trimmedBase
        } else if assumeV1Base && !lower.hasSuffix("/v1") {
            fullString = trimmedBase + "/v1/models"
        } else {
            fullString = trimmedBase + "/models"
        }

        guard let url = URL(string: fullString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    private struct OpenAIModelsResponse: Decodable {
        struct Item: Decodable {
            var id: String?
        }
        var data: [Item]?
    }

    /// Strictly fetches models using ONLY the provided `provider`'s own `baseURL` and `apiKey`.
    /// Never mixes or falls back to another provider's key or endpoint.
    static func fetchModels(
        provider: AIProvider,
        baseURLOverride: String,
        apiKeyOverride: String,
        displayNameOverride: String? = nil,
        timeout: TimeInterval = AIParser.timeoutInterval,
        assumeV1Base: Bool = false
    ) async -> AIModelFetchResult {
        let rawOverrideName = displayNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = rawOverrideName.isEmpty ? provider.displayName : rawOverrideName
        let key = apiKeyOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取模型列表失败：尚未填写 \(name) API Key，已保留当前模型。"
            )
        }
        guard let url = resolveModelsURL(for: provider, baseURLOverride: baseURLOverride, assumeV1Base: assumeV1Base) else {
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取模型列表失败：接口地址格式不对，已保留当前模型。"
            )
        }

        let data: Data
        do {
            data = try await AITransport.sendGET(url: url, apiKey: key, timeout: timeout)
        } catch AITransportError.http(let status, let detail) {
            let reason = detail.isEmpty ? "HTTP \(status)" : "HTTP \(status)：\(detail)"
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取模型列表失败（\(reason)），已保留当前模型。"
            )
        } catch AITransportError.transport(let detail) {
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取模型列表失败：\(detail)（已保留当前模型）"
            )
        } catch {
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取模型列表失败：\(error.localizedDescription)（已保留当前模型）"
            )
        }

        guard let decoded = try? JSONDecoder().decode(OpenAIModelsResponse.self, from: data),
              let items = decoded.data else {
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取模型列表失败：返回 JSON 缺少 data 数组，已保留当前模型。"
            )
        }

        var seen = Set<String>()
        var ids: [String] = []
        for item in items {
            let id = (item.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty && seen.insert(id).inserted {
                ids.append(id)
            }
        }

        guard !ids.isEmpty else {
            return AIModelFetchResult(
                success: false,
                models: [],
                message: "\(name) 拉取成功但未返回可用模型，已保留当前模型。"
            )
        }

        return AIModelFetchResult(
            success: true,
            models: ids,
            message: "已拉取 \(ids.count) 个模型"
        )
    }
}
