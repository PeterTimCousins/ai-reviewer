import Darwin
import CryptoKit
import Foundation

// The ledger (state.json) holds every review ever recorded, so reading it is not free. One decoded copy is
// kept in memory and read again only when the file on disk has changed, and it is written only when a
// review has something to record.

/// What the ledger says, looked up by commit rather than by worktree and commit.
struct ReviewLedgerIndexes: Sendable {
    let reviewedByCommit: [String: ReviewRecord]
    let failedByCommit: [String: ReviewFailureRecord]
    let skippedByCommit: [String: ReviewSkipRecord]
    /// The newest review each engine finished, as an ISO date. ISO dates sort as text. Reviews that needed no engine
    /// say nothing about one; old records that do not name theirs count for all of them.
    private var lastSuccesses: [AIProvider?: String] = [:]

    /// What came of reviewing a commit again, when that gave no new report. The review from before still stands.
    func laterRun(of commit: String) -> LaterRun? {
        guard let reviewed = reviewedByCommit[commit] else {
            return nil
        }
        if let failure = failedByCommit[commit], failure.failedAt >= reviewed.reviewedAt {
            return LaterRun(
                status: .failed, detail: failure.error, requestID: failure.requestID, bundlePath: failure.bundlePath,
                localReviewPath: failure.localReviewPath, execution: failure.execution, engine: failure.engine
            )
        }
        if let skip = skippedByCommit[commit], skip.skippedAt >= reviewed.reviewedAt {
            return LaterRun(status: .skipped, detail: skip.reason, requestID: skip.requestID)
        }
        return nil
    }

    func lastSuccess(of provider: AIProvider) -> String? {
        [lastSuccesses[provider], lastSuccesses[nil]].compactMap { $0 }.max()
    }

    init(state: ReviewState) {
        var reviewed: [String: ReviewRecord] = [:]
        reviewed.reserveCapacity(state.reviewed.count)
        for record in state.reviewed.values where (reviewed[record.sha]?.reviewedAt ?? "") < record.reviewedAt {
            reviewed[record.sha] = record
        }
        var failed: [String: ReviewFailureRecord] = [:]
        for record in state.failed.values where (failed[record.sha]?.failedAt ?? "") < record.failedAt {
            failed[record.sha] = record
        }
        var skipped: [String: ReviewSkipRecord] = [:]
        for record in (state.skipped ?? [:]).values where (skipped[record.sha]?.skippedAt ?? "") < record.skippedAt {
            skipped[record.sha] = record
        }
        reviewedByCommit = reviewed
        failedByCommit = failed
        skippedByCommit = skipped
        for record in reviewed.values {
            let providers: [AIProvider?] = record.execution.map { $0.values.map(\.provider) } ?? [nil]
            for provider in providers where (lastSuccesses[provider] ?? "") < record.reviewedAt {
                lastSuccesses[provider] = record.reviewedAt
            }
        }
    }
}

/// A try that ended without a report, for a commit that has one already.
struct LaterRun: Sendable, Equatable {
    let status: ReviewHistoryStatus
    let detail: String
    var requestID: UUID?
    var bundlePath: String?
    var localReviewPath: String?
    var execution: [String: AgentExecution]?
    var engine: AIProvider?
}

struct FileStamp: Equatable {
    var inode: UInt64
    var size: Int64
    var seconds: Int
    var nanoseconds: Int

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return nil
        }
        inode = info.st_ino
        size = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    var text: String {
        "\(inode).\(size).\(seconds).\(nanoseconds)"
    }
}

/// Changes whenever the file is replaced or written to.
func fileStamp(_ url: URL) -> String {
    FileStamp(url)?.text ?? "missing"
}

private final class LedgerCache: @unchecked Sendable {
    static let shared = LedgerCache()

    private let lock = NSLock()
    private var path = ""
    private var stamp: FileStamp?
    private var state: ReviewState?
    private var indexes: ReviewLedgerIndexes?

    func read(_ url: URL) throws -> ReviewState {
        lock.lock()
        defer { lock.unlock() }
        return try readLocked(url)
    }

