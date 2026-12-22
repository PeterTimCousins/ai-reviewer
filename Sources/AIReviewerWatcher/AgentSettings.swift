import Foundation

// Which agents review a commit, and on what. The review profile lists the agents a project starts with; what is
// changed in the window is kept beside it in the settings, so a newer profile still reaches everything untouched.

struct ModelChoice: Equatable, Sendable {
    var provider: AIProvider
    var model: String?
    var effort: String?
}

extension AppConfig {
    func using(_ provider: AIProvider) -> AppConfig {
        var config = self
        config.aiProvider = provider.rawValue
        return config
    }

    /// The model an agent runs on, or what every agent without one of its own runs on.
    func modelChoice(for agent: ReviewAgentProfile?, in profile: ReviewProfile) -> ModelChoice {
        let provider = agent?.ownProvider ?? resolvedAIProvider
        let config = using(provider)
        var profile = profile
        if provider != resolvedAIProvider {
            profile.defaultModel = instructionSet?.resolvedProviderDefaultModel(for: provider)
        }
        let model = resolvedReviewModel(config: config, profile: profile, agent: agent)
        return ModelChoice(
            provider: provider, model: model,
            effort: resolvedReviewReasoningEffort(config: config, profile: profile, agent: agent, model: model)
        )
    }

    /// Every engine a review may need. A review with a gap in it is not finished, so each of them matters.
    func enginesInUse() -> Set<AIProvider> {
        guard let profile = try? loadReviewProfile(config: self) else {
            return [resolvedAIProvider]
        }
        let engines = Set(profile.agents.filter(\.isOn).map { $0.ownProvider ?? resolvedAIProvider })
        return engines.isEmpty ? [resolvedAIProvider] : engines
    }

    private mutating func editInstructions(_ edit: (inout InstructionSet) -> Void) {
        var instructions = instructionSet ?? InstructionSet()
        edit(&instructions)
        instructionSet = instructions
    }

    mutating func editAgent(_ id: String, _ edit: (inout InstructionSetAgentConfig) -> Void) {
        editInstructions { instructions in
            var agent = instructions.agents?[id] ?? InstructionSetAgentConfig()
            edit(&agent)
            instructions.agents = instructions.agents ?? [:]
            instructions.agents?[id] = agent.isEmpty ? nil : agent
        }
    }

    /// Moves every agent to one model, apart from those given a model of their own.
    mutating func setModelForEveryAgent(_ choice: ModelChoice) {
        let engine = choice.provider.rawValue
        aiProvider = engine
        editInstructions { instructions in
            var selection = instructions.engineModels?[engine] ?? InstructionSetEngineModelSelection()
            selection.defaultModel = choice.model
            selection.defaultReasoningEffort = choice.effort
            let own = Set((instructions.agents ?? [:]).filter { $0.value.provider.flatMap(AIProvider.init(rawValue:)) != nil }.keys)
            selection.agents = selection.agents?.filter { own.contains($0.key) }
            selection.agentReasoningEfforts = selection.agentReasoningEfforts?.filter { own.contains($0.key) }
            instructions.engineModels = instructions.engineModels ?? [:]
            instructions.engineModels?[engine] = selection
            for (id, var agent) in instructions.agents ?? [:] where !own.contains(id) {
                agent.providerModels?[engine] = nil
                agent.model = nil
                instructions.agents?[id] = agent.isEmpty ? nil : agent
            }
        }
    }

    /// Gives one agent a model of its own, or with nil the same one as the others.
    mutating func setModel(_ choice: ModelChoice?, forAgent id: String) {
        let engine = (choice?.provider ?? resolvedAIProvider).rawValue
        if let before = instructionSet?.agents?[id]?.provider, before != engine {
            instructionSet?.engineModels?[before]?.agents?[id] = nil
            instructionSet?.engineModels?[before]?.agentReasoningEfforts?[id] = nil
        }
        let shared = followingTheOthers(id)
        editAgent(id) { agent in
            agent.provider = choice?.provider.rawValue ?? shared
            agent.model = nil
            agent.providerModels?[engine] = nil
        }
        let fromProfile = instructionSet?.engineModels?[engine] == nil ? modelsFromProfile(for: choice?.provider ?? resolvedAIProvider) : [:]
        editInstructions { instructions in
            guard choice != nil || instructions.engineModels?[engine] != nil || fromProfile[id] != nil else {
                return
            }
            var selection = instructions.engineModels?[engine] ?? InstructionSetEngineModelSelection()
            selection.agents = selection.agents ?? fromProfile
            selection.agents?[id] = choice?.model
            selection.agentReasoningEfforts = selection.agentReasoningEfforts ?? [:]
            selection.agentReasoningEfforts?[id] = choice?.effort
            instructions.engineModels = instructions.engineModels ?? [:]
            instructions.engineModels?[engine] = selection
        }
    }

