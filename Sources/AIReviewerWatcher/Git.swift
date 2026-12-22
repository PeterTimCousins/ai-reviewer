import Foundation

// Reading the repository and its worktrees.

func codexWorktreeID(from path: String) -> String? {
    let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    guard let codexIndex = components.lastIndex(of: ".codex"),
          codexIndex + 2 < components.count,
          components[codexIndex + 1] == "worktrees" else {
        return nil
    }

    let identifier = components[codexIndex + 2]
    return identifier.isEmpty ? nil : identifier
}

/// Short-lived memo for worktree facts that need a `git` subprocess. Ledger lookups ask for the same worktree ID
/// several times per commit, which across many worktrees and a deep history meant thousands of git spawns per pass.
/// Entries expire after a few seconds, so a branch switch or a new worktree is still picked up promptly.
final class WorktreeFactCache: @unchecked Sendable {
    static let shared = WorktreeFactCache()

    private let lock = NSLock()
    private var entries: [String: (value: String, expires: Date)] = [:]
    private let lifetime: TimeInterval = 5

    func value(for key: String, compute: () -> String) -> String {
        let now = Date()
        lock.lock()
        if let entry = entries[key], entry.expires > now {
            lock.unlock()
            return entry.value
        }
        lock.unlock()

        let value = compute()
        lock.lock()
        entries[key] = (value, Date().addingTimeInterval(lifetime))
        if entries.count > 512 {
            entries = entries.filter { $0.value.expires > now }
        }
        lock.unlock()
        return value
    }
}

func reportWorktreeID(config: AppConfig) -> String {
    let repoPath = standardizedWorktreePath(repoURL(config: config).path)
    if let codexID = codexWorktreeID(from: repoPath) {
        return sanitizedReportFilenameComponent(codexID)
    }
    return WorktreeFactCache.shared.value(for: "id:\(repoPath)") {
        if standardizedWorktreePath(primaryWorktreePath(config: config)) == repoPath {
            return "main"
        }
        if let branch = try? runGit(repoPath: repoPath, arguments: ["branch", "--show-current"]),
           !branch.isEmpty {
            return sanitizedReportFilenameComponent(branch)
        }

        let fallback = URL(fileURLWithPath: repoPath).lastPathComponent
        return sanitizedReportFilenameComponent(fallback)
    }
}

func reportWorktreeBranch(config: AppConfig) -> String? {
    let repoPath = standardizedWorktreePath(repoURL(config: config).path)
    guard let branch = try? runGit(repoPath: repoPath, arguments: ["branch", "--show-current"]),
          !branch.isEmpty else {
        return nil
    }
    return branch
}

func reviewLedgerKey(config: AppConfig, commit: String) -> String {
    "\(reportWorktreeID(config: config)):\(commit)"
}

func reviewBundleKey(config: AppConfig, commit: String) -> String {
    "\(reportWorktreeID(config: config))-\(commit)"
}

func primaryWorktreePath(config: AppConfig) -> String {
    let repoPath = standardizedWorktreePath(repoURL(config: config).path)
    return WorktreeFactCache.shared.value(for: "primary:\(repoPath)") {
        guard let output = try? runGit(repoPath: repoPath, arguments: ["worktree", "list", "--porcelain"]),
              let first = parseWorktreeList(output).first?.path else {
            return repoPath
        }
        return standardizedWorktreePath(first)
    }
}

func copiedReportsURL(config: AppConfig) -> URL {
    URL(fileURLWithPath: primaryWorktreePath(config: config)).appendingPathComponent(config.reportsPath)
}

func gitExecutableURL() -> URL {
    let candidates = [
        ProcessInfo.processInfo.environment["AI_REVIEWER_GIT"],
        expandedPath("~/.cache/codex-runtimes/codex-primary-runtime/dependencies/bin/git"),
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
        "/usr/bin/git"
    ].compactMap { $0 }

    for candidate in candidates {
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
    }

    return URL(fileURLWithPath: "/usr/bin/git")
}

