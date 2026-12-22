import Foundation

// How the reviewer is doing: what is being reviewed, what went wrong and whether it still matters, and what is
// being watched. The window, the menu bar icon and the `activity` command all tell it from here.

struct ActivityRunningReview: Sendable, Equatable {
    var sha: String
    var subject: String
    var place: String
    var startedAt: Date?
    var agentsStarted: Int
    var agentsFinished: Int
    var agents: [ActivityRunningAgent] = []
}

struct ActivityRunningAgent: Sendable, Equatable {
    enum Stage: String, Sendable {
        case waiting, reading, done
    }
    var id: String
    var stage: Stage
}

/// How much an error matters to someone deciding whether to keep working.
enum ActivitySeverity: String, Sendable, Equatable {
    /// Cleared on its own. Nothing to do.
    case transient
    /// One review did not finish. The rest carry on; this one can be rerun.
    case attention
    /// No review can finish until this is fixed.
    case blocking
}

enum ActivityHealth: String, Sendable, Equatable {
    case ok
    case attention
    case blocked
}

struct ActivityProblem: Sendable, Equatable {
    /// When it last happened.
    var date: Date
    var firstSeen: Date
    var title: String
    var message: String
    var count = 1
    var kind: String
    var severity: ActivitySeverity
    /// What to do about it, or why nothing needs doing.
    var advice: String
    var sha: String?
    var place: String?
    /// The engine it happened on, when the error says.
    var engine: AIProvider?
    var retryAt: Date?
    /// A review has succeeded since, so whatever caused this is no longer in the way.
    var resolved = false
    /// It was a commit that was reviewed again, and the review from before is still there.
    var keepsReview = false

    var needsAction: Bool {
        severity != .transient && !resolved
    }
}

struct ActivitySnapshot: Sendable, Equatable {
    var running: [ActivityRunningReview] = []
    var problems: [ActivityProblem] = []
    var olderFailures = 0
    var newestOlderFailure: Date?
    var health = ActivityHealth.ok
    var healthSummary = ""
    /// Reviews that failed one after another, with no success in between, up to now.
    var consecutiveFailures = 0
    var lastSuccess: Date?
    /// Errors up to this moment were cleared by hand and are left out.
    var dismissedBefore: Date?
    var worktreeNames: [String] = []
    var repoName = ""
    var worktreeError: String?
    var ledgerError: String?
    /// When the watcher last started, if it has not stopped since.
    var watchingSince: Date?
}

/// How far back errors are looked for.
let activityProblemWindow: TimeInterval = 7 * 24 * 3600

// MARK: Diagnosis

struct ActivityDiagnosis {
    var kind: String
    var severity: ActivitySeverity
    var advice: String
}

/// Decides from an error's text whether it is noise, one failed review, or something that stops every review.
/// Comes before the end of an engine's transcript in an error. What an agent wrote there is about the code.
let transcriptNote = "\nThe end of its transcript:\n"

