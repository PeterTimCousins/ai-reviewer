import AppKit
import Foundation

// The command line, apart from `reviews`.

enum Command: String {
    case validate
    case status
    case activity
    case logs
    case app
    case watcher
    case reviews
    case config
    case instructionSet = "instruction-set"
    case engine
    case models
    case watch
    case materializeHead = "materialize-head"
    case reviewHead = "review-head"
    case reviewOnce = "review-once"
}

func usage() -> String {
    """
    Usage:
      --config <path> is optional everywhere: without it the app's own config is used
      (~/Library/Application Support/com.ai-reviewer/config.json).
      <commit> is a sha, a short sha, or anything git resolves from the current directory
      (HEAD, a branch). Left out, it means HEAD.

      After a commit, one command waits for its review and prints the result:
        ai-reviewer-watcher reviews wait
      Exit 0 the review finished (read the verdict), 10 it failed, 20 the reviewer cannot
      review right now, 30 still running when --timeout ran out (default 1800 seconds).
      A provider that is only busy for a moment is waited out: the review is tried again by itself.
      Is the reviewer itself healthy: ai-reviewer-watcher activity --check (0 ok, 10 attention, 20 blocked).
      Without --check it says why reviews are held up and when the next try is.
      To try a failed review again at once: ai-reviewer-watcher reviews rerun <commit> --wait

      ai-reviewer-watcher ui-snapshot <output-directory>
      ai-reviewer-watcher window-check <config> <script.js> [light|dark] [<width>x<height>]
      ai-reviewer-watcher validate --config <path>
      ai-reviewer-watcher status --config <path> [--json]
      ai-reviewer-watcher activity --config <path> [--json] [--check]
      ai-reviewer-watcher activity --config <path> dismiss-errors
      ai-reviewer-watcher logs --config <path>
      ai-reviewer-watcher app --config <path> <show|refresh|quit>
      ai-reviewer-watcher app --config <path> tab <reviews|logs|settings|instruction-set|providers>
      ai-reviewer-watcher watcher --config <path> <start|stop>
      ai-reviewer-watcher reviews --config <path> list [all|completed|failed|skipped|queued|running|pending] [--json] [--limit <count>] [--offset <count>]
      ai-reviewer-watcher reviews --config <path> list [status] --json --details --limit <count <= 100>
      ai-reviewer-watcher reviews --config <path> show [<commit>] [--json]
      ai-reviewer-watcher reviews --config <path> wait [<commit>...] [--timeout <seconds>] [--json]
      ai-reviewer-watcher reviews --config <path> run|rerun <commit> [--wait] [--timeout <seconds>] [--json]
        [--provider <provider>] [--model <model>] [--effort <effort>]
        [--agent-model <id>=<model>] [--agent-effort <id>=<effort>]
      ai-reviewer-watcher reviews --config <path> queue-pending
      ai-reviewer-watcher reviews --config <path> reconcile
      ai-reviewer-watcher config --config <path> show
      ai-reviewer-watcher config --config <path> get <dot.path>
      ai-reviewer-watcher config --config <path> set <dot.path> <json-or-string-value>
      ai-reviewer-watcher config --config <path> unset <dot.path>
      ai-reviewer-watcher config --config <path> restore-backup
      ai-reviewer-watcher instruction-set --config <path> <show|clear>
      ai-reviewer-watcher instruction-set --config <path> <export|import> <path>
      ai-reviewer-watcher engine --config <path> <show|set> [codex|cursor|openrouter|claude|antigravity]
      ai-reviewer-watcher models --config <path> list [codex|cursor|openrouter|claude|antigravity]
      ai-reviewer-watcher models --config <path> set <model> [--provider <provider>] [--effort <effort>] [--agent <id>]
      ai-reviewer-watcher watch --config <path>
      ai-reviewer-watcher materialize-head --config <path>
      ai-reviewer-watcher review-head --config <path>
      ai-reviewer-watcher review-once --config <path>
    """
}

