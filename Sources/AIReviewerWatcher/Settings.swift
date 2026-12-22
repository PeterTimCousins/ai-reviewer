import Foundation

// The settings file: what is in it, and reading and saving it.

enum AIProvider: String, Codable, Sendable, CaseIterable {
    case codex
    case cursor
    case openrouter
    case claude
    case antigravity
}

struct AppConfig: Codable, Sendable {
    var repoPath: String
    var reportsPath: String
    var maxParallelReviews: Int
    var maxParallelCommitReviews: Int?
    var pollIntervalSeconds: Int
    var codexHome: String
    var reviewCachePath: String
    var maxSnapshotBytes: Int?
    var codexModel: String?
    var aiProvider: String?
    var cursorHome: String?
    var cursorModel: String?
    var cursorAPIKey: String?
    var openRouterModel: String?
    var openRouterAPIKey: String?
    var claudeModel: String?
    var claudeOAuthToken: String?
    var claudeAPIKey: String?
    var antigravityModel: String?
    var reviewProfilePath: String?
    var instructionSet: InstructionSet?
    var maxDiffBytes: Int?
    var statePath: String?
    var reviewCurrentHeadOnStartup: Bool?
    var startWatcherOnLaunch: Bool?
    var watchAllWorktrees: Bool?
    var hideDockIcon: Bool?
    var sweepDepth: Int?
    var retryFailedAfterSeconds: Int?
    var codexTimeoutSeconds: Int?
    var maxPromptSnapshotBytes: Int?
    var maxCodexRunCacheEntries: Int?
    var maxBundleCacheEntries: Int?

    var snapshotByteLimit: Int {
        max(1, maxSnapshotBytes ?? 200_000)
    }

    var promptSnapshotByteLimit: Int {
        max(1, maxPromptSnapshotBytes ?? 150_000)
    }

    var reviewDiffByteLimit: Int? {
        guard let maxDiffBytes, maxDiffBytes > 0 else {
            return nil
        }
        return maxDiffBytes
    }

    var shouldReviewCurrentHeadOnStartup: Bool {
        reviewCurrentHeadOnStartup ?? false
    }

    var shouldStartWatcherOnLaunch: Bool {
        startWatcherOnLaunch ?? true
    }

    var shouldWatchAllWorktrees: Bool {
        watchAllWorktrees ?? false
    }

    var shouldHideDockIcon: Bool {
        hideDockIcon ?? true
    }

    var reviewSweepDepth: Int {
        max(1, sweepDepth ?? 50)
    }

    var failedReviewRetrySeconds: Int {
        max(0, retryFailedAfterSeconds ?? 3_600)
    }

    var codexRunTimeoutSeconds: Int {
        max(30, codexTimeoutSeconds ?? 1_800)
    }

    var commitReviewConcurrency: Int {
        max(1, maxParallelCommitReviews ?? 1)
    }

    var agentReviewConcurrency: Int {
        max(1, maxParallelReviews)
    }

    var codexRunCacheEntryLimit: Int {
        max(0, maxCodexRunCacheEntries ?? 0)
    }

    var bundleCacheEntryLimit: Int {
        max(1, maxBundleCacheEntries ?? 200)
    }

    var codexRunCacheMinimumAgeSeconds: TimeInterval {
        3_600
    }

    var resolvedAIProvider: AIProvider {
        if let aiProvider, let provider = AIProvider(rawValue: aiProvider) {
            return provider
        }

        return .codex
    }

    var resolvedCursorHome: String {
        cursorHome ?? "~/.cursor"
    }

    var resolvedCursorModel: String {
        cursorModel ?? "composer-2.5"
    }

    var resolvedOpenRouterModel: String {
        let model = openRouterModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        return model?.isEmpty == false ? model! : "deepseek/deepseek-v4-pro"
    }

    var resolvedClaudeModel: String? {
        compatibleModel(claudeModel, for: .claude)
    }

    var resolvedAntigravityModel: String? {
        compatibleModel(antigravityModel, for: .antigravity)
    }
}