/// The lines an engine wrote about itself, as opposed to what the model said.
func engineErrorLines(_ log: String) -> [String] {
    log.split(separator: "\n").map(String.init)
        .filter { $0.range(of: #"^(\S+\s+)?ERROR[\s:]|^stream (error|disconnected)"#, options: .regularExpression) != nil }
        .suffix(5)
}

/// An error without what a specialist wrote about the code, and without the names in it. A branch called
/// `rate-limit` or an agent called "quota" says nothing about the engine.
private func engineWords(_ message: String) -> String {
    guard !message.contains(unusableAnswerNote) else {
        return ""
    }
    let names = [
        #"^\d+ of \d+ specialists did not finish \(.*\), so the review is incomplete\.\n[^:\n]+: "#,
        #"(?m)^log: .*$"#,
        #"(?m)^.* returned nothing\.$"#,
        #"(?m)(?<=^git timed out after \d{1,9}s): .*$"#
    ]
    return names.reduce(message.components(separatedBy: transcriptNote)[0]) {
        $0.replacingOccurrences(of: $1, with: "", options: .regularExpression)
    }
}

func diagnoseReviewerError(_ message: String, sha: String?) -> ActivityDiagnosis {
    let text = engineWords(message).lowercased()
    func has(_ needles: String...) -> Bool {
        needles.contains { text.contains($0) }
    }
    let rerun = sha.map { "`reviews rerun \($0.prefix(12)) --wait` reruns it now and waits for the result." } ?? "Rerun the review."

    if has("cannot change to") && has("no such file or directory") {
        return ActivityDiagnosis(
            kind: "worktree-removed",
            severity: .transient,
            advice: "Nothing to do. A worktree was deleted while it was being checked; later checks carry on without it."
        )
    }
    if has("is already running") {
        return ActivityDiagnosis(
            kind: "already-running",
            severity: .transient,
            advice: "Nothing to do. The commit was already being reviewed."
        )
    }
    if has("not authenticated", "authentication required", "not signed in", "unauthorized", "invalid api key",
           "invalid x-api-key", "api key not configured", "authentication_error", "token has expired", "please run /login") {
        return ActivityDiagnosis(
            kind: "sign-in",
            severity: .blocking,
            advice: "The review engine is not signed in. Fix it under Settings, Providers (or run the engine's login command), then the failed reviews are tried again."
        )
    }
    if has("keychain could not be read", "keychain did not answer") {
        return ActivityDiagnosis(
            kind: "keychain-locked",
            severity: .blocking,
            advice: "The login keychain is locked, so the saved key cannot be read. Unlock it in Keychain Access; reviews then carry on."
        )
    }
    if has("cli not found", "not found. install") {
        return ActivityDiagnosis(
            kind: "engine-missing",
            severity: .blocking,
            advice: "The review engine's command line tool is missing. Install it under Settings, Providers, or switch engine with `engine set`."
        )
    }
    if has("xcode license") {
        return ActivityDiagnosis(
            kind: "xcode-license",
            severity: .blocking,
            advice: "Git is blocked until the Xcode license is accepted. Run `sudo xcodebuild -license` in Terminal."
        )
    }
    if isUsageLimitMessage(text) {
        return ActivityDiagnosis(
            kind: "usage-limit",
            severity: .blocking,
            advice: "The engine's plan limit was reached. Wait for it to reset or switch engine with `engine set`; failed reviews are retried."
        )
    }
    if isOverloadedMessage(text) {
        return ActivityDiagnosis(
            kind: "overloaded",
            severity: .blocking,
            advice: "The engine has too much to do at the moment. Nothing to fix; it is tried again every few minutes."
        )
    }
    if has("invalid config", "is not a git worktree", "numeric settings must be") {
        return ActivityDiagnosis(
            kind: "configuration",
            severity: .blocking,
            advice: "A setting is wrong. Check it with `config show` or under Settings."
        )
    }
    if has("timed out") {
        return ActivityDiagnosis(
            kind: "timeout",
            severity: .attention,
            advice: "The review ran out of time. \(rerun) If it keeps happening, raise `codexTimeoutSeconds` with `config set`."
        )
    }
    if sha != nil {
        return ActivityDiagnosis(
            kind: "review-failed",
            severity: .attention,
            advice: "This one review did not finish; other commits are still reviewed. \(rerun)"
        )
    }
    return ActivityDiagnosis(
        kind: "watcher-error",
        severity: .attention,
        advice: "Not a known error. If it keeps repeating, the watcher may not be reviewing anything; read the message."
    )
}

// MARK: Clearing errors

func activityDismissalURL() -> URL {
    appSupportURL().appendingPathComponent("activity.json")
}

/// Errors up to this moment have been cleared by hand.
func activityErrorsDismissedAt() -> Date? {
    guard let data = try? Data(contentsOf: activityDismissalURL()),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let value = object["errorsDismissedAt"] as? String else {
        return nil
    }
    return ISO8601DateFormatter().date(from: value)
}

/// Hides every error recorded so far.
/// Nothing is deleted: the log and the ledger keep them, and failed reviews can still be rerun.
func dismissActivityErrors(at date: Date = Date()) throws {
    let url = activityDismissalURL()
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = try JSONSerialization.data(
        withJSONObject: ["errorsDismissedAt": ISO8601DateFormatter().string(from: date)],
        options: [.prettyPrinted]
    )
    try data.write(to: url, options: .atomic)
}

// MARK: Ledger

private struct ActivityLedgerEntry {
    enum Kind {
        case reviewed
        case failed
        case skipped
    }

    var kind: Kind
    var sha: String
    var date: String
    var place: String
    var reportPaths: [String] = []
    var note = ""
    var failure: ReviewFailureRecord?
    /// A review from before still stands, so this one is not missing and is not tried again by itself.
    var hasReview = false
    /// The engines it ran on. Empty when none was needed, nil when the record is too old to say.
    var engines: Set<AIProvider>?
}

/// Remembers what was read from the ledger, Git and report files, so a refresh every few seconds stays cheap.
private final class ActivityCache: @unchecked Sendable {
    static let shared = ActivityCache()

    private let lock = NSLock()
    private var ledgerStamp: String?
    private var recent: [ActivityLedgerEntry] = []
    private var failures: [ActivityLedgerEntry] = []
    private var subjects: [String: String] = [:]

    func ledger(config: AppConfig) -> (recent: [ActivityLedgerEntry], failures: [ActivityLedgerEntry]) {
        let url = stateURL(config: config)
        let stamp = "\(url.path)|\(fileStamp(url))"

        lock.lock()
        if stamp == ledgerStamp {
            defer { lock.unlock() }
            return (recent, failures)
        }
        lock.unlock()

        var entries: [ActivityLedgerEntry] = []
        var failed: [ActivityLedgerEntry] = []
        if let state = try? loadState(config: config) {
            func place(_ worktreeID: String?, _ branch: String?) -> String {
                if let worktreeID, !worktreeID.isEmpty {
                    return worktreeID
                }
                return branch ?? ""
            }
            for record in state.reviewed.values {
                entries.append(ActivityLedgerEntry(
                    kind: .reviewed,
                    sha: record.sha,
                    date: record.reviewedAt,
                    place: place(record.worktreeID, record.worktreeBranch),
                    reportPaths: [record.localReviewPath, record.copiedReportPath],
                    engines: record.execution.map { Set($0.values.map(\.provider)) }
                ))
            }
            for record in (state.skipped ?? [:]).values {
                entries.append(ActivityLedgerEntry(
                    kind: .skipped,
                    sha: record.sha,
                    date: record.skippedAt,
                    place: place(record.worktreeID, record.worktreeBranch),
                    note: record.reason
                ))
            }
            let reviewed = Set(state.reviewed.values.map(\.sha))
            for record in state.failed.values {
                let entry = ActivityLedgerEntry(
                    kind: .failed,
                    sha: record.sha,
                    date: record.failedAt,
                    place: place(record.worktreeID, record.worktreeBranch),
                    note: record.error,
                    failure: record,
                    hasReview: reviewed.contains(record.sha),
                    engines: record.engine.map { [$0] } ?? record.execution.map { Set($0.values.map(\.provider)) }
                )
                entries.append(entry)
                failed.append(entry)
            }
        }
        // ISO timestamps sort as text.
        entries.sort { $0.date > $1.date }
        failed.sort { $0.date > $1.date }

        lock.lock()
        ledgerStamp = stamp
        recent = Array(entries.prefix(80))
        failures = failed
        lock.unlock()
        return (Array(entries.prefix(80)), failed)
    }

    func subject(of sha: String, repoPath: String) -> String? {
        lock.lock()
        let cached = subjects[sha]
        lock.unlock()
        if let cached {
            return cached.isEmpty ? nil : cached
        }
        let subject = (try? runGit(repoPath: repoPath, arguments: ["log", "-1", "--format=%s", sha]))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.lock()
        subjects[sha] = subject
        lock.unlock()
        return subject.isEmpty ? nil : subject
    }
}

/// An error with its quoted paths blanked, so the same failure in different folders groups together.
private func activityProblemKey(_ message: String) -> String {
    let firstLine = message.components(separatedBy: "\n").first ?? message
    return firstLine.replacingOccurrences(of: #"'[^']*'"#, with: "'…'", options: .regularExpression)
}

// MARK: What is running

/// Commits whose review lock is held right now. Only recently touched locks are probed.
private func commitsBeingReviewed() -> [(sha: String, startedAt: Date)] {
    let directory = reviewCommitLockURL(commit: "x").deletingLastPathComponent()
    guard let entries = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.contentModificationDateKey]
    ) else {
        return []
    }
    let cutoff = Date().addingTimeInterval(-12 * 3600)
    var running: [(sha: String, startedAt: Date)] = []
    for entry in entries where entry.pathExtension == "lock" {
        guard let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              modified > cutoff else {
            continue
        }
        let fd = open(entry.path, O_RDONLY)
        guard fd >= 0 else {
            continue
        }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            continue
        }
        let lockErrno = errno
        close(fd)
        if lockErrno == EWOULDBLOCK || lockErrno == EAGAIN {
            running.append((entry.deletingPathExtension().lastPathComponent, modified))
        }
    }
    return running.sorted { $0.startedAt < $1.startedAt }
}