func postAppCommand(action: String, value: String? = nil, launchIfNeeded: Bool = true) throws {
    // The checks run commands against a private home and must not reach the app the user has open.
    if ProcessInfo.processInfo.environment["AI_REVIEWER_DISABLE_APP_COMMANDS"] == "1" {
        return
    }
    let bundleIdentifier = "com.ai-reviewer"
    if launchIfNeeded && NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty {
        let appURL = installedAppURL()
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw AIReviewerError.missingPath(appURL.path)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [appURL.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AIReviewerError.commandFailed("Unable to open AI Reviewer")
        }
        usleep(500_000)
    }

    var userInfo: [String: String] = ["action": action]
    if let value {
        userInfo["value"] = value
    }
    DistributedNotificationCenter.default().postNotificationName(
        appCLICommandNotification,
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
    )
}

func validationSummary(config: AppConfig) throws -> String {
    try validatePaths(config: config)
    try validateProviderRuntime(config: config)

    let repoPath = repoURL(config: config).path
    let head = try runGit(repoPath: repoPath, arguments: ["rev-parse", "--short", "HEAD"])
    let branch = try runGit(repoPath: repoPath, arguments: ["branch", "--show-current"])
    let worktrees = try configuredWorktreeTargets(config: config)
    let profile = try loadReviewProfile(config: config)

    return """
    AI Reviewer
    repo: \(repoPath)
    reports: \(copiedReportsURL(config: config).path)
    cache: \(cacheURL(config: config).path)
    state: \(stateURL(config: config).path)
    codexHome: \(expandedPath(config.codexHome))
    aiProvider: \(config.resolvedAIProvider.rawValue)
    providerRuntime: ready
    cursorHome: \(expandedPath(config.resolvedCursorHome))
    cursorModel: \(config.resolvedCursorModel)
    cursorAPIKey: \(resolvedCursorAPIKey(config: config) == nil ? "(not configured)" : "(configured)")
    openRouterModel: \(config.resolvedOpenRouterModel)
    openRouterAPIKey: \(resolvedOpenRouterAPIKey(config: config) == nil ? "(not configured)" : "(configured)")
    claudeModel: \(config.resolvedClaudeModel ?? "(Claude Code default)")
    claudeAuth: \(resolvedClaudeCredential(config: config)?.summary ?? "(not configured)")
    antigravityModel: \(config.resolvedAntigravityModel ?? "(Antigravity default)")
    reviewProfile: \(profile.name)
    instructionSetModelOverride: \(config.instructionSet?.defaultModel ?? "(none)")
    instructionSetCodexDefaultEffort: \(config.instructionSet?.providerDefaultReasoningEffort(for: .codex) ?? "(model default)")
    instructionSetAgentsOverride: \(config.instructionSet?.agents?.count ?? 0)
    reviewProfileProvider: \(profile.resolvedProvider?.rawValue ?? "(unspecified)")
    head: \(head)
    branch: \(branch.isEmpty ? "(detached)" : branch)
    maxParallelAgentsPerReview: \(config.agentReviewConcurrency)
    maxParallelCommitReviews: \(config.commitReviewConcurrency)
    pollIntervalSeconds: \(config.pollIntervalSeconds)
    startWatcherOnLaunch: \(config.shouldStartWatcherOnLaunch)
    watchAllWorktrees: \(config.shouldWatchAllWorktrees)
    watchedWorktrees: \(worktrees.count)
    hideDockIcon: \(config.shouldHideDockIcon)
    reviewCurrentHeadOnStartup: \(config.shouldReviewCurrentHeadOnStartup)
    sweepDepth: \(config.reviewSweepDepth)
    retryFailedAfterSeconds: \(config.failedReviewRetrySeconds)
    codexTimeoutSeconds: \(config.runTimeoutSeconds)
    maxDiffBytes: \(profile.maxDiffBytes.map(String.init) ?? "unlimited")
    maxPromptSnapshotBytes: \(config.promptSnapshotByteLimit)
    maxCodexRunCacheEntries: \(config.codexRunCacheEntryLimit)
    maxBundleCacheEntries: \(config.bundleCacheEntryLimit)
    """
}

func validate(config: AppConfig) throws {
    print(try validationSummary(config: config))
}

