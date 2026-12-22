import AppKit
import Foundation

// What the Providers page knows about each review engine on this Mac: whether its command line
// tool is installed, which version, whether a newer one exists, and whether it is signed in.

struct ProviderHealth: Sendable {
    let provider: AIProvider
    /// False for OpenRouter, which is called over HTTPS and has nothing to install.
    var usesCommandLineTool = true
    var executablePath: String?
    /// Where the command is found before links are followed, such as `~/.local/bin/codex`.
    var commandPath: String?
    var installedVersion: String?
    var latestVersion: String?
    var signedIn = false
    var signInSummary = ""

    var installed: Bool {
        !usesCommandLineTool || executablePath != nil
    }

    var updateAvailable: Bool {
        guard let installedVersion, let latestVersion else {
            return false
        }
        return versionIsOlder(installedVersion, than: latestVersion)
    }

    var ready: Bool {
        installed && signedIn
    }
}

func providerDisplayName(_ provider: AIProvider) -> String {
    switch provider {
    case .codex:
        return "Codex"
    case .cursor:
        return "Cursor Agent"
    case .openrouter:
        return "OpenRouter"
    case .claude:
        return "Claude Code"
    case .antigravity:
        return "Antigravity"
    }
}

func providerMaker(_ provider: AIProvider) -> String {
    switch provider {
    case .codex:
        return "OpenAI"
    case .cursor:
        return "Cursor"
    case .openrouter:
        return "Any hosted model, with an API key"
    case .claude:
        return "Anthropic"
    case .antigravity:
        return "Google Gemini"
    }
}

/// The name people type in Terminal.
func providerCommandName(_ provider: AIProvider) -> String? {
    switch provider {
    case .codex:
        return "codex"
    case .cursor:
        return "agent"
    case .openrouter:
        return nil
    case .claude:
        return "claude"
    case .antigravity:
        return "agy"
    }
}

func providerInstallCommand(_ provider: AIProvider) -> String? {
    switch provider {
    case .codex:
        return "brew install --cask codex"
    case .cursor:
        return "curl https://cursor.com/install -fsS | bash"
    case .openrouter:
        return nil
    case .claude:
        return "curl -fsSL https://claude.ai/install.sh | bash"
    case .antigravity:
        return "brew install --cask antigravity-cli"
    }
}

/// Homebrew installs are updated through Homebrew; everything else updates itself.
func providerUpdateCommand(_ provider: AIProvider, executablePath: String?) -> String? {
    let managedByHomebrew = executablePath.map { $0.contains("/Caskroom/") || $0.contains("/Cellar/") } ?? false
    switch provider {
    case .codex:
        return managedByHomebrew ? "brew upgrade --cask codex" : "codex update"
    case .cursor:
        return "agent update"
    case .openrouter:
        return nil
    case .claude:
        return "claude update"
    case .antigravity:
        return managedByHomebrew ? "brew upgrade --cask antigravity-cli" : "agy update"
    }
}

func providerSignInCommand(_ provider: AIProvider) -> String? {
    switch provider {
    case .codex:
        return "codex login"
    case .cursor:
        return "agent login"
    case .openrouter:
        return nil
    case .claude:
        return "claude setup-token"
    case .antigravity:
        return "agy login"
    }
}

// MARK: Versions

/// The version inside whatever a tool prints for `--version`, such as `codex-cli 0.179.0`.
func extractVersion(_ text: String) -> String? {
    guard let range = text.range(of: #"\d+(?:\.\d+)+(?:-[0-9A-Za-z]+)?"#, options: .regularExpression) else {
        return nil
    }
    return String(text[range])
}

/// A version without its build hash, for showing to people.
func displayVersion(_ version: String) -> String {
    version.split(separator: "-").first.map(String.init) ?? version
}

func versionNumbers(_ version: String) -> [Int] {
    let numeric = version.split(separator: "-").first.map(String.init) ?? version
    return numeric.split(separator: ".").compactMap { Int($0) }
}

func versionIsOlder(_ installed: String, than latest: String) -> Bool {
    let left = versionNumbers(installed)
    let right = versionNumbers(latest)
    guard !left.isEmpty, !right.isEmpty else {
        return false
    }
    for index in 0..<max(left.count, right.count) {
        let a = index < left.count ? left[index] : 0
        let b = index < right.count ? right[index] : 0
        if a != b {
            return a < b
        }
    }
    return false
}

/// Runs a short command and returns what it printed, or nil if it could not run or took too long.
/// `environment` is added to the current one.
func captureCommandOutput(
    _ executable: String,
    _ arguments: [String],
    environment: [String: String] = [:],
    timeout: Int = 15
) -> String? {
    let outputURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("ai-reviewer-capture-\(UUID().uuidString).txt")
    FileManager.default.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
    defer {
        try? FileManager.default.removeItem(at: outputURL)
    }
    guard let outputHandle = try? FileHandle(forWritingTo: outputURL) else {
        return nil
    }
    defer {
        try? outputHandle.close()
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, added in added }
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = outputHandle
    process.standardError = FileHandle.nullDevice

    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
        finished.signal()
    }
    do {
        try process.run()
    } catch {
        return nil
    }
    if finished.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
        process.terminate()
        if finished.wait(timeout: .now() + .seconds(2)) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = finished.wait(timeout: .now() + .seconds(2))
        }
        return nil
    }
    guard process.terminationStatus == 0,
          let data = try? Data(contentsOf: outputURL) else {
        return nil
    }
    return String(decoding: data, as: UTF8.self)
}

