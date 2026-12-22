import Foundation

// What the ledger records about each commit, and the list of reviews that is made of it.

struct ReviewRecord: Codable, Sendable {
    var sha: String
    var shortSha: String
    var worktreeID: String?
    var worktreePath: String?
    var worktreeBranch: String?
    var reviewedAt: String
    var bundlePath: String
    var localReviewPath: String
    var copiedReportPath: String
    var requestID: UUID?
    var execution: [String: AgentExecution]?
}

struct ReviewFailureRecord: Codable, Sendable {
    var sha: String
    var shortSha: String
    var worktreeID: String?
    var worktreePath: String?
    var worktreeBranch: String?
    var failedAt: String
    var error: String
    var bundlePath: String?
    var localReviewPath: String?
    var requestID: UUID?
    var execution: [String: AgentExecution]?
    /// The engine that did not finish. Older records leave it out.
    var engine: AIProvider?
    /// How many times in a row this commit has failed. Older records leave it out.
    var attempts: Int?
}

struct ReviewState: Codable, Sendable {
    var schemaVersion: Int
    var updatedAt: String?
    var lastSeenHead: String?
    var worktreeHeads: [String: String]?
    var lastBundlePath: String?
    var lastReviewPath: String?
    var skipped: [String: ReviewSkipRecord]?
    var reviewed: [String: ReviewRecord]
    var failed: [String: ReviewFailureRecord]
    /// Set on the first run ever: commits older than this are history, not work to do.
    var ignoreCommitsBefore: String?
    /// Commits that were found and have no result yet.
    var owed: [String]?
    /// Which repository this is about. Only written once there is more than one.
    var repository: String?

    init(
        schemaVersion: Int,
        updatedAt: String?,
        lastSeenHead: String?,
        worktreeHeads: [String: String]?,
        lastBundlePath: String?,
        lastReviewPath: String?,
        skipped: [String: ReviewSkipRecord]?,
        reviewed: [String: ReviewRecord],
        failed: [String: ReviewFailureRecord]
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.lastSeenHead = lastSeenHead
        self.worktreeHeads = worktreeHeads
        self.lastBundlePath = lastBundlePath
        self.lastReviewPath = lastReviewPath
        self.skipped = skipped
        self.reviewed = reviewed
        self.failed = failed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        lastSeenHead = try container.decodeIfPresent(String.self, forKey: .lastSeenHead)
        worktreeHeads = try container.decodeIfPresent([String: String].self, forKey: .worktreeHeads) ?? [:]
        lastBundlePath = try container.decodeIfPresent(String.self, forKey: .lastBundlePath)
        lastReviewPath = try container.decodeIfPresent(String.self, forKey: .lastReviewPath)
        skipped = try container.decodeIfPresent([String: ReviewSkipRecord].self, forKey: .skipped) ?? [:]
        reviewed = try container.decodeIfPresent([String: ReviewRecord].self, forKey: .reviewed) ?? [:]
        failed = try container.decodeIfPresent([String: ReviewFailureRecord].self, forKey: .failed) ?? [:]
        ignoreCommitsBefore = try container.decodeIfPresent(String.self, forKey: .ignoreCommitsBefore)
        owed = try container.decodeIfPresent([String].self, forKey: .owed)
        repository = try container.decodeIfPresent(String.self, forKey: .repository)
    }

    static func empty() -> ReviewState {
        ReviewState(
            schemaVersion: 1,
            updatedAt: nil,
            lastSeenHead: nil,
            worktreeHeads: [:],
            lastBundlePath: nil,
            lastReviewPath: nil,
            skipped: [:],
            reviewed: [:],
            failed: [:]
        )
    }
}

struct ReviewSkipRecord: Codable, Sendable {
    var sha: String
    var shortSha: String
    var worktreeID: String?
    var worktreePath: String?
    var worktreeBranch: String?
    var skippedAt: String
    var reason: String
    var requestID: UUID?
}