    /// What to save for an agent that runs on the same engine as the others: nothing, unless the profile says otherwise.
    private func followingTheOthers(_ id: String) -> String? {
        profileAgents(config: self).first { $0.id == id }?.ownProvider == nil ? nil : InstructionSetAgentConfig.sharedProvider
    }

    /// The models the profile gives to agents. They no longer count once anything is chosen for that provider here,
    /// so the first choice takes them along. Otherwise changing one agent would change the others too.
    private func modelsFromProfile(for provider: AIProvider) -> [String: String] {
        let agents = (try? loadReviewProfile(config: self))?.agents ?? []
        return agents.reduce(into: [:]) { models, agent in
            if (agent.ownProvider ?? resolvedAIProvider) == provider {
                models[agent.id] = compatibleModel(agent.model, for: provider)
            }
        }
    }

    mutating func addAgent(title: String, instructions text: String) -> String {
        var id = sanitizedReportFilenameComponent(title.lowercased()).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        id = id.isEmpty ? "agent" : String(id.prefix(40))
        // Reports name the category, so one that another agent has would give this agent its findings.
        // Removed ones count too: they can come back.
        let others = (instructionSet?.addedAgents ?? []) + profileAgents(config: self)
        let taken = Set(others.flatMap { [$0.id, $0.category] }).union((instructionSet?.agents ?? [:]).keys)
        let base = id
        var number = 2
        while taken.contains(id) {
            id = "\(base)-\(number)"
            number += 1
        }
        editInstructions {
            $0.addedAgents = ($0.addedAgents ?? []) + [
                ReviewAgentProfile(id: id, title: title, category: id, instructions: text, alwaysRun: true)
            ]
        }
        return id
    }

    /// Saves what the editor shows. What matches the profile is not kept here, so a newer profile still reaches it.
    /// `folders` is nil for every commit. They only count when the choice of when to run was changed.
    mutating func saveAgent(
        _ id: String, title: String, instructions text: String, changingWhen: Bool, folders: [String]?
    ) throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw AIReviewerError.invalidConfig("Give the agent a name.")
        }
        guard !text.isEmpty else {
            throw AIReviewerError.invalidConfig("Say what the agent should look for.")
        }
        guard !changingWhen || folders?.isEmpty != true else {
            throw AIReviewerError.invalidConfig("Add at least one folder, or run it on every commit.")
        }
        if let index = instructionSet?.addedAgents?.firstIndex(where: { $0.id == id }) {
            instructionSet?.addedAgents?[index].title = title
            instructionSet?.addedAgents?[index].instructions = text
            if changingWhen {
                instructionSet?.addedAgents?[index].alwaysRun = folders == nil
                instructionSet?.addedAgents?[index].runIfPathPrefixes = folders
            }
            return
        }
        guard let original = profileAgents(config: self).first(where: { $0.id == id }) else {
            throw AIReviewerError.invalidConfig("There is no agent called \(id).")
        }
        editAgent(id) { agent in
            agent.title = title == original.title ? nil : title
            agent.instructions = text == original.instructions.trimmingCharacters(in: .whitespacesAndNewlines) ? nil : text
            if changingWhen {
                let asBefore = folders == nil ? original.shouldAlwaysRun
                    : !original.shouldAlwaysRun && original.runIfPathPrefixes == folders
                        && original.runIfPathContains == nil && original.runIfDiffContains == nil
                agent.alwaysRun = asBefore ? nil : folders == nil
                agent.runIfPathPrefixes = asBefore ? nil : folders
            }
        }
    }

    /// Moves everything that ran on one engine to another, on the model last chosen for that one.
    mutating func switchEngine(from old: AIProvider, to new: AIProvider) {
        let moving = ((try? loadReviewProfile(config: self).agents) ?? []).filter { $0.ownProvider == old }
        if resolvedAIProvider == old {
            aiProvider = new.rawValue
        }
        // Without an engine of its own an agent goes to the shared one, which may be a third. The models chosen on the
        // old one are kept for when everything moves back.
        let own = resolvedAIProvider == new ? nil : new.rawValue
        for agent in moving {
            let shared = followingTheOthers(agent.id)
            editAgent(agent.id) { $0.provider = own ?? shared }
        }
    }

    /// Everything about it is kept, so bringing it back brings back all of it.
    mutating func removeAgent(_ id: String) {
        editAgent(id) { $0.removed = true }
    }
}

/// The agents as the profile has them, before any change made here.
func profileAgents(config: AppConfig) -> [ReviewAgentProfile] {
    var original = config
    original.instructionSet = nil
    return (try? loadReviewProfile(path: config.reviewProfilePath, config: original).agents) ?? []
}
