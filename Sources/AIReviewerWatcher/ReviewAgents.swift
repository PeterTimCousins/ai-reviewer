import CryptoKit
import Foundation

/// What the specialists that did finish wrote, kept while a review is incomplete. The next try then asks only
/// the ones that are missing, rather than paying for all of them again.
struct FinishedAgents: Sendable {
    let directory: URL
    let bundleURL: URL

    init(config: AppConfig, bundleURL: URL) {
        // By commit alone: the bundle is also named after the worktree, which can change between two tries.
        let commit = bundleURL.lastPathComponent.split(separator: "-").last.map(String.init) ?? bundleURL.lastPathComponent
        directory = finishedAgentsURL(config: config).appendingPathComponent(commit, isDirectory: true)
        self.bundleURL = bundleURL
    }

    /// The same question to the same model has the same key; any change to either is asked afresh.
    private func url(profile: ReviewProfile, agent: ReviewAgentProfile, selection: AgentExecution) -> URL {
        var hash = SHA256()
        for part in [selection.provider.rawValue, selection.model ?? "", selection.effort ?? "",
                     profile.globalInstructions, agent.id, agent.category, agent.instructions] {
            hash.update(data: Data(part.utf8))
            hash.update(data: Data([0]))
        }
        for name in ["diff.patch", "context.txt"] {
            hash.update(data: (try? Data(contentsOf: bundleURL.appendingPathComponent(name))) ?? Data())
            hash.update(data: Data([0]))
        }
        return directory.appendingPathComponent(hash.finalize().map { String(format: "%02x", $0) }.joined() + ".md")
    }

    /// An answer that an older version accepted has to pass today's check too.
    func output(profile: ReviewProfile, agent: ReviewAgentProfile, selection: AgentExecution) -> String? {
        readTextFileIfPresent(path: url(profile: profile, agent: agent, selection: selection).path)
            .flatMap { agentOutputIsUsable($0) ? $0 : nil }
    }

    func keep(_ output: String, profile: ReviewProfile, agent: ReviewAgentProfile, selection: AgentExecution) {
        try? writeData(Data(output.utf8), to: url(profile: profile, agent: agent, selection: selection))
    }

    func clear(config: AppConfig) {
        try? removeCacheItemDirectly(at: directory, under: finishedAgentsURL(config: config))
    }
}

func finishedAgentsURL(config: AppConfig) -> URL {
    cacheURL(config: config).appendingPathComponent("finished-agents", isDirectory: true)
}

private final class AgentResults: @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [Int: String] = [:]
    private var failures: [Int: Error] = [:]
    private var stopped: Set<AIProvider> = []
    private var interrupted = false

    /// True once a failure means the remaining specialists on that engine would fail the same way.
    func isStopped(_ engine: AIProvider?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return interrupted || engine.map(stopped.contains) ?? false
    }

    func finish(_ index: Int, _ output: String) {
        lock.lock()
        outputs[index] = output
        lock.unlock()
    }

    func fail(_ index: Int, _ error: Error, on engine: AIProvider?) {
        lock.lock()
        failures[index] = error
        if case AIReviewerError.interrupted = error {
            interrupted = true
        } else if failureStopsEveryAgent(error), let engine {
            stopped.insert(engine)
        }
        lock.unlock()
    }

    /// Every specialist's output, or an error that says which ones are missing. A review with a gap in it is
    /// never passed off as a finished one.
    func complete(_ agents: [ReviewAgentProfile], settings: [String: AgentExecution]) throws -> [(agent: ReviewAgentProfile, output: String)] {
        lock.lock()
        defer { lock.unlock() }
        let missing = agents.indices.filter { outputs[$0] == nil }
        guard !missing.isEmpty else {
            return agents.enumerated().map { ($1, outputs[$0] ?? "") }
        }
        if failures.values.contains(where: { if case AIReviewerError.interrupted = $0 { return true } else { return false } }) {
            throw AIReviewerError.interrupted
        }
        let ordered = failures.sorted { $0.key < $1.key }
        // The one that stops everything explains the rest.
        let cause = ordered.first { failureStopsEveryAgent($0.value) } ?? ordered.first
        let engine = cause.flatMap { settings[agents[$0.key].id]?.provider }
        guard missing.count < agents.count, let cause else {
            let message = cause.map { "\($0.value)" } ?? "No specialist finished."
            throw AIReviewerError.engineFailed(engine, message)
        }
        let names = missing.map { agents[$0].id }.joined(separator: ", ")
        throw AIReviewerError.engineFailed(
            engine,
            "\(missing.count) of \(agents.count) specialists did not finish (\(names)), so the review is incomplete.\n"
                + "\(agents[cause.key].id): \(cause.value)"
        )
    }
}

private func failureStopsEveryAgent(_ error: Error) -> Bool {
    if case AIReviewerError.interrupted = error {
        return true
    }
    return diagnoseReviewerError("\(error)", sha: "").severity == .blocking
}