func statusSummary(config: AppConfig) throws -> String {
    let state = try loadState(config: config)
    let profile = try loadReviewProfile(config: config)
    let provider = config.resolvedAIProvider
    let providerSelection = config.instructionSet?.engineModels?[provider.rawValue]
    let logURL = watcherLogURL()
    let logAttributes = try? FileManager.default.attributesOfItem(atPath: logURL.path)
    let logBytes = (logAttributes?[.size] as? NSNumber)?.intValue ?? 0
    let appRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.ai-reviewer").isEmpty
    let latestWatcherLine = readLogText(lineLimit: 1).trimmingCharacters(in: .whitespacesAndNewlines)
    let health = buildActivitySnapshot(config: config)

    return """
    AI Reviewer Status
    health: \(health.health.rawValue) (\(health.healthSummary) Details: `activity`.)
    watcherRunning: \(watcherIsRunningSomewhere())
    appRunning: \(appRunning)
    provider: \(provider.rawValue)
    profile: \(profile.name)
    defaultModel: \(providerSelection?.defaultModel ?? profile.defaultModel ?? "(engine default)")
    defaultReasoningEffort: \(providerSelection?.defaultReasoningEffort ?? "(model default)")
    configuredAgents: \(profile.agents.count)
    reviewed: \(state.reviewed.count)
    failed: \(state.failed.count)
    skipped: \(state.skipped?.count ?? 0)
    lastSeenHead: \(state.lastSeenHead ?? "(none)")
    trackedWorktreeHeads: \(state.worktreeHeads?.count ?? 0)
    stateUpdatedAt: \(state.updatedAt ?? "(unknown)")
    statePath: \(stateURL(config: config).path)
    watcherLogPath: \(logURL.path)
    watcherLogBytes: \(logBytes)
    latestWatcherStatus: \(latestWatcherLine)
    """
}

func jsonNullable(_ value: String?) -> Any {
    value ?? NSNull()
}

func statusJSONObject(config: AppConfig) throws -> [String: Any] {
    let state = try loadState(config: config)
    let profile = try loadReviewProfile(config: config)
    let provider = config.resolvedAIProvider
    let providerSelection = config.instructionSet?.engineModels?[provider.rawValue]
    let logURL = watcherLogURL()
    let logAttributes = try? FileManager.default.attributesOfItem(atPath: logURL.path)
    let logBytes = (logAttributes?[.size] as? NSNumber)?.intValue ?? 0
    let appRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.ai-reviewer").isEmpty
    let health = buildActivitySnapshot(config: config)

    return [
        "appRunning": appRunning,
        "provider": provider.rawValue,
        "profile": profile.name,
        "defaultModel": jsonNullable(providerSelection?.defaultModel ?? profile.defaultModel),
        "defaultReasoningEffort": jsonNullable(providerSelection?.defaultReasoningEffort),
        "configuredAgents": profile.agents.count,
        "reviewed": state.reviewed.count,
        "failed": state.failed.count,
        "skipped": state.skipped?.count ?? 0,
        "lastSeenHead": jsonNullable(state.lastSeenHead),
        "trackedWorktreeHeads": state.worktreeHeads?.count ?? 0,
        "stateUpdatedAt": jsonNullable(state.updatedAt),
        "statePath": stateURL(config: config).path,
        "watcherLogPath": logURL.path,
        "watcherLogBytes": logBytes,
        "latestWatcherStatus": readLogText(lineLimit: 1).trimmingCharacters(in: .whitespacesAndNewlines),
        "watcherRunning": watcherIsRunningSomewhere(),
        "health": health.health.rawValue,
        "healthSummary": health.healthSummary
    ]
}

func jsonText(_ value: Any) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed])
    return String(decoding: data, as: UTF8.self)
}

func configJSONObject(at path: String) throws -> [String: Any] {
    let url = URL(fileURLWithPath: expandedPath(path))
    let data = try Data(contentsOf: url)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw AIReviewerError.invalidConfig("Config root must be a JSON object")
    }
    return object
}

func isSecretConfigKey(_ key: String) -> Bool {
    let normalized = key.lowercased()
    return normalized.contains("apikey") || normalized.contains("secret") || normalized.contains("token")
}

func redactedConfigValue(_ value: Any, key: String? = nil) -> Any {
    if let key, isSecretConfigKey(key), !(value is NSNull) {
        return "(configured)"
    }
    if let dictionary = value as? [String: Any] {
        var redacted: [String: Any] = [:]
        for (nestedKey, nestedValue) in dictionary {
            redacted[nestedKey] = redactedConfigValue(nestedValue, key: nestedKey)
        }
        return redacted
    }
    if let array = value as? [Any] {
        return array.map { redactedConfigValue($0) }
    }
    return value
}

