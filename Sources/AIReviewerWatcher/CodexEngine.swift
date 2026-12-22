import Foundation

// Running Codex.

/// Gives one run its own copy of the sign-in, so it never touches the original. Codex's own settings stay behind:
/// a review does not use them, and they can hold keys for other services.
func copyCodexAuthMaterial(from sourcePath: String, to destinationURL: URL) throws {
    guard let signIn = codexPlanSignIn(home: sourcePath) else {
        throw AIReviewerError.invalidConfig(codexSignedOutMessage)
    }
    try copyFiles(["version.json", "installation_id", "models_cache.json"], from: sourcePath, to: destinationURL)
    let copy = destinationURL.appendingPathComponent("auth.json").path
    guard FileManager.default.createFile(atPath: copy, contents: signIn, attributes: [.posixPermissions: 0o600]) else {
        throw AIReviewerError.unableToWrite(copy)
    }
}

func resolveCodexExecutable() throws -> String {
    let candidates = [
        expandedPath("~/.local/bin/codex"),
        "/opt/homebrew/bin/codex",
        "/usr/local/bin/codex"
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
        "Codex CLI not found. Install Codex, or ensure `codex` exists in ~/.local/bin, /opt/homebrew/bin, or /usr/local/bin."
    )
}

func codexSandboxSubpaths(for codexExecutable: String) -> [String] {
    let resolved = URL(fileURLWithPath: codexExecutable).resolvingSymlinksInPath()
    let candidates = [
        expandedPath("~/.local/bin"),
        resolved.deletingLastPathComponent().standardizedFileURL.path
    ]

    var seen = Set<String>()
    return candidates.filter { path in
        guard FileManager.default.fileExists(atPath: path), seen.insert(path).inserted else {
            return false
        }
        return true
    }
}

func codexFailureMessage(status: Int32, logURL: URL) -> String {
    var message = "codex exited with status \(status)"
    if status == SIGTERM {
        message += " (terminated by SIGTERM)"
    } else if status == SIGKILL {
        message += " (terminated by SIGKILL)"
    }

    message += "\nlog: \(logURL.path)"
    let errors = engineErrorLines((try? String(contentsOf: logURL, encoding: .utf8)) ?? "")
    if !errors.isEmpty {
        message += "\n" + errors.joined(separator: "\n")
    }
    if let tail = sanitizedCodexLogTail(logURL: logURL), !tail.isEmpty {
        message += transcriptNote + tail
    }

    return message
}

func sanitizedCodexLogTail(logURL: URL, maxLines: Int = 12) -> String? {
    guard let logData = try? Data(contentsOf: logURL),
          let logText = String(data: logData, encoding: .utf8)
    else {
        return nil
    }

    let lines = logText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let recentLines = Array(lines.suffix(200))
    guard let lastCodexMarker = recentLines.lastIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "codex" }) else {
        if recentLines.contains(where: { $0.contains("Failed to synchronize managed preferences") }) {
            return "Codex could not synchronize macOS managed preferences during startup."
        }
        return nil
    }

    let usefulTail = recentLines[(lastCodexMarker + 1)...]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .suffix(maxLines)

    return usefulTail.joined(separator: "\n")
}

/// Codex brings the apps and plugins of the ChatGPT account, such as mail and GitHub, and those run outside the sandbox. A
/// review needs none of it, and a commit could hold instructions that use it. Its commands go too: they cannot start inside
/// our sandbox, and the project tools take their place. Codex refuses names it does not know.
func codexIsolationArguments(executable: String) -> [String] {
    let unwanted = [
        "apps", "plugins", "remote_plugin", "browser_use", "browser_use_external", "in_app_browser", "computer_use",
        "image_generation", "hooks", "memories", "goals", "tool_suggest", "shell_tool", "unified_exec", "view_image"
    ]
    let known = Set((captureCommandOutput(executable, ["features", "list"]) ?? "").split(separator: "\n")
        .compactMap { $0.split(separator: " ").first.map(String.init) })
    // Without the list all are named: a run that does not start is better than one that can read the owner's mail.
    return unwanted.filter { known.isEmpty || known.contains($0) }.flatMap { ["-c", "features.\($0)=false"] }
        + ["-c", "web_search=\"disabled\""]
}

