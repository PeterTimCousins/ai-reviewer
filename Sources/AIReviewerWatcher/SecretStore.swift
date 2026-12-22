import Foundation

// Provider keys live in the macOS login keychain, never in the config file, so reading, searching or copying the
// config cannot reveal one. Apple's `security` tool owns the items: this app is signed ad hoc, so items it owned itself
// would raise a permission prompt after every rebuild, which a background review cannot answer.

enum ProviderSecret: String, CaseIterable, Sendable {
    // The raw values are the config keys that older versions used.
    case cursorAPIKey
    case openRouterAPIKey
    case claudeOAuthToken
    case claudeAPIKey

    var configField: WritableKeyPath<AppConfig, String?> {
        switch self {
        case .cursorAPIKey: return \.cursorAPIKey
        case .openRouterAPIKey: return \.openRouterAPIKey
        case .claudeOAuthToken: return \.claudeOAuthToken
        case .claudeAPIKey: return \.claudeAPIKey
        }
    }

    var title: String {
        switch self {
        case .cursorAPIKey: return "Cursor API key"
        case .openRouterAPIKey: return "OpenRouter API key"
        case .claudeOAuthToken: return "Claude subscription token"
        case .claudeAPIKey: return "Anthropic API key"
        }
    }
}

private let secretService = "com.ai-reviewer"
private let secretNotFoundStatus: Int32 = 44

/// Checks point this at a throwaway keychain file. Normally the login keychain is used.
private var secretKeychainArguments: [String] {
    ProcessInfo.processInfo.environment["AI_REVIEWER_KEYCHAIN"].map { [$0] } ?? []
}

private func runSecurity(_ arguments: [String], input: String? = nil) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    process.arguments = arguments
    let outputPipe = Pipe()
    let inputPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = input == nil ? FileHandle.nullDevice : inputPipe
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
        finished.signal()
    }
    try process.run()
    if let input {
        try inputPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try inputPipe.fileHandleForWriting.close()
    }
    // A locked keychain waits for a password that nobody may be there to type.
    if finished.wait(timeout: .now() + .seconds(20)) == .timedOut {
        process.terminate()
        throw AIReviewerError.commandFailed("The macOS keychain did not answer. Unlock the login keychain and try again.")
    }
    let output = String(decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    return (process.terminationStatus, output)
}

/// The saved key, or nil when there is none. Throws when the keychain could not be read, which is not the same thing.
func storedSecret(_ secret: ProviderSecret) throws -> String? {
    let result = try runSecurity(
        ["find-generic-password", "-s", secretService, "-a", secret.rawValue, "-w"] + secretKeychainArguments
    )
    if result.status == secretNotFoundStatus {
        return nil
    }
    guard result.status == 0 else {
        throw AIReviewerError.commandFailed(
            "The macOS keychain could not be read (status \(result.status)). Unlock the login keychain and try again."
        )
    }
    let value = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}

/// Saving to a keychain that does not exist makes macOS show a dialog offering to reset the user's keychains, so look
/// before asking it to save.
private func requireKeychainForSaving() throws {
    let path: String
    if let override = secretKeychainArguments.first {
        path = override
    } else {
        path = try runSecurity(["default-keychain"]).output
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespacesAndNewlines))
    }
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
        throw AIReviewerError.commandFailed("No macOS keychain is available to save the key in.")
    }
}

func storeSecret(_ value: String, as secret: ProviderSecret) throws {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 1000, trimmed.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
        throw AIReviewerError.invalidConfig("That does not look like a key: it is empty, too long, or contains spaces.")
    }
    if try storedSecret(secret) == trimmed {
        return
    }
    try requireKeychainForSaving()
    func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    // The command goes through standard input, because arguments are visible to other processes in `ps`.
    let hex = trimmed.utf8.map { String(format: "%02x", $0) }.joined()
    let command = [
        "add-generic-password", "-U", "-s", quoted(secretService), "-a", quoted(secret.rawValue),
        "-l", quoted("AI Reviewer: \(secret.rawValue)"), "-X", hex
    ] + secretKeychainArguments.map(quoted)
    _ = try runSecurity(["-i"], input: command.joined(separator: " ") + "\n")
    guard try storedSecret(secret) == trimmed else {
        throw AIReviewerError.commandFailed("The key could not be saved to the macOS keychain.")
    }
}

