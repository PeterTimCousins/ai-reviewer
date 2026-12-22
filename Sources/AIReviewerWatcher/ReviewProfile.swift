import Foundation

// The review profile and what the settings change in it: which agents there are and what each is told.

struct ReviewProfile: Codable, Sendable {
    var schemaVersion: Int
    var name: String
    var description: String?
    var provider: String?
    var maxDiffBytes: Int?
    var ignorePaths: [String]
    var globalInstructions: String
    var defaultModel: String?
    var agents: [ReviewAgentProfile]
    var contextRules: [ReviewContextRule]?

    var resolvedProvider: AIProvider? {
        guard let provider, !provider.isEmpty else {
            return nil
        }

        return AIProvider(rawValue: provider)
    }
}

struct ReviewContextRule: Codable, Sendable {
    var paths: [String]
    var whenPathPrefixes: [String]?
    var headings: [String]?
}

struct ReviewContextFile: Codable {
    var path: String
    var status: String
    var bytes: Int
    var excerpt: Bool
}

struct InstructionSetEngineModelSelection: Codable, Sendable {
    var defaultModel: String?
    var agents: [String: String]?
    var defaultReasoningEffort: String?
    var agentReasoningEfforts: [String: String]?
}

struct InstructionSet: Codable, Sendable {
    var defaultModel: String?
    var globalInstructions: String?
    var agents: [String: InstructionSetAgentConfig]?
    var engineModels: [String: InstructionSetEngineModelSelection]?
    /// Agents added to the ones in the profile.
    var addedAgents: [ReviewAgentProfile]?

    func normalizedText(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    func providerDefaultModel(for provider: AIProvider) -> String? {
        guard let providerSelection = engineModels?[provider.rawValue] else {
            return nil
        }

        return compatibleModel(normalizedText(providerSelection.defaultModel), for: provider)
    }

    func providerModel(for provider: AIProvider, agentID: String) -> String? {
        guard let providerSelection = engineModels?[provider.rawValue],
              let model = providerSelection.agents?[agentID] else {
            return nil
        }

        return compatibleModel(normalizedText(model), for: provider)
    }

    func providerDefaultReasoningEffort(for provider: AIProvider) -> String? {
        normalizedText(engineModels?[provider.rawValue]?.defaultReasoningEffort)
    }

    func providerReasoningEffort(for provider: AIProvider, agentID: String) -> String? {
        normalizedText(engineModels?[provider.rawValue]?.agentReasoningEfforts?[agentID])
    }

    func hasEngineSelection(for provider: AIProvider) -> Bool {
        engineModels?[provider.rawValue] != nil
    }

    func resolvedProviderDefaultModel(for provider: AIProvider) -> String? {
        providerDefaultModel(for: provider) ?? compatibleModel(normalizedText(defaultModel), for: provider)
    }

    func resolvedAgentModel(for provider: AIProvider, agentID: String) -> String? {
        if let model = providerModel(for: provider, agentID: agentID) {
            return model
        }

        if let model = agents?[agentID]?.providerModel(for: provider) {
            return model
        }

        if hasEngineSelection(for: provider) {
            return resolvedProviderDefaultModel(for: provider)
        }

        return compatibleModel(agents?[agentID].flatMap { normalizedText($0.model) }, for: provider)
    }
}

func migrateInstructionSet(_ instructionSet: InstructionSet, for provider: AIProvider) -> InstructionSet {
    var migrated = instructionSet

    if let legacyDefaultModel = compatibleModel(instructionSet.defaultModel, for: provider) {
        var selections = migrated.engineModels ?? [:]
        var providerSelection = selections[provider.rawValue] ?? InstructionSetEngineModelSelection(
            defaultModel: nil,
            agents: nil,
            defaultReasoningEffort: nil,
            agentReasoningEfforts: nil
        )

        let normalizedDefault = legacyDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if providerSelection.defaultModel == nil || providerSelection.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            providerSelection.defaultModel = normalizedDefault
        }

        selections[provider.rawValue] = providerSelection
        migrated.engineModels = selections
        migrated.defaultModel = nil
    }

