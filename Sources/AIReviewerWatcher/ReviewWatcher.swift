import Foundation

// MARK: Pausing an engine

/// When a plan's limit is reached or its sign-in is missing, every review fails the same way. Rather than
/// failing one commit after another, new reviews wait and one is tried again every few minutes.
final class EnginePauses: @unchecked Sendable {
    static let shared = EnginePauses()

    struct Pause: Sendable {
        let until: Date
        let reason: String
    }

    private let lock = NSLock()
    private var pauses: [AIProvider: Pause] = [:]
    private var fixes: [AIProvider: Date] = [:]

    /// The pause that holds reviews up, if any engine they need is paused. The one that ends last counts.
    func current(_ engines: Set<AIProvider>, now: Date = Date()) -> Pause? {
        lock.lock()
        defer { lock.unlock() }
        return engines.compactMap { pauses[$0] }.filter { $0.until > now }.max { $0.until < $1.until }
    }

    fileprivate func noteFailure(_ provider: AIProvider, _ failure: ReviewFailureRecord, retryAfterSeconds: Int) {
        let reason: String
        switch diagnoseReviewerError(failure.error, sha: "").kind {
        case "usage-limit": reason = "usage limit reached"
        case "overloaded": reason = "too busy at the moment"
        case "sign-in": reason = "not signed in"
        case "keychain-locked": reason = "the login keychain is locked"
        case "engine-missing": reason = "not installed"
        case "xcode-license": reason = "the Xcode license needs accepting"
        default: return
        }
        lock.lock()
        pauses[provider] = Pause(
            until: Date().addingTimeInterval(min(TimeInterval(max(1, retryAfterSeconds)), engineWait(after: failure))),
            reason: "\(providerDisplayName(provider)): \(reason)"
        )
        lock.unlock()
    }

    /// Somebody signed in or changed a key: what waited for that is tried again at once.
    func noteFixed(_ provider: AIProvider) {
        lock.lock()
        pauses[provider] = nil
        fixes[provider] = Date()
        lock.unlock()
    }

    func wasFixed(_ provider: AIProvider, since failure: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return fixes[provider].map { $0 > failure } ?? false
    }

    func clear(_ provider: AIProvider? = nil) {
        lock.lock()
        if let provider {
            pauses[provider] = nil
        } else {
            pauses = [:]
        }
        lock.unlock()
    }
}

// MARK: One commit