    private func readLocked(_ url: URL) throws -> ReviewState {
        // The stamp is taken first: a write that lands while reading is then noticed next time.
        guard let current = FileStamp(url) else {
            stamp = nil
            state = nil
            indexes = nil
            return .empty()
        }
        if path == url.path, stamp == current, let state {
            return state
        }
        let loaded: ReviewState
        do {
            loaded = try JSONDecoder().decode(ReviewState.self, from: Data(contentsOf: url))
        } catch {
            throw AIReviewerError.commandFailed(
                "The list of finished reviews could not be read: \(describeDecodingError(error)). "
                    + "Put back a copy of \(url.path), or move it away to start a new list."
            )
        }
        remember(loaded, url: url, stamp: current)
        return loaded
    }

    func indexes(_ url: URL) throws -> ReviewLedgerIndexes {
        // In one go: in between, another project's ledger could take the place of this one.
        lock.lock()
        defer { lock.unlock() }
        let read = try readLocked(url)
        if let indexes {
            return indexes
        }
        let built = ReviewLedgerIndexes(state: read)
        if state != nil {
            indexes = built
        }
        return built
    }

    func write(_ next: ReviewState, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(next)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        lock.lock()
        defer { lock.unlock() }
        try data.write(to: url, options: .atomic)
        remember(next, url: url, stamp: FileStamp(url))
    }

    private func remember(_ next: ReviewState, url: URL, stamp next_: FileStamp?) {
        path = url.path
        stamp = next_
        state = next
        indexes = nil
    }
}

func loadState(config: AppConfig) throws -> ReviewState {
    try LedgerCache.shared.read(stateURL(config: config))
}

func ledgerIndexes(config: AppConfig) throws -> ReviewLedgerIndexes {
    try LedgerCache.shared.indexes(stateURL(config: config))
}

@discardableResult
func mutateState(config: AppConfig, _ update: (inout ReviewState) throws -> Void) throws -> ReviewState {
    let lock = FileLock(url: stateMutationLockURL())
    try lock.lock()
    defer { lock.unlock() }
    var state = try loadState(config: config)
    try update(&state)
    state.skipped = state.skipped ?? [:]
    // Worktrees come and go; only the ones that still exist are worth remembering.
    state.worktreeHeads = (state.worktreeHeads ?? [:]).filter { FileManager.default.fileExists(atPath: $0.key) }
    state.updatedAt = isoNow()
    try LedgerCache.shared.write(state, to: stateURL(config: config))
    return state
}

func recordSeenHead(_ state: inout ReviewState, config: AppConfig, head: String) {
    state.lastSeenHead = head
    state.worktreeHeads = state.worktreeHeads ?? [:]
    state.worktreeHeads?[worktreeStateKey(config: config)] = head
}

/// Forgets what every worktree recorded about a commit, ready for its new result. Only a new report takes the place of
/// one that is there.
func removeReviewLedgerEntries(_ state: inout ReviewState, commit: String, keepingReviews: Bool) {
    func others(_ key: String) -> Bool {
        key != commit && !laneRecordKeyMatchesCommit(key, commit: commit)
    }
    if !keepingReviews {
        state.reviewed = state.reviewed.filter { others($0.key) }
    }
    state.failed = state.failed.filter { others($0.key) }
    state.skipped = state.skipped?.filter { others($0.key) }
    state.owed?.removeAll { $0 == commit }
}

// MARK: Retrying

enum RetryDecision: Equatable {
    case at(Date)
    /// It keeps failing, or it is too old to be worth a surprise review. A person can still rerun it.
    case never
}

/// The longest wait after a failure that is about the engine rather than about one commit.
let engineRetrySeconds = 900
/// An engine that is too busy for longer than this is reported as out of order.
let passingTroubleSeconds: TimeInterval = 600
let automaticReviewAttempts = 5
let automaticRetryWindow: TimeInterval = 7 * 86_400

/// How long an engine is left alone after a failure. Being too busy mostly passes within a minute, so that is tried
/// again soon, and then each time after as long as it has lasted.
func engineWait(after failure: ReviewFailureRecord) -> TimeInterval {
    guard diagnoseReviewerError(failure.error, sha: failure.sha).kind == "overloaded" else {
        return TimeInterval(engineRetrySeconds)
    }
    guard let since = failure.busySince.flatMap(isoDate), let failedAt = isoDate(failure.failedAt) else {
        return 60
    }
    return min(max(60, failedAt.timeIntervalSince(since)), TimeInterval(engineRetrySeconds))
}

