import Foundation

// Running Cursor.

/// The account's sign-in for one run. A key that was saved beside it stays behind.
func copyCursorAuthMaterial(from sourcePath: String, to destinationURL: URL) throws {
    try copyFiles(["cli-config.json", "agent-cli-state.json"], from: sourcePath, to: destinationURL)
    let source = URL(fileURLWithPath: expandedPath(sourcePath)).appendingPathComponent("auth.json")
    guard let data = try? Data(contentsOf: source),
          let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return
    }
    let signIn = try JSONSerialization.data(withJSONObject: saved.filter { ["accessToken", "refreshToken"].contains($0.key) })
    let copy = destinationURL.appendingPathComponent("auth.json").path
    guard FileManager.default.createFile(atPath: copy, contents: signIn, attributes: [.posixPermissions: 0o600]) else {
        throw AIReviewerError.unableToWrite(copy)
    }
}

func prepareCursorRuntimeHome(homeURL: URL, cursorHomeURL: URL) throws {
    try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: cursorHomeURL, withIntermediateDirectories: true)

    let homeCursorURL = homeURL.appendingPathComponent(".cursor")
    if FileManager.default.fileExists(atPath: homeCursorURL.path) {
        try FileManager.default.removeItem(at: homeCursorURL)
    }
    try FileManager.default.createSymbolicLink(at: homeCursorURL, withDestinationURL: cursorHomeURL)
}

/// Cursor's command says who is signed in in its own settings; the token itself is in a file or the keychain.
func cursorAuthMaterialExists(at path: String) -> Bool {
    let folder = URL(fileURLWithPath: expandedPath(path))
    func saved(_ name: String) -> [String: Any] {
        let data = try? Data(contentsOf: folder.appendingPathComponent(name))
        return data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    }
    func holds(_ names: [String], _ values: Any?) -> Bool {
        let values = values as? [String: Any] ?? [:]
        return names.contains { (values[$0] as? String)?.isEmpty == false }
    }
    return holds(["accessToken", "refreshToken"], saved("auth.json"))
        || holds(["authId", "userId", "email"], saved("cli-config.json")["authInfo"])
}

func resolvedCursorAPIKey(config: AppConfig) -> String? {
    if let configured = configuredSecret(.cursorAPIKey, config: config) {
        return configured
    }
    return cursorKeyFromEnvironment()
}

/// Cursor uses it before the account, like a saved key, but only whoever started the app can take it away.
func cursorKeyFromEnvironment() -> String? {
    let raw = ProcessInfo.processInfo.environment["CURSOR_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let key = raw, !key.isEmpty else {
        return nil
    }
    return key
}

func cursorLaunchStaggerDelay(index: Int, config: AppConfig) -> UInt32 {
    guard config.resolvedAIProvider == .cursor,
          resolvedCursorAPIKey(config: config) == nil,
          config.agentReviewConcurrency > 1
    else {
        return 0
    }

    return UInt32(index % max(1, config.agentReviewConcurrency)) * 250_000
}

func cursorAuthFailureMessage(authPath: String, status: Int32) -> String {
    """
    cursor authentication required (agent exited with status \(status)).
    Run `agent login` in Terminal, set CURSOR_API_KEY before launching AI Reviewer,
    or add a Cursor API key under Settings, Providers.
    Auth is read from \(authPath) and macOS Keychain.
    """
}

func resolveCursorAgentExecutable() throws -> String {
    let candidates = [
        expandedPath("~/.local/bin/agent"),
        "/opt/homebrew/bin/agent",
        "/usr/local/bin/agent"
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
        "Cursor Agent CLI not found. Install it from Cursor, or ensure `agent` exists in ~/.local/bin, /opt/homebrew/bin, or /usr/local/bin."
    )
}

