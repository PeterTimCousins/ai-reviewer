import Foundation

// What a provider gets to see of a commit: its details, diff, files and the context that goes with them.

let bundleReviewFilename = "review.md"
let legacyBundleReviewFilename = "codex-review.md"
let bundleReviewLogFilename = "ai.log"
let legacyBundleReviewLogFilename = "codex.log"
let appCLICommandNotification = Notification.Name("com.ai-reviewer.cli-command")

func bundleReviewURL(bundleURL: URL) -> URL {
    bundleURL.appendingPathComponent(bundleReviewFilename)
}

func resolveBundleReviewURL(bundleURL: URL) -> URL? {
    let current = bundleReviewURL(bundleURL: bundleURL)
    if FileManager.default.fileExists(atPath: current.path) {
        return current
    }

    let legacy = bundleURL.appendingPathComponent(legacyBundleReviewFilename)
    if FileManager.default.fileExists(atPath: legacy.path) {
        return legacy
    }

    return nil
}

func bundleReviewLogURL(bundleURL: URL) -> URL {
    bundleURL.appendingPathComponent(bundleReviewLogFilename)
}

func resolveBundleReviewLogURL(bundleURL: URL) -> URL? {
    let current = bundleReviewLogURL(bundleURL: bundleURL)
    if FileManager.default.fileExists(atPath: current.path) {
        return current
    }

    let legacy = bundleURL.appendingPathComponent(legacyBundleReviewLogFilename)
    if FileManager.default.fileExists(atPath: legacy.path) {
        return legacy
    }

    return nil
}

struct ChangedFile: Codable {
    let status: String
    let path: String
    let oldPath: String?
}

struct BundleManifest: Codable {
    let schemaVersion: Int
    let commit: String
    let shortCommit: String
    let branch: String
    let worktreeID: String?
    let worktreePath: String?
    let worktreeBranch: String?
    let createdAt: String
    let reviewProfile: String
    let changedFiles: [ChangedFile]
}

func parseChangedFiles(repoPath: String, commit: String) throws -> [(status: String, path: String, oldPath: String?)] {
    try parseChangedFiles(repoPath: repoPath, commit: commit, ignorePaths: [])
}

func parseChangedFiles(repoPath: String, commit: String, ignorePaths: [String]) throws -> [(status: String, path: String, oldPath: String?)] {
    // Names come between zero bytes, because in lines Git puts quotes and escapes in the ones that are not plain ASCII.
    let output = try runGitData(
        repoPath: repoPath,
        arguments: ["diff-tree", "--root", "--no-commit-id", "--name-status", "-z", "-r", "-M", commit] + gitPathspecArguments(ignorePaths: ignorePaths)
    )
    var fields = output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }[...]
    var changes: [(status: String, path: String, oldPath: String?)] = []
    while let status = fields.popFirst(), let path = fields.popFirst() {
        if status.hasPrefix("R") || status.hasPrefix("C"), let newPath = fields.popFirst() {
            changes.append((status: status, path: newPath, oldPath: path))
        } else {
            changes.append((status: status, path: path, oldPath: nil))
        }
    }
    return changes
}

func gitPathspecArguments(ignorePaths: [String]) -> [String] {
    guard !ignorePaths.isEmpty else {
        return []
    }

    return ["--", "."] + ignorePaths.map { ":(exclude)\($0)" }
}

func reviewableDiffData(repoPath: String, commit: String, ignorePaths: [String], maxDiffBytes: Int?) throws -> Data {
    let limit: Int?
    if let maxDiffBytes, maxDiffBytes > 0 {
        guard maxDiffBytes < Int.max else {
            throw AIReviewerError.invalidConfig("maxDiffBytes is too large")
        }
        limit = maxDiffBytes + 1
    } else {
        limit = nil
    }

    do {
        return try runGitData(
            repoPath: repoPath,
            arguments: ["-c", "core.quotePath=false", "show", "--format=", "--find-renames", "--patch", commit] + gitPathspecArguments(ignorePaths: ignorePaths),
            maxOutputBytes: limit
        )
    } catch AIReviewerError.invalidConfig(_) where limit != nil {
        throw AIReviewerError.permanentReviewSkip("reviewable diff is above profile limit \(maxDiffBytes ?? 0) bytes")
    }
}

func safeRelativePath(_ path: String) throws -> String {
    guard !path.isEmpty,
          !path.hasPrefix("/"),
          !path.split(separator: "/").contains("..")
    else {
        throw AIReviewerError.invalidPath(path)
    }

    return path
}

