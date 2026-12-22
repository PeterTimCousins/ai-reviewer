import Foundation

// Running Claude Code.

enum ClaudeCredential {
    case oauthToken(String)
    case apiKey(String)

    var summary: String {
        switch self {
        case .oauthToken:
            return "subscription token (claude setup-token)"
        case .apiKey:
            return "Anthropic API key (billed to the API, not the plan)"
        }
    }
}

let claudeAuthMissingMessage = """
Claude Code is not authenticated for sandboxed reviews. Run `claude setup-token` in Terminal and paste the token \
into Settings, Providers, Claude, or launch AI Reviewer with CLAUDE_CODE_OAUTH_TOKEN set. \
Reviews run with an isolated home directory, so the Keychain login from `claude` itself is not used.
"""

/// Resolves the credential passed to sandboxed Claude Code runs. A subscription token wins over an API key so
/// reviews bill the Claude plan by default. ANTHROPIC_API_KEY is deliberately not read from the environment: in
/// print mode it would silently take priority and bill the API, so an API key must be saved explicitly.
func resolvedClaudeCredential(config: AppConfig) -> ClaudeCredential? {
    if let token = configuredSecret(.claudeOAuthToken, config: config) {
        return .oauthToken(token)
    }
    if let token = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"]?
        .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
        return .oauthToken(token)
    }
    if let key = configuredSecret(.claudeAPIKey, config: config) {
        return .apiKey(key)
    }
    return nil
}

func resolveClaudeExecutable() throws -> String {
    let candidates = [
        expandedPath("~/.local/bin/claude"),
        "/opt/homebrew/bin/claude",
        "/usr/local/bin/claude"
    ]

    for candidate in candidates {
        let url = URL(fileURLWithPath: candidate)
        guard FileManager.default.fileExists(atPath: url.path) else {
            continue
        }

        let resolved = url.resolvingSymlinksInPath().path
        if FileManager.default.isExecutableFile(atPath: resolved) {
            return resolved
        }
    }

    throw AIReviewerError.invalidConfig(
        "Claude Code CLI not found. Install Claude Code, or ensure `claude` exists in ~/.local/bin, /opt/homebrew/bin, or /usr/local/bin."
    )
}

func claudeSandboxSubpaths(for claudeExecutable: String) -> [String] {
    let resolved = URL(fileURLWithPath: claudeExecutable).resolvingSymlinksInPath().standardizedFileURL
    var candidates = [
        expandedPath("~/.local/bin"),
        expandedPath("~/.local/share/claude"),
        resolved.deletingLastPathComponent().path
    ]
    // Native installs ship the binary inside a .app bundle; the whole bundle must be readable.
    let components = resolved.pathComponents
    if let appIndex = components.lastIndex(where: { $0.hasSuffix(".app") }) {
        candidates.append(NSString.path(withComponents: Array(components[...appIndex])))
    }

    var seen = Set<String>()
    return candidates.filter { path in
        guard FileManager.default.fileExists(atPath: path), seen.insert(path).inserted else {
            return false
        }
        return true
    }
}

func claudeReviewArguments(server: ProjectToolServer, model: String?, reasoningEffort: String?) throws -> [String] {
    var arguments = [
        "-p",
        "--output-format", "json",
        // None of its own tools, only the project's. Anything that would prompt is denied.
        "--tools", "",
        "--mcp-config", String(decoding: try server.configuration(["alwaysLoad": true]), as: UTF8.self),
        "--allowedTools", ProjectTools.names.map { "mcp__\(ProjectTools.serverName)__\($0)" }.joined(separator: ","),
        "--permission-mode", "dontAsk",
        // Ignores user/project/local settings, so no hooks.
        "--restricted",
        "--strict-mcp-config",
        "--disable-slash-commands",
        "--no-session-persistence"
    ]
    if let model, !model.isEmpty {
        arguments += ["--model", model]
    }
    if let reasoningEffort, !reasoningEffort.isEmpty {
        arguments += ["--effort", reasoningEffort]
    }
    return arguments
}

func parseClaudePrintResult(_ data: Data) -> [String: Any]? {
    if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        return object
    }
    // Fall back to the last JSON line that is a result message.
    let text = String(data: data, encoding: .utf8) ?? ""
    for line in text.split(separator: "\n").reversed() {
        guard let lineData = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              object["type"] as? String == "result"
        else {
            continue
        }
        return object
    }
    return nil
}

/// Every engine words this differently: "You've hit your session limit", "Usage limit reached", "429"...
func isUsageLimitMessage(_ text: String) -> Bool {
    text.lowercased().range(
        of: #"(usage|session|weekly|daily|hourly|5-hour|opus|sonnet|request|spend|rate)[ _-]limit|(?<!context |token |output |length )limit (reached|exceeded)|hit your [a-z0-9 -]*limit|quota|resource_exhausted|too many requests"#,
        options: .regularExpression
    ) != nil
}

/// Busy for a moment, which has nothing to do with the plan.
func isOverloadedMessage(_ text: String) -> Bool {
    text.lowercased().contains("overloaded")
}