func gitInvocationPrefix(repoPath: String) -> [String] {
    let workTree = standardizedWorktreePath(repoPath)
    let dotGitURL = URL(fileURLWithPath: workTree).appendingPathComponent(".git")
    var isDirectory: ObjCBool = false

    if FileManager.default.fileExists(atPath: dotGitURL.path, isDirectory: &isDirectory) {
        if isDirectory.boolValue {
            return ["--git-dir", dotGitURL.path, "--work-tree", workTree]
        }

        if let data = try? Data(contentsOf: dotGitURL),
           let text = String(data: data, encoding: .utf8) {
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.lowercased().hasPrefix("gitdir:") {
                let rawPath = String(line.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                let gitDir: String
                if rawPath.hasPrefix("/") {
                    gitDir = rawPath
                } else {
                    gitDir = URL(fileURLWithPath: workTree)
                        .appendingPathComponent(rawPath)
                        .standardizedFileURL
                        .path
                }
                return ["--git-dir", gitDir, "--work-tree", workTree]
            }
        }
    }

    return ["-C", workTree]
}

func runGitData(repoPath: String, arguments: [String], maxOutputBytes: Int? = nil, allowTruncatedOutput: Bool = false) throws -> Data {
    gitExecutionLock.lock()
    defer { gitExecutionLock.unlock() }

    let process = Process()
    process.executableURL = gitExecutableURL()
    process.arguments = gitInvocationPrefix(repoPath: repoPath) + arguments

    let outputPipe = Pipe()
    let errorPipe = Pipe()
    let outputBuffer = PipeBuffer()
    let errorBuffer = PipeBuffer()
    defer {
        outputPipe.fileHandleForReading.closeFile()
        outputPipe.fileHandleForWriting.closeFile()
        errorPipe.fileHandleForReading.closeFile()
        errorPipe.fileHandleForWriting.closeFile()
    }
    process.standardOutput = outputPipe
    process.standardError = errorPipe

    let readerGroup = DispatchGroup()
    readerGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        defer { readerGroup.leave() }
        while true {
            let data = outputPipe.fileHandleForReading.readData(ofLength: 64 * 1024)
            guard !data.isEmpty else {
                return
            }
            if let maxOutputBytes, !outputBuffer.append(data, maxBytes: maxOutputBytes) {
                process.terminate()
                return
            }
            if maxOutputBytes == nil {
                outputBuffer.append(data)
            }
        }
    }
    readerGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        defer { readerGroup.leave() }
        while true {
            let data = errorPipe.fileHandleForReading.readData(ofLength: 64 * 1024)
            guard !data.isEmpty else {
                return
            }
            errorBuffer.append(data)
        }
    }

    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
        finished.signal()
    }

    try process.run()
    outputPipe.fileHandleForWriting.closeFile()
    errorPipe.fileHandleForWriting.closeFile()

    let timeoutSeconds = maxOutputBytes == nil ? 30 : 120
    if finished.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
        process.terminate()
        if finished.wait(timeout: .now() + .seconds(2)) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = finished.wait(timeout: .now() + .seconds(2))
        }
        readerGroup.wait()
        throw AIReviewerError.commandFailed("git timed out after \(timeoutSeconds)s: git \(arguments.joined(separator: " "))")
    }

    readerGroup.wait()

    let output = outputBuffer.snapshot()
    let errorOutput = String(data: errorBuffer.snapshot(), encoding: .utf8) ?? ""

    if let maxOutputBytes, outputBuffer.didExceedLimit {
        if allowTruncatedOutput {
            return output
        }

        throw AIReviewerError.invalidConfig("git output exceeded \(maxOutputBytes) bytes for git \(arguments.joined(separator: " "))")
    }

    guard process.terminationStatus == 0 else {
        let message = errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        throw AIReviewerError.commandFailed(message.isEmpty ? "git exited with status \(process.terminationStatus)" : message)
    }

    return output
}

func runGit(repoPath: String, arguments: [String]) throws -> String {
    let output = String(decoding: try runGitData(repoPath: repoPath, arguments: arguments), as: UTF8.self)
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
}

func repoURL(config: AppConfig) -> URL {
    URL(fileURLWithPath: expandedPath(config.repoPath))
}

struct WorktreeTarget {
    let path: String
    let head: String
    let branch: String?

    var displayName: String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        if let branch, !branch.isEmpty {
            return "\(name) (\(branch))"
        }
        return name
    }
}

func cacheURL(config: AppConfig) -> URL {
    URL(fileURLWithPath: expandedPath(config.reviewCachePath))
}

func bundlesURL(config: AppConfig) -> URL {
    cacheURL(config: config).appendingPathComponent("bundles")
}

func aiRunsURL(config: AppConfig) -> URL {
    cacheURL(config: config).appendingPathComponent("ai-runs")
}

