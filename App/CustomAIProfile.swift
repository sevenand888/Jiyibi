import Foundation

/// A saved OpenAI-compatible custom AI provider configuration profile.
/// Non-sensitive metadata (`id`, `name`, `baseURL`, `model`) is stored as JSON in UserDefaults;
/// the API key is stored strictly in Keychain under `keychainAccount`.
struct CustomAIProfile: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var baseURL: String
    var model: String

    init(id: UUID = UUID(), name: String, baseURL: String = "", model: String = "") {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "自定义" : trimmed
    }

    var trimmedBaseURL: String {
        baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedModel: String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var keychainAccount: String {
        "customAiApiKey_\(id.uuidString.lowercased())"
    }
}
