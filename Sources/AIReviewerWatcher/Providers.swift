import AppKit
import Foundation

// What the window knows about each review engine on this Mac: whether its command line
// tool is installed, which version, whether a newer one exists, and whether it is signed in.

struct ProviderHealth: Sendable {
    let provider: AIProvider
    /// False for OpenRouter, which is called over HTTPS and has nothing to install.
    var usesCommandLineTool = true
    var executablePath: String?
    /// Where the command is found before links are followed, such as `~/.local/bin/codex`.
    var commandPath: String?
    var installedVersion: String?
    var hasSavedKey = false
    var latestVersion: String?
    var signedIn = false
    var signInSummary = ""
    /// The keychain did not let its key be read, which is not the same as there being none.
    var keychainIsLocked = false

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
        return "Cursor"
    case .openrouter:
        return "OpenRouter"
    case .claude:
        return "Claude"
    case .antigravity:
        return "Antigravity"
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
/// `environment` is added to the current one. The output is only ever held in memory, and a key in `environment` is taken
/// out of it. With `asking`, that is what it gets to read, and it can go once it has printed the answer.
func captureCommandOutput(
    _ executable: String,
    _ arguments: [String],
    environment: [String: String] = [:],
    asking question: (text: String, answer: String)? = nil,
    timeout: Int = 15
) -> String? {
    let pipe = Pipe()
    let printed = PipeBuffer()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let keys = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "CURSOR_API_KEY", "OPENROUTER_API_KEY"]
    process.environment = ProcessInfo.processInfo.environment.filter { !keys.contains($0.key) }
        .merging(environment) { _, added in added }
    let input = question.map { _ in Pipe() }
    process.standardInput = input ?? FileHandle.nullDevice
    process.standardOutput = pipe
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
    // Read while it runs, because a full pipe would hold it up.
    let everything = DispatchSemaphore(value: 0)
    try? pipe.fileHandleForWriting.close()
    if let question, let input {
        // It may be gone already, which must not end this app as well.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data(question.text.utf8))
    }
    Thread.detachNewThread {
        while case let data = pipe.fileHandleForReading.availableData, !data.isEmpty {
            printed.append(data)
            if let question, String(decoding: printed.snapshot(), as: UTF8.self).contains(question.answer) {
                try? input?.fileHandleForWriting.close()
            }
        }
        everything.signal()
    }
    if finished.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
        process.terminate()
        if finished.wait(timeout: .now() + .seconds(2)) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = finished.wait(timeout: .now() + .seconds(2))
        }
        return nil
    }
    // A helper it left running can keep the pipe open; what it says does not count.
    _ = everything.wait(timeout: .now() + .seconds(1))
    guard process.terminationStatus == 0 else {
        return nil
    }
    return removing(keys.compactMap { environment[$0] }.filter { !$0.isEmpty }, from: String(decoding: printed.snapshot(), as: UTF8.self))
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
        let hasFile = FileManager.default.fileExists(atPath: expandedPath(config.codexHome + "/auth.json"))
        health.signedIn = codexPlanSignIn(home: config.codexHome) != nil
        health.signInSummary = health.signedIn ? "Signed in with your ChatGPT plan"
            : hasFile ? "Not signed in with a ChatGPT plan" : "Not signed in"
    case .cursor:
        if configuredSecret(.cursorAPIKey, config: config) != nil {
            health.signedIn = true
            health.signInSummary = "Connected with a key"
        } else if cursorKeyFromEnvironment() != nil {
            health.signedIn = true
            health.signInSummary = "Using CURSOR_API_KEY from the environment"
        } else if cursorAuthMaterialExists(at: config.resolvedCursorHome) {
            health.signedIn = true
            health.signInSummary = "Signed in with your Cursor account"
        } else {
            health.signInSummary = "Not signed in"
        }
    case .openrouter:
        if configuredSecret(.openRouterAPIKey, config: config) != nil {
            health.signedIn = true
            health.signInSummary = "Connected with a key"
        } else if resolvedOpenRouterAPIKey(config: config) != nil {
            health.signedIn = true
            health.signInSummary = "Using OPENROUTER_API_KEY from the environment"
        } else {
            health.signInSummary = "Not connected"
        }
    case .claude:
        switch resolvedClaudeCredential(config: config) {
        case .oauthToken:
            health.signedIn = true
            health.signInSummary = "Signed in with your Claude plan"
        case .apiKey:
            health.signedIn = true
            health.signInSummary = "Using an Anthropic key, which is billed separately from your plan"
        case nil:
            health.signInSummary = "Not signed in"
        }
    case .antigravity:
        if antigravitySignInExists() {
            health.signedIn = true
            health.signInSummary = "Signed in with your Google account"
        } else {
            health.signInSummary = "Not signed in"
        }
    }
    do {
        health.hasSavedKey = try windowProviderKeys(provider).contains { try storedSecret($0) != nil }
    } catch {
        health.keychainIsLocked = true
        if !health.signedIn {
            health.signInSummary = "Your Mac’s keychain is locked, so a saved key cannot be read"
        }
    }
    return health
}