enum ReviewHistoryStatus: String {
    case completed = "Completed"
    case failed = "Failed"
    case skipped = "Skipped"
    case queued = "Queued"
    case running = "Running"
    case pending = "Pending"
}

struct ReviewHistoryItem: Sendable, Equatable {
    let sha: String
    let shortSha: String
    let worktreeID: String
    let worktreePath: String
    let worktreeBranch: String?
    let ledgerKey: String
    let date: String
    let subject: String
    let status: ReviewHistoryStatus
    let detail: String
    let reviewPath: String?
    let localReviewPath: String?
    let bundlePath: String?
    let logPath: String?
    var requestID: UUID?
    var execution: [String: AgentExecution]?
    var reviewedAt: String?
    /// Where its report may be, best first. Which of them is there can change while the window is open.
    var reportPaths: [String] = []
    /// Set when it was reviewed again since and that gave no new report.
    var laterRun: LaterRun?

    /// What came of the last try, for whoever asked for it. The review from before is not an answer to them.
    var lastTry: ReviewHistoryItem {
        guard let run = laterRun else {
            return self
        }
        return ReviewHistoryItem(
            sha: sha, shortSha: shortSha, worktreeID: worktreeID, worktreePath: worktreePath, worktreeBranch: worktreeBranch,
            ledgerKey: ledgerKey, date: date, subject: subject, status: run.status, detail: run.detail,
            reviewPath: run.localReviewPath, localReviewPath: run.localReviewPath, bundlePath: run.bundlePath,
            logPath: logPathForReviewPath(run.localReviewPath), requestID: run.requestID, execution: run.execution
        )
    }
}

struct ReviewHistoryLine {
    let worktreeID: String
    let worktreePath: String
    let worktreeBranch: String?
    let committed: Int
    let line: String

    static let format = "%ct%x1f%H%x1f%h%x1f%cI%x1f%s"

    var sha: String {
        String(line.prefix { $0 != "\u{1f}" })
    }
}

struct ManualReviewRequest: Sendable {
    let sha: String
    let shortSha: String
    let worktreePath: String
    let ledgerKey: String
    /// The settings when it was asked for. Newer ones are used unless they are for another project by then.
    let config: AppConfig
    var command: ReviewCommand?
    var prepared: PreparedReview?
}

func laneRecordKeyMatchesCommit(_ key: String, commit: String) -> Bool {
    key.hasSuffix(":\(commit)")
}

func logPathForReviewPath(_ path: String?) -> String? {
    guard let path, !path.isEmpty else {
        return nil
    }

    let url = URL(fileURLWithPath: path)
    let directory = url.deletingLastPathComponent()
    if let bundleLog = resolveBundleReviewLogURL(bundleURL: directory)?.path {
        return bundleLog
    }

    let derived = directory.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".log").path
    if FileManager.default.fileExists(atPath: derived) {
        return derived
    }

    return nil
}

func reportPaths(_ record: ReviewRecord) -> [String] {
    let inBundle = record.bundlePath.isEmpty
        ? nil : resolveBundleReviewURL(bundleURL: URL(fileURLWithPath: record.bundlePath, isDirectory: true))?.path
    let paths = [record.copiedReportPath, record.localReviewPath, inBundle ?? ""]
    return paths.enumerated().filter { !$1.isEmpty && paths.firstIndex(of: $1) == $0 }.map(\.element)
}

func preferredReviewPath(_ record: ReviewRecord) -> String? {
    reportPaths(record).first { FileManager.default.fileExists(atPath: $0) } ?? record.copiedReportPath
}

