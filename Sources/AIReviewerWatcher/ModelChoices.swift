import Foundation

// Which models and efforts can be chosen for each provider.

struct CodexModelsCache: Codable {
    let models: [CodexModelsCacheModel]?
}

struct CodexModelsCacheModel: Codable {
    let slug: String?
    let supportedInAPI: Bool?
    let visibility: String?
    let defaultReasoningLevel: String?
    let supportedReasoningLevels: [CodexModelsCacheReasoningLevel]?

    enum CodingKeys: String, CodingKey {
        case slug
        case supportedInAPI = "supported_in_api"
        case visibility
        case defaultReasoningLevel = "default_reasoning_level"
        case supportedReasoningLevels = "supported_reasoning_levels"
    }
}

struct CodexModelsCacheReasoningLevel: Codable {
    let effort: String?
}

struct CodexReasoningEffortOptions {
    let supported: [String]
    let defaultEffort: String?
}

func codexReasoningEffortOptions(config: AppConfig, model: String?) -> CodexReasoningEffortOptions {
    guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
        return CodexReasoningEffortOptions(supported: [], defaultEffort: nil)
    }

    let cacheURL = URL(fileURLWithPath: expandedPath(config.codexHome))
        .appendingPathComponent("models_cache.json")
    if let data = try? Data(contentsOf: cacheURL),
       let cache = try? JSONDecoder().decode(CodexModelsCache.self, from: data),
       let cachedModel = cache.models?.first(where: {
           $0.slug?.trimmingCharacters(in: .whitespacesAndNewlines) == model
       }) {
        let supported = cachedModel.supportedReasoningLevels?
            .compactMap { $0.effort?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "ultra" } ?? []
        let defaultEffort = cachedModel.defaultReasoningLevel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return CodexReasoningEffortOptions(
            supported: supported,
            defaultEffort: supported.contains(defaultEffort ?? "") ? defaultEffort : supported.first
        )
    }

    let supported: [String]
    switch model {
    case "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
         "gpt-5.6-sol", "gpt-5.6-terra":
        supported = ["low", "medium", "high", "xhigh", "max"]
    case "gpt-5.6-luna":
        supported = ["low", "medium", "high", "xhigh", "max"]
    case "gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-5.3-codex-spark", "codex-auto-review":
        supported = ["low", "medium", "high", "xhigh"]
    default:
        supported = []
    }
    let defaultEffort: String?
    switch model {
    case "gpt-6.1-sol": defaultEffort = "low"
    case "gpt-5.3-codex-spark": defaultEffort = "high"
    default: defaultEffort = supported.contains("medium") ? "medium" : supported.first
    }
    return CodexReasoningEffortOptions(supported: supported, defaultEffort: defaultEffort)
}

let claudeReasoningEfforts = ["low", "medium", "high", "xhigh", "max"]

func claudeReasoningEffortOptions(model: String?) -> CodexReasoningEffortOptions {
    guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
        return CodexReasoningEffortOptions(supported: [], defaultEffort: nil)
    }
    var supported = claudeReasoningEfforts
    if let listed = claudeCatalogModels().first(where: { $0.id == model }) {
        // A listed model without effort levels, such as Haiku 4.5, does not take an effort at all.
        supported = (listed.runtime?.effortLevels ?? []).filter { claudeReasoningEfforts.contains($0) }
    }
    return CodexReasoningEffortOptions(
        supported: supported,
        defaultEffort: supported.contains("high") ? "high" : supported.first
    )
}

func providerSupportsReasoningEffort(_ provider: AIProvider) -> Bool {
    switch provider {
    case .codex, .claude:
        return true
    case .cursor, .openrouter, .antigravity:
        // Antigravity model IDs carry their own effort level (for example gemini-4-neon-high).
        return false
    }
}

func reasoningEffortOptions(provider: AIProvider, config: AppConfig, model: String?) -> CodexReasoningEffortOptions {
    switch provider {
    case .codex:
        return codexReasoningEffortOptions(config: config, model: model)
    case .claude:
        return claudeReasoningEffortOptions(model: model)
    case .cursor, .openrouter, .antigravity:
        return CodexReasoningEffortOptions(supported: [], defaultEffort: nil)
    }
}

func resolvedProviderReasoningEffort(
    provider: AIProvider,
    config: AppConfig,
    model: String?,
    requested: String?
) -> String? {
    let options = reasoningEffortOptions(provider: provider, config: config, model: model)
    guard !options.supported.isEmpty else {
        return nil
    }

    if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines),
       options.supported.contains(requested) {
        return requested
    }
    return options.defaultEffort
}

func resolvedCodexReasoningEffort(config: AppConfig, model: String?, requested: String?) -> String? {
    let options = codexReasoningEffortOptions(config: config, model: model)
    guard !options.supported.isEmpty else {
        return nil
    }

    if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines),
       options.supported.contains(requested) {
        return requested
    }
    return options.defaultEffort
}