/// Since when an engine that is too busy now has been so without a break, whichever commits found out.
func busySince(_ engine: AIProvider, error: String, index: ReviewLedgerIndexes, now: Date = Date()) -> String? {
    guard diagnoseReviewerError(error, sha: "").kind == "overloaded" else {
        return nil
    }
    // Tries are never further apart than this. What is older is another time that it was busy.
    let recent = now.addingTimeInterval(-2 * TimeInterval(engineRetrySeconds)).ISO8601Format()
    let after = max(recent, index.lastSuccess(of: engine) ?? "")
    return index.failedByCommit.values.filter {
        $0.engine == engine && $0.failedAt > after && diagnoseReviewerError($0.error, sha: $0.sha).kind == "overloaded"
    }.map { $0.busySince ?? $0.failedAt }.min()
}

/// When a failed review is tried again. Each failure doubles the wait, and it stops after a few, so a commit
/// that can never be reviewed does not use up the plan. A usage limit or a missing sign-in clears for every
/// commit at once, so those are tried again sooner, and straight away once the engine was put right or replaced.
func retryDecision(
    _ failure: ReviewFailureRecord, retryAfterSeconds: Int, inUse: Set<AIProvider>, now: Date = Date()
) -> RetryDecision {
    guard let failedAt = isoDate(failure.failedAt), now.timeIntervalSince(failedAt) < automaticRetryWindow else {
        return .never
    }
    let attempts = max(1, failure.attempts ?? 1)
    guard attempts < automaticReviewAttempts else {
        return .never
    }
    let base = max(0, retryAfterSeconds)
    if diagnoseReviewerError(failure.error, sha: failure.sha).severity == .blocking {
        if let engine = failure.engine, !inUse.contains(engine) || EnginePauses.shared.wasFixed(engine, since: failedAt) {
            return .at(failedAt)
        }
        return .at(failedAt.addingTimeInterval(min(TimeInterval(base), engineWait(after: failure))))
    }
    return .at(failedAt.addingTimeInterval(TimeInterval(base) * pow(2, Double(attempts - 1))))
}

/// Which attempt a new failure is. While an engine is down nothing succeeds, and those failures say nothing
/// about the commit, so they do not use up its attempts.
func nextAttempt(after previous: ReviewFailureRecord?, engineLastWorked: (AIProvider) -> String?) -> Int {
    guard let previous else {
        return 1
    }
    let attempts = max(1, previous.attempts ?? 1)
    if diagnoseReviewerError(previous.error, sha: previous.sha).severity == .blocking,
       let provider = previous.engine ?? previous.execution?.values.first?.provider,
       (engineLastWorked(provider) ?? "") < previous.failedAt {
        return attempts
    }
    return attempts + 1
}

// MARK: What a failure means now

/// A failed review as things stand: why it failed, whether that is still in the way, and how it carries on.
struct FailureOutlook {
    var kind: String
    var severity: ActivitySeverity
    /// Why, in one sentence.
    var reason: String
    /// What to do about it, or why nothing needs doing.
    var advice: String
    /// When it, or else the next new commit, is tried again by itself. Nil when it is not.
    var retryAt: Date?
    var since: Date
}

func failureOutlook(
    _ failure: ReviewFailureRecord, hasReview: Bool, config: AppConfig, index: ReviewLedgerIndexes?, now: Date = Date()
) -> FailureOutlook {
    let failedAt = isoDate(failure.failedAt) ?? now
    let current = config.resolvedAIProvider
    let engine = failure.engine ?? failure.execution?.values.first?.provider ?? current
    let inUse = config.enginesInUse()
    let short = failure.sha.prefix(12)
    let diagnosis = diagnoseReviewerError(failure.error, sha: failure.sha)
    let since = failure.busySince.flatMap(isoDate) ?? failedAt
    var outlook = FailureOutlook(
        kind: diagnosis.kind, severity: diagnosis.severity,
        reason: plainProblem(diagnosis.kind, engine: engine, message: failure.error), advice: diagnosis.advice, since: since
    )
    if diagnosis.severity == .blocking {
        if !inUse.contains(engine) {
            outlook.severity = .attention
            outlook.advice = "This was on \(providerDisplayName(engine)), which is no longer the review engine. "
                + "`reviews rerun \(short)` reviews it on \(providerDisplayName(current))."
        } else if EnginePauses.shared.wasFixed(engine, since: failedAt) {
            outlook.severity = .attention
            outlook.advice = "\(providerDisplayName(engine)) has been put right since."
        } else if let worked = index?.lastSuccess(of: engine).flatMap(isoDate), worked > failedAt {
            // Reviews have worked since, so the cause is gone; only this commit is left unreviewed.
            outlook.severity = .attention
            outlook.advice = "The cause looks fixed, because reviews have succeeded since. "
                + "Rerun this one with `reviews rerun \(short)`."
        } else if diagnosis.kind == "overloaded", now.timeIntervalSince(since) < passingTroubleSeconds {
            outlook.severity = .waiting
            outlook.advice = "Nothing to fix, and no need to rerun it."
        }
    }
    if hasReview {
        outlook.advice += " The review from before is kept."
        if outlook.severity == .waiting {
            outlook.retryAt = failedAt.addingTimeInterval(min(TimeInterval(config.failedReviewRetrySeconds), engineWait(after: failure)))
        }
        return outlook
    }
    switch retryDecision(failure, retryAfterSeconds: config.failedReviewRetrySeconds, inUse: inUse, now: now) {
    case .at(let due):
        outlook.retryAt = due
        outlook.advice += " The watcher tries it again \(retryTime(due, now: now))."
        if outlook.severity == .waiting {
            outlook.advice += " `reviews wait \(short)` waits for that."
        }
    case .never:
        outlook.advice += " It has failed too often to be tried again by itself."
    }
    return outlook
}