/// The commits in the window: the newest ones, and further back or on a branch that no worktree is on any more, those
/// that are still to be reviewed, were reviewed since the oldest of the newest, or have something open.
func listedHistoryLines(
    _ lines: [ReviewHistoryLine], config: AppConfig, state: ReviewState, repoPath: String, active: Set<String>, open: Set<String> = []
) -> [ReviewHistoryLine] {
    var newest = Set<String>()
    var oldest = Date.distantPast
    for line in lines where newest.count < config.reviewSweepDepth && newest.insert(line.sha).inserted {
        oldest = Date(timeIntervalSince1970: TimeInterval(line.committed))
    }
    let since = ISO8601DateFormatter().string(from: oldest)
    let inUse = config.enginesInUse()
    var wanted = active.union(state.owed ?? []).union(open)
    for record in state.reviewed.values where record.reviewedAt > since {
        wanted.insert(record.sha)
    }
    for record in state.failed.values where record.failedAt > since
        || retryDecision(record, retryAfterSeconds: config.failedReviewRetrySeconds, inUse: inUse) != .never {
        wanted.insert(record.sha)
    }
    wanted.subtract(newest)
    var listed = lines.filter { newest.contains($0.sha) || wanted.contains($0.sha) }
    wanted.subtract(listed.map(\.sha))
    guard !wanted.isEmpty, let names = namesHolding(wanted, repoPath: repoPath), !names.isEmpty, let output = try? runGit(
        repoPath: repoPath, arguments: ["log", "--no-walk", "--format=\(ReviewHistoryLine.format)"] + names.keys.sorted()
    ) else {
        return listed
    }
    for line in output.split(separator: "\n") {
        let parts = line.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let committed = Int(parts[0]) else {
            continue
        }
        listed.append(ReviewHistoryLine(
            worktreeID: reportWorktreeID(config: config), worktreePath: standardizedWorktreePath(repoURL(config: config).path),
            worktreeBranch: names[String(parts[1].prefix { $0 != "\u{1f}" })], committed: committed, line: parts[1]
        ))
    }
    return listed.sorted { $0.committed > $1.committed }
}

/// A worktree that Git cannot read is passed to `unreadable` and leaves the others alone. When it can read none, that is an error.
func reviewHistoryLines(
    config: AppConfig, targets: [WorktreeTarget], unreadable: (WorktreeTarget) -> Void = { _ in }
) throws -> [ReviewHistoryLine] {
    let arguments = [
        "log",
        "--max-count=\(config.reviewSweepDepth)",
        "--format=\(ReviewHistoryLine.format)"
    ]
    var rows: [ReviewHistoryLine] = []
    var failed = 0
    let primaryPath = primaryWorktreePath(config: config)

    for target in targets {
        let worktreePath = standardizedWorktreePath(target.path)
        let worktreeID: String
        if let codexID = codexWorktreeID(from: worktreePath) {
            worktreeID = sanitizedReportFilenameComponent(codexID)
        } else if worktreePath == primaryPath {
            worktreeID = "main"
        } else if let branch = target.branch, !branch.isEmpty {
            worktreeID = sanitizedReportFilenameComponent(branch)
        } else {
            worktreeID = sanitizedReportFilenameComponent(URL(fileURLWithPath: worktreePath).lastPathComponent)
        }
        let output: String
        do {
            output = try runGit(repoPath: worktreePath, arguments: arguments)
        } catch {
            failed += 1
            guard failed < targets.count else {
                throw error
            }
            unreadable(target)
            continue
        }
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let committed = Int(parts[0]) else {
                continue
            }
            rows.append(ReviewHistoryLine(
                worktreeID: worktreeID,
                worktreePath: worktreePath,
                worktreeBranch: target.branch,
                committed: committed,
                line: String(parts[1])
            ))
        }
    }

    // By the moment, not the text: dates from different time zones do not sort by their text.
    return rows.sorted { $0.committed > $1.committed }
}