private func runningReview(sha: String, startedAt: Date, config: AppConfig, repoPath: String) -> ActivityRunningReview {
    var review = ActivityRunningReview(
        sha: sha,
        subject: ActivityCache.shared.subject(of: sha, repoPath: repoPath) ?? "Commit \(sha.prefix(9))",
        place: "",
        startedAt: startedAt,
        agentsStarted: 0,
        agentsFinished: 0
    )
    let bundles = (try? FileManager.default.contentsOfDirectory(
        at: bundlesURL(config: config),
        includingPropertiesForKeys: [.contentModificationDateKey]
    )) ?? []
    // The same commit can have been reviewed in another worktree before. The one written to last is this one.
    func changed(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }
    guard let bundle = bundles.filter({ $0.lastPathComponent.hasSuffix("-\(sha)") }).max(by: { changed($0) < changed($1) }) else {
        return review
    }
    if let data = try? Data(contentsOf: bundle.appendingPathComponent("bundle.json")),
       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        review.place = (object["worktreeID"] as? String) ?? (object["worktreeBranch"] as? String) ?? ""
    }
    let files = (try? FileManager.default.contentsOfDirectory(
        at: bundle,
        includingPropertiesForKeys: [.contentModificationDateKey]
    )) ?? []
    // A rerun reuses the bundle folder, so only files written since this run began count.
    let fresh = Set(files.filter { url in
        ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate).map {
            $0 >= startedAt.addingTimeInterval(-2)
        } ?? false
    }.map(\.lastPathComponent))
    let written = fresh.filter { $0.hasPrefix("agent-") }
    review.agentsFinished = written.filter { $0.hasSuffix(".md") }.count
    review.agentsStarted = max(written.filter { $0.hasSuffix(".log") }.count, review.agentsFinished)
    let planned = plannedAgentsURL(bundleURL: bundle)
    if fresh.contains(planned.lastPathComponent), let data = try? Data(contentsOf: planned),
       let ids = try? JSONDecoder().decode([String].self, from: data) {
        review.agents = ids.enumerated().map { index, id in
            let name = "agent-\(index + 1)-\(safeFilenameComponent(id, fallback: "agent"))"
            return ActivityRunningAgent(
                id: id, stage: written.contains(name + ".md") ? .done : written.contains(name + ".log") ? .reading : .waiting
            )
        }
    }
    return review
}