/// Changes when somebody signs in again in Terminal. Empty for providers whose sign-in is a key that is saved here.
func signInStamp(_ provider: AIProvider, config: AppConfig) -> String {
    switch provider {
    case .codex:
        return fileStamp(URL(fileURLWithPath: expandedPath(config.codexHome + "/auth.json")))
    case .cursor:
        return ["auth.json", "cli-config.json"].map {
            fileStamp(URL(fileURLWithPath: expandedPath(config.resolvedCursorHome + "/" + $0)))
        }.joined(separator: " ")
    case .antigravity:
        // What the keychain says about the item, such as when it was changed. The sign-in itself is not read.
        return "item " + (captureCommandOutput("/usr/bin/security", ["find-generic-password", "-s", "gemini", "-a", "antigravity"]) ?? "")
    case .claude, .openrouter:
        return ""
    }
}

/// Codex's sign-in with a ChatGPT plan, without the API key its file can also hold, and without what renews it: that works
/// only once, so a copy that used it would leave the original signed out. Nil when there is no plan.
func codexPlanSignIn(home: String) -> Data? {
    let url = URL(fileURLWithPath: expandedPath(home)).appendingPathComponent("auth.json")
    guard let data = try? Data(contentsOf: url),
          var saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          var tokens = saved["tokens"] as? [String: Any],
          let token = tokens["access_token"] as? String, !token.isEmpty else {
        return nil
    }
    tokens["refresh_token"] = ""
    saved["tokens"] = tokens
    saved["OPENAI_API_KEY"] = NSNull()
    return try? JSONSerialization.data(withJSONObject: saved)
}

/// Codex renews its sign-in every ten days or so. A run has a copy that cannot, so when the sign-in would end during the
/// run, Codex itself renews the original first. If that fails the run goes ahead, and Codex says what is wrong.
func renewCodexSignIn(ifItEndsWithin seconds: Int, home: String, executable: String) {
    // Agents start together, and one renewal is enough for all of them.
    codexRenewal.lock()
    defer {
        codexRenewal.unlock()
    }
    guard let ends = codexPlanSignIn(home: home).flatMap(signInEnd), ends.timeIntervalSinceNow < Double(seconds),
          codexRenewalTried.timeIntervalSinceNow < -60 else {
        return
    }
    codexRenewalTried = Date()
    _ = captureCommandOutput(executable, ["app-server"], environment: ["CODEX_HOME": expandedPath(home)], asking: (text: """
    {"id":1,"method":"initialize","params":{"clientInfo":{"name":"ai-reviewer","version":"1"}}}
    {"method":"initialized"}
    {"id":2,"method":"account/read","params":{"refreshToken":true}}

    """, answer: "\"id\":2"), timeout: 30)
}

private let codexRenewal = NSLock()
nonisolated(unsafe) private var codexRenewalTried = Date.distantPast

/// The moment the access token in a sign-in ends, which it says itself.
private func signInEnd(_ signIn: Data) -> Date? {
    let saved = (try? JSONSerialization.jsonObject(with: signIn)) as? [String: Any]
    let parts = ((saved?["tokens"] as? [String: Any])?["access_token"] as? String ?? "").split(separator: ".")
    guard parts.count == 3 else {
        return nil
    }
    var claims = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    claims += String(repeating: "=", count: (4 - claims.count % 4) % 4)
    let read = Data(base64Encoded: claims).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    return (read?["exp"] as? Double).map(Date.init(timeIntervalSince1970:))
}

let codexSignedOutMessage = "Codex is not authenticated with a ChatGPT plan. Run `codex login` before starting AI Reviewer."

// MARK: Terminal

/// Opens Terminal and runs one command there, so sign-in pages, prompts and progress stay visible.
@MainActor
func runInTerminal(_ command: String, title: String) async throws {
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
    // Terminal by name: on a developer's Mac these files may well open in a code editor.
    let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
    do {
        _ = try await NSWorkspace.shared.open([scriptURL], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    } catch {
        try? FileManager.default.removeItem(at: scriptURL)
        throw AIReviewerError.commandFailed("Terminal could not be opened. Run this yourself: \(command)")
    }
}