func loadReviewHistory(
    config: AppConfig,
    targets: [WorktreeTarget]? = nil,
    runningCommits: Set<String> = [],
    queuedCommits: Set<String> = [],
    state loadedState: ReviewState? = nil,
    isOpen: (ReviewRecord) -> Bool = { _ in false },
    unreadable: (WorktreeTarget) -> Void = { _ in }
) throws -> [ReviewHistoryItem] {
    let state = try loadedState ?? loadState(config: config)
    let byCommit = try ledgerIndexes(config: config)
    let targets = try targets ?? configuredWorktreeTargets(config: config)
    let historyLines = listedHistoryLines(
        try reviewHistoryLines(config: config, targets: targets, unreadable: unreadable),
        config: config, state: state, repoPath: readableRepoPath(config: config, targets: targets),
        active: Set(runningCommits.union(queuedCommits).compactMap { $0.split(separator: ":").last.map(String.init) }),
        open: Set(byCommit.reviewedByCommit.values.filter(isOpen).map(\.sha))
    )
    let primaryPath = primaryWorktreePath(config: config)
    let historyCommits = historyLines.compactMap { line -> String? in
        line.line.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
    }
    let activeLockDetails = activeReviewLockDetails(for: Array(Set(historyCommits)))

    let rows = historyLines
        .compactMap { row -> ReviewHistoryItem? in
            let parts = row.line.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4 else {
                return nil
            }

            let sha = parts[0]
            let shortSha = parts[1]
            let date = parts[2]
            let subject = parts[3]
            let ledgerKey = "\(row.worktreeID):\(sha)"

            if runningCommits.contains(ledgerKey) || runningCommits.contains(sha) || activeLockDetails[sha] != nil {
                return ReviewHistoryItem(
                    sha: sha,
                    shortSha: shortSha,
                    worktreeID: row.worktreeID,
                    worktreePath: row.worktreePath,
                    worktreeBranch: row.worktreeBranch,
                    ledgerKey: ledgerKey,
                    date: date,
                    subject: subject,
                    status: .running,
                    detail: activeLockDetails[sha] ?? "Review is currently running.",
                    reviewPath: nil,
                    localReviewPath: nil,
                    bundlePath: nil,
                    logPath: nil
                )
            }

            if queuedCommits.contains(ledgerKey) || queuedCommits.contains(sha) {
                return ReviewHistoryItem(
                    sha: sha,
                    shortSha: shortSha,
                    worktreeID: row.worktreeID,
                    worktreePath: row.worktreePath,
                    worktreeBranch: row.worktreeBranch,
                    ledgerKey: ledgerKey,
                    date: date,
                    subject: subject,
                    status: .queued,
                    detail: "Review is queued.",
                    reviewPath: nil,
                    localReviewPath: nil,
                    bundlePath: nil,
                    logPath: nil
                )
            }

            if let reviewed = state.reviewed[ledgerKey] ?? byCommit.reviewedByCommit[sha] {
                let reviewPath = preferredReviewPath(reviewed)
                return ReviewHistoryItem(
                    sha: sha,
                    shortSha: reviewed.shortSha,
                    worktreeID: row.worktreeID,
                    worktreePath: row.worktreePath,
                    worktreeBranch: row.worktreeBranch,
                    ledgerKey: ledgerKey,
                    date: date,
                    subject: subject,
                    status: .completed,
                    detail: FileManager.default.fileExists(atPath: reviewed.copiedReportPath) ? "Review completed." : "Review completed, but the copied report file is missing.",
                    reviewPath: reviewPath,
                    localReviewPath: reviewed.localReviewPath,
                    bundlePath: reviewed.bundlePath,
                    logPath: logPathForReviewPath(reviewed.localReviewPath),
                    execution: reviewed.execution,
                    reviewedAt: reviewed.reviewedAt,
                    reportPaths: reportPaths(reviewed),
                    laterRun: byCommit.laterRun(of: sha)
                )
            }

            if let failure = state.failed[ledgerKey] ?? byCommit.failedByCommit[sha] {
                return ReviewHistoryItem(
                    sha: sha,
                    shortSha: failure.shortSha,
                    worktreeID: row.worktreeID,
                    worktreePath: row.worktreePath,
                    worktreeBranch: row.worktreeBranch,
                    ledgerKey: ledgerKey,
                    date: date,
                    subject: subject,
                    status: .failed,
                    detail: failure.error,
                    reviewPath: failure.localReviewPath,
                    localReviewPath: failure.localReviewPath,
                    bundlePath: failure.bundlePath,
                    logPath: logPathForReviewPath(failure.localReviewPath),
                    execution: failure.execution
                )
            }

            if let skipped = state.skipped?[ledgerKey] ?? byCommit.skippedByCommit[sha] {
                return ReviewHistoryItem(
                    sha: sha,
                    shortSha: skipped.shortSha,
                    worktreeID: row.worktreeID,
                    worktreePath: row.worktreePath,
                    worktreeBranch: row.worktreeBranch,
                    ledgerKey: ledgerKey,
                    date: date,
                    subject: subject,
                    status: .skipped,
                    detail: skipped.reason,
                    reviewPath: nil,
                    localReviewPath: nil,
                    bundlePath: nil,
                    logPath: nil
                )
            }

            return ReviewHistoryItem(
                sha: sha,
                shortSha: shortSha,
                worktreeID: row.worktreeID,
                worktreePath: row.worktreePath,
                worktreeBranch: row.worktreeBranch,
                ledgerKey: ledgerKey,
                date: date,
                subject: subject,
                status: .pending,
                detail: "No review ledger entry yet.",
                reviewPath: nil,
                localReviewPath: nil,
                bundlePath: nil,
                logPath: nil
            )
        }

    var preferredRowsByCommit: [String: ReviewHistoryItem] = [:]
    for row in rows {
        if let existing = preferredRowsByCommit[row.sha] {
            if reviewHistoryItem(row, isPreferredOver: existing, primaryWorktreePath: primaryPath) {
                preferredRowsByCommit[row.sha] = row
            }
        } else {
            preferredRowsByCommit[row.sha] = row
        }
    }

    // Each commit once. Worktrees can share an ID, so that says nothing about which row it is.
    var emitted = Set<String>()
    return rows.compactMap { emitted.insert($0.sha).inserted ? preferredRowsByCommit[$0.sha] : nil }
}