func redactedConfigObject(_ object: [String: Any]) -> [String: Any] {
    var result: [String: Any] = [:]
    for (key, value) in object {
        result[key] = redactedConfigValue(value, key: key)
    }
    return result
}

func configValue(in object: [String: Any], path: String) throws -> Any {
    let components = path.split(separator: ".").map(String.init)
    guard !components.isEmpty else {
        return object
    }
    var current: Any = object
    for component in components {
        guard let dictionary = current as? [String: Any], let next = dictionary[component] else {
            throw AIReviewerError.invalidConfig("No config value exists at '\(path)'")
        }
        current = next
    }
    return current
}

func parsedCLIJSONValue(_ rawValue: String) -> Any {
    if let data = rawValue.data(using: .utf8),
       let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
        return parsed
    }
    return rawValue
}

func settingConfigValue(_ value: Any?, path: String, in object: inout [String: Any]) throws {
    let components = path.split(separator: ".").map(String.init)
    guard let leaf = components.last else {
        throw AIReviewerError.invalidConfig("Config path cannot be empty")
    }

    func update(_ dictionary: inout [String: Any], at index: Int) throws {
        let component = components[index]
        if index == components.count - 1 {
            if let value {
                dictionary[leaf] = value
            } else {
                dictionary.removeValue(forKey: leaf)
            }
            return
        }

        var child = dictionary[component] as? [String: Any] ?? [:]
        try update(&child, at: index + 1)
        dictionary[component] = child
    }

    try update(&object, at: 0)
}

func saveConfigJSONObject(_ object: [String: Any], to path: String) throws -> AppConfig {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    let decoded: AppConfig
    do {
        decoded = try JSONDecoder().decode(AppConfig.self, from: data)
    } catch {
        throw AIReviewerError.invalidConfig(describeDecodingError(error))
    }
    try saveCLIConfig(decoded, to: path)
    return decoded
}

/// Options that each take a value. Anything else is refused, so a slip never changes more than was meant.
func cliOptions(_ names: Set<String>, in arguments: some Collection<String>) throws -> [String: String] {
    var options: [String: String] = [:]
    var rest = Array(arguments)[...]
    while let name = rest.popFirst() {
        guard names.contains(name) else {
            throw AIReviewerError.invalidConfig("Unknown option '\(name)'")
        }
        guard let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
            throw AIReviewerError.invalidConfig("\(name) needs a value")
        }
        guard options.updateValue(value, forKey: name) == nil else {
            throw AIReviewerError.invalidConfig("\(name) is there twice")
        }
    }
    return options
}

func cliProvider(_ rawValue: String?) throws -> AIProvider? {
    guard let rawValue else {
        return nil
    }
    guard let provider = AIProvider(rawValue: rawValue) else {
        throw AIReviewerError.invalidConfig("Unsupported provider '\(rawValue)'")
    }
    return provider
}

func runAppCLI(arguments: [String]) throws {
    switch arguments.first {
    case "show":
        try postAppCommand(action: "show")
        print("Opened AI Reviewer")
    case "refresh":
        try postAppCommand(action: "refresh")
        print("Refreshed the app")
    case "quit":
        try postAppCommand(action: "quit", launchIfNeeded: false)
        print("Sent app quit command")
    case "tab":
        guard arguments.count == 2, ["reviews", "logs", "settings", "instruction-set", "providers"].contains(arguments[1]) else {
            throw AIReviewerError.missingArgument(usage())
        }
        try postAppCommand(action: "tab", value: arguments[1])
        print("Switched app to \(arguments[1])")
    default:
        throw AIReviewerError.missingArgument(usage())
    }
}

func runWatcherCLI(arguments: [String]) throws {
    guard arguments.count == 1 else {
        throw AIReviewerError.missingArgument(usage())
    }
    switch arguments[0] {
    case "start":
        try postAppCommand(action: "watcher-start")
        print("Sent watcher start command")
    case "stop":
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.ai-reviewer").isEmpty else {
            print("AI Reviewer is not running")
            return
        }
        try postAppCommand(action: "watcher-stop", launchIfNeeded: false)
        print("Sent watcher stop command")
    default: throw AIReviewerError.missingArgument(usage())
    }
}

