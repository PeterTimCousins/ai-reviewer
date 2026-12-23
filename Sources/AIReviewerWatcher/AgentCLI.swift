import Foundation

// What an agent needs after a commit: one command that waits for the review and says what happened.

/// How long `reviews wait` waits unless told otherwise.
let defaultReviewWaitTimeout = 1_800

/// Turns what was typed (nothing, HEAD, a branch, a sha, a ledger key) into something the ledger can be searched for.
func resolveReviewQuery(_ argument: String?) throws -> String {
    if let argument {
        if argument.contains(":") {
            return argument
        }
        if argument.range(of: "^[0-9a-fA-F]{7,40}$", options: .regularExpression) != nil {
            return argument
        }
    }
    let directory = FileManager.default.currentDirectoryPath
    let name = argument ?? "HEAD"
    if let sha = try? runGit(
        repoPath: directory,
        arguments: ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(name)^{commit}"]
    ), !sha.isEmpty {
        return sha
    }
    if let argument, argument.range(of: "^[0-9a-fA-F]{4,}$", options: .regularExpression) != nil {
        return argument
    }
    throw AIReviewerError.commandFailed(
        "Cannot work out which commit '\(name)' is from \(directory). Run this inside the repository, or pass a commit sha."
    )
}

/// The review for each query, in order. A commit recorded under several worktrees gives its most telling entry.
func findReviewItems(config: AppConfig, queries: [String]) throws -> [ReviewHistoryItem] {
    let normalized = queries.map { $0.lowercased() }
    let history = try cliReviewHistory(config: config, activeCommitQueries: normalized)
    let primaryPath = primaryWorktreePath(config: config)
    return try zip(queries, normalized).map { original, query in
        let matches = history.filter {
            $0.ledgerKey.lowercased() == query ||
            $0.sha.lowercased() == query ||
            $0.sha.lowercased().hasPrefix(query)
        }
        guard var best = matches.first else {
            throw AIReviewerError.reviewNotFound(original)
        }
        guard Set(matches.map(\.sha)).count == 1 else {
            throw AIReviewerError.ambiguousReview(original)
        }
        for candidate in matches.dropFirst()
        where reviewHistoryItem(candidate, isPreferredOver: best, primaryWorktreePath: primaryPath) {
            best = candidate
        }
        return best
    }
}

private func reviewStateSignature(config: AppConfig) -> String {
    let attributes = try? FileManager.default.attributesOfItem(atPath: stateURL(config: config).path)
    let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return "\(size):\(modified)"
}

enum ReviewWaitOutcome: String {
    /// Every review reached a result. Says nothing about the verdict.
    case finished
    /// A review ended without a report, and rerunning it is the next step.
    case failed
    /// The reviewer cannot review at the moment; waiting longer will not help.
    case blocked
    /// Still waiting when the time ran out.
    case timeout

    var exitCode: Int32 {
        switch self {
        case .finished:
            return 0
        case .failed:
            return 10
        case .blocked:
            return 20
        case .timeout:
            return 30
        }
    }
}

struct ReviewWaitResult {
    var outcome: ReviewWaitOutcome
    var items: [ReviewHistoryItem]
    var waited: TimeInterval
    var snapshot: ActivitySnapshot
    var watcherRunning: Bool
    /// The failed ones, by commit.
    var failures: [String: FailureOutlook]

    /// Those whose engine is only busy for a moment, so that they still get a result by themselves.
    var heldUp: [FailureOutlook] {
        items.compactMap { failures[$0.sha] }.filter { $0.severity == .waiting }
    }
}

private func reviewIsOver(_ status: ReviewHistoryStatus) -> Bool {
    status == .completed || status == .failed || status == .skipped
}