func defaultConfig() -> AppConfig {
    AppConfig(
        repoPath: "",
        reportsPath: "tmp_docs/reviews",
        maxParallelReviews: 1,
        maxParallelCommitReviews: 1,
        pollIntervalSeconds: 10,
        codexHome: "~/.codex",
        reviewCachePath: "~/Library/Caches/com.ai-reviewer",
        maxSnapshotBytes: 200_000,
        codexModel: nil,
        aiProvider: AIProvider.codex.rawValue,
        cursorHome: "~/.cursor",
        cursorModel: "composer-2.5",
        cursorAPIKey: nil,
        openRouterModel: "deepseek/deepseek-v4-pro",
        openRouterAPIKey: nil,
        claudeModel: nil,
        claudeOAuthToken: nil,
        claudeAPIKey: nil,
        antigravityModel: nil,
        reviewProfilePath: nil,
        instructionSet: nil,
        maxDiffBytes: nil,
        statePath: nil,
        reviewCurrentHeadOnStartup: false,
        startWatcherOnLaunch: true,
        watchAllWorktrees: false,
        hideDockIcon: true,
        sweepDepth: 50,
        retryFailedAfterSeconds: 3_600,
        codexTimeoutSeconds: 1_800,
        maxPromptSnapshotBytes: 150_000,
        maxCodexRunCacheEntries: 0,
        maxBundleCacheEntries: 200
    )
}

func loadConfig(path: String) throws -> AppConfig {
    let expanded = expandedPath(path)
    guard let data = FileManager.default.contents(atPath: expanded) else {
        throw AIReviewerError.unreadableConfig(expanded)
    }

    var config: AppConfig
    do {
        config = try JSONDecoder().decode(AppConfig.self, from: data)
    } catch {
        throw AIReviewerError.invalidConfig(describeDecodingError(error))
    }
    migratePlaintextSecrets(in: &config, configURL: URL(fileURLWithPath: expanded))
    return config
}

/// Keys never reach the app's config file: any that are set here go to the keychain instead.
func saveConfig(_ config: AppConfig, to url: URL) throws {
    var config = config
    if isDefaultConfigURL(url) {
        try config.moveSecretsToKeychain()
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(config)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try writePrivateFile(data, to: url)
}

/// The config describes private projects and prompts, so it and its backups are readable only by the owner.
func writePrivateFile(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

/// Tightens config files written by older builds, which were created world-readable.
func restrictConfigFilePermissions(configURL: URL) {
    for url in configFileFamily(configURL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

func validateCLIConfigMutation(_ config: AppConfig) throws {
    if let configuredProvider = config.aiProvider, AIProvider(rawValue: configuredProvider) == nil {
        throw AIReviewerError.invalidConfig("Unsupported provider '\(configuredProvider)'")
    }
    guard config.maxParallelReviews > 0 else {
        throw AIReviewerError.invalidConfig("maxParallelReviews must be greater than zero")
    }
    if let maxParallelCommitReviews = config.maxParallelCommitReviews, maxParallelCommitReviews <= 0 {
        throw AIReviewerError.invalidConfig("maxParallelCommitReviews must be greater than zero")
    }
    guard config.pollIntervalSeconds > 0 else {
        throw AIReviewerError.invalidConfig("pollIntervalSeconds must be greater than zero")
    }

    for provider in AIProvider.allCases where providerSupportsReasoningEffort(provider) {
        guard let selection = config.instructionSet?.engineModels?[provider.rawValue] else {
            continue
        }
        if let effort = selection.defaultReasoningEffort {
            guard let model = selection.defaultModel else {
                throw AIReviewerError.invalidConfig("\(provider.rawValue) defaultReasoningEffort requires defaultModel")
            }
            let options = reasoningEffortOptions(provider: provider, config: config, model: model)
            guard options.supported.contains(effort) else {
                throw AIReviewerError.invalidConfig("Effort '\(effort)' is not supported by \(model)")
            }
        }
        for (agentID, effort) in selection.agentReasoningEfforts ?? [:] {
            guard let model = selection.agents?[agentID] ?? selection.defaultModel else {
                throw AIReviewerError.invalidConfig("\(provider.rawValue) effort for agent '\(agentID)' requires a model")
            }
            let options = reasoningEffortOptions(provider: provider, config: config, model: model)
            guard options.supported.contains(effort) else {
                throw AIReviewerError.invalidConfig("Effort '\(effort)' is not supported by \(model) for agent '\(agentID)'")
            }
        }
    }
}

func saveCLIConfig(_ config: AppConfig, to path: String) throws {
    try validateCLIConfigMutation(config)
    let url = URL(fileURLWithPath: expandedPath(path))
    if FileManager.default.fileExists(atPath: url.path), let existing = try? Data(contentsOf: url) {
        try writePrivateFile(existing, to: url.appendingPathExtension("cli-backup"))
    }
    try saveConfig(config, to: url)
    try postAppCommand(action: "reload-config", launchIfNeeded: false)
}

func defaultAppConfigURL() -> URL {
    FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.ai-reviewer/config.json")
}

func stateURL(config: AppConfig) -> URL {
    if let statePath = config.statePath, !statePath.isEmpty {
        return URL(fileURLWithPath: expandedPath(statePath))
    }

    return appSupportURL().appendingPathComponent("state.json")
}
