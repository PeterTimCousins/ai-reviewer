import Foundation

// `reviews`: listing, showing, waiting for and asking for reviews.

func ledgerWorktreeID(ledgerKey: String, storedID: String?, defaultWorktreeID: String) -> String {
    if let storedID, !storedID.isEmpty {
        return storedID
    }
    if let separator = ledgerKey.firstIndex(of: ":") {
        return String(ledgerKey[..<separator])
    }
    return defaultWorktreeID
}

func activeCLIReviewLockDetails(config: AppConfig, commits: Set<String>) -> [String: String] {
    let directory = reviewCommitLockURL(commit: "placeholder").deletingLastPathComponent()
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
    guard let urls = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles]
    ) else {
        return [:]
    }
    let cutoff = Date().addingTimeInterval(-max(86_400, Double(config.runTimeoutSeconds) * 2))
    let candidates = urls.compactMap { url -> String? in
        let commit = url.deletingPathExtension().lastPathComponent
        guard commits.contains(commit),
              let values = try? url.resourceValues(forKeys: keys),
              values.isRegularFile == true,
              (values.contentModificationDate ?? .distantPast) >= cutoff else {
            return nil
        }
        return commit
    }
    return activeReviewLockDetails(for: candidates)
}

func cliReviewHistory(config: AppConfig, activeCommitQueries: [String] = []) throws -> [ReviewHistoryItem] {
    let state = try loadState(config: config)
    let recentItems = try loadReviewHistory(config: config, runningCommits: [], queuedCommits: [], state: state)
    let byCommit = ReviewLedgerIndexes(state: state)
    let defaultWorktreeID = reportWorktreeID(config: config)
    let ledgerShas = Set(
        state.reviewed.values.map(\.sha) +
        state.failed.values.map(\.sha) +
        (state.skipped?.values.map(\.sha) ?? []) +
        recentItems.map(\.sha)
    )
    var activeCandidates = Set(recentItems.map(\.sha))
    for query in activeCommitQueries {
        activeCandidates.formUnion(ledgerShas.filter {
            $0.lowercased() == query || $0.lowercased().hasPrefix(query) || query.hasSuffix(":" + $0.lowercased())
        })
    }
    let activeLocks = activeCLIReviewLockDetails(config: config, commits: activeCandidates)
    var itemsByLedgerKey: [String: ReviewHistoryItem] = [:]

    // Every commit is in the list once.
    let recentByCommit = Dictionary(recentItems.map { ($0.sha, $0) }) { first, _ in first }

    func add(
        _ key: String, _ sha: String, _ shortSha: String, worktree: (id: String?, path: String?, branch: String?),
        at timestamp: String, _ status: ReviewHistoryStatus, _ detail: String, requestID: UUID?, fill: (inout ReviewHistoryItem) -> Void
    ) {
        let recent = recentByCommit[sha]
        var item = ReviewHistoryItem(
            sha: sha, shortSha: shortSha,
            worktreeID: ledgerWorktreeID(ledgerKey: key, storedID: worktree.id, defaultWorktreeID: defaultWorktreeID),
            worktreePath: worktree.path ?? recent?.worktreePath ?? repoURL(config: config).path,
            worktreeBranch: worktree.branch ?? recent?.worktreeBranch, ledgerKey: key,
            date: recent?.date ?? timestamp, subject: recent?.subject ?? "Commit \(shortSha)",
            status: status, detail: detail, requestID: requestID
        )
        if let running = activeLocks[sha] {
            item.status = .running
            item.detail = running
        } else {
            item.laterRun = byCommit.laterRun(of: sha)
            fill(&item)
        }
        itemsByLedgerKey[key] = item
    }

    // A commit that has a report is listed with that, and with what came of trying again.
    for (key, skipped) in state.skipped ?? [:] where byCommit.reviewedByCommit[skipped.sha] == nil {
        add(
            key, skipped.sha, skipped.shortSha, worktree: (skipped.worktreeID, skipped.worktreePath, skipped.worktreeBranch),
            at: skipped.skippedAt, .skipped, skipped.reason, requestID: skipped.requestID
        ) { _ in }
    }
    for (key, failure) in state.failed where byCommit.reviewedByCommit[failure.sha] == nil {
        add(
            key, failure.sha, failure.shortSha, worktree: (failure.worktreeID, failure.worktreePath, failure.worktreeBranch),
            at: failure.failedAt, .failed, failure.error, requestID: failure.requestID
        ) {
            $0.reviewPath = failure.localReviewPath
            $0.localReviewPath = failure.localReviewPath
            $0.bundlePath = failure.bundlePath
            $0.logPath = logPathForReviewPath(failure.localReviewPath)
            $0.execution = failure.execution
        }
    }
    for (key, reviewed) in state.reviewed {
        add(
            key, reviewed.sha, reviewed.shortSha, worktree: (reviewed.worktreeID, reviewed.worktreePath, reviewed.worktreeBranch),
            at: reviewed.reviewedAt, .completed, "Review completed.", requestID: reviewed.requestID
        ) {
            $0.reviewPath = reviewed.copiedReportPath
            $0.localReviewPath = reviewed.localReviewPath
            $0.bundlePath = reviewed.bundlePath
            $0.execution = reviewed.execution
        }
    }

    for recent in recentItems {
        let matchingLedgerKey = itemsByLedgerKey[recent.ledgerKey] != nil
            ? recent.ledgerKey
            : itemsByLedgerKey.first(where: {
                $0.value.sha == recent.sha && $0.value.worktreeID == recent.worktreeID
            })?.key
        if recent.status == .running || recent.status == .queued {
            itemsByLedgerKey[matchingLedgerKey ?? recent.ledgerKey] = recent
        } else if matchingLedgerKey == nil {
            itemsByLedgerKey[recent.ledgerKey] = recent
        }
    }

    // Only the keys are moved around: there are many reviews and each is a large record.
    return itemsByLedgerKey.map { (date: $0.value.date, key: $0.value.ledgerKey, place: $0.key) }
        .sorted { $0.date != $1.date ? $0.date > $1.date : $0.key < $1.key }
        .compactMap { itemsByLedgerKey[$0.place] }
}