/// Blocks until every commit has a review result, the reviewer turns out to be unable to give one, or time runs out.
/// A manual review must match its request, even if another run finished in the same second.
func waitForReviews(
    config: AppConfig,
    queries: [String],
    timeout: TimeInterval,
    command: ReviewCommand? = nil,
    progress: Bool = true
) throws -> ReviewWaitResult {
    let started = Date()
    let deadline = started.addingTimeInterval(timeout)
    var announced: [String: String] = [:]
    var found = false
    var lastSeen: [ReviewHistoryItem] = []
    var watcherSeenStopped = false

    func result(_ outcome: ReviewWaitOutcome, _ items: [ReviewHistoryItem], watching: Bool) -> ReviewWaitResult {
        ReviewWaitResult(
            outcome: outcome,
            items: items,
            waited: Date().timeIntervalSince(started),
            snapshot: buildActivitySnapshot(config: config),
            watcherRunning: watching,
            failures: Dictionary(items.compactMap { item in
                failureOutlook(of: item, config: config).map { (item.sha, $0) }
            }) { first, _ in first }
        )
    }
    /// The watcher tries it again within minutes, so the failure is not the result yet. Whoever asked for one run of its
    /// own is told how that ended.
    func isHeldUp(_ item: ReviewHistoryItem) -> Bool {
        command == nil && failureOutlook(of: item, config: config)?.severity == .waiting
    }

    while true {
        let signature = reviewStateSignature(config: config)
        let items: [ReviewHistoryItem]
        do {
            let found = try findReviewItems(config: config, queries: queries)
            items = command == nil ? found : found.map(\.lastTry)
        } catch AIReviewerError.reviewNotFound where found && command != nil {
            // Its worktree can go while it waits its turn. It was accepted, so it still gets a result, under the same key.
            items = lastSeen
        } catch AIReviewerError.reviewNotFound(let query) where found {
            throw AIReviewerError.commandFailed(
                "\(query) is no longer in a watched worktree, so it will not be reviewed. Was it amended or rebased away? Wait for the new commit instead."
            )
        }
        found = true
        lastSeen = items

        let waiting = items.filter {
            !reviewIsOver($0.status) || (command != nil && $0.requestID != command?.id) || isHeldUp($0)
        }
        if !waiting.isEmpty, let error = command?.rejection {
            throw AIReviewerError.commandFailed(error)
        }

        if progress {
            for item in waiting {
                var state = item.status.rawValue.lowercased()
                if command != nil, item.status != .running {
                    state = "review requested"
                } else if let outlook = failureOutlook(of: item, config: config) {
                    state = "held up. \(outlook.reason) Tried again \(retryTime(outlook.retryAt ?? Date(), now: .distantPast))"
                }
                if announced[item.sha] != state {
                    announced[item.sha] = state
                    fputs("waiting for \(item.shortSha) in \(item.worktreeID): \(state)\n", stderr)
                }
            }
        }

        let watching = watcherIsRunningSomewhere()
        if waiting.isEmpty {
            if items.contains(where: { $0.status == .failed }) {
                var finished = result(.failed, items, watching: watching)
                if finished.snapshot.health == .blocked {
                    finished.outcome = .blocked
                }
                return finished
            }
            return result(.finished, items, watching: watching)
        }

        // A commit nobody has started on only gets reviewed while something is watching.
        // A rerun is run by the app itself, so it does not need the watcher.
        let needsWatcher = command == nil && waiting.contains { $0.status != .running }
        if needsWatcher && !watching {
            // One more look, in case the app is only restarting.
            if watcherSeenStopped {
                return result(.blocked, items, watching: false)
            }
            watcherSeenStopped = true
            if Date() >= deadline {
                return result(.blocked, items, watching: false)
            }
            Thread.sleep(forTimeInterval: min(8, max(0, deadline.timeIntervalSinceNow)))
            continue
        }
        watcherSeenStopped = false

        if Date() >= deadline {
            return result(.timeout, items, watching: watching)
        }

        // Results land in the ledger, so wake as soon as it changes; otherwise look again every so often
        // to notice a review starting.
        let nextLook = min(deadline, Date().addingTimeInterval(20))
        while Date() < nextLook {
            Thread.sleep(forTimeInterval: min(2, max(0.1, nextLook.timeIntervalSinceNow)))
            if reviewStateSignature(config: config) != signature || command?.rejection != nil {
                break
            }
        }
    }
}