func runCursorExecution(
    config: AppConfig,
    projectURL: URL,
    prompt: String,
    model: String?,
    outputURL: URL,
    logURL: URL,
    homeURL: URL,
    tmpURL: URL,
    keys: SuppliedKeys
) throws {
    let cursorAPIKey = resolvedCursorAPIKey(config: config)
    let sourceCursorHomePath = expandedPath(config.resolvedCursorHome)
    let usesAPIKeyAuth = cursorAPIKey != nil
    let runCursorHomeURL = homeURL.deletingLastPathComponent().appendingPathComponent("cursor-home", isDirectory: true)

    let agentExecutable = try resolveCursorAgentExecutable()
    let localBin = expandedPath("~/.local/bin")
    let reviewPath = "\(localBin):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    if usesAPIKeyAuth {
        // The key is all it needs, so nothing of the account goes with it.
        try prepareCursorRuntimeHome(homeURL: homeURL, cursorHomeURL: runCursorHomeURL)
    } else {
        if !cursorAuthMaterialExists(at: config.resolvedCursorHome) {
            _ = try storedSecret(.cursorAPIKey)
        }
        try copyCursorAuthMaterial(from: sourceCursorHomePath, to: runCursorHomeURL)
        keys.add(signIn: runCursorHomeURL.appendingPathComponent("auth.json"))
        // It runs in the real home, so the account's own file is within its reach too.
        keys.add(signIn: URL(fileURLWithPath: sourceCursorHomePath).appendingPathComponent("auth.json"))
    }

    let folder = try ProjectToolServer.emptyFolder(in: homeURL.deletingLastPathComponent())
    try writeData(
        ProjectToolServer(projectURL: projectURL).configuration(), to: folder.appendingPathComponent(".cursor/mcp.json")
    )

    let logHandle = try engineOutputFile(logURL)
    defer {
        try? logHandle.close()
    }

    // Like the other engines it gets what it needs and nothing else, so no key for another provider.
    var environment = [
        "HOME": usesAPIKeyAuth ? homeURL.path : NSHomeDirectory(),
        "CURSOR_HOME": runCursorHomeURL.path,
        "TMPDIR": tmpURL.path,
        "PATH": reviewPath,
        "USER": NSUserName(),
        "LOGNAME": NSUserName(),
        "SHELL": "/bin/bash"
    ]
    if let cursorAPIKey {
        // Only through the environment: command-line arguments show up in `ps`.
        environment["CURSOR_API_KEY"] = cursorAPIKey
        keys.add(cursorAPIKey)
    }

    var arguments = [
        "-p",
        "--mode", "ask",
        "--sandbox", "enabled",
        "--trust",
        "--approve-mcps",
        "--workspace", folder.path,
        "--output-format", "text"
    ]

    if let model, !model.isEmpty {
        arguments += ["--model", model]
    }

    arguments += [prompt]

    // Not straight into `outputURL`: once that is there, the agent counts as finished.
    let answerURL = homeURL.deletingLastPathComponent().appendingPathComponent("cursor-answer.txt")
    let outputHandle = try engineOutputFile(answerURL)
    defer {
        try? outputHandle.close()
    }
    let status = try runEngineProcess(
        "cursor agent", executable: agentExecutable, arguments: arguments, environment: environment,
        directory: folder, scratch: homeURL.deletingLastPathComponent(), output: outputHandle, errors: logHandle,
        timeoutSeconds: config.runTimeoutSeconds
    )
    guard status == 0 else {
        let logData = (try? Data(contentsOf: logURL)) ?? Data()
        let logText = String(data: logData, encoding: .utf8) ?? ""
        let tail = logText.split(separator: "\n").suffix(40).joined(separator: "\n")
        let normalizedTail = logText.lowercased()
        if normalizedTail.contains("authentication required") {
            throw AIReviewerError.commandFailed(cursorAuthFailureMessage(authPath: sourceCursorHomePath, status: status))
        }
        throw AIReviewerError.commandFailed("cursor agent exited with status \(status)\n\(tail)")
    }
    try writeData(try Data(contentsOf: answerURL), to: outputURL)
}