    if let agents = migrated.agents {
        var updatedAgents = agents
        for (agentID, var agentConfig) in agents {
            if let legacyModel = compatibleModel(agentConfig.model, for: provider) {
                var providerModels = agentConfig.providerModels ?? [:]
                if providerModels[provider.rawValue] == nil {
                    providerModels[provider.rawValue] = legacyModel.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                agentConfig.providerModels = providerModels.isEmpty ? nil : providerModels
                agentConfig.model = nil
                updatedAgents[agentID] = agentConfig
            }
        }
        migrated.agents = updatedAgents
    }

    return removingIncompatibleModels(from: migrated)
}

/// Drops stored models that do not belong to the engine they are stored under, so an engine falls back to its own
/// default instead of receiving another engine's model. Selections for other engines are left untouched.
func removingIncompatibleModels(from instructionSet: InstructionSet) -> InstructionSet {
    var cleaned = instructionSet

    if var selections = cleaned.engineModels {
        for (providerRawValue, var selection) in selections {
            guard let provider = AIProvider(rawValue: providerRawValue) else {
                continue
            }
            if selection.defaultModel != nil, !modelIsCompatible(selection.defaultModel, with: provider) {
                selection.defaultModel = nil
                selection.defaultReasoningEffort = nil
            }
            if let agentModels = selection.agents {
                let kept = agentModels.filter { modelIsCompatible($0.value, with: provider) }
                if selection.defaultModel == nil {
                    // An agent effort needs a model; without a default, drop efforts whose model was removed.
                    for agentID in Set(agentModels.keys).subtracting(kept.keys) {
                        selection.agentReasoningEfforts?.removeValue(forKey: agentID)
                    }
                }
                selection.agents = kept.isEmpty ? nil : kept
            }
            if selection.agentReasoningEfforts?.isEmpty == true {
                selection.agentReasoningEfforts = nil
            }
            if selection.defaultModel == nil && selection.agents == nil &&
                selection.defaultReasoningEffort == nil && selection.agentReasoningEfforts == nil {
                selections.removeValue(forKey: providerRawValue)
            } else {
                selections[providerRawValue] = selection
            }
        }
        cleaned.engineModels = selections.isEmpty ? nil : selections
    }

    if var agents = cleaned.agents {
        for (agentID, var agentConfig) in agents {
            guard let providerModels = agentConfig.providerModels else {
                continue
            }
            let kept = providerModels.filter { entry in
                guard let provider = AIProvider(rawValue: entry.key) else {
                    return true
                }
                return modelIsCompatible(entry.value, with: provider)
            }
            agentConfig.providerModels = kept.isEmpty ? nil : kept
            agents[agentID] = agentConfig
        }
        cleaned.agents = agents
    }

    return cleaned
}

struct InstructionSetAgentConfig: Codable, Sendable {
    /// Chosen to run on the same engine as the others, although the profile gives it one.
    static let sharedProvider = "shared"

    var model: String?
    var instructions: String?
    var providerModels: [String: String]?
    /// The engine this agent runs on, when it has a model of its own, or `sharedProvider`.
    var provider: String?
    var title: String?
    var alwaysRun: Bool?
    var runIfPathPrefixes: [String]?
    /// False while it is switched off.
    var enabled: Bool?
    var removed: Bool?

    var isEmpty: Bool {
        model == nil && instructions == nil && (providerModels ?? [:]).isEmpty && provider == nil && title == nil
            && alwaysRun == nil && runIfPathPrefixes == nil && enabled == nil && removed == nil
    }

    func providerModel(for provider: AIProvider) -> String? {
        compatibleModel(providerModels?[provider.rawValue], for: provider)
    }
}

struct ReviewAgentProfile: Codable, Sendable {
    var id: String
    var title: String
    var category: String
    var model: String?
    var instructions: String
    var alwaysRun: Bool?
    var runIfPathContains: [String]?
    var runIfDiffContains: [String]?
    var runIfPathPrefixes: [String]?
    var provider: String?
    var enabled: Bool?

    var shouldAlwaysRun: Bool {
        alwaysRun ?? true
    }

    var isOn: Bool {
        enabled ?? true
    }