/// Reviews one commit and records the result. Returns the report, or nil when there was nothing to do.
/// `base` is the repository's own config, used when the commit's worktree has been removed since.
func reviewCommit(
    config requested: AppConfig, commit: String, manual: ManualReviewRequest? = nil, base: AppConfig? = nil
) throws -> URL? {
    func worktreeIsGone() -> Bool {
        !FileManager.default.fileExists(atPath: repoURL(config: requested).path)
    }
    let replaced = base != nil && worktreeIsGone()
    let config = configToRead(requested, base: base)
    try validatePaths(config: config)
    defer {
        scheduleReviewCacheCleanup(config: config)
    }

    // Everything about the worktree is read now, because it may be removed while the review runs.
    let repoPath = repoURL(config: config).path
    let worktreeID = reportWorktreeID(config: config)
    let worktreePath = standardizedWorktreePath(repoPath)
    let worktreeBranch = reportWorktreeBranch(config: config)
    let reportsDirectory = copiedReportsURL(config: config)
    let resolvedCommit = try runGit(repoPath: repoPath, arguments: ["rev-parse", "--verify", "\(commit)^{commit}"])
    let shortCommit = try runGit(repoPath: repoPath, arguments: ["rev-parse", "--short", resolvedCommit])
    // Whoever asked for it looks for the result where they asked, also when that worktree is gone by now.
    let ledgerKey = manual?.ledgerKey ?? reviewLedgerKey(config: config, commit: resolvedCommit)
    let commitLock = FileLock(url: reviewCommitLockURL(commit: resolvedCommit))
    // Looking at what is running touches this lock for an instant, so one refusal does not mean it is taken.
    var attemptsLeft = 5
    while try !commitLock.tryLock() {
        attemptsLeft -= 1
        guard attemptsLeft > 0 else {
            throw AIReviewerError.reviewAlreadyRunning(shortCommit)
        }
        usleep(40_000)
    }

    let known = try ledgerIndexes(config: config)
    if manual == nil, let reviewed = known.reviewedByCommit[resolvedCommit] {
        print("alreadyReviewed: \(shortCommit)")
        print("copiedReport: \(reviewed.copiedReportPath)")
        return nil
    }

    // A commit has one result, whichever worktree it was found in, so a new report replaces them all. A try that ends
    // without one leaves the last report and what it found where they are.
    func record(isReviewed: Bool = false, _ update: (inout ReviewState) -> Void) throws {
        try mutateState(config: config) { state in
            recordSeenHead(&state, config: config, head: resolvedCommit)
            removeReviewLedgerEntries(&state, commit: resolvedCommit, keepingReviews: !isReviewed)
            update(&state)
        }
    }
    func recordSkip(_ reason: String) throws {
        try record { state in
            state.skipped = state.skipped ?? [:]
            state.skipped?[ledgerKey] = ReviewSkipRecord(
                sha: resolvedCommit, shortSha: shortCommit,
                worktreeID: worktreeID, worktreePath: worktreePath, worktreeBranch: worktreeBranch,
                skippedAt: isoNow(), reason: reason, requestID: manual?.command?.id
            )
        }
        print("skippedReview: \(shortCommit) \(reason)")
    }

    // Somebody who asks for this one gets it, also when the first try failed.
    if try manual == nil && known.failedByCommit[resolvedCommit] == nil && asksToSkipReview(runGit(repoPath: repoPath, arguments: ["log", "-1", "--format=%B", resolvedCommit])) {
        try recordSkip("commit message bypass marker")
        return nil
    }
    if manual == nil, replaced, branchHolds(resolvedCommit, repoPath: repoPath) == false {
        try recordSkip(abandonedCommitReason)
        return nil
    }

    var bundleURL: URL?
    var reviewURL: URL?
    var execution: [String: AgentExecution]?
    var provider = config.resolvedAIProvider

    do {
        return try ReviewExecutionCoordinator.shared.withSlot(limit: config.commitReviewConcurrency) {
            var prepared = try manual?.prepared ?? ReviewOverrides().prepare(config)
            prepared.config = configForWorktree(prepared.config, path: repoPath)
            provider = prepared.config.resolvedAIProvider
            // Preparing the commit clears its folder, which can hold the only copy of the report from before.
            if let earlier = known.reviewedByCommit[resolvedCommit],
               readTextFileIfPresent(path: earlier.copiedReportPath).map(isWholeReport) != true,
               readTextFileIfPresent(path: earlier.localReviewPath).map(isWholeReport) == true {
                let copy = try copyReportBack(
                    URL(fileURLWithPath: earlier.localReviewPath), to: reportsDirectory, name: "\(worktreeID)-\(shortCommit)"
                )
                try mutateState(config: config) { state in
                    for (key, record) in state.reviewed where record.sha == resolvedCommit {
                        state.reviewed[key] = state.reviewed[key]?.with(report: copy.path)
                    }
                }
            }
            let materialized = try materializeCommit(config: config, profile: prepared.profile, commit: resolvedCommit)
            bundleURL = materialized
            let localReview = try runReviewProfile(
                config: prepared.config, bundleURL: materialized, profile: prepared.profile,
                settings: prepared.settings, reuseFinishedAgents: manual == nil
            ) { execution = $0 }
            reviewURL = localReview

            let report = try copyReportBack(localReview, to: reportsDirectory, name: "\(worktreeID)-\(shortCommit)")
            try record(isReviewed: true) { state in
                state.lastBundlePath = materialized.path
                state.lastReviewPath = localReview.path
                state.reviewed[ledgerKey] = ReviewRecord(
                    sha: resolvedCommit, shortSha: shortCommit,
                    worktreeID: worktreeID, worktreePath: worktreePath, worktreeBranch: worktreeBranch,
                    reviewedAt: isoNow(), bundlePath: materialized.path, localReviewPath: localReview.path,
                    copiedReportPath: report.path, requestID: manual?.command?.id, execution: execution
                )
            }
            // Only now that the result is safe. Until then a retry must not have to ask again.
            FinishedAgents(config: config, bundleURL: materialized).clear(config: config)
            for engine in Set((execution ?? [:]).values.map(\.provider)) {
                EnginePauses.shared.clear(engine)
            }
            print("reviewed: \(shortCommit)")
            return report
        }
    } catch AIReviewerError.permanentReviewSkip(let reason) {
        try recordSkip(reason)
        return nil
    } catch AIReviewerError.interrupted {
        // The reviewer is quitting. With nothing recorded, the next start picks this commit up again.
        throw AIReviewerError.interrupted
    } catch {
        if !replaced, let base, worktreeIsGone() {
            commitLock.unlock()
            return try reviewCommit(config: base, commit: resolvedCommit, manual: manual, base: base)
        }
        let message = "\(error)"
        if case AIReviewerError.engineFailed(let engine?, _) = error {
            provider = engine
        }
        let failure = ReviewFailureRecord(
            sha: resolvedCommit, shortSha: shortCommit,
            worktreeID: worktreeID, worktreePath: worktreePath, worktreeBranch: worktreeBranch,
            failedAt: isoNow(), error: message, bundlePath: bundleURL?.path, localReviewPath: reviewURL?.path,
            requestID: manual?.command?.id, execution: execution, engine: provider,
            attempts: manual == nil
                ? nextAttempt(after: known.failedByCommit[resolvedCommit], engineLastWorked: known.lastSuccess(of:)) : 1,
            // Read again, because other reviews can have ended while this one ran.
            busySince: busySince(provider, error: message, index: (try? ledgerIndexes(config: config)) ?? known)
        )
        EnginePauses.shared.noteFailure(provider, failure, retryAfterSeconds: config.failedReviewRetrySeconds)
        try record { state in
            state.failed[ledgerKey] = failure
        }
        throw error
    }
}