// MARK: Watcher log

private struct WatcherLogEntry {
    enum Kind {
        case started
        case stopped
        case problem
    }

    var kind: Kind
    var date: Date
    var title = ""
    var message = ""
    var isFailedCheck = false
    var recovered = false
}

private final class WatcherLogCache: @unchecked Sendable {
    static let shared = WatcherLogCache()
    private let lock = NSLock()
    private var known: (stamp: String, entries: [WatcherLogEntry])?

    func entries(_ read: () -> [WatcherLogEntry]) -> [WatcherLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        let stamp = fileStamp(watcherLogURL())
        if let known, known.stamp == stamp {
            return known.entries
        }
        let entries = read()
        known = (stamp, entries)
        return entries
    }
}

/// The parts of the watcher's status log the ledger cannot tell us: starts, stops, and errors
/// that were not about one commit.
private func watcherLogEntries(iso: ISO8601DateFormatter) -> [WatcherLogEntry] {
    let pattern = #"^(\S+) status=(.*?) running=(true|false) head=(\S*) review=(.*?) error=(.*)$"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
        return []
    }
    var entries: [WatcherLogEntry] = []
    var lastWasProblem = false
    for line in readLogText(lineLimit: 1200).split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
        guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let date = iso.date(from: (line as NSString).substring(with: match.range(at: 1))) else {
            // A long error wraps on to lines of its own.
            if lastWasProblem, !entries.isEmpty, entries[entries.count - 1].message.count < 600 {
                entries[entries.count - 1].message += "\n" + line
            }
            continue
        }
        let status = (line as NSString).substring(with: match.range(at: 2))
        let error = (line as NSString).substring(with: match.range(at: 6))
        lastWasProblem = false
        if status.hasPrefix("Watching") || status.hasPrefix("Reviewing"), error.isEmpty {
            // The next check worked, so whatever stopped an earlier one has passed.
            for index in entries.indices where entries[index].kind == .problem && entries[index].isFailedCheck {
                entries[index].recovered = true
            }
        }
        if status.hasPrefix("Starting watcher") {
            entries.append(WatcherLogEntry(kind: .started, date: date))
        } else if status.hasPrefix("Watcher stopped") {
            entries.append(WatcherLogEntry(kind: .stopped, date: date))
        } else if !error.isEmpty, !error.contains("is already running") {
            let title: String
            if error.contains("cannot change to"), error.contains("No such file or directory") {
                title = "A worktree was removed while it was being checked"
            } else if status.hasPrefix("Watcher poll failed") {
                title = "The watcher could not check for new commits"
            } else if status.hasPrefix("Watcher failed to start") {
                title = "The watcher could not start"
            } else if status.hasPrefix("Review failed") {
                title = "A review pass failed"
            } else {
                // The error from an earlier line is repeated on every status until it clears.
                continue
            }
            entries.append(WatcherLogEntry(
                kind: .problem, date: date, title: title, message: error, isFailedCheck: status.hasPrefix("Watcher poll failed")
            ))
            lastWasProblem = true
        }
    }
    return entries
}