func enrichedReviewMetadata(config: AppConfig, item: ReviewHistoryItem) -> (date: String, subject: String) {
    guard item.subject == "Commit \(item.shortSha)" else {
        return (item.date, item.subject)
    }
    var paths = [item.worktreePath]
    if let configured = try? configuredWorktreeConfigs(config: config) {
        paths.append(contentsOf: configured.map { repoURL(config: $0).path })
    }
    for path in Array(Set(paths)) {
        guard let output = try? runGit(
            repoPath: path,
            arguments: ["show", "-s", "--format=%cI%x1f%s", item.sha]
        ) else {
            continue
        }
        let parts = output.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2 {
            return (parts[0], parts[1])
        }
    }
    return (item.date, item.subject)
}

struct ReviewArtifactInfo {
    let text: String?
    let path: String?
    let source: String?
    let verdict: String?
    let findings: [String]
}

func reviewArtifactInfo(for item: ReviewHistoryItem) -> ReviewArtifactInfo {
    var candidates = item.reportPaths.enumerated().map { (path: $1, source: $0 == 0 ? "copied" : "cached") }
    if candidates.isEmpty, let path = item.reviewPath {
        candidates.append((path, path == item.localReviewPath ? "cached" : "copied"))
    }
    if let localPath = item.localReviewPath, !candidates.contains(where: { $0.path == localPath }) {
        candidates.append((localPath, "cached"))
    }
    if let bundlePath = item.bundlePath,
       let bundleReview = resolveBundleReviewURL(bundleURL: URL(fileURLWithPath: bundlePath, isDirectory: true))?.path,
       !candidates.contains(where: { $0.path == bundleReview }) {
        candidates.append((bundleReview, "cached"))
    }
    var selectedArtifact: (text: String, path: String, source: String)?
    for candidate in candidates {
        if let text = readTextFileIfPresent(path: candidate.path), isWholeReport(text) {
            selectedArtifact = (text, candidate.path, candidate.source)
            break
        }
    }
    guard let selectedArtifact else {
        return ReviewArtifactInfo(text: nil, path: item.reviewPath, source: nil, verdict: nil, findings: [])
    }
    let text = selectedArtifact.text
    let lines = text.components(separatedBy: .newlines)
    let verdict = lines.first { $0.hasPrefix("VERDICT:") }
        .map { String($0.dropFirst("VERDICT:".count)).trimmingCharacters(in: .whitespaces) }
    let findings = lines.filter {
        $0.range(of: #"^\[[0-9]+\|"#, options: .regularExpression) != nil
    }
    return ReviewArtifactInfo(
        text: text,
        path: selectedArtifact.path,
        source: selectedArtifact.source,
        verdict: verdict,
        findings: findings
    )
}

func reviewItemJSONObject(config: AppConfig, item: ReviewHistoryItem) -> [String: Any] {
    let metadata = enrichedReviewMetadata(config: config, item: item)
    let artifact = reviewArtifactInfo(for: item)
    let expectedBundleURL = bundlesURL(config: config)
        .appendingPathComponent("\(item.worktreeID)-\(item.sha)", isDirectory: true)
    let bundlePath = item.bundlePath
        ?? (FileManager.default.fileExists(atPath: expectedBundleURL.path) ? expectedBundleURL.path : nil)
    let logPath = item.logPath
        ?? bundlePath.flatMap {
            resolveBundleReviewLogURL(bundleURL: URL(fileURLWithPath: $0, isDirectory: true))?.path
        }
    return [
        "sha": item.sha,
        "shortSha": item.shortSha,
        "ledgerKey": item.ledgerKey,
        "worktree": [
            "id": item.worktreeID,
            "path": item.worktreePath,
            "branch": jsonNullable(item.worktreeBranch)
        ],
        "timestamp": metadata.date,
        "subject": metadata.subject,
        "status": item.status.rawValue.lowercased(),
        "detail": item.detail,
        "execution": item.execution?.mapValues(\.json) as Any? ?? NSNull(),
        "failure": reviewFailureJSONObject(item: item, config: config),
        "laterRun": laterRunJSONObject(item: item, config: config),
        "detailsIncluded": true,
        "artifactReady": item.status == .completed && artifact.text != nil,
        "artifactChecked": true,
        "artifactSource": jsonNullable(artifact.source),
        "verdict": jsonNullable(artifact.verdict),
        "findings": artifact.findings,
        "reportPath": jsonNullable(artifact.path),
        "bundlePath": jsonNullable(bundlePath),
        "logPath": jsonNullable(logPath)
    ]
}

/// For a failed review: why, whether it is one commit or a sign that no review can run, and how it is tried again.
func reviewFailureJSONObject(item: ReviewHistoryItem, config: AppConfig) -> Any {
    guard let outlook = failureOutlook(of: item, config: config) else {
        return NSNull()
    }
    return [
        "kind": outlook.kind,
        "severity": outlook.severity.rawValue,
        "reason": outlook.reason,
        "advice": outlook.advice,
        "retryAt": jsonNullable(outlook.retryAt?.ISO8601Format()),
        "rerun": rerunCommand(item.sha)
    ] as [String: Any]
}

/// The same in words, for `reviews show` and `reviews wait`.
func failureLines(_ outlook: FailureOutlook, sha: String) -> [String] {
    [
        "failure: \(outlook.kind) (\(outlook.severity.rawValue)). \(outlook.reason) \(outlook.advice)",
        "to try now: `\(rerunCommand(sha))`"
    ]
}

/// For a completed review that was done again without a new report: what came of that.
func laterRunJSONObject(item: ReviewHistoryItem, config: AppConfig) -> Any {
    item.laterRun.map { run in
        [
            "status": run.status.rawValue.lowercased(),
            "detail": run.detail,
            "failure": reviewFailureJSONObject(item: item.lastTry, config: config)
        ] as [String: Any]
    } ?? NSNull()
}

func reviewListItemJSONObject(config: AppConfig, item: ReviewHistoryItem) -> [String: Any] {
    let artifactSource: String?
    if let reviewPath = item.reviewPath {
        artifactSource = reviewPath == item.localReviewPath ? "cached" : "copied"
    } else {
        artifactSource = nil
    }
    return [
        "sha": item.sha,
        "shortSha": item.shortSha,
        "ledgerKey": item.ledgerKey,
        "worktree": [
            "id": item.worktreeID,
            "path": item.worktreePath,
            "branch": jsonNullable(item.worktreeBranch)
        ],
        "timestamp": item.date,
        "subject": item.subject,
        "status": item.status.rawValue.lowercased(),
        "detail": item.detail,
        "failure": reviewFailureJSONObject(item: item, config: config),
        "laterRun": laterRunJSONObject(item: item, config: config),
        "detailsIncluded": false,
        "artifactReady": item.status == .completed && item.reviewPath != nil,
        "artifactChecked": false,
        "artifactSource": jsonNullable(artifactSource),
        "verdict": NSNull(),
        "findings": NSNull(),
        "reportPath": jsonNullable(item.reviewPath),
        "bundlePath": jsonNullable(item.bundlePath),
        "logPath": jsonNullable(item.logPath)
    ]
}

struct ReviewCLIQueryOptions {
    let positional: [String]
    let jsonOutput: Bool
    let details: Bool
    let limit: Int?
    let offset: Int
    let wait: Bool
    let timeout: Int?
    let overrides: ReviewOverrides
}

func parseReviewCLIQueryOptions(_ arguments: [String]) throws -> ReviewCLIQueryOptions {
    var overrides = ReviewOverrides()
    var positional: [String] = []
    var jsonOutput = false
    var details = false
    var limit: Int?
    var offset = 0
    var wait = false
    var timeout: Int?
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--provider", "--model", "--effort", "--agent-model", "--agent-effort":
            index += 1
            guard arguments.indices.contains(index), !arguments[index].isEmpty, !arguments[index].hasPrefix("--") else {
                throw AIReviewerError.invalidReviewOption("\(argument) needs a value")
            }
            try overrides.add(argument, arguments[index])
        case "--json":
            jsonOutput = true
        case "--details":
            details = true
        case "--wait":
            wait = true
        case "--timeout":
            guard arguments.indices.contains(index + 1),
                  let value = Int(arguments[index + 1]), value >= 0 else {
                throw AIReviewerError.invalidReviewOption("--timeout requires a number of seconds, zero or more")
            }
            timeout = value
            index += 1
        case "--limit", "--offset":
            guard arguments.indices.contains(index + 1),
                  let value = Int(arguments[index + 1]) else {
                throw AIReviewerError.invalidReviewOption("\(argument) requires an integer value")
            }
            if argument == "--limit" {
                guard value > 0 else {
                    throw AIReviewerError.invalidReviewOption("--limit must be greater than zero")
                }
                limit = value
            } else {
                guard value >= 0 else {
                    throw AIReviewerError.invalidReviewOption("--offset cannot be negative")
                }
                offset = value
            }
            index += 1
        default:
            if argument.hasPrefix("--") {
                throw AIReviewerError.invalidReviewOption("unsupported option '\(argument)'")
            }
            positional.append(argument)
        }
        index += 1
    }
    if overrides != ReviewOverrides(), positional.first != "run", positional.first != "rerun" {
        throw AIReviewerError.invalidReviewOption("Review overrides require run or rerun")
    }
    return ReviewCLIQueryOptions(
        positional: positional,
        jsonOutput: jsonOutput,
        details: details,
        limit: limit,
        offset: offset,
        wait: wait,
        timeout: timeout,
        overrides: overrides
    )
}