func runConfigCLI(configPath: String, arguments: [String]) throws {
    guard !arguments.contains("--show-secrets") else {
        throw AIReviewerError.invalidConfig("Provider keys are kept in the macOS keychain and are never printed.")
    }
    var object = try configJSONObject(at: configPath)
    let secret = arguments.count > 1 ? ProviderSecret(rawValue: arguments[1]) : nil
    if arguments.first == "show" || arguments.first == "get" {
        for secret in ProviderSecret.allCases where (try? storedSecret(secret)) ?? nil != nil {
            object[secret.rawValue] = "(configured)"
        }
    }
    switch arguments.first {
    case "show":
        print(try jsonText(redactedConfigObject(object)))
    case "get":
        guard arguments.count >= 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let value = try configValue(in: object, path: arguments[1])
        print(try jsonText(redactedConfigValue(value, key: arguments[1].split(separator: ".").last.map(String.init))))
    case "set":
        if let secret {
            guard arguments.count == 2 || arguments.dropFirst(2) == ["-"] else {
                throw AIReviewerError.invalidConfig(
                    "Keys are not accepted as arguments, because the shell history would keep them. "
                        + "Run `config set \(secret.rawValue)` and paste the key when asked, or pipe it in."
                )
            }
            if let other = secret.alternative, try storedSecret(other) != nil {
                print("This replaces the \(other.rawValue) that is saved now.")
            }
            try chooseSecret(readSecretFromStandardInput(named: secret.rawValue), as: secret)
            try postAppCommand(action: "key-saved", value: secret.rawValue, launchIfNeeded: false)
            print("Saved \(secret.rawValue) in the macOS keychain")
            return
        }
        guard arguments.count == 3 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let value = parsedCLIJSONValue(arguments[2])
        if arguments[1] == "repoPath", let folder = value as? String {
            // As when it is chosen in the window: another project gets a ledger of its own.
            var config = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: object))
            try config.moveToRepository(folder)
            object["statePath"] = config.statePath
        }
        try settingConfigValue(value, path: arguments[1], in: &object)
        _ = try saveConfigJSONObject(object, to: configPath)
        print("Updated \(arguments[1])")
    case "unset":
        guard arguments.count == 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        if let secret {
            try deleteStoredSecret(secret)
            guard object[secret.rawValue] != nil else {
                try postAppCommand(action: "key-removed", value: secret.rawValue, launchIfNeeded: false)
                print("Removed \(secret.rawValue) from the macOS keychain")
                return
            }
        }
        try settingConfigValue(nil, path: arguments[1], in: &object)
        _ = try saveConfigJSONObject(object, to: configPath)
        print("Removed \(arguments[1])")
    case "restore-backup":
        guard arguments.count == 1 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let configURL = URL(fileURLWithPath: expandedPath(configPath))
        let backupURL = configURL.appendingPathExtension("cli-backup")
        let backupData = try Data(contentsOf: backupURL)
        var restored = try JSONDecoder().decode(AppConfig.self, from: backupData)
        // An old backup must not bring back an old key, and a key that is in the file now has no copy anywhere else.
        let current = (try? Data(contentsOf: configURL)).flatMap { try? JSONDecoder().decode(AppConfig.self, from: $0) }
        for secret in ProviderSecret.allCases {
            restored[keyPath: secret.configField] = current?[keyPath: secret.configField]
        }
        try validateCLIConfigMutation(restored)
        try backUpConfig(configURL, as: "cli-restore-point")
        try saveConfig(restored, to: configURL)
        try postAppCommand(action: "reload-config", launchIfNeeded: false)
        print("Restored \(backupURL.path)")
    default:
        throw AIReviewerError.missingArgument(usage())
    }
}

func instructionSetJSON(_ instructionSet: InstructionSet?) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let instructionSet {
        return try encoder.encode(instructionSet)
    }
    return Data("null\n".utf8)
}