// MARK: Snapshot

/// Touches Git and the disk, so call it off the main thread.
func buildActivitySnapshot(config: AppConfig, targets listed: Result<[WorktreeTarget], Error>? = nil) -> ActivitySnapshot {
    var snapshot = ActivitySnapshot()
    let repoPath = repoURL(config: config).path
    snapshot.repoName = URL(fileURLWithPath: repoPath).lastPathComponent
    let iso = ISO8601DateFormatter()
    let now = Date()

    do {
        let targets = try listed?.get() ?? configuredWorktreeTargets(config: config)
        snapshot.worktreeNames = targets.map { target in
            if let branch = target.branch, !branch.isEmpty {
                return branch
            }
            return URL(fileURLWithPath: target.path).lastPathComponent
        }
    } catch {
        snapshot.worktreeError = "\(error)"
    }

    snapshot.running = commitsBeingReviewed().map {
        runningReview(sha: $0.sha, startedAt: $0.startedAt, config: config, repoPath: repoPath)
    }

    do {
        _ = try loadState(config: config)
    } catch {
        snapshot.ledgerError = "\(error)"
    }
    let ledger = ActivityCache.shared.ledger(config: config)
    // How things stand: the newest review that worked, and how many have failed in a row since.
    let dismissedBefore = activityErrorsDismissedAt()
    snapshot.dismissedBefore = dismissedBefore
    var countingFailures = true
    let engine = config.resolvedAIProvider
    let inUse = config.enginesInUse()
    for entry in ledger.recent where entry.kind != .skipped {
        // Only reviews that ran on the engine in use say whether it works.
        if let engines = entry.engines, engines.isDisjoint(with: inUse), entry.kind == .reviewed || !engines.isEmpty {
            continue
        }
        guard let date = iso.date(from: entry.date) else {
            continue
        }
        if entry.kind == .reviewed {
            snapshot.lastSuccess = date
            break
        }
        // Whoever asked for another review of the same commit was told, and nothing is missing.
        guard !entry.hasReview else {
            continue
        }
        if countingFailures, dismissedBefore.map({ date > $0 }) ?? true {
            snapshot.consecutiveFailures += 1
        } else {
            countingFailures = false
        }
    }
    let lastSuccess = snapshot.lastSuccess

    // Problems: unfinished failed reviews first, then watcher errors that were not about one commit.
    let windowStart = now.addingTimeInterval(-activityProblemWindow)
    func dismissed(_ date: Date) -> Bool {
        dismissedBefore.map { date <= $0 } ?? false
    }
    var problems: [ActivityProblem] = []
    var ledgerMessages = Set<String>()
    for failure in ledger.failures {
        guard let date = iso.date(from: failure.date) else {
            continue
        }
        ledgerMessages.insert(failure.note)
        if date < windowStart {
            guard !dismissed(date) else {
                continue
            }
            snapshot.olderFailures += 1
            if snapshot.newestOlderFailure.map({ date > $0 }) ?? true {
                snapshot.newestOlderFailure = date
            }
            continue
        }
        var diagnosis = diagnoseReviewerError(failure.note, sha: failure.sha)
        let failedOn = failure.engines?.first ?? engine
        let workedSince = (try? ledgerIndexes(config: config))?.lastSuccess(of: failedOn).flatMap { iso.date(from: $0) }
        if diagnosis.severity == .blocking, !inUse.contains(failedOn) {
            diagnosis.severity = .attention
            diagnosis.advice = "This was on \(providerDisplayName(failedOn)), which is no longer the review engine. "
                + "`reviews rerun \(failure.sha.prefix(12))` reviews it on \(providerDisplayName(engine))."
        } else if diagnosis.severity == .blocking, EnginePauses.shared.wasFixed(failedOn, since: date) {
            diagnosis.severity = .attention
            diagnosis.advice = "\(providerDisplayName(failedOn)) has been put right since."
        } else if diagnosis.severity == .blocking, let workedSince, workedSince > date {
            // Reviews have worked since, so the cause is gone; only this commit is left unreviewed.
            diagnosis.severity = .attention
            diagnosis.advice = "The cause looks fixed, because reviews have succeeded since. "
                + "Rerun this one with `reviews rerun \(failure.sha.prefix(12))`."
        }
        // What holds up every review is tried again every few minutes. While that keeps failing it cannot be cleared away.
        if dismissed(date), diagnosis.severity != .blocking || now.timeIntervalSince(date) > TimeInterval(engineRetrySeconds + 300) {
            continue
        }
        let subject = ActivityCache.shared.subject(of: failure.sha, repoPath: repoPath) ?? "commit \(failure.sha.prefix(9))"
        var retryAt: Date?
        if failure.hasReview {
            diagnosis.advice += " The review from before is kept."
        } else if let record = failure.failure {
            switch retryDecision(record, retryAfterSeconds: config.failedReviewRetrySeconds, inUse: inUse, now: now) {
            case .at(let due) where due <= now:
                retryAt = due
                diagnosis.advice += " The watcher tries it again at its next check."
            case .at(let due):
                retryAt = due
                diagnosis.advice += " The watcher tries it again at \(due.formatted(date: .omitted, time: .shortened))."
            case .never:
                diagnosis.advice += " It has failed too often to be tried again by itself."
            }
        }
        problems.append(ActivityProblem(
            date: date,
            firstSeen: date,
            title: "Review failed: \(subject)",
            message: failure.note,
            kind: diagnosis.kind,
            severity: diagnosis.severity,
            advice: diagnosis.advice,
            sha: failure.sha,
            place: failure.place.isEmpty ? nil : failure.place,
            engine: failedOn, retryAt: retryAt, resolved: failure.hasReview && diagnosis.severity != .blocking,
            keepsReview: failure.hasReview
        ))
    }

    let logEntries = WatcherLogCache.shared.entries { watcherLogEntries(iso: iso) }
    var grouped: [String: ActivityProblem] = [:]
    for entry in logEntries where entry.kind == .problem && entry.date >= windowStart && !dismissed(entry.date) {
        let firstLine = entry.message.components(separatedBy: "\n").first ?? entry.message
        guard !ledgerMessages.contains(entry.message), !ledgerMessages.contains(firstLine) else {
            continue
        }
        let key = "\(entry.title)|\(activityProblemKey(entry.message))"
        if var existing = grouped[key] {
            existing.count += 1
            existing.firstSeen = min(existing.firstSeen, entry.date)
            if entry.date >= existing.date {
                existing.date = entry.date
                existing.message = entry.message
                existing.resolved = entry.recovered
            }
            grouped[key] = existing
        } else {
            let diagnosis = diagnoseReviewerError(entry.message, sha: nil)
            grouped[key] = ActivityProblem(
                date: entry.date,
                firstSeen: entry.date,
                title: entry.title,
                message: entry.message,
                kind: diagnosis.kind,
                severity: diagnosis.severity,
                advice: diagnosis.advice,
                resolved: entry.recovered
            )
        }
    }
    for var problem in grouped.values {
        if problem.resolved {
            problem.advice = "Nothing to do now. Checking has worked again since."
        }
        // To the second, so a retry that worked at once has the same time. A failure after it is in the ledger itself.
        if problem.severity != .transient, let lastSuccess, lastSuccess >= problem.date {
            problem.resolved = true
            problem.advice = "Nothing to do now. Reviews have succeeded since this last happened."
        }
        problems.append(problem)
    }
    // What needs doing first, then newest first.
    func rank(_ problem: ActivityProblem) -> Int {
        guard problem.needsAction else {
            return 2
        }
        return problem.severity == .blocking ? 0 : 1
    }
    snapshot.problems = problems.sorted { (rank($0), $1.date) < (rank($1), $0.date) }

    let blocking = snapshot.problems.filter { $0.needsAction && $0.severity == .blocking }
    let needingAction = snapshot.problems.filter(\.needsAction)
    let harmless = snapshot.problems.filter { !$0.needsAction }.reduce(0) { $0 + $1.count }
    if let first = blocking.first {
        snapshot.health = .blocked
        snapshot.healthSummary = "Reviews are blocked: \(first.title). \(first.advice)"
    } else if let error = snapshot.worktreeError ?? snapshot.ledgerError {
        snapshot.health = .blocked
        snapshot.healthSummary = "Reviews are blocked. \(error)"
    } else if snapshot.consecutiveFailures >= 3 {
        snapshot.health = .blocked
        snapshot.healthSummary = "The last \(snapshot.consecutiveFailures) reviews all failed, so the review engine is "
            + "probably not working. Check the providers and the newest error before relying on reviews."
    } else if !needingAction.isEmpty {
        snapshot.health = .attention
        let count = needingAction.count
        snapshot.healthSummary = (count == 1 ? "1 review did not finish" : "\(count) reviews did not finish")
            + " and can be rerun. Other commits are still being reviewed."
    } else if harmless > 0 {
        snapshot.healthSummary = "Nothing needs attention. "
            + (harmless == 1 ? "1 error in the last 7 days" : "\(harmless) errors in the last 7 days")
            + " cleared on \(harmless == 1 ? "its" : "their") own."
    } else {
        snapshot.healthSummary = "No errors in the last 7 days."
    }

    if let latest = logEntries.last(where: { $0.kind != .problem }), latest.kind == .started {
        snapshot.watchingSince = latest.date
    }
    return snapshot
}