func runProfileAgents(
    settings: [String: AgentExecution],
    config: AppConfig,
    bundleURL: URL,
    projectURL: URL,
    profile: ReviewProfile,
    agents: [ReviewAgentProfile],
    runURL: URL,
    reuse: FinishedAgents?
) throws -> [(agent: ReviewAgentProfile, output: String)] {
    guard !agents.isEmpty else {
        return []
    }
    let parallelism = max(1, min(config.agentReviewConcurrency, agents.count))
    let results = AgentResults()
    let finished = reuse ?? FinishedAgents(config: config, bundleURL: bundleURL)

    print("profileAgents: \(agents.map(\.id).joined(separator: ","))")
    print("profileAgentParallelism: \(parallelism)")
    print("reviewEngine: \(Set(agents.compactMap { settings[$0.id]?.provider.rawValue }).sorted().joined(separator: ","))")
    print("defaultProfileModel: \(profile.defaultModel ?? "default")")

    for (index, agent) in agents.enumerated() {
        try? FileManager.default.removeItem(at: agentOutputURL(bundleURL: bundleURL, index: index, agent: agent))
    }
    try? writeData(JSONEncoder().encode(agents.map(\.id)), to: plannedAgentsURL(bundleURL: bundleURL))

    let sharing = SharedPrompts(agents: agents.compactMap { settings[$0.id] })
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = parallelism
    for (index, agent) in agents.enumerated() {
        queue.addOperation {
            guard !results.isStopped(settings[agent.id]?.provider) else {
                return
            }
            do {
                guard let selection = settings[agent.id] else {
                    throw AIReviewerError.invalidConfig("Missing model settings for \(agent.id)")
                }
                if let earlier = reuse?.output(profile: profile, agent: agent, selection: selection) {
                    print("profileAgentReused: \(agent.id)")
                    try? writeData(Data(earlier.utf8), to: agentOutputURL(bundleURL: bundleURL, index: index, agent: agent))
                    results.finish(index, earlier)
                    return
                }
                let output = try runProfileAgent(
                    index: index, agent: agent, selection: selection,
                    config: config, bundleURL: bundleURL, projectURL: projectURL, profile: profile, runURL: runURL, sharing: sharing
                )
                finished.keep(output, profile: profile, agent: agent, selection: selection)
                results.finish(index, output)
            } catch {
                print("profileAgentFailed: \(agent.id): \(conciseAgentFailureMessage(error))")
                results.fail(index, error, on: settings[agent.id]?.provider)
            }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    return try results.complete(agents, settings: settings)
}

/// Where an agent's answer is written. It exists once the agent has finished, which is how progress is shown.
func agentOutputURL(bundleURL: URL, index: Int, agent: ReviewAgentProfile) -> URL {
    bundleURL.appendingPathComponent("agent-\(index + 1)-\(safeFilenameComponent(agent.id, fallback: "agent")).md")
}

/// The agents of the review that is running or ran last in this bundle, in order.
func plannedAgentsURL(bundleURL: URL) -> URL {
    bundleURL.appendingPathComponent("agents.json")
}

/// Runs one specialist, and once more if it stumbles. Not after a timeout, which would double a long wait, and
/// not when the engine itself is unavailable.
private func runProfileAgent(
    index: Int, agent: ReviewAgentProfile, selection: AgentExecution,
    config shared: AppConfig, bundleURL: URL, projectURL: URL, profile: ReviewProfile, runURL: URL, sharing: SharedPrompts
) throws -> String {
    let config = shared.using(selection.provider)
    let outputURL = agentOutputURL(bundleURL: bundleURL, index: index, agent: agent)
    let name = String(outputURL.deletingPathExtension().lastPathComponent.dropFirst("agent-".count))
    let agentURL = runURL.appendingPathComponent(name, isDirectory: true)
    let prompt = try profileAgentPrompt(config: config, bundleURL: bundleURL, projectURL: projectURL, profile: profile, agent: agent)
    let launchDelay = cursorLaunchStaggerDelay(index: index, config: config)
    if launchDelay > 0 {
        usleep(launchDelay)
    }

    func attempt() throws -> String {
        try? FileManager.default.removeItem(at: outputURL)
        let logURL = bundleURL.appendingPathComponent("agent-\(name).log")
        try keepingKeysOut(in: agentURL, log: logURL, output: outputURL) { logURL, outputURL, keys in
            try runReviewExecution(
                config: config, projectURL: projectURL, prompt: prompt, sharing: sharing,
                model: selection.model, reasoningEffort: selection.effort, outputURL: outputURL, logURL: logURL,
                homeURL: agentURL.appendingPathComponent("home"), tmpURL: agentURL.appendingPathComponent("tmp"), keys: keys
            )
            let output = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
            guard agentOutputIsUsable(output) else {
                // Without the keys before it is cut short, because part of one would not be recognised.
                let start = removing(keys.all, from: output).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
                throw AIReviewerError.commandFailed(
                    start.isEmpty ? "\(agent.id) returned nothing." : "\(agent.id) \(unusableAnswerNote): \(start)"
                )
            }
        }
        return String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
    }

    do {
        return try attempt()
    } catch {
        guard !failureStopsEveryAgent(error), diagnoseReviewerError("\(error)", sha: "").kind != "timeout" else {
            throw error
        }
        print("profileAgentRetry: \(agent.id): \(conciseAgentFailureMessage(error))")
        usleep(750_000)
        return try attempt()
    }
}

let unusableAnswerNote = "returned neither findings nor NO_ISSUES"

/// A specialist has answered when it reports findings, or says there are none and nothing else. Anything else, such as
/// "I could not read the diff" with or without NO_ISSUES after it, is a failed run and not a pass.
func agentOutputIsUsable(_ output: String) -> Bool {
    output.components(separatedBy: .newlines).contains { parsedFinding($0) != nil }
        || output.range(of: #"^\W*no[ _-]?issues?(\W+found)?\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil
}

private func conciseAgentFailureMessage(_ error: Error) -> String {
    let text = "\(error)".replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    return text.count <= 240 ? text : "\(text.prefix(237))..."
}