/// Saves a key somebody just chose. Claude can have a plan token or a key, and the one chosen last is the one to use,
/// so the other goes, once the new one is safe.
func chooseSecret(_ value: String, as secret: ProviderSecret) throws {
    try storeSecret(value, as: secret)
    if let other = secret.alternative {
        try deleteStoredSecret(other)
    }
}

extension ProviderSecret {
    var alternative: ProviderSecret? {
        switch self {
        case .claudeOAuthToken: return .claudeAPIKey
        case .claudeAPIKey: return .claudeOAuthToken
        default: return nil
        }
    }
}

func deleteStoredSecret(_ secret: ProviderSecret) throws {
    let result = try runSecurity(
        ["delete-generic-password", "-s", secretService, "-a", secret.rawValue] + secretKeychainArguments
    )
    guard result.status == 0 || result.status == secretNotFoundStatus else {
        throw AIReviewerError.commandFailed("The key could not be removed from the macOS keychain.")
    }
}

/// The key to use: one typed but not saved yet (or present in a config passed with --config), otherwise the saved one.
func configuredSecret(_ secret: ProviderSecret, config: AppConfig) -> String? {
    let value = config[keyPath: secret.configField]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return value.isEmpty ? (try? storedSecret(secret)) ?? nil : value
}

// MARK: Keeping keys out of config files

func isDefaultConfigURL(_ url: URL) -> Bool {
    url.resolvingSymlinksInPath().standardizedFileURL.path
        == defaultAppConfigURL().resolvingSymlinksInPath().standardizedFileURL.path
}

extension AppConfig {
    var holdsSecrets: Bool {
        ProviderSecret.allCases.contains { self[keyPath: $0.configField] != nil }
    }

    mutating func removeSecrets() {
        for secret in ProviderSecret.allCases {
            self[keyPath: secret.configField] = nil
        }
    }

    /// Moves any keys into the keychain. Throws before changing anything here if one cannot be saved.
    mutating func moveSecretsToKeychain() throws {
        for secret in ProviderSecret.allCases {
            if let value = self[keyPath: secret.configField],
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try storeSecret(value, as: secret)
            }
        }
        removeSecrets()
    }
}

private func removeSecrets(fromConfigFile url: URL) throws {
    if let data = try? Data(contentsOf: url), let clean = try withoutSecrets(data) {
        try writePrivateFile(clean, to: url)
    }
}

/// The settings in `data` without any key, or nil when there is none in them.
private func withoutSecrets(_ data: Data) throws -> Data? {
    guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          ProviderSecret.allCases.contains(where: { object[$0.rawValue] != nil }) else {
        return nil
    }
    for secret in ProviderSecret.allCases {
        object.removeValue(forKey: secret.rawValue)
    }
    return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
}

/// Keeps how a settings file was before a change. A key in it stays in that file and is not copied to another.
func backUpConfig(_ url: URL, as name: String = "cli-backup") throws {
    if let existing = try? Data(contentsOf: url) {
        try writePrivateFile(withoutSecrets(existing) ?? existing, to: url.appendingPathExtension(name))
    }
}

/// The app's own config and its backups, which share its name.
func configFileFamily(_ configURL: URL) -> [URL] {
    let directory = configURL.deletingLastPathComponent()
    let prefix = configURL.lastPathComponent
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { $0 == prefix || $0.hasPrefix(prefix + ".") }.map { directory.appendingPathComponent($0) }
}