/// Reviews a commit because somebody asked. `project` is the repository's own config, for when the worktree it was asked
/// for in is gone by the time its turn comes.
func reviewAsAsked(_ request: ManualReviewRequest, project: AppConfig) throws -> URL? {
    try reviewCommit(
        config: configForWorktree(request.prepared?.config ?? project, path: request.worktreePath),
        commit: request.sha, manual: request, base: project
    )
}

/// The same commit is in every worktree, so when its own is gone or Git cannot read it, another one will do.
private func configToRead(_ requested: AppConfig, base: AppConfig?) -> AppConfig {
    let isThere = FileManager.default.fileExists(atPath: repoURL(config: requested).path)
    let config = isThere ? requested : base ?? requested
    guard hasDamagedHead(worktreePath: repoURL(config: config).path), let targets = try? configuredWorktreeTargets(config: config) else {
        return config
    }
    return configForWorktree(config, path: readableRepoPath(config: config, targets: targets))
}

/// Whether a review that is asked for in Terminal can be done, and with which settings. What it is kept under stays as it
/// is, wherever it was reviewed last and will be now.
func acceptReview(_ command: ReviewCommand, config: AppConfig) throws -> (item: ReviewHistoryItem, prepared: PreparedReview) {
    guard let item = try findReviewItems(config: config, queries: [command.ledgerKey]).first,
          item.ledgerKey == command.ledgerKey else {
        throw AIReviewerError.reviewNotFound(command.ledgerKey)
    }
    guard item.status != .running, item.status != .queued else {
        throw AIReviewerError.reviewAlreadyRunning(item.sha)
    }
    let target = configToRead(configForWorktree(config, path: item.worktreePath), base: config)
    try validatePaths(config: target)
    _ = try runGit(
        repoPath: repoURL(config: target).path, arguments: ["rev-parse", "--verify", "--end-of-options", "\(item.sha)^{commit}"]
    )
    return (item, try command.overrides.prepare(target))
}

/// `review-again <config> <commit>`: what the app does with a request from Terminal, for the checks to run without it.
func runReviewAgain(configPath: String, commit: String) -> Never {
    do {
        let config = try loadConfig(path: configPath)
        guard let found = try findReviewItems(config: config, queries: [commit]).first else {
            throw AIReviewerError.reviewNotFound(commit)
        }
        let command = ReviewCommand(id: UUID(), ledgerKey: found.ledgerKey, overrides: ReviewOverrides())
        let (item, prepared) = try acceptReview(command, config: config)
        _ = try reviewAsAsked(ManualReviewRequest(
            sha: item.sha, shortSha: item.shortSha, worktreePath: item.worktreePath, ledgerKey: item.ledgerKey,
            config: config, command: command, prepared: prepared
        ), project: config)
        exit(0)
    } catch {
        fputs("\(error)\n", stderr)
        exit(1)
    }
}

