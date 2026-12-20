import Foundation
import GlideCore

/// Voice review shares provider credentials with the agent, but has its own model and prompt.
struct CorrectionSettings: Codable, Equatable {
    var enabled = false
    var aliases = ""
    // An opt-in must not silently choose a remote model for a local-only user.
    var model = "" {
        didSet { last[providerID] = model }
    }
    private var last: [String: String] = [:]
    var instructions = ""
    var includeApple = false
    var includeApp = false

    var preset: ModelPreset? { ModelChoice.apiPreset(for: model) }
    var providerID: String { model.isEmpty ? "" : (preset?.id ?? "claude") }
    var label: String { preset.map { ModelChoice.shortName(model: ModelChoice.apiModel(for: model), preset: $0) } ?? model.capitalized }

    mutating func select(_ id: String) {
        guard providerID != id else { return }
        if id == "claude" {
            model = last[id] ?? "haiku"
        } else if let preset = ModelPreset.preset(id: id), preset.backend != .claudeCode {
            model = last[id] ?? ModelChoice.apiID(preset: preset, model: preset.defaultModel)
        }
    }

    func request(_ text: String, apple: String, app: @autoclosure () -> String?) -> VoiceCorrection? {
        guard !model.isEmpty else { return nil }
        return VoiceCorrection(text: text, apple: apple, aliases: aliases, instructions: instructions,
                               includeApple: includeApple, appName: includeApp ? app() : nil)
    }

    @MainActor func review(_ choice: VoiceCorrection, settings: AppSettings) async -> String? {
        guard let preset else {
            guard ModelChoice.claude.contains(where: { $0.id == model }) else { return nil }
            return await choice.reviewClaude(model: model, override: settings.claudePath)
        }
        let name = ModelChoice.apiModel(for: model)
        let key = preset.backend == .openCode ? "" : APIKeyStore.shared.key(for: preset.id)
        guard settings.providerSetupProblem(preset, model: name, hasKey: !key.isEmpty) == nil else { return nil }
        let config = preset.makeConfig(model: name, apiKey: key, systemPrompt: VoiceCorrection.prompt,
                                       baseURL: settings.customBaseURL(for: preset))
        return await choice.reviewAPI(config)
    }
}