/// Asks the place each tool is published for its newest release number. Only the URL is sent.
func fetchLatestProviderVersion(_ provider: AIProvider) -> String? {
    func fetch(_ url: String) -> String? {
        captureCommandOutput("/usr/bin/curl", ["-fsSL", "--max-time", "8", url], timeout: 12)
    }
    func jsonVersion(_ url: String) -> String? {
        guard let text = fetch(url),
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let version = object["version"] as? String else {
            return nil
        }
        // Homebrew casks carry a build number after a comma.
        return version.split(separator: ",").first.map(String.init)
    }

    switch provider {
    case .codex:
        return jsonVersion("https://registry.npmjs.org/@openai/codex/latest")
    case .claude:
        return jsonVersion("https://registry.npmjs.org/@anthropic-ai/claude-code/latest")
    case .antigravity:
        return jsonVersion("https://formulae.brew.sh/api/cask/antigravity-cli.json")
    case .cursor:
        // Cursor publishes no version feed; its installer names the release it would fetch.
        guard let script = fetch("https://cursor.com/install"),
              let range = script.range(of: #"versions/\d{4}\.\d{2}\.\d{2}-[0-9a-f]+"#, options: .regularExpression) else {
            return nil
        }
        return String(script[range].dropFirst("versions/".count))
    case .openrouter:
        return nil
    }
}

// MARK: Local checks

/// Everything that can be learned without the network. Runs `--version`, so call it off the main thread.
func inspectProvider(_ provider: AIProvider, config: AppConfig) -> ProviderHealth {
    var health = ProviderHealth(provider: provider)

    let executable: String?
    switch provider {
    case .codex:
        executable = try? resolveCodexExecutable()
    case .cursor:
        executable = try? resolveCursorAgentExecutable()
    case .claude:
        executable = try? resolveClaudeExecutable()
    case .antigravity:
        executable = try? resolveAntigravityExecutable()
    case .openrouter:
        executable = nil
        health.usesCommandLineTool = false
    }
    if let executable {
        health.executablePath = executable
        if let command = providerCommandName(provider) {
            health.commandPath = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
                .map { expandedPath("\($0)/\(command)") }
                .first { FileManager.default.fileExists(atPath: $0) }
        }
        health.installedVersion = captureCommandOutput(executable, ["--version"]).flatMap(extractVersion)
    }

    switch provider {
    case .codex:
        let authURL = URL(fileURLWithPath: expandedPath(config.codexHome)).appendingPathComponent("auth.json")
        if let data = try? Data(contentsOf: authURL) {
            health.signedIn = true
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if object?["tokens"] is [String: Any] {
                health.signInSummary = "Signed in with your ChatGPT plan."
            } else if object?["OPENAI_API_KEY"] is String {
                health.signInSummary = "Using an OpenAI API key, billed to the API."
            } else {
                health.signInSummary = "Signed in."
            }
        } else {
            health.signInSummary = "Not signed in. Sign in once and reviews reuse that login."
        }
    case .cursor:
        if resolvedCursorAPIKey(config: config) != nil {
            health.signedIn = true
            health.signInSummary = "Using a Cursor API key."
        } else if cursorAuthMaterialExists(at: config.resolvedCursorHome) {
            health.signedIn = true
            health.signInSummary = "Signed in through agent login."
        } else {
            health.signInSummary = "Not signed in. Sign in, or save an API key below."
        }
    case .openrouter:
        if configuredSecret(.openRouterAPIKey, config: config) != nil {
            health.signedIn = true
            health.signInSummary = "An API key is saved."
        } else if resolvedOpenRouterAPIKey(config: config) != nil {
            health.signedIn = true
            health.signInSummary = "Using OPENROUTER_API_KEY from the environment."
        } else {
            health.signInSummary = "No API key yet. Paste one below."
        }
    case .claude:
        switch resolvedClaudeCredential(config: config) {
        case .oauthToken:
            health.signedIn = true
            health.signInSummary = "Using your Claude plan through a subscription token."
        case .apiKey:
            health.signedIn = true
            health.signInSummary = "Using an Anthropic API key, billed to the API rather than your plan."
        case nil:
            health.signInSummary = "No token saved. Reviews run in a sandbox and can't reuse the login from claude itself, "
                + "so get a token and paste it below."
        }
    case .antigravity:
        if antigravitySignInExists() {
            health.signedIn = true
            health.signInSummary = "Signed in with Google. Reviews use your Google AI plan."
        } else {
            health.signInSummary = "Not signed in. Sign in with the Google account that has your Google AI plan."
        }
    }
    return health
}

// MARK: Terminal

/// Opens Terminal and runs one command there, so sign-in pages, prompts and progress stay visible.
@MainActor
func runInTerminal(_ command: String, title: String) throws {
    let scriptURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("ai-reviewer-\(UUID().uuidString).command")
    let script = """
    #!/bin/zsh
    export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
    rm -f "$0"
    clear
    echo "AI Reviewer: \(title)"
    echo "$ \(command)"
    echo
    \(command)
    echo
    echo "Finished. Go back to AI Reviewer; it checks again when you return."
    """
    FileManager.default.createFile(
        atPath: scriptURL.path,
        contents: Data(script.utf8),
        attributes: [.posixPermissions: 0o700]
    )
    guard NSWorkspace.shared.open(scriptURL) else {
        try? FileManager.default.removeItem(at: scriptURL)
        throw AIReviewerError.commandFailed("Terminal could not be opened. Run this yourself: \(command)")
    }
}
