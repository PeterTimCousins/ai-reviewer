import Foundation

// Only these fields cross the CLI/app boundary. Credentials and saved settings stay in the app.
struct ReviewOverrides: Codable, Sendable, Equatable {
    var provider: String?
    var model: String?
    var effort: String?
    var models: [String: String] = [:]
    var efforts: [String: String] = [:]

    mutating func add(_ flag: String, _ value: String) throws {
        switch flag {
        case "--provider" where provider == nil: provider = value
        case "--model" where model == nil: model = value
        case "--effort" where effort == nil: effort = value
        case "--agent-model", "--agent-effort":
            let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw AIReviewerError.invalidReviewOption("\(flag) requires agent=value")
            }
            let id = String(parts[0])
            let previous = flag == "--agent-model"
                ? models.updateValue(String(parts[1]), forKey: id)
                : efforts.updateValue(String(parts[1]), forKey: id)
            guard previous == nil else {
                throw AIReviewerError.invalidReviewOption("Duplicate \(flag) for \(id)")
            }
        default:
            throw AIReviewerError.invalidReviewOption("Duplicate \(flag)")
        }
    }

    func prepare(_ base: AppConfig) throws -> PreparedReview {
        var config = base
        let engine = try cliProvider(provider) ?? base.resolvedAIProvider
        config.aiProvider = engine.rawValue
        let profile = try loadReviewProfile(config: config)
        let ids = Set(profile.agents.map(\.id))
        for id in Set(models.keys).union(efforts.keys) where !ids.contains(id) {
            throw AIReviewerError.invalidReviewOption("Unknown agent '\(id)' in \(profile.name)")
        }
        // Naming an engine or a model for the whole review puts every agent on it. Otherwise each keeps its own.
        func engineOf(_ agent: ReviewAgentProfile) -> AIProvider {
            provider == nil && model == nil ? agent.ownProvider ?? engine : engine
        }
        var named: [AIProvider: [String]] = [:]
        if let model {
            named[engine] = [model]
        }
        for agent in profile.agents {
            if let name = models[agent.id] {
                named[engineOf(agent), default: []].append(name)
            }
        }
        for (engine, names) in named {
            let known = currentModels(for: engine, config: config, naming: names)
            for name in names where !known.contains(name) {
                throw AIReviewerError.invalidReviewOption("Model '\(name)' is not available for \(engine.rawValue)")
            }
        }
        var settings: [String: AgentExecution] = [:]
        for var agent in profile.agents {
            let engine = engineOf(agent)
            if agent.ownProvider != engine {
                agent.provider = nil
            }
            let agentConfig = config.using(engine)
            let chosen = models[agent.id] ?? model ?? config.modelChoice(for: agent, in: profile).model
            // An effort for the whole review does not apply to an engine that has none.
            let requested = efforts[agent.id] ?? (agent.ownProvider == nil || providerSupportsReasoningEffort(engine) ? effort : nil)
            if let requested, !reasoningEffortOptions(provider: engine, config: config, model: chosen).supported.contains(requested) {
                throw AIReviewerError.invalidReviewOption("Unsupported effort '\(requested)' for \(agent.id) (\(chosen ?? engine.rawValue))")
            }
            let level = requested ?? resolvedReviewReasoningEffort(config: agentConfig, profile: profile, agent: agent, model: chosen)
            settings[agent.id] = AgentExecution(provider: engine, model: chosen, effort: level)
        }
        return PreparedReview(config: config, profile: profile, settings: settings)
    }
}

struct AgentExecution: Codable, Sendable, Equatable {
    let provider: AIProvider
    let model: String?
    let effort: String?

    var json: [String: Any] {
        ["provider": provider.rawValue, "model": jsonNullable(model), "effort": jsonNullable(effort)]
    }
}

struct PreparedReview: Sendable {
    let config: AppConfig
    let profile: ReviewProfile
    let settings: [String: AgentExecution]
}

struct ReviewCommand: Codable {
    let id: UUID
    let ledgerKey: String
    let overrides: ReviewOverrides

    // A distributed notification is one-way. Confirm the app accepted this exact request
    // before reporting success (including when an older app is still running).
    var receipt: URL { appSupportURL().appendingPathComponent("queue-\(id.uuidString).reply") }

    var isPending: Bool { (try? Data(contentsOf: receipt))?.isEmpty == true }

    var rejection: String? {
        guard let reply = try? String(contentsOf: receipt, encoding: .utf8),
              !reply.isEmpty, reply != "accepted" else { return nil }
        return reply
    }

    func submit() throws {
        let payload = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        try writeData(Data(), to: receipt)
        if ProcessInfo.processInfo.environment["AI_REVIEWER_DISABLE_APP_COMMANDS"] == "1" { return }
        try postAppCommand(action: "reviews-submit", value: payload)
        for _ in 0..<200 {
            if let reply = try? String(contentsOf: receipt, encoding: .utf8), !reply.isEmpty {
                guard reply == "accepted" else { throw AIReviewerError.commandFailed(reply) }
                return
            }
            usleep(50_000)
        }
        throw AIReviewerError.commandFailed("No queue confirmation. Check reviews show and ensure the updated app is running.")
    }
}
