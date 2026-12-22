import Foundation

// Running a provider on a bundle: what they have in common, and the sandbox around them.

func validateProviderRuntime(config: AppConfig) throws {
    switch config.resolvedAIProvider {
    case .codex:
        _ = try resolveCodexExecutable()
        guard codexPlanSignIn(home: config.codexHome) != nil else {
            throw AIReviewerError.invalidConfig(codexSignedOutMessage)
        }
    case .cursor:
        _ = try resolveCursorAgentExecutable()
        guard resolvedCursorAPIKey(config: config) != nil || cursorAuthMaterialExists(at: config.resolvedCursorHome) else {
            _ = try storedSecret(.cursorAPIKey)
            throw AIReviewerError.invalidConfig(
                "Cursor is not authenticated. Run `agent login`, set CURSOR_API_KEY, or save a Cursor API key under Settings, Providers."
            )
        }
    case .openrouter:
        guard resolvedOpenRouterAPIKey(config: config) != nil else {
            _ = try storedSecret(.openRouterAPIKey)
            throw AIReviewerError.invalidConfig(
                "OpenRouter is not authenticated. Set OPENROUTER_API_KEY or save an API key under Settings, Providers."
            )
        }
    case .claude:
        _ = try resolveClaudeExecutable()
        guard resolvedClaudeCredential(config: config) != nil else {
            _ = try storedSecret(.claudeOAuthToken)
            throw AIReviewerError.invalidConfig(claudeAuthMissingMessage)
        }
    case .antigravity:
        _ = try resolveAntigravityExecutable()
        guard antigravitySignInExists() else {
            throw AIReviewerError.invalidConfig(antigravityAuthMissingMessage)
        }
    }
}

/// A path for a sandbox rule. Foundation leaves the `/private` off, and the sandbox does not.
func sandboxPath(_ path: String) -> String {
    let isShort = ["/tmp/", "/var/", "/etc/"].contains { path.hasPrefix($0) }
    return sandboxString(isShort ? "/private" + path : path)
}

func sandboxString(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

func copyFiles(_ names: [String], from sourcePath: String, to destinationURL: URL) throws {
    let sourceURL = URL(fileURLWithPath: expandedPath(sourcePath))
    try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
    for name in names {
        let source = sourceURL.appendingPathComponent(name)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source.path),
              (attributes[.size] as? NSNumber)?.intValue ?? 0 <= 5_000_000 else {
            continue
        }
        let destination = destinationURL.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
    }
}

/// What a run may touch: itself and the system, and it may read the project's copy. Not the shared temporary folders, where
/// other apps keep files: a run has one of its own.
func sandboxProfile(
    projectURL: URL,
    runURL: URL,
    authHomeURL: URL,
    outputURL: URL,
    logURL: URL,
    extraReadSubpaths: [String] = [],
    extraReadLiterals: [String] = [],
    extraWriteSubpaths: [String] = []
) -> String {
    let projectPath = sandboxPath(projectURL.resolvingSymlinksInPath().standardizedFileURL.path)
    let runPath = sandboxPath(runURL.resolvingSymlinksInPath().standardizedFileURL.path)
    let authHomePath = sandboxPath(authHomeURL.resolvingSymlinksInPath().standardizedFileURL.path)
    let outputPath = sandboxPath(outputURL.resolvingSymlinksInPath().standardizedFileURL.path)
    let logPath = sandboxPath(logURL.resolvingSymlinksInPath().standardizedFileURL.path)
    // This app too, because the provider starts it for the project tools.
    let extraReadRules = (extraReadSubpaths + [Bundle.main.bundleURL.resolvingSymlinksInPath().path])
        .map { sandboxPath($0) }
        .map { "      (subpath \"\($0)\")" }
        .joined(separator: "\n")
    let extraReadLiteralRules = extraReadLiterals
        .map { sandboxPath($0) }
        .map { "      (literal \"\($0)\")" }
    let extraReadText = ([extraReadRules].filter { !$0.isEmpty } + extraReadLiteralRules).joined(separator: "\n")
    let extraWriteRules = extraWriteSubpaths
        .map { sandboxPath($0) }
        .map { "      (subpath \"\($0)\")" }
        .joined(separator: "\n")

    return """
    (version 1)
    (deny default)
    (allow process*)
    (allow signal (target self) (target children))
    (allow network*)
    (allow sysctl-read)
    (allow mach-lookup)
    ; CFPreferences uses shared memory when Codex reloads managed configuration.
    (allow ipc-posix-shm-read-data (ipc-posix-name-regex #"cfprefs"))
    (allow file-read-metadata)
    (allow file-read*
      (literal "/")
      (literal "/dev/null")
      (subpath "/dev")
      (subpath "/System")
      (subpath "/Library")
      (subpath "/usr")
      (subpath "/bin")
      (subpath "/sbin")
      (subpath "/opt/homebrew")
      (subpath "/usr/local")
      (subpath "/private/etc")
      (subpath "/private/var/db/timezone")
      (subpath "\(projectPath)")
      (subpath "\(runPath)")
      (subpath "\(authHomePath)")
    \(extraReadText))
    (allow file-write*
      (subpath "/dev")
      (subpath "\(runPath)")
      (subpath "\(authHomePath)")
      (literal "\(outputPath)")
      (literal "\(logPath)")
    \(extraWriteRules))
    """
}

func runReviewExecution(
    config: AppConfig,
    projectURL: URL,
    prompt: String,
    model: String?,
    reasoningEffort: String?,
    outputURL: URL,
    logURL: URL,
    homeURL: URL,
    tmpURL: URL,
    keys: SuppliedKeys
) throws {
    print("runReviewExecution: provider=\(config.resolvedAIProvider.rawValue)")
    switch config.resolvedAIProvider {
    case .codex:
        try runCodexExecution(
            config: config,
            projectURL: projectURL,
            prompt: prompt,
            model: model,
            reasoningEffort: reasoningEffort,
            outputURL: outputURL,
            logURL: logURL,
            homeURL: homeURL,
            tmpURL: tmpURL,
            keys: keys
        )
    case .cursor:
        try runCursorExecution(
            config: config,
            projectURL: projectURL,
            prompt: prompt,
            model: model,
            outputURL: outputURL,
            logURL: logURL,
            homeURL: homeURL,
            tmpURL: tmpURL,
            keys: keys
        )
    case .openrouter:
        try runOpenRouterExecution(
            config: config,
            projectURL: projectURL,
            prompt: prompt,
            model: model,
            outputURL: outputURL,
            logURL: logURL,
            keys: keys
        )
    case .claude:
        try runClaudeExecution(
            config: config,
            projectURL: projectURL,
            prompt: prompt,
            model: model,
            reasoningEffort: reasoningEffort,
            outputURL: outputURL,
            logURL: logURL,
            homeURL: homeURL,
            tmpURL: tmpURL,
            keys: keys
        )
    case .antigravity:
        try runAntigravityExecution(
            config: config,
            projectURL: projectURL,
            prompt: prompt,
            model: model,
            outputURL: outputURL,
            logURL: logURL,
            homeURL: homeURL,
            tmpURL: tmpURL
        )
    }
}