// MARK: Reporting

private func countPhrase(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
}

private func reviewRunning(_ item: ReviewHistoryItem, in result: ReviewWaitResult) -> ActivityRunningReview? {
    result.snapshot.running.first { $0.sha == item.sha }
}

private func reviewWaitSummary(_ result: ReviewWaitResult) -> (summary: String, advice: String) {
    let items = result.items
    let total = countPhrase(items.count, "review")
    switch result.outcome {
    case .finished:
        let artifacts = items.filter { $0.status == .completed }.map { reviewArtifactInfo(for: $0) }
        let findings = artifacts.reduce(0) { $0 + $1.findings.count }
        var parts: [String] = []
        for verdict in ["FAIL", "WARN", "PASS"] {
            let count = artifacts.filter { $0.verdict == verdict }.count
            if count > 0 {
                parts.append(items.count == 1 ? verdict : "\(count) \(verdict)")
            }
        }
        let unread = artifacts.filter { $0.verdict == nil }.count
        if unread > 0 {
            parts.append(items.count == 1 ? "report could not be read" : "\(unread) with no readable report")
        }
        let skipped = items.filter { $0.status == .skipped }.count
        if skipped > 0 {
            parts.append(items.count == 1 ? "skipped, not reviewed" : "\(skipped) skipped")
        }
        let summary = "\(total) finished: \(parts.joined(separator: ", "))\(findings > 0 ? ", \(countPhrase(findings, "finding"))" : "")."
        let scores = artifacts.flatMap { $0.findings.compactMap(findingScore) }
        let notes = scores.filter { $0 < ReviewScore.warn }.count
        if findings > 0 && notes == findings {
            return (
                summary,
                "Nothing scored \(ReviewScore.warn) or higher, so the verdict is not affected. The findings are minor notes: fix the ones that are real, and look for one that repeats or points at something larger."
            )
        }
        if findings > 0 {
            let minor = notes > 0
                ? " \(notes) scored below \(ReviewScore.warn): minor notes that do not affect the verdict, but check them for a pattern."
                : ""
            return (summary, "Read the findings and deal with them, highest score first. Each review names its full report.\(minor)")
        }
        if unread > 0 {
            return (summary, "The review completed but its report file is missing. Rerun it with `reviews rerun <commit> --wait`.")
        }
        return (summary, "Nothing to deal with.")
    case .failed:
        let failed = items.filter { $0.status == .failed }
        let first = failed.first.flatMap { result.failures[$0.sha] }.map { "\($0.reason) \($0.advice)" } ?? ""
        return ("\(failed.count) of \(total) failed without a report.", first)
    case .blocked:
        if !result.watcherRunning && (items.contains { !reviewIsOver($0.status) } || !result.heldUp.isEmpty) {
            return (
                "The watcher is not running, so these commits will not be reviewed.",
                "Stop waiting and tell the user. `watcher start` starts it again."
            )
        }
        return (
            result.snapshot.healthSummary,
            result.snapshot.heldUpBy?.retryAt == nil
                ? "Stop and tell the user why. Reviews will keep failing until this is fixed; `activity` has the details."
                : "Stop and tell the user why. The watcher keeps trying by itself, so do not rerun it before the cause is gone."
        )
    case .timeout:
        let heldUp = result.heldUp
        if let first = heldUp.first {
            return (
                "\(heldUp.count) of \(total) held up after \(Int(result.waited)) seconds. \(first.reason)",
                "Not a failure. The watcher tries again \(retryTime(first.retryAt ?? Date())); run the same command again to keep waiting."
            )
        }
        let waiting = items.filter { !reviewIsOver($0.status) }
        let running = waiting.filter { $0.status == .running }.count
        let state = running == waiting.count
            ? "still running"
            : (running == 0 ? "not started yet" : "\(running) running, \(waiting.count - running) not started yet")
        return (
            "\(waiting.count) of \(total) \(state) after \(Int(result.waited)) seconds.",
            "Not a failure. Run the same command again to keep waiting."
        )
    }
}