private func copyReportBack(_ reviewURL: URL, to directory: URL, name: String) throws -> URL {
    let reportURL = directory.appendingPathComponent("\(name)-\(timestampForFilename()).md")
    try writeData(try Data(contentsOf: reviewURL), to: reportURL)
    print("copiedReport: \(reportURL.path)")
    return reportURL
}

// MARK: One pass

private final class PassResults: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [URL] = []
    private var firstError: Error?

    func add(_ result: Result<URL?, Error>) {
        lock.lock()
        defer { lock.unlock() }
        switch result {
        case .success(let report):
            reports += report.map { [$0] } ?? []
        case .failure(AIReviewerError.reviewAlreadyRunning):
            // Another process is reviewing it.
            break
        case .failure(let error):
            firstError = firstError ?? error
        }
    }

    func finish() throws -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        if let firstError {
            throw firstError
        }
        return reports
    }
}

/// Reviews everything that is waiting and returns the new reports. One failure does not stop the others.
func reviewPendingNow(config: AppConfig) throws -> [URL] {
    try validatePaths(config: config)
    let tasks = try pendingReviews(config: config, targets: configuredWorktreeTargets(config: config)).tasks
    let results = PassResults()
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = config.commitReviewConcurrency
    for task in tasks {
        queue.addOperation {
            guard EnginePauses.shared.current(config.enginesInUse()) == nil else {
                return
            }
            results.add(Result { try reviewCommit(config: task.config, commit: task.commit, base: config) })
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    return try results.finish()
}

// MARK: Watching

/// Everything the window, the menu bar and the log show about the watcher. The menu bar icon is drawn from
/// `reviewing`, `isRunning` and `health`, never from the wording of `status`.
struct WatcherUpdate: Sendable, Equatable {
    var status: String
    var isRunning: Bool
    /// Commits being reviewed right now.
    var reviewing: [String] = []
    /// Commits it will review next, in order.
    var waiting: [String] = []
    var lastReview: String?
    /// What went wrong in the latest check, if it failed.
    var lastError: String?
    /// The same verdict the `activity` command gives.
    var health = ActivityHealth.ok
    var healthSummary = ""
}

/// Checks the watched worktrees every few seconds and reviews what is new, what is owed from before a restart,
/// and what failed and is due again. Checking carries on while reviews run, so a long one holds nothing up.
final class ReviewWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ai-reviewer.watcher", qos: .utility)
    private var onUpdate: (@Sendable (WatcherUpdate) -> Void)?
    private var timer: DispatchSourceTimer?
    private var configURL = defaultAppConfigURL()
    private var config: AppConfig?
    private var configStamp = ""
    private var isRunning = false

    private var waiting: [PendingReviewTask] = []
    private var inFlight: Set<String> = []
    private var worktreeProblem: String?
    /// Commits to leave alone for a moment: another process has them, or their failure could not be recorded.
    private var heldUntil: [String: Date] = [:]
    /// What the last full check looked at. While none of it has changed there is nothing to do.
    private var lastLook: String?
    private var failedChecks = 0
    private var hasStarted = false
    private let checkedLock = NSLock()
    private var checkedAt: Date?
    private var problem: String?

    /// When it was last known what still needs a review.
    var lastChecked: Date? {
        checkedLock.withLock { checkedAt }
    }

    /// Why nothing new can be found to review, while that is so.
    var checkProblem: String? {
        checkedLock.withLock { problem }
    }

    private func checked(_ problem: String? = nil) {
        failedChecks = 0
        checkedLock.withLock {
            self.problem = problem
            checkedAt = problem == nil ? Date() : checkedAt
        }
    }
    private var lookAgainAt = Date.distantPast

    private var watching = "Watching"
    private var lastReview: String?
    private var lastUpdate: WatcherUpdate?
    private var lastLogged: String?
    private var lastLoggedIdleStatus: String?

    func start(configURL: URL, onUpdate: @escaping @Sendable (WatcherUpdate) -> Void) {
        queue.async { [self] in
            self.configURL = configURL
            self.onUpdate = onUpdate
            timer?.cancel()
            timer = nil
            isRunning = true
            config = nil
            configStamp = ""
            lastLook = nil
            waiting = []
            heldUntil = [:]
            lastReview = nil
            failedChecks = 0
            hasStarted = false
            checkedLock.withLock { problem = nil }
            lastUpdate = nil
            lastLogged = nil
            lastLoggedIdleStatus = nil
            EnginePauses.shared.clear()
            send("Starting watcher...")

            do {
                let config = try currentConfig()
                scheduleReviewCacheCleanup(config: config)
                // From here on whatever goes wrong is tried again, so a ledger that is repaired or a disk that comes back
                // is enough.
                check()
                let interval = max(1, config.pollIntervalSeconds)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval), leeway: .seconds(1))
                timer.setEventHandler { [weak self] in
                    self?.check()
                }
                self.timer = timer
                timer.resume()
            } catch {
                isRunning = false
                checked("\(error)")
                send("Watcher failed to start", error: "\(error)")
            }
        }
    }

    func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            waiting = []
            checkedLock.withLock { problem = nil }
            if isRunning {
                isRunning = false
                send(inFlight.isEmpty ? "Watcher stopped" : "Watcher stopped after current review finishes")
            }
            completion?()
        }
    }

    /// Something changed that the files on disk may not show yet, such as a rerun that has just finished.
    func checkNow() {
        queue.async { [self] in
            lastLook = nil
            check()
        }
    }

    private func currentConfig() throws -> AppConfig {
        let stamp = fileStamp(configURL)
        if let config, stamp == configStamp {
            return config
        }
        let loaded = try loadConfig(path: configURL.path)
        if config != nil {
            // New settings may well be the fix for whatever paused the engine.
            EnginePauses.shared.clear()
        }
        config = loaded
        configStamp = fileStamp(configURL)
        return loaded
    }

    private func check() {
        guard isRunning else {
            return
        }
        do {
            let config = try currentConfig()
            let targets = try configuredWorktreeTargets(config: config)
            let look = ([configStamp, fileStamp(stateURL(config: config)), fileStamp(activityDismissalURL())]
                + targets.map { "\($0.path) \($0.head)" }).joined(separator: "\n")
            let now = Date()
            guard look != lastLook || now >= lookAgainAt else {
                checked()
                return
            }

            if !hasStarted || fileStamp(stateURL(config: config)) == "missing" {
                // Also when somebody took the ledger away: a fresh start, not a reason to review all there is.
                try setBaselineOnFirstRun(config: config, targets: targets)
            }
            let pending = try pendingReviews(config: config, targets: targets, now: now)
            hasStarted = true
            checked()
            worktreeProblem = pending.problem
            heldUntil = heldUntil.filter { $0.value > now }
            waiting = pending.tasks.filter { !inFlight.contains($0.commit) && heldUntil[$0.commit] == nil }
            // Once an hour regardless, so old errors drop off by themselves. A worktree that Git cannot read may be
            // repaired without anything here changing, so that is looked at again soon.
            let regardless = now.addingTimeInterval(pending.problem == nil ? 3600 : 10)
            lookAgainAt = ([pending.nextRetry, heldUntil.values.min()].compactMap { $0 } + [regardless]).min()!
            lastLook = look
            if let target = targets.first {
                watching = config.shouldWatchAllWorktrees
                    ? "Watching \(targets.count) worktree\(targets.count == 1 ? "" : "s")" : "Watching \(target.displayName)"
            }
            startWaiting(config: config)
            sendProgress()
        } catch {
            lastLook = nil
            failedChecks += 1
            if failedChecks > 1 {
                // Once can be a file that was just being replaced.
                checkedLock.withLock { problem = "\(error)" }
            }
            send("Watcher poll failed", error: "\(error)")
        }
    }

    private func startWaiting(config: AppConfig) {
        if let pause = EnginePauses.shared.current(config.enginesInUse()) {
            if !waiting.isEmpty {
                lookAgainAt = min(lookAgainAt, pause.until)
            }
            return
        }
        while inFlight.count < config.commitReviewConcurrency, !waiting.isEmpty {
            let task = waiting.removeFirst()
            inFlight.insert(task.commit)
            DispatchQueue.global(qos: .utility).async { [self] in
                let started = isoNow()
                let result = Result { try reviewCommit(config: task.config, commit: task.commit, base: config) }
                queue.async { [self] in
                    finished(task, result, started: started)
                }
            }
        }
    }

    private func finished(_ task: PendingReviewTask, _ result: Result<URL?, Error>, started: String) {
        inFlight.remove(task.commit)
        switch result {
        case .success(let report):
            if let report {
                lastReview = report.path
                if isRunning {
                    send("Review completed")
                }
            }
        case .failure(AIReviewerError.reviewAlreadyRunning):
            heldUntil[task.commit] = Date().addingTimeInterval(30)
        case .failure(AIReviewerError.interrupted):
            return
        case .failure(let error):
            // A recorded failure has its own retry time. One that could not be recorded must not be tried in a loop.
            // An older failure of the same commit does not count: it is already due, so it would start again at once.
            if ((try? ledgerIndexes(config: task.config))?.failedByCommit[task.commit]?.failedAt ?? "") < started {
                heldUntil[task.commit] = Date().addingTimeInterval(60)
            }
            if isRunning {
                send("Review failed", error: "\(error)")
            }
        }
        guard isRunning else {
            if inFlight.isEmpty {
                send("Watcher stopped")
            }
            return
        }
        lastLook = nil
        check()
    }

    private func sendProgress() {
        if !inFlight.isEmpty {
            let count = inFlight.count
            send("Reviewing \(count) commit\(count == 1 ? "" : "s")" + (waiting.isEmpty ? "" : ", \(waiting.count) waiting"))
        } else if !waiting.isEmpty, let config, let pause = EnginePauses.shared.current(config.enginesInUse()) {
            let time = pause.until.formatted(date: .omitted, time: .shortened)
            send("Paused. \(pause.reason). \(waiting.count) waiting, next try at \(time)")
        } else {
            send(watching)
        }
    }

    private func send(_ status: String, error: String? = nil) {
        var update = WatcherUpdate(
            status: status, isRunning: isRunning, reviewing: inFlight.sorted(), waiting: waiting.map(\.commit),
            lastReview: lastReview, lastError: error ?? worktreeProblem
        )
        appendLog(update)
        if let config {
            let activity = buildActivitySnapshot(config: config)
            update.health = activity.health
            update.healthSummary = activity.healthSummary
            if let checkProblem, update.health != .blocked {
                update.health = .blocked
                update.healthSummary = "New commits cannot be looked for. \(checkProblem)"
            } else if let worktreeProblem, update.health == .ok {
                update.health = .attention
                update.healthSummary = worktreeProblem
            }
        }
        if update != lastUpdate {
            lastUpdate = update
            onUpdate?(update)
        }
    }

    /// The log records each change once. "Watching" after every review is not news, unless the number changed.
    private func appendLog(_ update: WatcherUpdate) {
        let fields = [
            "status=\(update.status)",
            "running=\(update.isRunning)",
            "head=\(update.reviewing.first ?? "")",
            "review=\(update.lastReview ?? "")",
            "error=\(update.lastError ?? "")"
        ].joined(separator: " ")
        let idle = update.status == watching && update.lastError == nil
        guard fields != lastLogged, !(idle && lastLoggedIdleStatus == update.status) else {
            return
        }
        lastLogged = fields
        // After a failed check, "Watching" is news again: it says the watcher has recovered.
        lastLoggedIdleStatus = idle ? update.status : (update.status == "Watcher poll failed" ? nil : lastLoggedIdleStatus)

        let logURL = watcherLogURL()
        do {
            try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            try trimWatcherLogIfNeeded(url: logURL)
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(isoNow()) \(fields)\n".utf8))
        } catch {
            fputs("watcher log warning: \(error)\n", stderr)
        }
    }
}

/// Calls `end` when macOS or a terminal asks the process to stop. Keep what it returns for as long as it should work.
func onTerminationSignal(_ end: @escaping @Sendable () -> Void) -> [DispatchSourceSignal] {
    [SIGTERM, SIGINT, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler(handler: end)
        source.resume()
        return source
    }
}

@MainActor
func watch(config: AppConfig, configURL: URL) throws -> Never {
    try validate(config: config)
    let lock = FileLock(url: watcherLockURL())
    guard try lock.tryLock() else {
        throw AIReviewerError.commandFailed("AI Reviewer watcher is already running.")
    }
    setlinebuf(stdout)
    let signals = onTerminationSignal {
        EngineProcesses.shared.stopAll()
        exit(0)
    }
    let watcher = ReviewWatcher()
    watcher.start(configURL: configURL) { update in
        print("watcher: \(update.status)\(update.lastError.map { " (\($0))" } ?? "")")
        if !update.isRunning {
            exit(1)
        }
    }
    withExtendedLifetime((lock, signals, watcher)) {
        dispatchMain()
    }
}
