import AppKit
import Foundation

// The Activity page answers three questions first: what is being reviewed, what went wrong, and
// what is being watched. Below that it lists what the reviewer did, one row per commit, taken from
// the review ledger rather than the watcher's status log so nothing repeats.

struct ActivityRunningReview: Sendable, Equatable {
    var sha: String
    var subject: String
    var place: String
    var startedAt: Date?
    var agentsStarted: Int
    var agentsFinished: Int
}

enum ActivityTone: Sendable, Equatable {
    case pass
    case warn
    case fail
    case neutral
    case quiet
}

struct ActivityEvent: Sendable, Equatable {
    var date: Date
    var title: String
    var place: String?
    var sha: String?
    var outcome: String
    var tone: ActivityTone
    var detail: String?
    /// Shown when the pointer rests on the outcome.
    var hint: String?
    /// The scores of what was found, for a review that finished and whose report is still there.
    var scores: [Int]?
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
    /// A review has succeeded since, so whatever caused this is no longer in the way.
    var resolved = false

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
    /// When the watcher last started, if it has not stopped since.
    var watchingSince: Date?
    var events: [ActivityEvent] = []
}

/// How far back the Errors row looks.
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

func diagnoseReviewerError(_ message: String, sha: String?) -> ActivityDiagnosis {
    // What a specialist wrote is about the code under review, not about the engine.
    let text = message.components(separatedBy: unusableAnswerNote)[0].components(separatedBy: transcriptNote)[0].lowercased()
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
            advice: "The review engine is not signed in. Fix it on the Providers page (or run the engine's login command), then the failed reviews are tried again."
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
            advice: "The review engine's command line tool is missing. Install it from the Providers page, or switch engine with `engine set`."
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
    if has("invalid config", "is not a git worktree", "numeric settings must be") {
        return ActivityDiagnosis(
            kind: "configuration",
            severity: .blocking,
            advice: "A setting is wrong. Check it with `config show` or on the Settings page."
        )
    }
    if has("timed out") {
        return ActivityDiagnosis(
            kind: "timeout",
            severity: .attention,
            advice: "The review ran out of time. \(rerun) If it keeps happening, let agents run for longer under Reviewing in Settings."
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

/// Hides every error recorded so far from the Activity page and the `activity` command.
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
    /// The engines it ran on. Empty when none was needed, nil when the record is too old to say.
    var engines: Set<AIProvider>?
}

private struct ActivityReportSummary {
    var verdict: String?
    /// Score and category of each finding.
    var findings: [(score: Int, category: String)]

    var scores: [Int] { findings.map(\.score) }
}

/// Remembers what was read from the ledger, Git and report files, so a refresh every few seconds stays cheap.
private final class ActivityCache: @unchecked Sendable {
    static let shared = ActivityCache()

    private let lock = NSLock()
    private var ledgerStamp: String?
    private var recent: [ActivityLedgerEntry] = []
    private var failures: [ActivityLedgerEntry] = []
    private var reviewed: [ActivityLedgerEntry] = []
    private var subjects: [String: String] = [:]
    private var reports: [String: ActivityReportSummary] = [:]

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
            for record in state.failed.values {
                let entry = ActivityLedgerEntry(
                    kind: .failed,
                    sha: record.sha,
                    date: record.failedAt,
                    place: place(record.worktreeID, record.worktreeBranch),
                    note: record.error,
                    failure: record,
                    engines: record.execution.map { Set($0.values.map(\.provider)) }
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
        reviewed = Array(entries.lazy.filter { $0.kind == .reviewed }.prefix(200))
        failures = failed
        lock.unlock()
        return (Array(entries.prefix(80)), failed)
    }

    /// The latest finished reviews, further back than the timeline goes.
    func recentReviews(config: AppConfig) -> [ActivityLedgerEntry] {
        _ = ledger(config: config)
        lock.lock()
        defer { lock.unlock() }
        return reviewed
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

    func report(paths: [String]) -> ActivityReportSummary? {
        for path in paths where !path.isEmpty {
            lock.lock()
            let cached = reports[path]
            lock.unlock()
            if let cached {
                return cached
            }
            guard let text = readTextFileIfPresent(path: path) else {
                continue
            }
            let lines = text.components(separatedBy: .newlines)
            let verdict = lines.first { $0.hasPrefix("VERDICT:") }
                .map { String($0.dropFirst("VERDICT:".count)).trimmingCharacters(in: .whitespaces).uppercased() }
            let findings = lines.filter { $0.hasPrefix("[") }.map(ReviewFindingLine.init).compactMap { line in
                line.score.map { (score: $0, category: line.category) }
            }
            let summary = ActivityReportSummary(verdict: verdict, findings: findings)
            lock.lock()
            reports[path] = summary
            lock.unlock()
            return summary
        }
        return nil
    }
}

/// What each specialist raised in the latest reviews whose reports can still be read, by the category on its findings.
func recentFindings(config: AppConfig) -> (reviews: Int, scores: [String: [Int]]) {
    let reports = ActivityCache.shared.recentReviews(config: config).compactMap {
        ActivityCache.shared.report(paths: $0.reportPaths)
    }
    return (reports.count, Dictionary(grouping: reports.flatMap(\.findings), by: \.category).mapValues { $0.map(\.score) })
}

/// An error with its quoted paths blanked, so the same failure in different folders groups together.
private func activityProblemKey(_ message: String) -> String {
    let firstLine = message.components(separatedBy: "\n").first ?? message
    return firstLine.replacingOccurrences(of: #"'[^']*'"#, with: "'…'", options: .regularExpression)
}

private func readableSkipReason(_ reason: String) -> String {
    switch reason {
    case "commit message bypass marker":
        return "The commit message asks to skip review."
    case "merge commit":
        return "Merge commits are not reviewed."
    default:
        return reason
    }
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
    guard let bundle = bundles.first(where: { $0.lastPathComponent.hasSuffix("-\(sha)") }) else {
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
    let fresh = files.filter { url in
        guard url.lastPathComponent.hasPrefix("agent-"),
              let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return false
        }
        return modified >= startedAt.addingTimeInterval(-2)
    }
    review.agentsStarted = fresh.filter { $0.pathExtension == "log" }.count
    review.agentsFinished = fresh.filter { $0.pathExtension == "md" }.count
    review.agentsStarted = max(review.agentsStarted, review.agentsFinished)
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

/// Reads everything the Activity page shows. Touches Git and the disk, so call it off the main thread.
func buildActivitySnapshot(config: AppConfig, includeTimeline: Bool = true) -> ActivitySnapshot {
    var snapshot = ActivitySnapshot()
    let repoPath = repoURL(config: config).path
    snapshot.repoName = URL(fileURLWithPath: repoPath).lastPathComponent
    let iso = ISO8601DateFormatter()
    let now = Date()

    do {
        let targets = try configuredWorktreeTargets(config: config)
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

    let ledger = ActivityCache.shared.ledger(config: config)
    var events: [ActivityEvent] = []
    for entry in ledger.recent where includeTimeline {
        guard let date = iso.date(from: entry.date) else {
            continue
        }
        let title = ActivityCache.shared.subject(of: entry.sha, repoPath: repoPath) ?? "Commit \(entry.sha.prefix(9))"
        var event = ActivityEvent(
            date: date,
            title: title,
            place: entry.place.isEmpty ? nil : entry.place,
            sha: String(entry.sha.prefix(9)),
            outcome: "Reviewed",
            tone: .neutral
        )
        switch entry.kind {
        case .reviewed:
            if let report = ActivityCache.shared.report(paths: entry.reportPaths) {
                let outcome = ReviewOutcome(verdict: report.verdict, scores: report.scores)
                event.outcome = outcome.text
                event.tone = outcome.tone
                event.scores = report.scores
            }
        case .skipped:
            event.outcome = "Skipped"
            event.tone = .quiet
            event.hint = readableSkipReason(entry.note)
        case .failed:
            event.outcome = "Run failed"
            event.tone = .fail
            event.detail = entry.note
        }
        events.append(event)
    }
    let oldestShown = events.map(\.date).min() ?? now.addingTimeInterval(-activityProblemWindow)

    // How things stand: the newest review that worked, and how many have failed in a row since.
    let dismissedBefore = activityErrorsDismissedAt()
    snapshot.dismissedBefore = dismissedBefore
    var countingFailures = true
    let engine = config.resolvedAIProvider
    for entry in ledger.recent where entry.kind != .skipped {
        // Only reviews that ran on the engine in use say whether it works.
        if let engines = entry.engines, entry.kind == .reviewed ? engines.isEmpty : !engines.isEmpty && !engines.contains(engine) {
            continue
        }
        guard let date = iso.date(from: entry.date) else {
            continue
        }
        if entry.kind == .reviewed {
            snapshot.lastSuccess = date
            break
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
        if dismissed(date) {
            continue
        }
        if date < windowStart {
            snapshot.olderFailures += 1
            if snapshot.newestOlderFailure.map({ date > $0 }) ?? true {
                snapshot.newestOlderFailure = date
            }
            continue
        }
        let subject = ActivityCache.shared.subject(of: failure.sha, repoPath: repoPath) ?? "commit \(failure.sha.prefix(9))"
        var diagnosis = diagnoseReviewerError(failure.note, sha: failure.sha)
        let failedOn = failure.engines?.first ?? engine
        let workedSince = (try? ledgerIndexes(config: config))?.lastSuccess(of: failedOn).flatMap { iso.date(from: $0) }
        if diagnosis.severity == .blocking, failedOn != engine {
            diagnosis.severity = .attention
            diagnosis.advice = "This was on \(providerDisplayName(failedOn)), which is no longer the review engine. "
                + "`reviews rerun \(failure.sha.prefix(12))` reviews it on \(providerDisplayName(engine))."
        } else if diagnosis.severity == .blocking, let workedSince, workedSince > date {
            // Reviews have worked since, so the cause is gone; only this commit is left unreviewed.
            diagnosis.severity = .attention
            diagnosis.advice = "The cause looks fixed, because reviews have succeeded since. "
                + "Rerun this one with `reviews rerun \(failure.sha.prefix(12))`."
        }
        if let record = failure.failure {
            switch retryDecision(record, retryAfterSeconds: config.failedReviewRetrySeconds, now: now) {
            case .at(let due) where due <= now:
                diagnosis.advice += " The watcher tries it again at its next check."
            case .at(let due):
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
            place: failure.place.isEmpty ? nil : failure.place
        ))
    }

    let logEntries = watcherLogEntries(iso: iso)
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
        if problem.severity != .transient, let lastSuccess, lastSuccess > problem.date {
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
    } else if snapshot.consecutiveFailures >= 3 {
        snapshot.health = .blocked
        snapshot.healthSummary = "The last \(snapshot.consecutiveFailures) reviews all failed, so the review engine is "
            + "probably not working. Check the Providers page and the newest error before relying on reviews."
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

    // Starts and stops are not rows of their own: the Watching row says whether it is running and since when.
    if let latest = logEntries.last(where: { $0.kind != .problem }), latest.kind == .started {
        snapshot.watchingSince = latest.date
    }
    for entry in logEntries where entry.kind == .problem && entry.date >= oldestShown {
        let firstLine = entry.message.components(separatedBy: "\n").first ?? entry.message
        guard !ledgerMessages.contains(entry.message), !ledgerMessages.contains(firstLine) else {
            continue
        }
        let harmless = diagnoseReviewerError(entry.message, sha: nil).severity == .transient
        events.append(ActivityEvent(
            date: entry.date, title: entry.title, outcome: "Error", tone: harmless ? .quiet : .fail, detail: entry.message
        ))
    }
    events.sort { $0.date > $1.date }

    // The same error many times in a day is one row, at its latest time, with a count.
    let calendar = Calendar.current
    var errorRows: [String: Int] = [:]
    var errorCounts: [String: Int] = [:]
    var deduplicated: [ActivityEvent] = []
    for event in events {
        guard event.outcome == "Error", includeTimeline else {
            deduplicated.append(event)
            continue
        }
        let key = "\(calendar.startOfDay(for: event.date).timeIntervalSince1970)|\(event.title)|"
            + activityProblemKey(event.detail ?? "")
        if errorRows[key] == nil {
            errorRows[key] = deduplicated.count
            deduplicated.append(event)
        }
        errorCounts[key, default: 0] += 1
    }
    for (key, row) in errorRows {
        if let count = errorCounts[key], count > 1 {
            deduplicated[row].outcome = "Error, \(count) times"
        }
    }
    events = deduplicated

    snapshot.events = Array(events.prefix(100))
    return snapshot
}

extension ActivitySnapshot {
    /// Made-up content for `ui-snapshot`, so the busy and failing states can be checked by eye.
    static func sample(now: Date = Date()) -> ActivitySnapshot {
        var snapshot = ActivitySnapshot()
        snapshot.repoName = "example-repo"
        snapshot.worktreeNames = ["main", "feature/checkout", "fix/login-timeout", "release/2.4"]
        snapshot.running = [
            ActivityRunningReview(
                sha: "4f2a91c07d3e5b8a", subject: "feat(checkout): hold stock while a payment is pending",
                place: "feature-checkout", startedAt: now.addingTimeInterval(-190), agentsStarted: 7, agentsFinished: 4
            )
        ]
        snapshot.problems = [
            ActivityProblem(
                date: now.addingTimeInterval(-2400),
                firstSeen: now.addingTimeInterval(-2400),
                title: "Review failed: fix(login): refresh the session before it expires",
                message: "claude exited with status 1\nlog: ~/Library/Caches/com.ai-reviewer/bundles/fix-login-timeout-91be/agent-2-bug.log",
                kind: "review-failed",
                severity: .attention,
                advice: "This one review did not finish; other commits are still reviewed. Rerun it with `reviews rerun 91be77d04c1a`.",
                sha: "91be77d04c1a",
                place: "fix-login-timeout"
            ),
            ActivityProblem(
                date: now.addingTimeInterval(-9000),
                firstSeen: now.addingTimeInterval(-90000),
                title: "A worktree was removed while it was being checked",
                message: "fatal: cannot change to '/Users/example/worktrees/old-branch': No such file or directory",
                count: 12,
                kind: "worktree-removed",
                severity: .transient,
                advice: "Nothing to do. A worktree was deleted while it was being checked; later checks carry on without it."
            )
        ]
        snapshot.health = .attention
        snapshot.healthSummary = "1 review did not finish and can be rerun. Other commits are still being reviewed."
        snapshot.watchingSince = now.addingTimeInterval(-5200)
        snapshot.olderFailures = 3
        snapshot.newestOlderFailure = now.addingTimeInterval(-40 * 24 * 3600)
        snapshot.events = [
            ActivityEvent(
                date: now.addingTimeInterval(-600), title: "feat(cart): keep the basket when the tab is restored",
                place: "feature-checkout", sha: "a81c03e2f", outcome: "Clean", tone: .pass, scores: []
            ),
            ActivityEvent(
                date: now.addingTimeInterval(-2400), title: "fix(login): refresh the session before it expires",
                place: "fix-login-timeout", sha: "91be77d04", outcome: "Run failed", tone: .fail,
                detail: "claude exited with status 1"
            ),
            ActivityEvent(
                date: now.addingTimeInterval(-7000), title: "feat(orders): cancel what is still unsent",
                place: "main", sha: "0c9d1e5aa", outcome: "1 to look at", tone: .warn, scores: [85, 40, 25]
            ),
            ActivityEvent(
                date: now.addingTimeInterval(-9000), title: "A worktree was removed while it was being checked",
                outcome: "Error, 12 times", tone: .quiet,
                detail: "fatal: cannot change to '/Users/example/worktrees/old-branch': No such file or directory"
            ),
            ActivityEvent(
                date: now.addingTimeInterval(-90000), title: "Merge branch 'release/2.4'",
                place: "main", sha: "77aa01b3c", outcome: "Skipped", tone: .quiet,
                hint: "Merge commits are not reviewed."
            )
        ]
        return snapshot
    }
}

// MARK: Page

/// A wrapping label that stops after `lines` lines and keeps the rest for the hover.
@MainActor
private func activityParagraph(_ string: String, size: CGFloat, color: NSColor, lines: Int) -> NSTextField {
    let label = textLabel(string, size: size, color: color, wraps: true)
    label.maximumNumberOfLines = lines
    label.lineBreakMode = .byWordWrapping
    label.cell?.truncatesLastVisibleLine = true
    label.toolTip = string
    return label
}

private func activityElapsed(since date: Date, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))
    if seconds < 60 {
        return "started just now"
    }
    let minutes = seconds / 60
    if minutes < 60 {
        return "started \(minutes) min ago"
    }
    return "started \(minutes / 60) h \(minutes % 60) min ago"
}

/// One of the answers on the left: a coloured dot, what it is about, and the answer below.
@MainActor
private func activityAnswer(dot: NSColor, label: String, content: [NSView]) -> NSView {
    let block = NSView()
    block.translatesAutoresizingMaskIntoConstraints = false
    let dotView = StatusDot(color: dot)
    let labelView = textLabel(label, size: 12, color: Theme.inkMuted)
    let stack = NSStackView(views: content)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 3
    stack.translatesAutoresizingMaskIntoConstraints = false
    for view in content {
        view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    }
    let line = hairline()
    for view in [dotView, labelView, stack, line] {
        block.addSubview(view)
    }
    NSLayoutConstraint.activate([
        dotView.leadingAnchor.constraint(equalTo: block.leadingAnchor, constant: 16),
        dotView.centerYAnchor.constraint(equalTo: labelView.centerYAnchor),
        labelView.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 7),
        labelView.topAnchor.constraint(equalTo: block.topAnchor, constant: 14),
        stack.leadingAnchor.constraint(equalTo: block.leadingAnchor, constant: 16),
        stack.trailingAnchor.constraint(equalTo: block.trailingAnchor, constant: -16),
        stack.topAnchor.constraint(equalTo: labelView.bottomAnchor, constant: 6),
        stack.bottomAnchor.constraint(equalTo: block.bottomAnchor, constant: -16),
        line.leadingAnchor.constraint(equalTo: block.leadingAnchor),
        line.trailingAnchor.constraint(equalTo: block.trailingAnchor),
        line.bottomAnchor.constraint(equalTo: block.bottomAnchor)
    ])
    return block
}

/// Worktree and commit on one quiet line, with only the hash in mono.
@MainActor
private func activityMetaLabel(place: String?, sha: String?, extra: [String] = []) -> NSTextField {
    let meta = NSMutableAttributedString()
    func append(_ string: String, mono: Bool = false, color: NSColor = Theme.inkMuted) {
        if meta.length > 0 {
            meta.append(NSAttributedString(string: "   "))
        }
        meta.append(NSAttributedString(string: string, attributes: [
            .font: mono ? Theme.mono(11.5) : Theme.text(12),
            .foregroundColor: color
        ]))
    }
    if let place, !place.isEmpty {
        append(place)
    }
    if let sha, !sha.isEmpty {
        append(String(sha.prefix(9)), mono: true, color: Theme.inkSubtle)
    }
    for item in extra {
        append(item, color: Theme.inkSubtle)
    }
    let label = textLabel("", size: 12, color: Theme.inkMuted)
    label.attributedStringValue = meta
    return label
}

@MainActor
private func activityEventRow(_ event: ActivityEvent) -> NSView {
    let row = NSView()
    row.translatesAutoresizingMaskIntoConstraints = false
    let time = textLabel(clockTime(event.date), size: 12, color: Theme.inkMuted)

    let quiet = event.tone == .quiet
    let title = textLabel(event.title, size: 13, weight: quiet ? .regular : .medium, color: quiet ? Theme.inkMuted : Theme.ink)
    var lines: [NSView] = [title]
    if event.place != nil || event.sha != nil {
        lines.append(activityMetaLabel(place: event.place, sha: event.sha))
    }
    if let detail = event.detail, !detail.isEmpty {
        lines.append(activityParagraph(
            detail, size: 12, color: event.tone == .fail ? Theme.fail : Theme.inkSubtle, lines: 3
        ))
    }
    let stack = NSStackView(views: lines)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 2
    stack.translatesAutoresizingMaskIntoConstraints = false
    for view in lines {
        view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
    }

    let scale = MiniScaleView(event.scores ?? [])
    scale.isHidden = event.scores == nil
    let calm = event.tone == .quiet || event.tone == .neutral
    let outcome = textLabel(event.outcome, size: 12, weight: calm ? .regular : .semibold, color: toneColor(event.tone))
    outcome.setContentCompressionResistancePriority(.required, for: .horizontal)
    outcome.setContentHuggingPriority(.required, for: .horizontal)
    outcome.toolTip = event.hint

    for view in [time, stack, scale, outcome] {
        row.addSubview(view)
    }
    NSLayoutConstraint.activate([
        time.leadingAnchor.constraint(equalTo: row.leadingAnchor),
        time.widthAnchor.constraint(equalToConstant: 58),
        time.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
        stack.leadingAnchor.constraint(equalTo: time.trailingAnchor, constant: 8),
        stack.topAnchor.constraint(equalTo: row.topAnchor),
        stack.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        stack.trailingAnchor.constraint(lessThanOrEqualTo: event.scores == nil ? outcome.leadingAnchor : scale.leadingAnchor, constant: -16),
        scale.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        scale.topAnchor.constraint(equalTo: row.topAnchor),
        outcome.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        event.scores == nil
            ? outcome.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor)
            : outcome.topAnchor.constraint(equalTo: scale.bottomAnchor, constant: 3),
        outcome.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
        outcome.widthAnchor.constraint(greaterThanOrEqualToConstant: 0)
    ])
    return row
}

/// How things stand, as a column: what is running, what went wrong, and what is being watched.
@MainActor
func buildActivityStatus(
    snapshot: ActivitySnapshot?,
    watcherRunning: Bool,
    queued: Int,
    clearErrors: NSView? = nil,
    now: Date = Date()
) -> NSStackView {
    let page = NSStackView()
    page.orientation = .vertical
    page.alignment = .leading
    page.spacing = 0

    func add(dot: NSColor, label: String, content: [NSView]) {
        let block = activityAnswer(dot: dot, label: label, content: content)
        page.addArrangedSubview(block)
        block.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
    }

    guard let snapshot else {
        add(dot: Theme.inkSubtle, label: "Reviewing", content: [
            textLabel("Checking what the reviewer is doing…", size: 13, color: Theme.inkMuted)
        ])
        return page
    }

    // 1. What is being reviewed.
    var reviewing: [NSView] = []
    for review in snapshot.running {
        reviewing.append(textLabel(review.subject, size: 13, weight: .medium))
        var extra: [String] = []
        if let startedAt = review.startedAt {
            extra.append(activityElapsed(since: startedAt, now: now))
        }
        if review.agentsStarted > 0 {
            extra.append("\(review.agentsFinished) of \(review.agentsStarted) agents finished")
        }
        let meta = activityMetaLabel(place: review.place, sha: review.sha, extra: extra)
        reviewing.append(meta)
    }
    if snapshot.running.isEmpty {
        reviewing.append(textLabel("Nothing is being reviewed right now.", size: 13, color: Theme.inkMuted))
    }
    if queued > 0 {
        reviewing.append(textLabel(
            queued == 1 ? "1 more commit is waiting in the queue." : "\(queued) more commits are waiting in the queue.",
            size: 12,
            color: Theme.inkMuted
        ))
    }
    add(dot: snapshot.running.isEmpty ? Theme.inkSubtle : Theme.accent, label: "Reviewing", content: reviewing)

    // 2. What went wrong.
    let dayFormatter = DateFormatter()
    dayFormatter.dateStyle = .medium
    dayFormatter.timeStyle = .none
    let stampFormatter = DateFormatter()
    stampFormatter.dateStyle = .medium
    stampFormatter.timeStyle = .short
    stampFormatter.doesRelativeDateFormatting = true

    var errors: [NSView] = []
    let needingAction = snapshot.problems.filter(\.needsAction)
    let errorColor: NSColor
    switch snapshot.health {
    case .blocked:
        errorColor = Theme.fail
        errors.append(textLabel("Reviews are blocked", size: 13, weight: .medium, color: Theme.fail))
    case .attention:
        errorColor = Theme.warn
        errors.append(textLabel(
            needingAction.count == 1 ? "1 needs a look" : "\(needingAction.count) need a look",
            size: 13,
            weight: .medium,
            color: Theme.warn
        ))
    case .ok:
        errorColor = Theme.pass
        errors.append(textLabel(
            snapshot.problems.isEmpty ? "None in the last 7 days." : "Nothing needs attention.",
            size: 13,
            weight: snapshot.problems.isEmpty ? .regular : .medium,
            color: snapshot.problems.isEmpty ? Theme.inkMuted : Theme.ink
        ))
    }
    if snapshot.health == .blocked, needingAction.allSatisfy({ $0.severity != .blocking }) {
        errors.append(activityParagraph(snapshot.healthSummary, size: 12, color: Theme.inkMuted, lines: 3))
    }
    for problem in snapshot.problems.prefix(4) {
        let title = textLabel(problem.title, size: 13, color: problem.needsAction ? Theme.ink : Theme.inkMuted)
        let message = activityParagraph(problem.message, size: 12, color: Theme.inkMuted, lines: 3)
        let advice = activityParagraph(
            problem.advice, size: 12, color: problem.needsAction ? Theme.ink : Theme.inkMuted, lines: 3
        )
        advice.attributedStringValue = findingText(problem.advice, size: 12, color: advice.textColor ?? Theme.ink)
        var when = stampFormatter.string(from: problem.date)
        if problem.count > 1 {
            when = "\(problem.count) times, most recently \(when.prefix(1).lowercased() + when.dropFirst())"
        }
        let block = NSStackView(views: [title, message, advice, textLabel(when, size: 12, color: Theme.inkSubtle)])
        block.orientation = .vertical
        block.alignment = .leading
        block.spacing = 2
        block.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 0, right: 0)
        for view in block.arrangedSubviews {
            view.widthAnchor.constraint(lessThanOrEqualTo: block.widthAnchor).isActive = true
        }
        errors.append(block)
    }
    if snapshot.problems.count > 4 {
        errors.append(textLabel(
            "\(snapshot.problems.count - 4) more kinds are in the list below.", size: 12, color: Theme.inkMuted
        ))
    }
    if snapshot.olderFailures > 0 {
        var older = snapshot.olderFailures == 1
            ? "1 older review never finished"
            : "\(snapshot.olderFailures) older reviews never finished"
        if let newest = snapshot.newestOlderFailure {
            older += "; the most recent was on \(dayFormatter.string(from: newest))."
        } else {
            older += "."
        }
        errors.append(textLabel(older, size: 12, color: Theme.inkSubtle, wraps: true))
    }
    if let clearErrors, !snapshot.problems.isEmpty || snapshot.olderFailures > 0 {
        let holder = NSStackView(views: [clearErrors])
        holder.edgeInsets = NSEdgeInsets(top: 6, left: -7, bottom: 0, right: 0)
        errors.append(holder)
    }
    add(dot: errorColor, label: "Errors", content: errors)

    // 3. What is being watched.
    var watching: [NSView] = []
    let count = snapshot.worktreeNames.count
    let countText = count == 1 ? "1 worktree" : "\(count) worktrees"
    if let worktreeError = snapshot.worktreeError {
        watching.append(textLabel("The repository could not be read.", size: 13, weight: .medium, color: Theme.fail))
        watching.append(textLabel(worktreeError, size: 12, color: Theme.inkMuted, wraps: true))
    } else if watcherRunning {
        watching.append(textLabel("\(countText) in \(snapshot.repoName)", size: 13, weight: .medium))
        if let since = snapshot.watchingSince {
            let stamp = stampFormatter.string(from: since)
            watching.append(textLabel(
                "Watching since \(stamp.prefix(1).lowercased() + stamp.dropFirst())", size: 12, color: Theme.inkMuted
            ))
        }
    } else {
        watching.append(textLabel("The watcher is stopped.", size: 13, weight: .medium))
        watching.append(textLabel(
            "Start watching in the sidebar to cover \(countText) in \(snapshot.repoName).",
            size: 12,
            color: Theme.inkMuted
        ))
    }
    if count > 1, snapshot.worktreeError == nil {
        let names = activityParagraph(
            snapshot.worktreeNames.joined(separator: ", "), size: 12, color: Theme.inkSubtle, lines: 2
        )
        names.toolTip = snapshot.worktreeNames.joined(separator: "\n")
        watching.append(names)
    }
    add(
        dot: snapshot.worktreeError != nil ? Theme.fail : (watcherRunning ? Theme.pass : Theme.inkSubtle),
        label: "Watching",
        content: watching
    )
    return page
}

enum ActivityFilter: Int {
    case everything, reviews, errors

    func includes(_ event: ActivityEvent) -> Bool {
        switch self {
        case .everything:
            return true
        case .reviews:
            return event.sha != nil && event.outcome != "Skipped"
        case .errors:
            return event.outcome.hasPrefix("Error") || event.outcome == "Run failed"
        }
    }
}

/// What happened, newest first, under a heading for each day.
@MainActor
func buildActivityTimeline(snapshot: ActivitySnapshot?, filter: ActivityFilter) -> NSStackView {
    let page = NSStackView()
    page.orientation = .vertical
    page.alignment = .leading
    page.spacing = 0

    func add(_ view: NSView, spacingAfter: CGFloat) {
        page.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true
        page.setCustomSpacing(spacingAfter, after: view)
    }

    guard let snapshot else {
        return page
    }
    let shown = snapshot.events.filter(filter.includes)
    if shown.isEmpty {
        let text: String
        switch filter {
        case _ where snapshot.events.isEmpty:
            text = "Nothing has been reviewed yet. Commits appear here as the watcher picks them up."
        case .errors:
            text = "No errors in what is listed here."
        default:
            text = "Everything recent was skipped."
        }
        add(textLabel(text, size: 13, color: Theme.inkMuted, wraps: true), spacingAfter: 0)
        return page
    }

    let headingFormatter = DateFormatter()
    headingFormatter.dateStyle = .full
    headingFormatter.timeStyle = .none
    headingFormatter.doesRelativeDateFormatting = true
    var day: Date?
    var section: FormSection?
    for event in shown {
        let eventDay = Calendar.current.startOfDay(for: event.date)
        if eventDay != day {
            if let section {
                page.setCustomSpacing(24, after: section)
            }
            day = eventDay
            add(textLabel(headingFormatter.string(from: event.date), size: 15, weight: .semibold), spacingAfter: 4)
            let next = FormSection()
            add(next, spacingAfter: 0)
            section = next
        }
        section?.addBlock(activityEventRow(event), top: 10, bottom: 11)
    }
    return page
}

// MARK: Command line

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

/// The Activity page as data, for agents and scripts deciding whether to carry on.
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