func availableCodexModels(config: AppConfig) -> [String] {
    let cacheURL = URL(fileURLWithPath: expandedPath(config.codexHome))
        .appendingPathComponent("models_cache.json")
    guard FileManager.default.fileExists(atPath: cacheURL.path),
          let data = try? Data(contentsOf: cacheURL) else {
        return fallbackCodexModelChoices()
    }

    let decoder = JSONDecoder()
    guard let cache = try? decoder.decode(CodexModelsCache.self, from: data),
          let models = cache.models else {
        return fallbackCodexModelChoices()
    }

    let normalized = models.compactMap { model -> String? in
        guard let slug = model.slug else {
            return nil
        }
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let supported = model.supportedInAPI, !supported {
            return nil
        }
        guard model.visibility == nil || model.visibility == "list" else {
            return nil
        }
        return trimmed
    }

    var seen = Set<String>()
    let unique = normalized.compactMap { (slug: String) -> String? in
        if seen.contains(slug) {
            return nil
        }
        seen.insert(slug)
        return slug
    }

    return unique.isEmpty ? fallbackCodexModelChoices() : unique
}

func fallbackCodexModelChoices() -> [String] {
    [
        "gpt-6.1-sol",
        "gpt-6-astra",
        "gpt-6-sol",
        "gpt-6-luna",
        "gpt-5.6-sol",
        "gpt-5.6-terra",
        "gpt-5.6-luna",
        "gpt-5.5",
        "gpt-5.4",
        "gpt-5.4-mini",
        "gpt-5.3-codex-spark",
        "codex-auto-review",
        "gpt-4.1",
        "gpt-4.1-mini",
        "gpt-4o",
        "gpt-4o-mini"
    ]
}

func availableModels(for provider: AIProvider, config: AppConfig) -> [String] {
    switch provider {
    case .codex:
        return availableCodexModels(config: config)
    case .cursor:
        return savedModels(for: .cursor) ?? fallbackCursorModels()
    case .openrouter:
        return availableOpenRouterModels()
    case .claude:
        let listed = claudeCatalogModels().map(\.id)
        return listed.isEmpty ? fallbackClaudeModels() : listed
    case .antigravity:
        return savedModels(for: .antigravity) ?? fallbackAntigravityModels()
    }
}

/// Cursor's first-party models with confirmed CLI IDs. Other `grok-*` and `composer-*` IDs (for example Fast
/// variants) can still be typed in; `modelIsCompatible` accepts them for Cursor.
func fallbackCursorModels() -> [String] {
    [
        "composer-2.5",
        "grok-4.7",
        "grok-4.6"
    ]
}

func fallbackClaudeModels() -> [String] {
    [
        "claude-opus-5-6",
        "claude-fable-5-2",
        "claude-sonnet-5-6",
        "claude-haiku-5-5",
        "claude-opus-5-5",
        "claude-sonnet-5-5"
    ]
}

/// Google's own Gemini models from `agy models` on a Google AI plan. Each ID includes its thinking level. Antigravity
/// also routes to Claude models; those are left out here because Claude Code is its own engine.
func fallbackAntigravityModels() -> [String] {
    [
        "gemini-4-neon-xhigh",
        "gemini-4-neon-high",
        "gemini-4-neon-medium",
        "gemini-4-neon-low",
        "gemini-4-carbon-high",
        "gemini-4-carbon-medium",
        "gemini-4-carbon-low",
        "gemini-4-hydrogen-xhigh",
        "gemini-4-hydrogen-high",
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low"
    ]
}

func availableOpenRouterModels() -> [String] {
    [
        "deepseek/deepseek-v4-pro",
        "minimax/minimax-m2.5",
        "deepseek/deepseek-v3.2",
        "z-ai/glm-5.2",
        "z-ai/glm-4.5",
        "google/gemini-2.5-pro",
        "anthropic/claude-sonnet-4.5"
    ]
}

let claudeModelAliases = ["opus", "sonnet", "haiku", "fable", "default", "best", "opusplan"]

/// Whether a model name belongs to a review engine. Model selections are stored per engine, and this gate keeps one
/// engine's model (for example a Codex `gpt-*` model from a review profile) from ever being sent to another engine.
func modelIsCompatible(_ rawModel: String?, with provider: AIProvider) -> Bool {
    guard let model = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !model.isEmpty,
          !model.contains(where: \.isWhitespace) else {
        return false
    }
    let isClaude = model.hasPrefix("claude-") ||
        claudeModelAliases.contains { model == $0 || model.hasPrefix($0 + "[") }
    let isOpenRouter = model.contains("/")
    // Cursor's own first-party models: Composer and Grok (not the third-party models Cursor also routes to).
    let isCursor = model == "composer" || model.hasPrefix("composer-") || model.hasPrefix("grok-")
    // Antigravity's first-party Gemini models (OpenRouter's `google/gemini-*` IDs contain a slash and stay there).
    let isAntigravity = !isOpenRouter && model.hasPrefix("gemini-")

    switch provider {
    case .claude:
        return isClaude
    case .openrouter:
        return isOpenRouter
    case .cursor:
        return isCursor
    case .antigravity:
        return isAntigravity
    case .codex:
        return !isClaude && !isOpenRouter && !isCursor && !isAntigravity
    }
}

/// Returns the trimmed model only when it belongs to the provider.
func compatibleModel(_ rawModel: String?, for provider: AIProvider) -> String? {
    guard modelIsCompatible(rawModel, with: provider) else {
        return nil
    }
    return rawModel?.trimmingCharacters(in: .whitespacesAndNewlines)
}