/// The whole project as it was at the commit, for the agents to look things up in. Taken from Git and not from the working
/// folder, which has secrets, unfinished work and whatever changes while they read.
func copyProject(repoPath: String, commit: String, ignorePaths: [String], to projectURL: URL) throws {
    let archiveURL = projectURL.appendingPathExtension("tar")
    try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: archiveURL) }
    // Read from the top folder: started anywhere below it, Git would take only that part.
    _ = try runGitData(
        repoPath: repoPath,
        arguments: ["archive", "--format=tar", "--output=\(archiveURL.path)", "\(commit)^{tree}"] + gitPathspecArguments(ignorePaths: ignorePaths)
    )
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    process.arguments = ["-x", "-f", archiveURL.path, "-C", projectURL.path]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw AIReviewerError.commandFailed("The copy of the project could not be unpacked (tar exited with status \(process.terminationStatus))")
    }
}

func reviewContextExcerpt(_ source: String, path: String, headings: [String]?) -> String {
    let lines = source.components(separatedBy: "\n")
    guard let headings, !headings.isEmpty else {
        return "--- \(path):1 (complete file) ---\n\(source)"
    }
    var output: [String] = []
    var activeLevel: Int?
    var introductory = true
    var found = Set<String>()
    for (index, line) in lines.enumerated() {
        let level = line.prefix(while: { $0 == "#" }).count
        let isHeading = level > 0 && line.dropFirst(level).hasPrefix(" ")
        if isHeading && level > 1 { introductory = false }
        if isHeading, let active = activeLevel, level <= active { activeLevel = nil }
        if isHeading && headings.contains(line) {
            activeLevel = level
            found.insert(line)
            output.append("--- \(path):\(index + 1) (selected section) ---")
        }
        // Include the document's introductory section as scope evidence.
        if activeLevel != nil || introductory {
            output.append(line)
        }
    }
    for heading in headings where !found.contains(heading) {
        output.append("--- \(path): requested section missing at commit: \(heading) ---")
    }
    return output.joined(separator: "\n")
}

func materializeReviewContext(repoPath: String, commit: String, profile: ReviewProfile,
                              changedFiles: [ChangedFile], bundleURL: URL) throws {
    let totalLimit = 196608
    let fileLimit = 65536
    var remaining = totalLimit
    var sections: [String] = []
    var records: [ReviewContextFile] = []
    var seen = Set<String>()
    let tree = try runGitData(repoPath: repoPath, arguments: ["ls-tree", "-r", "-z", "--name-only", commit])
    let available = Set(tree.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { path in
        !profile.ignorePaths.contains { pattern in
            pattern.withCString { glob in path.withCString { candidate in fnmatch(glob, candidate, 0) == 0 } }
        }
    })

    func include(_ path: String, headings: [String]? = nil) throws {
        let safePath = try safeRelativePath(path)
        guard seen.insert(safePath).inserted else { return }
        guard available.contains(safePath) else {
            records.append(ReviewContextFile(path: safePath, status: "missing-at-commit", bytes: 0, excerpt: false))
            return
        }
        guard remaining > 256 else {
            records.append(ReviewContextFile(path: safePath, status: "omitted-budget", bytes: 0, excerpt: headings != nil))
            return
        }
        // Read bounded Git blobs, never the working tree or symlink targets.
        let raw = try runGitData(repoPath: repoPath, arguments: ["show", "\(commit):\(safePath)"],
                                 maxOutputBytes: 524289, allowTruncatedOutput: true)
        guard !raw.contains(0), let source = String(data: raw, encoding: .utf8) else {
            records.append(ReviewContextFile(path: safePath, status: "omitted-nontext", bytes: 0, excerpt: false))
            return
        }
        let excerpt = reviewContextExcerpt(source, path: safePath, headings: headings)
        let bytes = Data(excerpt.utf8)
        // Reserve space for separators and a truncation notice within the total cap.
        let limit = min(remaining - 256, fileLimit)
        let capped = bytes.count > limit || raw.count > 524288
        sections.append(String(decoding: bytes.prefix(limit), as: UTF8.self))
        if capped { sections.append("--- \(safePath): context truncated; missing content is not evidence of a defect ---") }
        remaining = totalLimit - sections.joined(separator: "\n\n").utf8.count
        records.append(ReviewContextFile(path: safePath, status: capped ? "capped" : "included",
                                         bytes: min(bytes.count, limit), excerpt: headings != nil))
    }

    var selectedRules: [ReviewContextRule] = []
    for rule in profile.contextRules ?? [] {
        if let prefixes = rule.whenPathPrefixes,
           !prefixes.contains(where: { prefix in
               changedFiles.contains { $0.path.hasPrefix(prefix) || ($0.oldPath?.hasPrefix(prefix) ?? false) }
           }) { continue }
        for path in rule.paths {
            if let index = selectedRules.firstIndex(where: { $0.paths == [path] }) {
                if let existing = selectedRules[index].headings, let additional = rule.headings {
                    selectedRules[index].headings = Array(Set(existing + additional)).sorted()
                } else { selectedRules[index].headings = nil }
            } else {
                selectedRules.append(ReviewContextRule(paths: [path], headings: rule.headings))
            }
        }
    }
    for rule in selectedRules { try include(rule.paths[0], headings: rule.headings) }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try writeData(try encoder.encode(records), to: bundleURL.appendingPathComponent("context-files.json"))
    try writeData(Data(sections.joined(separator: "\n\n").utf8), to: bundleURL.appendingPathComponent("context.txt"))
}