func legacyCodexRunsURL(config: AppConfig) -> URL {
    cacheURL(config: config).appendingPathComponent("codex-runs")
}

func standardizedWorktreePath(_ path: String) -> String {
    URL(fileURLWithPath: expandedPath(path)).standardizedFileURL.path
}

func gitDirURL(forWorktreePath path: String) -> URL? {
    let worktreeURL = URL(fileURLWithPath: standardizedWorktreePath(path), isDirectory: true)
    let dotGitURL = worktreeURL.appendingPathComponent(".git")
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: dotGitURL.path, isDirectory: &isDirectory) else {
        return nil
    }
    if isDirectory.boolValue {
        return dotGitURL
    }
    guard let data = try? Data(contentsOf: dotGitURL),
          let text = String(data: data, encoding: .utf8) else {
        return nil
    }
    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard line.lowercased().hasPrefix("gitdir:") else {
        return nil
    }
    let rawPath = String(line.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    if rawPath.hasPrefix("/") {
        return URL(fileURLWithPath: rawPath).standardizedFileURL
    }
    return worktreeURL.appendingPathComponent(rawPath).standardizedFileURL
}

func commonGitDirURL(for gitDirURL: URL) -> URL {
    let commonDirURL = gitDirURL.appendingPathComponent("commondir")
    guard let data = try? Data(contentsOf: commonDirURL),
          let text = String(data: data, encoding: .utf8) else {
        return gitDirURL
    }
    let rawPath = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if rawPath.hasPrefix("/") {
        return URL(fileURLWithPath: rawPath).standardizedFileURL
    }
    return gitDirURL.appendingPathComponent(rawPath).standardizedFileURL
}

/// Git keeps most branches of a big repository in one file. It is read once and then only when it changes,
/// because every worktree is looked up in it at every check.
private final class PackedRefs: @unchecked Sendable {
    static let shared = PackedRefs()

    private let lock = NSLock()
    private var path = ""
    private var stamp = ""
    private var commits: [Substring: Substring] = [:]

    func commit(of ref: String, in url: URL) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let current = fileStamp(url)
        if path != url.path || stamp != current {
            commits = [:]
            for line in ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
                where !line.hasPrefix("#") && !line.hasPrefix("^") {
                if let space = line.firstIndex(of: " ") {
                    commits[line[line.index(after: space)...]] = line[..<space]
                }
            }
            (path, stamp) = (url.path, current)
        }
        return commits[Substring(ref)].map(String.init)
    }
}

func packedRef(in commonGitDirURL: URL, ref: String) -> String? {
    PackedRefs.shared.commit(of: ref, in: commonGitDirURL.appendingPathComponent("packed-refs"))
}