func claudeFailureMessage(result: [String: Any]) -> String {
    let detail = (result["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let apiError = result["api_error"] as? String ?? ""
    let lowered = "\(detail) \(apiError)".lowercased()

    if apiError == "no_credential" || lowered.contains("not logged in") {
        return claudeAuthMissingMessage
    }
    if isUsageLimitMessage(lowered) {
        return "Claude usage limit reached; the review will be retried later.\n\(detail)"
    }
    if isOverloadedMessage(lowered) {
        return "Claude is overloaded; the review will be retried later.\n\(detail)"
    }
    if apiError.contains("auth") || lowered.contains("invalid api key") || lowered.contains("oauth") {
        return "Claude rejected the configured credential (\(apiError)). Regenerate it with `claude setup-token`.\n\(detail)"
    }
    let subtype = result["subtype"] as? String ?? "unknown"
    return "claude reported an error (subtype: \(subtype)\(apiError.isEmpty ? "" : ", api_error: \(apiError)"))\n\(detail)"
}

func runClaudeExecution(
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
    guard let credential = resolvedClaudeCredential(config: config) else {
        // A locked keychain is not the same as not being signed in; this says which one it is.
        _ = try storedSecret(.claudeOAuthToken)
        throw AIReviewerError.invalidConfig(claudeAuthMissingMessage)
    }
    let claudeExecutable = try resolveClaudeExecutable()
    let reviewPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let runURL = homeURL.deletingLastPathComponent()
    let sandboxURL = runURL.appendingPathComponent("claude.sb")
    try writeData(
        Data(sandboxProfile(
            projectURL: projectURL,
            runURL: runURL,
            authHomeURL: homeURL,
            outputURL: outputURL,
            logURL: logURL,
            extraReadSubpaths: claudeSandboxSubpaths(for: claudeExecutable)
        ).utf8),
        to: sandboxURL
    )

    let logHandle = try engineOutputFile(logURL)
    defer {
        try? logHandle.close()
    }

    // Stdout goes to a file rather than a pipe so a large JSON result cannot fill the pipe buffer and stall.
    let resultURL = runURL.appendingPathComponent("claude-result.json")
    let resultHandle = try engineOutputFile(resultURL)
    defer {
        try? resultHandle.close()
    }

    // A minimal environment set directly on the process (equivalent to `env -i`) keeps the credential out of argv.
    var environment = [
        "HOME": homeURL.path,
        "TMPDIR": tmpURL.path,
        // Claude uses `/tmp` otherwise, which a run cannot reach.
        "CLAUDE_CODE_TMPDIR": tmpURL.path,
        "PATH": reviewPath,
        "USER": NSUserName(),
        "LOGNAME": NSUserName(),
        "SHELL": "/bin/bash",
        "DISABLE_AUTOUPDATER": "1",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "MAX_MCP_OUTPUT_TOKENS": "50000"
    ]
    switch credential {
    case .oauthToken(let token):
        environment["CLAUDE_CODE_OAUTH_TOKEN"] = token
        keys.add(token)
    case .apiKey(let key):
        environment["ANTHROPIC_API_KEY"] = key
        keys.add(key)
    }

    let exitStatus = try runEngineProcess(
        "claude", executable: "/usr/bin/sandbox-exec",
        arguments: ["-f", sandboxURL.path, claudeExecutable]
            + claudeReviewArguments(server: ProjectToolServer(projectURL: projectURL), model: model, reasoningEffort: reasoningEffort),
        environment: environment, directory: try ProjectToolServer.emptyFolder(in: runURL),
        input: Data(prompt.utf8), scratch: runURL, output: resultHandle, errors: logHandle,
        timeoutSeconds: config.runTimeoutSeconds
    )

    let resultData = (try? Data(contentsOf: resultURL)) ?? Data()
    guard let result = parseClaudePrintResult(resultData) else {
        let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        let tail = logText.split(separator: "\n").suffix(20).joined(separator: "\n")
        throw AIReviewerError.commandFailed(
            "claude exited with status \(exitStatus) without a result\nlog: \(logURL.path)\n\(tail)"
        )
    }

    let denials = (result["permission_denials"] as? [Any])?.count ?? 0
    let summary = [
        "claude",
        "auth: \(credential.summary)",
        "model: \(model ?? "(Claude Code default)")",
        "effort: \(reasoningEffort ?? "(default)")",
        "exitStatus: \(exitStatus)",
        "subtype: \(result["subtype"] as? String ?? "unknown")",
        "isError: \(result["is_error"] as? Bool ?? false)",
        "apiError: \(result["api_error"] as? String ?? "none")",
        "terminalReason: \(result["terminal_reason"] as? String ?? "none")",
        "numTurns: \((result["num_turns"] as? NSNumber)?.intValue ?? 0)",
        "durationMs: \((result["duration_ms"] as? NSNumber)?.intValue ?? 0)",
        "permissionDenials: \(denials)",
        "estimatedCostUSD (client estimate, not a bill): \((result["total_cost_usd"] as? NSNumber)?.doubleValue ?? 0)"
    ].joined(separator: "\n")
    logHandle.write(Data("\n\(summary)\n".utf8))

    // Print mode can exit 0 while reporting an error (for example missing authentication), so check is_error.
    if result["is_error"] as? Bool == true {
        throw AIReviewerError.commandFailed(claudeFailureMessage(result: result))
    }
    guard exitStatus == 0 else {
        throw AIReviewerError.commandFailed("claude exited with status \(exitStatus)\nlog: \(logURL.path)")
    }
    guard let reviewText = result["result"] as? String,
          !reviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw AIReviewerError.commandFailed("claude result did not include a review message")
    }

    try writeData(Data(reviewText.utf8), to: outputURL)
}
