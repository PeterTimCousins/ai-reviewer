import Foundation

// Running Antigravity.

let antigravityAuthMissingMessage = """
Antigravity is not signed in. Run `agy` in Terminal once and sign in with the Google account that has your \
Google AI plan. Reviews reuse that sign-in from your login keychain; no API key is needed.
"""

/// Antigravity keeps its Google sign-in in the login keychain (service "gemini", account "antigravity"). This only
/// checks that the item exists; it never reads the secret, so it cannot trigger a keychain prompt.
func antigravitySignInExists() -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return false
    }
    process.waitUntilExit()
    return process.terminationStatus == 0
}

func resolveAntigravityExecutable() throws -> String {
    let candidates = [
        expandedPath("~/.local/bin/agy"),
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy"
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
        "Antigravity CLI not found. Install it with `brew install --cask antigravity-cli`, or ensure `agy` exists in ~/.local/bin, /opt/homebrew/bin, or /usr/local/bin."
    )
}

func antigravitySandboxSubpaths(for executable: String) -> [String] {
    let resolved = URL(fileURLWithPath: executable).resolvingSymlinksInPath().standardizedFileURL
    let candidates = [
        expandedPath("~/.local/bin"),
        expandedPath("~/.local/share/antigravity-cli"),
        // Homebrew's wrapper script execs the real binary one level up; /opt/homebrew is already readable.
        resolved.deletingLastPathComponent().path
    ]

    var seen = Set<String>()
    return candidates.filter { path in
        guard path != "/", FileManager.default.fileExists(atPath: path), seen.insert(path).inserted else {
            return false
        }
        return true
    }
}