func retryTime(_ due: Date, now: Date = Date()) -> String {
    due <= now ? "at its next check" : "at \(due.formatted(date: .omitted, time: .shortened))"
}

/// The same for a commit in the list. Nil when its last try did not fail.
func failureOutlook(of item: ReviewHistoryItem, config: AppConfig) -> FailureOutlook? {
    guard item.status == .failed else {
        return nil
    }
    let index = try? ledgerIndexes(config: config)
    let record = index?.failedByCommit[item.sha] ?? ReviewFailureRecord(
        sha: item.sha, shortSha: item.shortSha, failedAt: item.date, error: item.detail, execution: item.execution
    )
    return failureOutlook(record, hasReview: index?.reviewedByCommit[item.sha] != nil, config: config, index: index)
}

/// The command that tries a commit again at once.
func rerunCommand(_ sha: String) -> String {
    "reviews rerun \(sha.prefix(12)) --wait"
}

// MARK: What still needs a review

struct PendingReviewTask: Sendable {
    let config: AppConfig
    let commit: String
}

struct PendingReviews {
    var tasks: [PendingReviewTask] = []
    /// When a failed review is next due, if any is.
    var nextRetry: Date?
    /// A worktree that Git cannot read. The others are still looked after.
    var problem: String?
}

/// Remembers the recent commits of each worktree, so Git is only asked again when one moves.
private final class RecentCommitCache: @unchecked Sendable {
    static let shared = RecentCommitCache()

    private let lock = NSLock()
    private var entries: [String: (key: String, commits: [String])] = [:]

    func commits(target: WorktreeTarget, depth: Int) throws -> [String] {
        let key = "\(target.head)|\(depth)"
        lock.lock()
        let cached = entries[target.path]
        lock.unlock()
        if let cached, cached.key == key {
            return cached.commits
        }
        let commits = try runGit(repoPath: target.path, arguments: ["rev-list", "--reverse", "--max-count=\(depth)", target.head])
            .split(separator: "\n").map(String.init)
        lock.lock()
        entries[target.path] = (key, commits)
        lock.unlock()
        return commits
    }

    func keep(paths: Set<String>) {
        lock.lock()
        entries = entries.filter { paths.contains($0.key) }
        lock.unlock()
    }
}