/// True while some process holds the watcher lock, which the app and `watch` keep for as long as they watch.
func watcherIsRunningSomewhere() -> Bool {
    let fd = open(watcherLockURL().path, O_RDONLY)
    guard fd >= 0 else {
        return false
    }
    defer {
        close(fd)
    }
    if flock(fd, LOCK_SH | LOCK_NB) == 0 {
        _ = flock(fd, LOCK_UN)
        return false
    }
    return errno == EWOULDBLOCK || errno == EAGAIN
}

/// The same as data, for agents and scripts deciding whether to carry on.
func activityJSONObject(snapshot: ActivitySnapshot, watcherRunning: Bool) -> [String: Any] {
    let iso = ISO8601DateFormatter()
    func stamp(_ date: Date?) -> Any {
        date.map { iso.string(from: $0) as Any } ?? NSNull()
    }
    let errors: [[String: Any]] = snapshot.problems.map { problem in
        [
            "kind": problem.kind,
            "severity": problem.severity.rawValue,
            "needsAction": problem.needsAction,
            "resolved": problem.resolved,
            "title": problem.title,
            "message": problem.message,
            "advice": problem.advice,
            "count": problem.count,
            "firstSeen": iso.string(from: problem.firstSeen),
            "lastSeen": iso.string(from: problem.date),
            "sha": problem.sha.map { $0 as Any } ?? NSNull(),
            "worktree": problem.place.map { $0 as Any } ?? NSNull()
        ]
    }
    let reviewing: [[String: Any]] = snapshot.running.map { review in
        [
            "sha": review.sha,
            "subject": review.subject,
            "worktree": review.place,
            "startedAt": stamp(review.startedAt),
            "agentsStarted": review.agentsStarted,
            "agentsFinished": review.agentsFinished
        ]
    }
    func total(_ matching: (ActivityProblem) -> Bool) -> Int {
        snapshot.problems.filter(matching).reduce(0) { $0 + $1.count }
    }
    return [
        "health": snapshot.health.rawValue,
        "summary": snapshot.healthSummary,
        "willReviewNewCommits": watcherRunning && snapshot.health != .blocked,
        "watcher": [
            "running": watcherRunning,
            "since": watcherRunning ? stamp(snapshot.watchingSince) : NSNull(),
            "repository": snapshot.repoName,
            "worktrees": snapshot.worktreeNames.count,
            "worktreeNames": snapshot.worktreeNames,
            "error": snapshot.worktreeError.map { $0 as Any } ?? NSNull()
        ] as [String: Any],
        "reviewing": reviewing,
        "errors": errors,
        "errorCounts": [
            "blocking": total { $0.needsAction && $0.severity == .blocking },
            "needsAction": total { $0.needsAction },
            "transient": total { $0.severity == .transient },
            "resolved": total { $0.resolved }
        ],
        "errorWindowDays": Int(activityProblemWindow / 86_400),
        "errorsDismissedBefore": stamp(snapshot.dismissedBefore),
        "consecutiveFailedReviews": snapshot.consecutiveFailures,
        "lastSuccessfulReviewAt": stamp(snapshot.lastSuccess),
        "olderFailedReviews": snapshot.olderFailures
    ]
}