/// `reviews wait` as data: the outcome, each review in full, and whether the reviewer itself is healthy.
func reviewWaitJSONObject(_ result: ReviewWaitResult, config: AppConfig) -> [String: Any] {
    let text = reviewWaitSummary(result)
    let reviews: [[String: Any]] = result.items.map { item in
        var object = reviewItemJSONObject(config: config, item: item)
        if item.status == .running, let running = reviewRunning(item, in: result) {
            object["progress"] = [
                "startedAt": running.startedAt.map { $0.ISO8601Format() as Any } ?? NSNull(),
                "agentsStarted": running.agentsStarted,
                "agentsFinished": running.agentsFinished
            ] as [String: Any]
        } else {
            object["progress"] = NSNull()
        }
        return object
    }
    return [
        "outcome": result.outcome.rawValue,
        "exitCode": Int(result.outcome.exitCode),
        "summary": text.summary,
        "advice": text.advice,
        "waitedSeconds": Int(result.waited),
        "reviews": reviews,
        "reviewer": [
            "health": result.snapshot.health.rawValue,
            "summary": result.snapshot.healthSummary,
            "watcherRunning": result.watcherRunning,
            "willReviewNewCommits": result.watcherRunning && result.snapshot.health != .blocked,
            "heldUpBy": holdUpJSONObject(result.snapshot, watcherRunning: result.watcherRunning)
        ] as [String: Any]
    ]
}

/// `reviews wait` for reading: the outcome first, then each review with its findings.
func reviewWaitText(_ result: ReviewWaitResult, config: AppConfig) -> String {
    let text = reviewWaitSummary(result)
    var lines = [
        "\(result.outcome.rawValue): \(text.summary)",
        "next: \(text.advice)"
    ]
    for item in result.items {
        let metadata = enrichedReviewMetadata(config: config, item: item)
        var state = item.status.rawValue.lowercased()
        let artifact = item.status == .completed ? reviewArtifactInfo(for: item) : nil
        if let artifact {
            if let verdict = artifact.verdict {
                state += " \(verdict), \(countPhrase(artifact.findings.count, "finding"))"
            } else {
                state += ", report could not be read"
            }
        }
        lines.append("")
        lines.append("\(item.shortSha) \(state) in \(item.worktreeID): \(metadata.subject)")
        switch item.status {
        case .completed:
            if let path = artifact?.path {
                lines.append("  report: \(path)")
            }
            lines.append(contentsOf: (artifact?.findings ?? []).map { "  \($0)" })
            if let run = item.laterRun {
                lines.append("  reviewed again: \(run.status.rawValue.lowercased()), so this is the review from before")
            }
        case .failed:
            let message = item.detail.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? item.detail
            lines.append("  error: \(message)")
            lines.append(contentsOf: (result.failures[item.sha].map { failureLines($0, sha: item.sha) } ?? []).map { "  \($0)" })
        case .skipped:
            lines.append("  reason: \(item.detail)")
        case .running:
            if let running = reviewRunning(item, in: result) {
                var parts: [String] = []
                if running.agentsStarted > 0 {
                    parts.append("\(running.agentsFinished) of \(running.agentsStarted) agents finished")
                }
                if let startedAt = running.startedAt {
                    parts.append("started \(startedAt.ISO8601Format())")
                }
                if !parts.isEmpty {
                    lines.append("  progress: \(parts.joined(separator: ", "))")
                }
            }
        case .queued, .pending:
            lines.append("  waiting to start")
        }
    }
    if result.outcome != .finished {
        lines.append("")
        lines.append("reviewer: \(result.snapshot.health.rawValue), watcher \(result.watcherRunning ? "running" : "stopped"). \(result.snapshot.healthSummary)")
    }
    return lines.joined(separator: "\n")
}