func runInstructionSetCLI(configPath: String, config: AppConfig, arguments: [String]) throws {
    var next = config
    switch arguments.first {
    case "show":
        print(String(decoding: try instructionSetJSON(config.instructionSet), as: UTF8.self))
    case "export":
        guard arguments.count == 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let url = URL(fileURLWithPath: expandedPath(arguments[1]))
        try writeData(try instructionSetJSON(config.instructionSet), to: url)
        print("Exported \(url.path)")
    case "import":
        guard arguments.count == 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let url = URL(fileURLWithPath: expandedPath(arguments[1]))
        let data = try Data(contentsOf: url)
        next.instructionSet = try JSONDecoder().decode(InstructionSet.self, from: data)
        try saveCLIConfig(next, to: configPath)
        print("Imported \(url.path)")
    case "clear":
        next.instructionSet = nil
        try saveCLIConfig(next, to: configPath)
        print("Cleared instruction set overrides")
    default:
        throw AIReviewerError.missingArgument(usage())
    }
}

func runEngineCLI(configPath: String, config: AppConfig, arguments: [String]) throws {
    switch arguments.first {
    case "show":
        print(config.resolvedAIProvider.rawValue)
    case "set":
        guard arguments.count == 2, let provider = try cliProvider(arguments[1]) else {
            throw AIReviewerError.missingArgument(usage())
        }
        var next = config
        next.aiProvider = provider.rawValue
        try saveCLIConfig(next, to: configPath)
        print("Engine set to \(provider.rawValue)")
    default:
        throw AIReviewerError.missingArgument(usage())
    }
}

func runModelsCLI(configPath: String, config: AppConfig, arguments: [String]) throws {
    switch arguments.first {
    case "list":
        let provider = try cliProvider(arguments.count > 1 ? arguments[1] : nil) ?? config.resolvedAIProvider
        for model in currentModels(for: provider, config: config) {
            if providerSupportsReasoningEffort(provider) {
                let options = reasoningEffortOptions(provider: provider, config: config, model: model)
                let efforts = options.supported.isEmpty ? "none" : options.supported.joined(separator: ",")
                print("\(model)\tdefault=\(options.defaultEffort ?? "none")\tefforts=\(efforts)")
            } else {
                print(model)
            }
        }
    case "set":
        guard arguments.count >= 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let model = arguments[1]
        let options = try cliOptions(["--provider", "--effort", "--agent"], in: arguments.dropFirst(2))
        let provider = try cliProvider(options["--provider"]) ?? config.resolvedAIProvider
        let requestedEffort = options["--effort"]
        let agentID = options["--agent"]
        if let agentID {
            let agents = try loadReviewProfile(config: config).agents.map(\.id)
            guard agents.contains(agentID) else {
                throw AIReviewerError.invalidConfig("There is no agent '\(agentID)'; choose \(agents.joined(separator: ", "))")
            }
        }
        let knownModels = currentModels(for: provider, config: config, naming: [model])
        guard knownModels.contains(model) else {
            throw AIReviewerError.invalidConfig("Model '\(model)' is not available for \(provider.rawValue)")
        }

        let effort: String?
        if providerSupportsReasoningEffort(provider) {
            let options = reasoningEffortOptions(provider: provider, config: config, model: model)
            if let requestedEffort, !options.supported.contains(requestedEffort) {
                throw AIReviewerError.invalidConfig(
                    "Effort '\(requestedEffort)' is not supported by \(model); choose \(options.supported.joined(separator: ", "))"
                )
            }
            effort = requestedEffort ?? options.defaultEffort
        } else {
            guard requestedEffort == nil else {
                throw AIReviewerError.invalidConfig("Reasoning effort only applies to Codex and Claude models")
            }
            effort = nil
        }

        var next = config
        if let agentID {
            // As in the window, so whatever is chosen there later leaves it alone.
            next.setModel(ModelChoice(provider: provider, model: model, effort: effort), forAgent: agentID)
        } else {
            var instructions = next.instructionSet ?? InstructionSet()
            var selection = instructions.engineModels?[provider.rawValue] ?? InstructionSetEngineModelSelection()
            selection.defaultModel = model
            selection.defaultReasoningEffort = effort
            instructions.engineModels = instructions.engineModels ?? [:]
            instructions.engineModels?[provider.rawValue] = selection
            next.instructionSet = instructions
        }
        try saveCLIConfig(next, to: configPath)
        print("Set \(agentID.map { "agent \($0)" } ?? "default") \(provider.rawValue) model to \(model)\(effort.map { " at \($0)" } ?? "")")
    default:
        throw AIReviewerError.missingArgument(usage())
    }
}
