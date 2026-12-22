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
            let own = Set((instructions.agents ?? [:]).filter { $0.value.provider != nil }.keys)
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
        editAgent(id) { agent in
            agent.provider = choice?.provider.rawValue
            agent.model = nil
            agent.providerModels?[engine] = nil
        }
        editInstructions { instructions in
            guard choice != nil || instructions.engineModels?[engine] != nil else {
                return
            }
            var selection = instructions.engineModels?[engine] ?? InstructionSetEngineModelSelection()
            selection.agents = selection.agents ?? [:]
            selection.agents?[id] = choice?.model
            selection.agentReasoningEfforts = selection.agentReasoningEfforts ?? [:]
            selection.agentReasoningEfforts?[id] = choice?.effort
            instructions.engineModels = instructions.engineModels ?? [:]
            instructions.engineModels?[engine] = selection
        }
    }

    mutating func addAgent(title: String, instructions text: String) -> String {
        var id = sanitizedReportFilenameComponent(title.lowercased()).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        id = id.isEmpty ? "agent" : String(id.prefix(40))
        let taken = Set((instructionSet?.addedAgents ?? []).map(\.id))
            .union((instructionSet?.agents ?? [:]).keys)
            .union((try? loadReviewProfile(path: reviewProfilePath, config: self).agents.map(\.id)) ?? [])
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
        for agent in (try? loadReviewProfile(config: self).agents) ?? [] where agent.ownProvider == old {
            setModel(nil, forAgent: agent.id)
        }
        if resolvedAIProvider == old {
            aiProvider = new.rawValue
        }
    }

    /// One that came with the profile can be brought back later. One that was added here is gone.
    mutating func removeAgent(_ id: String) {
        setModel(nil, forAgent: id)
        let added = instructionSet?.addedAgents?.contains { $0.id == id } ?? false
        editInstructions { instructions in
            instructions.addedAgents = instructions.addedAgents?.filter { $0.id != id }
            for engine in (instructions.engineModels ?? [:]).keys where added {
                instructions.engineModels?[engine]?.agents?[id] = nil
                instructions.engineModels?[engine]?.agentReasoningEfforts?[id] = nil
            }
            if added {
                instructions.agents?[id] = nil
            }
        }
        if !added {
            editAgent(id) { $0.removed = true }
        }
    }
}

/// The agents as the profile has them, before any change made here.
func profileAgents(config: AppConfig) -> [ReviewAgentProfile] {
    var original = config
    original.instructionSet = nil
    return (try? loadReviewProfile(path: config.reviewProfilePath, config: original).agents) ?? []
}