    var ownProvider: AIProvider? {
        provider.flatMap(AIProvider.init(rawValue:))
    }
}

func bundledProfileURL(name: String) -> URL? {
    let candidates = [
        Bundle.main.resourceURL?
            .appendingPathComponent("profiles")
            .appendingPathComponent(name),
        Bundle.main.executableURL?
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("profiles")
            .appendingPathComponent(name),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("profiles")
            .appendingPathComponent(name)
    ]

    return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
}

func defaultBundledProfileName(config: AppConfig) -> String {
    return "default-review.json"
}

func resolvedReviewProfilePath(for path: String?, config: AppConfig) -> String? {
    guard let path, !path.isEmpty else {
        return nil
    }

    return expandedPath(path)
}

func reviewAgentIdentity(config: AppConfig) -> String {
    switch config.resolvedAIProvider {
    case .codex:
        return "Codex"
    case .cursor:
        return "Cursor Agent"
    case .openrouter:
        return "OpenRouter"
    case .claude:
        return "Claude Code"
    case .antigravity:
        return "Antigravity"
    }
}

func resolvedReviewModel(config: AppConfig, profile: ReviewProfile, agent: ReviewAgentProfile?) -> String? {
    let provider = config.resolvedAIProvider

    if let instructionSet = config.instructionSet,
       let agentID = agent?.id,
       instructionSet.hasEngineSelection(for: provider),
       let model = instructionSet.resolvedAgentModel(for: provider, agentID: agentID) {
        return model
    }

    if let model = compatibleModel(agent?.model, for: provider) {
        return model
    }

    if let model = compatibleModel(profile.defaultModel, for: provider) {
        return model
    }

    switch provider {
    case .codex:
        return config.codexModel
    case .cursor:
        return config.resolvedCursorModel
    case .openrouter:
        return config.resolvedOpenRouterModel
    case .claude:
        return config.resolvedClaudeModel
    case .antigravity:
        return config.resolvedAntigravityModel
    }
}

func resolvedReviewReasoningEffort(
    config: AppConfig,
    profile: ReviewProfile,
    agent: ReviewAgentProfile?,
    model: String?
) -> String? {
    let provider = config.resolvedAIProvider
    guard providerSupportsReasoningEffort(provider) else {
        return nil
    }

    let requested: String?
    if let agentID = agent?.id,
       let agentEffort = config.instructionSet?.providerReasoningEffort(for: provider, agentID: agentID) {
        requested = agentEffort
    } else {
        requested = config.instructionSet?.providerDefaultReasoningEffort(for: provider)
    }

    return resolvedProviderReasoningEffort(provider: provider, config: config, model: model, requested: requested)
}

func defaultReviewProfile(config: AppConfig) -> ReviewProfile {
    ReviewProfile(
        schemaVersion: 1,
        name: "Enterprise Default Review",
        description: "Generic enterprise-grade post-commit review profile.",
        provider: nil,
        maxDiffBytes: 200_000,
        ignorePaths: [],
        globalInstructions: """
        You are \(reviewAgentIdentity(config: config)) running a precise, read-only post-commit review for an enterprise software project.
        Review only changes introduced by the commit represented in the bundle.
        Do not report pre-existing issues unless this diff clearly makes them worse.
        Report only concrete correctness, security, data integrity, authorization, API compatibility, migration, concurrency, resilience, observability, user-facing behavior, or test issues visible from the diff and included snapshots.
        """,
        defaultModel: nil,
        agents: [
            ReviewAgentProfile(
                id: "correctness",
                title: "Correctness",
                category: "correctness",
                model: nil,
                instructions: "Check for concrete bugs: missing awaits, null/undefined access, wrong variable usage, inverted conditions, error handling gaps, data loss, and API contract breakage.",
                alwaysRun: true,
                runIfPathContains: nil,
                runIfDiffContains: nil
            ),
            ReviewAgentProfile(
                id: "security",
                title: "Security",
                category: "security",
                model: nil,
                instructions: "Check for security issues: injection, auth or authorization gaps, unsafe filesystem/shell/network use, secret exposure, tenant or user isolation failures, and unsafe logging.",
                alwaysRun: true,
                runIfPathContains: nil,
                runIfDiffContains: nil
            ),
            ReviewAgentProfile(
                id: "quality",
                title: "Quality",
                category: "quality",
                model: nil,
                instructions: "Check for maintainability risks that can cause real future defects: duplicated logic, unclear state transitions, overly broad abstractions, dead compatibility shims, and fragile UI state.",
                alwaysRun: true,
                runIfPathContains: nil,
                runIfDiffContains: nil
            )
        ]
    )
}

func validateReviewProfile(_ profile: ReviewProfile, for config: AppConfig) throws {
    guard let provider = profile.provider, !provider.isEmpty else {
        return
    }

    guard AIProvider(rawValue: provider) != nil else {
        throw AIReviewerError.invalidConfig(
            "Review profile '\(profile.name)' uses unsupported provider '\(provider)'"
        )
    }
}

func mergedReviewProfile(
    _ profile: ReviewProfile,
    with instructionSet: InstructionSet?,
    for provider: AIProvider
) -> ReviewProfile {
    guard let instructionSet else {
        return profile
    }

    var mergedProfile = profile
    if let globalInstructions = instructionSet.normalizedText(instructionSet.globalInstructions) {
        mergedProfile.globalInstructions = globalInstructions
    }
    if let defaultModel = instructionSet.resolvedProviderDefaultModel(for: provider) {
        mergedProfile.defaultModel = defaultModel
    }

    let known = Set(mergedProfile.agents.map(\.id))
    mergedProfile.agents += (instructionSet.addedAgents ?? []).filter { !known.contains($0.id) }
    mergedProfile.agents.removeAll { instructionSet.agents?[$0.id]?.removed == true }

    for (index, agent) in mergedProfile.agents.enumerated() {
        if let override = instructionSet.agents?[agent.id] {
            if let instructions = instructionSet.normalizedText(override.instructions) {
                mergedProfile.agents[index].instructions = instructions
            }
            if let title = instructionSet.normalizedText(override.title) {
                mergedProfile.agents[index].title = title
            }
            if let alwaysRun = override.alwaysRun {
                // Chosen here, so these folders and nothing else decide.
                mergedProfile.agents[index].alwaysRun = alwaysRun
                mergedProfile.agents[index].runIfPathPrefixes = override.runIfPathPrefixes ?? agent.runIfPathPrefixes
                mergedProfile.agents[index].runIfPathContains = nil
                mergedProfile.agents[index].runIfDiffContains = nil
            }
            if override.provider == InstructionSetAgentConfig.sharedProvider {
                mergedProfile.agents[index].provider = nil
                mergedProfile.agents[index].model = compatibleModel(agent.model, for: provider)
            } else {
                mergedProfile.agents[index].provider = override.provider ?? agent.provider
            }
            mergedProfile.agents[index].enabled = override.enabled ?? agent.enabled
        }
        let provider = mergedProfile.agents[index].ownProvider ?? provider

        if instructionSet.hasEngineSelection(for: provider) {
            mergedProfile.agents[index].model = instructionSet.resolvedAgentModel(for: provider, agentID: agent.id)
            continue
        }

        guard let override = instructionSet.agents?[agent.id] else {
            continue
        }

        let providerModel = instructionSet.providerModel(for: provider, agentID: agent.id)
            ?? compatibleModel(instructionSet.normalizedText(override.model), for: provider)
            ?? override.providerModel(for: provider)
        if let model = providerModel {
            mergedProfile.agents[index].model = model
        }
    }

    return mergedProfile
}

func loadReviewProfile(path: String?, config: AppConfig) throws -> ReviewProfile {
    let decoder = JSONDecoder()
    let profile: ReviewProfile
    let profilePath = resolvedReviewProfilePath(for: path, config: config)

    if let profilePath, !profilePath.isEmpty {
        do {
            profile = try decoder.decode(ReviewProfile.self, from: Data(contentsOf: URL(fileURLWithPath: profilePath)))
        } catch let error as DecodingError {
            throw AIReviewerError.invalidConfig("the review profile \(profilePath) is not valid: \(describeDecodingError(error))")
        } catch {
            throw AIReviewerError.invalidConfig("the review profile \(profilePath) could not be read")
        }
    } else if let url = bundledProfileURL(name: defaultBundledProfileName(config: config)),
              FileManager.default.fileExists(atPath: url.path) {
        let data = try Data(contentsOf: url)
        profile = try decoder.decode(ReviewProfile.self, from: data)
    } else {
        profile = defaultReviewProfile(config: config)
    }

    return mergedReviewProfile(
        profile,
        with: config.instructionSet,
        for: config.resolvedAIProvider
    )
}

func loadReviewProfile(config: AppConfig) throws -> ReviewProfile {
    var profile = try loadReviewProfile(path: config.reviewProfilePath, config: config)
    if let maxDiffBytes = config.reviewDiffByteLimit {
        profile.maxDiffBytes = maxDiffBytes
    }
    try validateReviewProfile(profile, for: config)
    return profile
}