/// Moves keys that an older version saved as plain text into the keychain, then removes them from the config and its
/// backups. If the keychain refuses, the files are left alone so no key is lost, and the next load tries again.
func migratePlaintextSecrets(in config: inout AppConfig, configURL: URL) {
    guard isDefaultConfigURL(configURL), config.holdsSecrets else {
        return
    }
    do {
        try config.moveSecretsToKeychain()
        for url in configFileFamily(configURL) {
            try removeSecrets(fromConfigFile: url)
        }
    } catch {
        fputs("Provider keys are still in the config file: \(error)\n", stderr)
    }
}

/// Backups can hold keys after the config itself is clean, for example a copy made by an older version.
func removeSecretsFromConfigBackups(configURL: URL) {
    guard isDefaultConfigURL(configURL) else {
        return
    }
    for url in configFileFamily(configURL) where url.lastPathComponent != configURL.lastPathComponent {
        try? removeSecrets(fromConfigFile: url)
    }
}

// MARK: Command line

/// Reads a key without showing it or taking it as an argument, which would leave it in the shell history.
func readSecretFromStandardInput(named name: String) -> String {
    if isatty(STDIN_FILENO) == 1 {
        // Not getpass, which silently cuts anything longer than 128 characters.
        var typed = [CChar](repeating: 0, count: 2048)
        guard readpassphrase("Paste \(name) (it will not be shown): ", &typed, typed.count, RPP_ECHO_OFF) != nil else {
            return ""
        }
        return typed.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
    return readLine() ?? ""
}

// MARK: Keeping keys out of what providers write

/// What one run was given to sign in with. It could turn up in anything the provider writes. Each key is noted where it is
/// handed over, so this can never be another one than the provider got.
final class SuppliedKeys {
    private var keys: Set<String> = []
    private var signIns: [URL] = []

    func add(_ key: String) {
        keys.insert(key)
    }

    /// A sign-in file that the provider can read, and renew while it runs.
    func add(signIn: URL) {
        signIns.append(signIn)
        keys.formUnion(tokens(in: signIn))
    }

    /// The longest first, in case one is part of another.
    var all: [String] {
        keys.union(signIns.flatMap(tokens)).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
    }

    private func tokens(in file: URL) -> [String] {
        let saved = (try? Data(contentsOf: file)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        let tokens = saved["tokens"] as? [String: Any] ?? saved.filter { ["accessToken", "refreshToken"].contains($0.key) }
        return tokens.values.compactMap { $0 as? String }
    }
}

func removing(_ secrets: [String], from text: String) -> String {
    secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: "(key removed)") }
}

/// Runs a provider so that no key it was given can be read in the files it leaves, or in the error it ends with. It writes
/// inside `folder`, which is removed after the run and holds its sign-in anyway. What is kept is a copy without the keys.
func keepingKeysOut(
    in folder: URL, log: URL, output: URL, _ run: (_ log: URL, _ output: URL, _ keys: SuppliedKeys) throws -> Void
) throws {
    let written = folder.appendingPathComponent("written", isDirectory: true)
    try? FileManager.default.removeItem(at: written)
    try FileManager.default.createDirectory(at: written, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let pairs = [log, output].map { (kept: $0, written: written.appendingPathComponent($0.lastPathComponent)) }
    // An agent with a log is shown as reading.
    try writeData(Data(), to: log)

    let keys = SuppliedKeys()
    func publish(_ files: [(kept: URL, written: URL)]) throws {
        let secrets = keys.all
        for (kept, written) in files {
            if let data = try? Data(contentsOf: written) {
                try writeData(Data(removing(secrets, from: String(decoding: data, as: UTF8.self)).utf8), to: kept)
            }
        }
    }
    do {
        try run(pairs[0].written, pairs[1].written, keys)
    } catch {
        // Not the answer: it counts as finished once that is there.
        try? publish([pairs[0]])
        if case AIReviewerError.interrupted = error {
            throw error
        }
        let message = "\(error)"
        let cleaned = pairs.reduce(removing(keys.all, from: message)) {
            $0.replacingOccurrences(of: $1.written.path, with: $1.kept.path)
        }
        throw cleaned == message ? error : AIReviewerError.commandFailed(cleaned)
    }
    try publish(pairs)
}