/// Session-only settings. It may use the project tools and nothing else: the sandbox has to let the tool itself reach the
/// login keychain, but not the model. Headless print mode denies whatever would ask for permission. Rules take whole
/// folders by their full path, not patterns. In its own folder it finds how the tools work and what they returned.
func antigravityReviewSettings(ownFolder: String, keychainPaths: [String]) throws -> String {
    let denied = keychainPaths.map { "read_file(\($0))" }
        + ["write_file(*)", "command(*)", "read_url(*)", "execute_url(*)", "download_url(*)"]
    let settings = ["permissions": ["allow": ["mcp(\(ProjectTools.serverName)/*)", "read_file(\(ownFolder))"], "deny": denied]]
    return String(decoding: try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

func antigravityReviewArguments(settings: String, model: String?, timeoutSeconds: Int) -> [String] {
    var arguments = [
        // Embedded language server, so the agent runs inside this process's sandbox rather than a shared server.
        "--no-server",
        "--settings", settings,
        "--disable-slash-commands",
        // The prompt is sent as one NDJSON message on stdin; review prompts are too large for argv.
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--print-timeout", "\(max(30, timeoutSeconds - 15))s"
    ]
    if let model, !model.isEmpty {
        arguments += ["--model", model]
    }
    return arguments
}

func antigravityPromptMessage(_ prompt: String) throws -> Data {
    let message: [String: Any] = ["event": "user", "message": ["content": prompt]]
    var data = try JSONSerialization.data(withJSONObject: message)
    data.append(0x0A)
    return data
}

func parseAntigravityStreamResult(_ data: Data) -> (result: [String: Any]?, initModel: String?, toolErrors: Int) {
    let text = String(data: data, encoding: .utf8) ?? ""
    var result: [String: Any]?
    var initModel: String?
    var toolErrors = 0
    for line in text.split(separator: "\n") {
        guard let lineData = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            continue
        }
        switch object["event"] as? String {
        case "init":
            initModel = (object["init"] as? [String: Any])?["model"] as? String
        case "step_update":
            if let step = object["step_update"] as? [String: Any],
               step["state"] as? String == "ERROR",
               step["tool_info"] != nil {
                toolErrors += 1
            }
        case "result":
            result = object["result"] as? [String: Any]
        default:
            continue
        }
    }
    return (result, initModel, toolErrors)
}

func antigravityFailureMessage(status: String, error: String, logTail: String) -> String {
    let lowered = "\(error) \(logTail)".lowercased()
    if lowered.contains("authentication") || lowered.contains("not signed in") || lowered.contains("sign in") {
        return antigravityAuthMissingMessage + "\n\(error)"
    }
    if isUsageLimitMessage(lowered) {
        return "Antigravity usage limit reached; the review will be retried later.\n\(error)"
    }
    if isOverloadedMessage(lowered) {
        return "Antigravity is overloaded; the review will be retried later.\n\(error)"
    }
    return "antigravity reported \(status)\n\(error)\n\(logTail)"
}

func runAntigravityExecution(
    config: AppConfig,
    projectURL: URL,
    prompt: String,
    model: String?,
    outputURL: URL,
    logURL: URL,
    homeURL: URL,
    tmpURL: URL
) throws {
    let executable = try resolveAntigravityExecutable()
    guard antigravitySignInExists() else {
        throw AIReviewerError.invalidConfig(antigravityAuthMissingMessage)
    }
    let reviewPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let runURL = homeURL.deletingLastPathComponent()

    // The Google sign-in lives in the login keychain, which macOS looks up under $HOME/Library/Keychains. Point the
    // scratch home at the real keychain folder; the sandbox only lets the run read the login keychain file itself.
    let realKeychainsURL = URL(fileURLWithPath: expandedPath("~/Library/Keychains"))
        .resolvingSymlinksInPath().standardizedFileURL
    let scratchLibraryURL = homeURL.appendingPathComponent("Library", isDirectory: true)
    try FileManager.default.createDirectory(at: scratchLibraryURL, withIntermediateDirectories: true)
    let scratchKeychainsURL = scratchLibraryURL.appendingPathComponent("Keychains")
    if (try? FileManager.default.destinationOfSymbolicLink(atPath: scratchKeychainsURL.path)) == nil {
        try FileManager.default.createSymbolicLink(at: scratchKeychainsURL, withDestinationURL: realKeychainsURL)
    }
    defer {
        // Removes only the link itself, so no kept run directory still points at the real keychain folder.
        try? FileManager.default.removeItem(at: scratchKeychainsURL)
    }

    try writeData(
        ProjectToolServer(projectURL: projectURL).configuration(),
        to: homeURL.appendingPathComponent(".gemini/config/mcp_config.json")
    )
    let sandboxURL = runURL.appendingPathComponent("antigravity.sb")
    try writeData(
        Data(sandboxProfile(
            projectURL: projectURL,
            runURL: runURL,
            authHomeURL: homeURL,
            outputURL: outputURL,
            logURL: logURL,
            extraReadSubpaths: antigravitySandboxSubpaths(for: executable),
            extraReadLiterals: [
                realKeychainsURL.path,
                realKeychainsURL.appendingPathComponent("login.keychain-db").path
            ]
        ).utf8),
        to: sandboxURL
    )

    let logHandle = try engineOutputFile(logURL)
    defer {
        try? logHandle.close()
    }

    // Stdout goes to a file rather than a pipe so the event stream cannot fill the pipe buffer and stall.
    let resultURL = runURL.appendingPathComponent("antigravity-events.ndjson")
    let resultHandle = try engineOutputFile(resultURL)
    defer {
        try? resultHandle.close()
    }

    let environment = [
        "HOME": homeURL.path,
        "TMPDIR": tmpURL.path,
        "PATH": reviewPath,
        "USER": NSUserName(),
        "LOGNAME": NSUserName(),
        "SHELL": "/bin/bash",
        "AGY_CLI_DISABLE_AUTO_UPDATE": "true"
    ]

    let settings = try antigravityReviewSettings(
        ownFolder: homeURL.appendingPathComponent(".gemini/antigravity-cli").path,
        keychainPaths: [realKeychainsURL.path, scratchKeychainsURL.path]
    )
    let exitStatus = try runEngineProcess(
        "antigravity", executable: "/usr/bin/sandbox-exec",
        arguments: ["-f", sandboxURL.path, executable]
            + antigravityReviewArguments(settings: settings, model: model, timeoutSeconds: config.runTimeoutSeconds),
        environment: environment, directory: try ProjectToolServer.emptyFolder(in: runURL),
        input: try antigravityPromptMessage(prompt), scratch: runURL, output: resultHandle, errors: logHandle,
        timeoutSeconds: config.runTimeoutSeconds
    )

    let logTail: () -> String = {
        let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return logText.split(separator: "\n").suffix(20).joined(separator: "\n")
    }
    let parsed = parseAntigravityStreamResult((try? Data(contentsOf: resultURL)) ?? Data())
    guard let result = parsed.result else {
        let tail = logTail()
        if tail.lowercased().contains("authentication") || tail.lowercased().contains("not signed in") {
            throw AIReviewerError.commandFailed(antigravityAuthMissingMessage + "\n\(tail)")
        }
        throw AIReviewerError.commandFailed(
            "antigravity exited with status \(exitStatus) without a result\nlog: \(logURL.path)\n\(tail)"
        )
    }

    let status = result["status"] as? String ?? "unknown"
    let usage = result["usage"] as? [String: Any] ?? [:]
    let deniedActions = (result["denied_actions"] as? [[String: Any]] ?? [])
        .compactMap { $0["action"] as? String }
    let summary = [
        "antigravity",
        "auth: Google sign-in (login keychain)",
        "model: \(parsed.initModel ?? model ?? "(Antigravity default)")",
        "exitStatus: \(exitStatus)",
        "status: \(status)",
        "numTurns: \((result["num_turns"] as? NSNumber)?.intValue ?? 0)",
        "durationSeconds: \(Int((result["duration_seconds"] as? NSNumber)?.doubleValue ?? 0))",
        "inputTokens: \((usage["input_tokens"] as? NSNumber)?.intValue ?? 0)",
        "reusedTokens: \((usage["cache_read_tokens"] as? NSNumber)?.intValue ?? 0)",
        "outputTokens: \((usage["output_tokens"] as? NSNumber)?.intValue ?? 0)",
        "blockedToolCalls: \(parsed.toolErrors)",
        "autoDeniedActions: \(deniedActions.isEmpty ? "none" : deniedActions.joined(separator: ","))"
    ].joined(separator: "\n")
    logHandle.write(Data("\n\(summary)\n".utf8))

    guard status == "SUCCESS" else {
        let error = (result["error"] as? String) ?? (result["error"].map { "\($0)" } ?? "")
        throw AIReviewerError.commandFailed(antigravityFailureMessage(status: status, error: error, logTail: logTail()))
    }
    guard let reviewText = result["response"] as? String,
          !reviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw AIReviewerError.commandFailed(
            "antigravity result did not include a review message\nlog: \(logURL.path)\n\(logTail())"
        )
    }

    try writeData(Data(reviewText.utf8), to: outputURL)
}