func materializeHead(config: AppConfig) throws -> URL {
    let profile = try loadReviewProfile(config: config)
    let repoPath = repoURL(config: config).path
    let commit = try runGit(repoPath: repoPath, arguments: ["rev-parse", "HEAD"])
    return try materializeCommit(config: config, profile: profile, commit: commit)
}

func materializeHead(config: AppConfig, profile: ReviewProfile) throws -> URL {
    let repoPath = repoURL(config: config).path
    let commit = try runGit(repoPath: repoPath, arguments: ["rev-parse", "HEAD"])
    return try materializeCommit(config: config, profile: profile, commit: commit)
}

func materializeCommit(config: AppConfig, profile: ReviewProfile, commit: String) throws -> URL {
    try validatePaths(config: config)

    let repoPath = repoURL(config: config).path
    let branch = try runGit(repoPath: repoPath, arguments: ["branch", "--show-current"])
    let worktreeID = reportWorktreeID(config: config)
    let worktreePath = standardizedWorktreePath(repoPath)
    let resolvedCommit = try runGit(repoPath: repoPath, arguments: ["rev-parse", commit])
    let shortCommit = try runGit(repoPath: repoPath, arguments: ["rev-parse", "--short", resolvedCommit])

    let bundleURL = bundlesURL(config: config)
        .appendingPathComponent(reviewBundleKey(config: config, commit: resolvedCommit))

    try removeCacheItemDirectly(at: bundleURL, under: bundlesURL(config: config))
    try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)

    let commitText = try runGitData(repoPath: repoPath, arguments: ["show", "--no-patch", "--format=fuller", resolvedCommit])
    try writeData(commitText, to: bundleURL.appendingPathComponent("commit.txt"))

    let diff = try reviewableDiffData(
        repoPath: repoPath,
        commit: resolvedCommit,
        ignorePaths: profile.ignorePaths,
        maxDiffBytes: profile.maxDiffBytes
    )
    if let maxDiffBytes = profile.maxDiffBytes, maxDiffBytes > 0, diff.count > maxDiffBytes {
        throw AIReviewerError.permanentReviewSkip("reviewable diff is \(diff.count) bytes, above profile limit \(maxDiffBytes)")
    }
    try writeData(diff, to: bundleURL.appendingPathComponent("diff.patch"))

    let profileEncoder = JSONEncoder()
    profileEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try writeData(try profileEncoder.encode(profile), to: bundleURL.appendingPathComponent("review-profile.json"))

    let changedFiles = try parseChangedFiles(repoPath: repoPath, commit: resolvedCommit, ignorePaths: profile.ignorePaths)
        .map { ChangedFile(status: $0.status, path: $0.path, oldPath: $0.oldPath) }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601

    let changedFilesData = try encoder.encode(changedFiles)
    try writeData(changedFilesData, to: bundleURL.appendingPathComponent("changed-files.json"))
    try materializeReviewContext(repoPath: repoPath, commit: resolvedCommit,
                                 profile: profile, changedFiles: changedFiles, bundleURL: bundleURL)

    let manifest = BundleManifest(
        schemaVersion: 1,
        commit: resolvedCommit,
        shortCommit: shortCommit,
        branch: branch.isEmpty ? "(detached)" : branch,
        worktreeID: worktreeID,
        worktreePath: worktreePath,
        worktreeBranch: branch.isEmpty ? nil : branch,
        createdAt: ISO8601DateFormatter().string(from: Date()),
        reviewProfile: profile.name,
        changedFiles: changedFiles
    )
    let manifestData = try encoder.encode(manifest)
    try writeData(manifestData, to: bundleURL.appendingPathComponent("bundle.json"))

    print("materialized: \(bundleURL.path)")
    print("commit: \(shortCommit)")
    print("changedFiles: \(changedFiles.count)")

    return bundleURL
}