func resolveGitHead(worktreePath: String) -> (head: String, branch: String?)? {
    guard let gitDirURL = gitDirURL(forWorktreePath: worktreePath),
          let headData = try? Data(contentsOf: gitDirURL.appendingPathComponent("HEAD")),
          let headText = String(data: headData, encoding: .utf8) else {
        return nil
    }
    let headLine = headText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard headLine.hasPrefix("ref: ") else {
        return headLine.isEmpty ? nil : (headLine, nil)
    }
    let ref = String(headLine.dropFirst("ref: ".count))
    let commonDirURL = commonGitDirURL(for: gitDirURL)
    let refURL = commonDirURL.appendingPathComponent(ref)
    let resolved = (try? String(contentsOf: refURL, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        ?? packedRef(in: commonDirURL, ref: ref)
    guard let resolved, !resolved.isEmpty else {
        return nil
    }
    let branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
    return (resolved, branch)
}

/// Whether a checkout is there but what it has checked out cannot be read. One on a branch without any commits is fine.
func hasDamagedHead(worktreePath: String) -> Bool {
    guard FileManager.default.fileExists(atPath: "\(worktreePath)/.git") else {
        return false
    }
    guard let gitDirURL = gitDirURL(forWorktreePath: worktreePath),
          let head = try? String(contentsOf: gitDirURL.appendingPathComponent("HEAD"), encoding: .utf8) else {
        return true
    }
    let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
    guard line.hasPrefix("ref: ") else {
        return line.isEmpty
    }
    let ref = commonGitDirURL(for: gitDirURL).appendingPathComponent(String(line.dropFirst("ref: ".count)))
    return (try? String(contentsOf: ref, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? false
}

func worktreeStateKey(config: AppConfig) -> String {
    standardizedWorktreePath(repoURL(config: config).path)
}

func configForWorktree(_ config: AppConfig, path: String) -> AppConfig {
    var next = config
    next.repoPath = path
    return next
}

func currentWorktreeTarget(config: AppConfig) throws -> WorktreeTarget {
    let repoPath = standardizedWorktreePath(repoURL(config: config).path)
    guard let resolved = resolveGitHead(worktreePath: repoPath) else {
        throw AIReviewerError.invalidPath("\(repoPath) is not a Git worktree")
    }
    return WorktreeTarget(path: repoPath, head: resolved.head, branch: resolved.branch)
}

func parseWorktreeList(_ output: String) -> [(path: String, head: String?, branch: String?)] {
    var entries: [(path: String, head: String?, branch: String?)] = []
    var currentPath: String?
    var currentHead: String?
    var currentBranch: String?

    func flushCurrent() {
        guard let currentPath else {
            return
        }
        entries.append((path: currentPath, head: currentHead, branch: currentBranch))
    }

    for line in output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
        if line.hasPrefix("worktree ") {
            flushCurrent()
            currentPath = String(line.dropFirst("worktree ".count))
            currentHead = nil
            currentBranch = nil
        } else if line.hasPrefix("HEAD ") {
            currentHead = String(line.dropFirst("HEAD ".count))
        } else if line.hasPrefix("branch ") {
            let ref = String(line.dropFirst("branch ".count))
            currentBranch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        }
    }

    flushCurrent()
    return entries
}

func discoveredWorktreeTargets(config: AppConfig) throws -> [WorktreeTarget] {
    let basePath = standardizedWorktreePath(repoURL(config: config).path)
    guard let baseGitDirURL = gitDirURL(forWorktreePath: basePath) else {
        return [try currentWorktreeTarget(config: config)]
    }
    let commonDirURL = commonGitDirURL(for: baseGitDirURL)
    // The main checkout is not among the linked ones, and the project can be any of them.
    var paths = [basePath, primaryWorktreePath(config: config)]
    let worktreesURL = commonDirURL.appendingPathComponent("worktrees", isDirectory: true)
    if let entries = try? FileManager.default.contentsOfDirectory(at: worktreesURL, includingPropertiesForKeys: nil) {
        for entry in entries {
            let gitdirURL = entry.appendingPathComponent("gitdir")
            guard let data = try? Data(contentsOf: gitdirURL),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }
            let dotGitPath = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dotGitPath.isEmpty else {
                continue
            }
            let worktreePath = URL(fileURLWithPath: dotGitPath)
                .deletingLastPathComponent()
                .standardizedFileURL
                .path
            paths.append(worktreePath)
        }
    }

    var seen = Set<String>()
    let targets = paths.compactMap { rawPath -> WorktreeTarget? in
        let path = standardizedWorktreePath(rawPath)
        guard seen.insert(path).inserted,
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        guard let resolved = resolveGitHead(worktreePath: path) else {
            // Kept without a commit, so that it is missed rather than forgotten.
            return hasDamagedHead(worktreePath: path) ? WorktreeTarget(path: path, head: "", branch: nil) : nil
        }
        return WorktreeTarget(path: path, head: resolved.head, branch: resolved.branch)
    }

    if targets.allSatisfy(\.head.isEmpty) {
        return [try currentWorktreeTarget(config: config)]
    }

    return targets
}

func configuredWorktreeTargets(config: AppConfig) throws -> [WorktreeTarget] {
    if config.shouldWatchAllWorktrees {
        return try discoveredWorktreeTargets(config: config)
    }

    return [try currentWorktreeTarget(config: config)]
}

func configuredWorktreeConfigs(config: AppConfig) throws -> [AppConfig] {
    try configuredWorktreeTargets(config: config).map { target in
        configForWorktree(config, path: target.path)
    }
}

func validatePaths(config: AppConfig) throws {
    let repoPath = repoURL(config: config).path
    guard FileManager.default.fileExists(atPath: repoPath) else {
        throw AIReviewerError.missingPath(repoPath)
    }

    guard resolveGitHead(worktreePath: repoPath) != nil else {
        throw AIReviewerError.invalidPath("\(repoPath) is not a Git worktree")
    }
    try FileManager.default.createDirectory(at: copiedReportsURL(config: config), withIntermediateDirectories: true)
}