/// Every commit in the watched worktrees that has no result yet, oldest first and each one once, plus the
/// failed ones that are due again. Merges and commits that ask to be left alone are recorded as skipped.
func pendingReviews(config: AppConfig, targets: [WorktreeTarget], now: Date = Date()) throws -> PendingReviews {
    let index = try ledgerIndexes(config: config)
    let state = try loadState(config: config)
    let baseline = state.ignoreCommitsBefore.flatMap(isoDate)
    let repoPath = readableRepoPath(config: config, targets: targets)
    let inUse = config.enginesInUse()
    var pending = PendingReviews()
    var seen = Set<String>()
    var skips: [String: ReviewSkipRecord] = [:]
    RecentCommitCache.shared.keep(paths: Set(targets.map(\.path)))

    func due(_ failure: ReviewFailureRecord) -> Bool {
        guard case .at(let date) = retryDecision(
            failure, retryAfterSeconds: config.failedReviewRetrySeconds, inUse: inUse, now: now
        ) else {
            return false
        }
        if date <= now {
            return true
        }
        pending.nextRetry = min(pending.nextRetry ?? date, date)
        return false
    }

    func skip(_ commit: String, config target: AppConfig, reason: String) {
        skips[reviewLedgerKey(config: target, commit: commit)] = ReviewSkipRecord(
            sha: commit, shortSha: String(commit.prefix(9)),
            worktreeID: reportWorktreeID(config: target),
            worktreePath: standardizedWorktreePath(repoURL(config: target).path),
            worktreeBranch: reportWorktreeBranch(config: target),
            skippedAt: isoNow(), reason: reason
        )
    }

    for target in targets {
        let targetConfig = configForWorktree(config, path: target.path)
        do {
            let unrecorded = try RecentCommitCache.shared.commits(target: target, depth: config.reviewSweepDepth).filter { commit in
                guard index.reviewedByCommit[commit] == nil, index.skippedByCommit[commit] == nil,
                      seen.insert(commit).inserted else {
                    return false
                }
                return index.failedByCommit[commit].map(due) ?? true
            }
            guard !unrecorded.isEmpty else {
                continue
            }
            let details = try runGit(
                repoPath: target.path,
                arguments: ["log", "--no-walk=unsorted", "--format=%H%x1f%P%x1f%cI%x1f%B%x1e"] + unrecorded
            )
            for entry in details.components(separatedBy: "\u{1e}") {
                let fields = entry.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\u{1f}")
                guard fields.count == 4 else {
                    continue
                }
                // One that was tried was wanted, whatever its age and message, so it is tried again.
                let isRetry = index.failedByCommit[fields[0]] != nil
                if !isRetry, let baseline, let committed = isoDate(fields[2]), committed < baseline {
                    continue
                }
                if isRetry {
                    pending.tasks.append(PendingReviewTask(config: targetConfig, commit: fields[0]))
                } else if fields[1].split(separator: " ").count > 1 {
                    skip(fields[0], config: targetConfig, reason: "merge commit")
                } else if asksToSkipReview(fields[3]) {
                    skip(fields[0], config: targetConfig, reason: "commit message bypass marker")
                } else {
                    pending.tasks.append(PendingReviewTask(config: targetConfig, commit: fields[0]))
                }
            }
        } catch {
            // A worktree can be deleted between being listed and being read. That must not stop the others.
            guard FileManager.default.fileExists(atPath: target.path) else {
                continue
            }
            // Neither must one that is damaged, unless Git does not work at all.
            guard targets.contains(where: { other in
                other.path != target.path && (try? runGit(repoPath: other.path, arguments: ["rev-parse", "HEAD"])) != nil
            }) else {
                throw error
            }
            pending.problem = "Commits in \(target.displayName) are not being reviewed, because Git cannot read it. \(error)"
        }
    }

    // Remember what is waiting. Its worktree can be removed, or move to another branch, before its turn comes.
    let owed = Set(state.owed ?? [])
    let found = pending.tasks.map(\.commit).filter { index.failedByCommit[$0] == nil && !owed.contains($0) }

    // Those, and failed ones that are due, are still reviewed for as long as some branch holds them.
    let failedAndDue = index.failedByCommit.filter { !seen.contains($0.key) && due($0.value) }.map(\.key)
    for commit in Set(owed.filter { index.failedByCommit[$0] == nil } + failedAndDue).subtracting(seen).sorted()
        where index.reviewedByCommit[commit] == nil && index.skippedByCommit[commit] == nil {
        switch branchHolds(commit, repoPath: repoPath) {
        case true:
            pending.tasks.append(PendingReviewTask(config: configForWorktree(config, path: repoPath), commit: commit))
        case false:
            skip(commit, config: config, reason: abandonedCommitReason)
        default:
            // Git could not say, so it is asked again next time.
            break
        }
    }

    // New commits first, so ones that keep failing never hold them up.
    pending.tasks = pending.tasks.filter { index.failedByCommit[$0.commit] == nil }
        + pending.tasks.filter { index.failedByCommit[$0.commit] != nil }

    if !skips.isEmpty || !found.isEmpty {
        try mutateState(config: config) { state in
            let skipped = Set(skips.values.map(\.sha))
            state.skipped?.merge(skips) { $1 }
            state.failed = state.failed.filter { !skipped.contains($0.value.sha) }
            state.owed = Set((state.owed ?? []) + found).subtracting(skipped).sorted()
        }
    }
    return pending
}