func runReviewsCLI(config: AppConfig, arguments: [String]) throws {
    let options = try parseReviewCLIQueryOptions(arguments)
    let jsonOutput = options.jsonOutput
    let positional = options.positional
    switch positional.first {
    case "list":
        guard positional.count <= 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let filter = positional.count > 1 ? positional[1].lowercased() : "all"
        let allowed = ["all", "completed", "failed", "skipped", "queued", "running", "pending"]
        guard allowed.contains(filter) else {
            throw AIReviewerError.invalidReviewFilter(filter)
        }
        if options.details {
            guard jsonOutput else {
                throw AIReviewerError.invalidReviewOption("--details requires --json")
            }
            guard let limit = options.limit, limit <= 100 else {
                throw AIReviewerError.invalidReviewOption("--details requires --limit with a value from 1 to 100")
            }
        }
        let items = try cliReviewHistory(config: config)
            .filter { filter == "all" || $0.status.rawValue.lowercased() == filter }
        let start = min(options.offset, items.count)
        let remaining = items.dropFirst(start)
        let page = Array(remaining.prefix(options.limit ?? remaining.count))
        if jsonOutput {
            let objects = options.details
                ? page.map { reviewItemJSONObject(config: config, item: $0) }
                : page.map { reviewListItemJSONObject(config: config, item: $0) }
            print(try jsonText(objects))
        } else {
            for item in page {
                print("\(item.status.rawValue.lowercased())\t\(item.shortSha)\t\(item.worktreeID)\t\(item.subject)")
            }
        }
    case "show":
        guard options.limit == nil, options.offset == 0, !options.wait, options.timeout == nil else {
            throw AIReviewerError.invalidReviewOption("reviews show takes a commit and --json only; use reviews wait to wait")
        }
        guard positional.count <= 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let query = try resolveReviewQuery(positional.count == 2 ? positional[1] : nil)
        guard let item = try findReviewItems(config: config, queries: [query]).first else {
            throw AIReviewerError.reviewNotFound(query)
        }
        if jsonOutput {
            print(try jsonText(reviewItemJSONObject(config: config, item: item)))
        } else {
            let metadata = enrichedReviewMetadata(config: config, item: item)
            print("Commit: \(item.sha)")
            print("Ledger Key: \(item.ledgerKey)")
            print("Worktree: \(item.worktreeID)")
            print("Status: \(item.status.rawValue)")
            print("Date: \(metadata.date)")
            print("Subject: \(metadata.subject)")
            print("Detail: \(item.detail)")
            if let run = item.laterRun {
                print("Reviewed again: \(run.status.rawValue.lowercased()), so this is the review from before. \(run.detail)")
            }
            if let outlook = failureOutlook(of: item, config: config) {
                failureLines(outlook, sha: item.sha).forEach { print($0.prefix(1).uppercased() + $0.dropFirst()) }
            }
            let artifact = reviewArtifactInfo(for: item)
            print("Artifact: \(artifact.text == nil ? "Not ready" : "\(artifact.source ?? "available") at \(artifact.path ?? "unknown path")")")
            if let review = artifact.text {
                print("\n\(review)")
            } else if let log = readTextFileIfPresent(path: item.logPath) {
                print("\nLog:\n\(log)")
            }
        }
    case "wait":
        guard options.limit == nil, options.offset == 0, !options.details, !options.wait else {
            throw AIReviewerError.invalidReviewOption("reviews wait takes commits, --timeout <seconds> and --json")
        }
        let named = Array(positional.dropFirst())
        let queries = try named.isEmpty ? [resolveReviewQuery(nil)] : named.map { try resolveReviewQuery($0) }
        let result = try waitForReviews(
            config: config,
            queries: queries,
            timeout: TimeInterval(options.timeout ?? defaultReviewWaitTimeout),
            progress: !jsonOutput
        )
        print(jsonOutput ? try jsonText(reviewWaitJSONObject(result, config: config)) : reviewWaitText(result, config: config))
        if result.outcome.exitCode != 0 {
            exit(result.outcome.exitCode)
        }
    case "run", "rerun":
        guard !options.details, options.limit == nil, options.offset == 0, positional.count == 2 else {
            throw AIReviewerError.missingArgument(usage())
        }
        guard options.wait || (!jsonOutput && options.timeout == nil) else {
            throw AIReviewerError.invalidReviewOption("--json and --timeout need --wait on reviews run or rerun")
        }
        let query = try resolveReviewQuery(positional[1])
        guard let item = try findReviewItems(config: config, queries: [query]).first else {
            throw AIReviewerError.reviewNotFound(query)
        }
        guard item.status != .running, item.status != .queued else {
            throw AIReviewerError.reviewAlreadyRunning(item.sha)
        }
        _ = try options.overrides.prepare(configForWorktree(config, path: item.worktreePath))
        let command = ReviewCommand(id: UUID(), ledgerKey: item.ledgerKey, overrides: options.overrides)
        // Leave this scope before exit() so failures and timeouts also remove the receipt.
        let result: ReviewWaitResult
        do {
            defer { try? FileManager.default.removeItem(at: command.receipt) }
            try command.submit()
            guard options.wait else {
                print("Queued review request for \(item.ledgerKey)")
                return
            }
            result = try waitForReviews(
                config: config,
                queries: [item.ledgerKey],
                timeout: TimeInterval(options.timeout ?? defaultReviewWaitTimeout),
                command: command,
                progress: !jsonOutput
            )
        }
        print(jsonOutput ? try jsonText(reviewWaitJSONObject(result, config: config)) : reviewWaitText(result, config: config))
        if result.outcome.exitCode != 0 {
            exit(result.outcome.exitCode)
        }
    case "queue-pending":
        guard !jsonOutput, !options.details, options.limit == nil, options.offset == 0, positional.count == 1 else {
            throw AIReviewerError.missingArgument(usage())
        }
        try postAppCommand(action: "reviews-queue-pending")
        print("Queued failed and pending reviews")
    case "reconcile":
        guard !jsonOutput, !options.details, options.limit == nil, options.offset == 0, positional.count == 1 else {
            throw AIReviewerError.missingArgument(usage())
        }
        let reports = try reviewPendingNow(config: config)
        print("Reconciliation completed with \(reports.count) new \(reports.count == 1 ? "report" : "reports")")
    default:
        throw AIReviewerError.missingArgument(usage())
    }
}