func reviewHistoryCacheSignature(
    config: AppConfig,
    targets: [WorktreeTarget],
    runningCommits: Set<String>,
    queuedCommits: Set<String>
) -> String {
    let targetSignature = targets
        .map { "\($0.path):\($0.head):\($0.branch ?? "")" }
        .sorted()
        .joined(separator: "\u{1E}")
    let attributes = try? FileManager.default.attributesOfItem(atPath: stateURL(config: config).path)
    let stateSize = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    let stateModified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

    return [
        standardizedWorktreePath(repoURL(config: config).path),
        String(config.shouldWatchAllWorktrees),
        String(config.reviewSweepDepth),
        targetSignature,
        "\(stateSize):\(stateModified)",
        runningCommits.sorted().joined(separator: ","),
        queuedCommits.sorted().joined(separator: ",")
    ].joined(separator: "\u{1F}")
}

func reviewHistoryStatusRank(_ status: ReviewHistoryStatus) -> Int {
    switch status {
    case .running:
        return 0
    case .queued:
        return 1
    case .completed:
        return 2
    case .failed:
        return 3
    case .skipped:
        return 4
    case .pending:
        return 5
    }
}

func reviewHistoryItem(_ candidate: ReviewHistoryItem, isPreferredOver existing: ReviewHistoryItem, primaryWorktreePath: String) -> Bool {
    let candidateStatusRank = reviewHistoryStatusRank(candidate.status)
    let existingStatusRank = reviewHistoryStatusRank(existing.status)
    if candidateStatusRank != existingStatusRank {
        return candidateStatusRank < existingStatusRank
    }

    let candidateIsPrimary = standardizedWorktreePath(candidate.worktreePath) == primaryWorktreePath
    let existingIsPrimary = standardizedWorktreePath(existing.worktreePath) == primaryWorktreePath
    if candidateIsPrimary != existingIsPrimary {
        return candidateIsPrimary
    }

    if candidate.worktreeID != existing.worktreeID {
        return candidate.worktreeID < existing.worktreeID
    }

    return candidate.ledgerKey < existing.ledgerKey
}