/// Where to ask Git about the project as a whole: its folder, or another worktree when that one is damaged.
func readableRepoPath(config: AppConfig, targets: [WorktreeTarget]) -> String {
    let folder = repoURL(config: config).path
    let isDamaged = targets.contains { $0.head.isEmpty && $0.path == standardizedWorktreePath(folder) }
    return isDamaged ? targets.first { !$0.head.isEmpty }?.path ?? folder : folder
}

let abandonedCommitReason = "The commit is no longer on any branch."

func asksToSkipReview(_ message: String) -> Bool {
    message.range(of: #"\[(skip-review|no-review)\]"#, options: .regularExpression) != nil
}

/// Whether any branch or tag contains the commit, or nil when Git could not tell.
func branchHolds(_ commit: String, repoPath: String) -> Bool? {
    namesHolding([commit], repoPath: repoPath).map { $0[commit] != nil }
}

/// For each of the commits that a branch or tag contains, the name of one, a local branch if there is one. Nil when Git
/// could not tell. Other references do not count: tools keep hidden ones to commits that were replaced long ago.
func namesHolding(_ commits: Set<String>, repoPath: String) -> [String: String]? {
    var names: [String: String] = [:]
    for refs in [["--refs=refs/heads/*"], ["--refs=refs/remotes/*", "--refs=refs/tags/*"]] {
        let unknown = commits.filter { names[$0] == nil }
        guard !unknown.isEmpty else {
            break
        }
        guard let output = try? runGit(repoPath: repoPath, arguments: ["name-rev"] + refs + unknown.sorted()) else {
            return nil
        }
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[1] != "undefined" {
                names[parts[0]] = String(parts[1].prefix { $0 != "~" && $0 != "^" })
            }
        }
    }
    return names
}

extension AppConfig {
    /// Moves to another repository, with a ledger of its own: what was reviewed in one says nothing about the other.
    /// The first repository keeps the usual ledger, and one that was chosen by hand stays.
    mutating func moveToRepository(_ root: String) throws {
        func repository(_ path: String) -> String {
            gitDirURL(forWorktreePath: path).map { commonGitDirURL(for: $0).path } ?? standardizedWorktreePath(path)
        }
        let (before, after) = (repoPath.isEmpty ? nil : repository(repoPath), repository(root))
        repoPath = root
        let own = appSupportURL().appendingPathComponent("ledger-").path
        guard before != after, statePath?.isEmpty ?? true || statePath?.hasPrefix(own) == true else {
            return
        }
        var usual = self
        usual.statePath = nil
        var first = try loadState(config: usual).repository
        if first == nil, let before {
            try mutateState(config: usual) { $0.repository = before }
            first = before
        }
        let id = SHA256.hash(data: Data(after.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        statePath = first == nil || first == after ? nil : "\(own)\(id).json"
        try setBaselineOnFirstRun(config: self, targets: configuredWorktreeTargets(config: self))
    }
}

/// On the very first run every old commit has no result. Review the newest one, not the whole history.
func setBaselineOnFirstRun(config: AppConfig, targets: [WorktreeTarget]) throws {
    let state = try loadState(config: config)
    guard state.reviewed.isEmpty, state.failed.isEmpty, (state.skipped ?? [:]).isEmpty,
          state.ignoreCommitsBefore == nil, !config.shouldReviewCurrentHeadOnStartup,
          let first = targets.first(where: { !$0.head.isEmpty }) else {
        return
    }
    func dates(_ heads: [String], in path: String) -> [String]? {
        (try? runGit(repoPath: path, arguments: ["log", "--no-walk", "--format=%cI"] + heads))?
            .split(separator: "\n").map(String.init)
    }
    // One worktree that Git cannot read makes it refuse them all, so then each is asked about by itself.
    let heads = targets.map(\.head).filter { !$0.isEmpty }
    let known = dates(heads, in: first.path) ?? targets.flatMap { $0.head.isEmpty ? [] : dates([$0.head], in: $0.path) ?? [] }
    let newest = known.max { isoDate($0) ?? .distantPast < isoDate($1) ?? .distantPast }
    try mutateState(config: config) { $0.ignoreCommitsBefore = newest ?? isoNow() }
}