func activityText(snapshot: ActivitySnapshot, watcherRunning: Bool) -> String {
    let iso = ISO8601DateFormatter()
    var lines = ["AI Reviewer Activity", "health: \(snapshot.health.rawValue)", "summary: \(snapshot.healthSummary)"]

    let count = snapshot.worktreeNames.count
    let covered = "\(count) worktree\(count == 1 ? "" : "s") in \(snapshot.repoName)"
    if watcherRunning {
        let since = snapshot.watchingSince.map { ", since \(iso.string(from: $0))" } ?? ""
        lines.append("watcher: running, \(covered)\(since)")
    } else {
        lines.append("watcher: stopped (it would cover \(covered)); new commits are not being reviewed")
    }

    if snapshot.running.isEmpty {
        lines.append("reviewing: nothing")
    } else {
        for review in snapshot.running {
            var parts = ["reviewing: \(review.sha.prefix(12)) \(review.subject)"]
            if !review.place.isEmpty {
                parts.append("in \(review.place)")
            }
            if let startedAt = review.startedAt {
                parts.append("started \(iso.string(from: startedAt))")
            }
            if review.agentsStarted > 0 {
                parts.append("\(review.agentsFinished)/\(review.agentsStarted) agents finished")
            }
            lines.append(parts.joined(separator: ", "))
        }
    }

    let needsAction = snapshot.problems.filter(\.needsAction).reduce(0) { $0 + $1.count }
    let harmless = snapshot.problems.filter { !$0.needsAction }.reduce(0) { $0 + $1.count }
    lines.append("errors in the last 7 days: \(needsAction) need action, \(harmless) need none")
    for problem in snapshot.problems {
        let label = problem.resolved ? "resolved" : problem.severity.rawValue
        let times = problem.count > 1 ? ", \(problem.count) times" : ""
        lines.append("  [\(label)] \(problem.title) (last \(iso.string(from: problem.date))\(times))")
        if let firstLine = problem.message.components(separatedBy: "\n").first, !firstLine.isEmpty {
            lines.append("      \(firstLine)")
        }
        lines.append("      action: \(problem.advice)")
    }
    if snapshot.consecutiveFailures > 0 {
        lines.append("failed reviews in a row: \(snapshot.consecutiveFailures)")
    }
    if snapshot.olderFailures > 0 {
        let latest = snapshot.newestOlderFailure.map { ", latest \(iso.string(from: $0))" } ?? ""
        lines.append("older failed reviews: \(snapshot.olderFailures)\(latest)")
    }
    if let dismissed = snapshot.dismissedBefore {
        lines.append("errors before \(iso.string(from: dismissed)) were cleared and are not shown")
    }
    return lines.joined(separator: "\n")
}