/// Codex takes settings as TOML, in which a JSON string or list means the same.
func codexProjectToolArguments(_ server: ProjectToolServer) throws -> [String] {
    func toml(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }
    let name = "mcp_servers.\(ProjectTools.serverName)"
    return [
        "-c", "\(name).command=\(try toml(server.command))",
        "-c", "\(name).args=\(try toml(server.arguments))",
        "-c", "\(name).default_tools_approval_mode=\"approve\"",
        // Without the tools it would review half blind, so then it does not start.
        "-c", "\(name).required=true",
        "-c", "tool_output_token_limit=30000"
    ]
}

func runCodexExecution(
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
    let reviewPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    let codexExecutable = try resolveCodexExecutable()

    try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let runURL = homeURL.deletingLastPathComponent()
    let runCodexHomeURL = runURL.appendingPathComponent("codex-home", isDirectory: true)
    renewCodexSignIn(ifItEndsWithin: config.runTimeoutSeconds + 600, home: config.codexHome, executable: codexExecutable)
    try copyCodexAuthMaterial(from: config.codexHome, to: runCodexHomeURL)
    keys.add(signIn: runCodexHomeURL.appendingPathComponent("auth.json"))
    let folder = try ProjectToolServer.emptyFolder(in: runURL)
    let sandboxURL = runURL.appendingPathComponent("codex.sb")
    try writeData(
        Data(sandboxProfile(
            projectURL: projectURL,
            runURL: runURL,
            authHomeURL: runCodexHomeURL,
            outputURL: outputURL,
            logURL: logURL,
            extraReadSubpaths: codexSandboxSubpaths(for: codexExecutable)
        ).utf8),
        to: sandboxURL
    )

    let logHandle = try engineOutputFile(logURL)
    defer {
        try? logHandle.close()
    }

    var arguments = [
        "-f",
        sandboxURL.path,
        "/usr/bin/env",
        "-i",
        "HOME=\(homeURL.path)",
        "CODEX_HOME=\(runCodexHomeURL.path)",
        "TMPDIR=\(tmpURL.path)",
        "PATH=\(reviewPath)",
        "USER=\(NSUserName())",
        "LOGNAME=\(NSUserName())",
        "SHELL=/bin/bash",
        codexExecutable,
        "--ask-for-approval", "never",
        "exec",
        "--disable", "multi_agent",
        "--disable", "shell_zsh_fork",
        "--disable", "shell_snapshot",
        "--ignore-user-config",
        "--ignore-rules",
        "--skip-git-repo-check",
        "--cd", folder.path,
        "--sandbox", "read-only",
        "--ephemeral",
        "--color", "never",
        // Codex 0.174+ no longer applies the global --ask-for-approval flag to exec.
        "-c", "approval_policy=\"never\"",
        "-c", "shell_environment_policy.inherit=none"
    ] + codexIsolationArguments(executable: codexExecutable)
    arguments += try codexProjectToolArguments(ProjectToolServer(projectURL: projectURL))

    if let model, !model.isEmpty {
        arguments += ["--model", model]
    }
    if let reasoningEffort, !reasoningEffort.isEmpty {
        arguments += ["-c", "model_reasoning_effort=\"\(reasoningEffort)\""]
    }

    arguments += ["--output-last-message", outputURL.path, "-"]

    let status = try runEngineProcess(
        "codex", executable: "/usr/bin/sandbox-exec", arguments: arguments, directory: folder,
        input: Data(prompt.utf8), scratch: runURL, output: logHandle, errors: logHandle,
        timeoutSeconds: config.runTimeoutSeconds
    )
    guard status == 0 else {
        throw AIReviewerError.commandFailed(codexFailureMessage(status: status, logURL: logURL))
    }

    guard FileManager.default.fileExists(atPath: outputURL.path) else {
        throw AIReviewerError.missingPath(outputURL.path)
    }
}
