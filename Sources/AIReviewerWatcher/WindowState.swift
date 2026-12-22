import Foundation

// Everything the window shows, worked out here and sent to it as data. The window itself decides nothing about
// reviews; it draws what is in these types. Keys never appear in any of them.

struct WindowReview: Encodable, Equatable {
    enum State: String, Encodable {
        case running, waiting, done, failed, skipped
        /// Not reviewed, and nothing is going to review it by itself.
        case missed
    }

    var key: String
    var short: String
    var subject: String
    var at: String
    var branch: String
    var state: State
    /// Findings nobody has dealt with yet that need fixing, and that are worth checking.
    var must = 0
    var look = 0
    /// Findings of either kind, dealt with or not, and the small ones.
    var serious = 0
    var minor = 0
    /// Everything serious in it was marked as done.
    var settled = false
    var agents: [String] = []
    var stages: [String: String] = [:]
    /// Why it was not reviewed, in plain words, and what was reported.
    var reason: String?
    var error: String?
    var retryAt: String?
    /// It was reviewed again since, and that gave no new report. `reason` and `error` say why.
    var again: String?
    var hasReport = false
    /// Changes whenever what is inside the review does.
    var version = ""
}

struct WindowFinding: Encodable {
    var id: String
    var score: Int
    var agents: [String]
    var path: String
    var line: Int?
    var headline: String
    var problem: String
    var fix: String
    var evidence: String
    var done: Bool
}

struct WindowModel: Encodable, Equatable {
    var provider: String
    /// Nil for whichever one the provider picks by itself.
    var model: String?
    var effort: String?

    init(_ choice: ModelChoice) {
        provider = choice.provider.rawValue
        model = choice.model
        effort = choice.effort
    }
}

struct WindowAgent: Encodable, Equatable {
    var id: String
    var title: String
    var instructions: String
    var everyCommit: Bool
    var folders: [String]
    /// It also looks at file names or changed text, which only the profile can set.
    var hasOtherRules: Bool
    var on: Bool
    var model: WindowModel
    /// Chosen for this agent, so it stays when the shared one changes, even while the two are the same.
    var ownModel: Bool
}

struct WindowAgents: Encodable, Equatable {
    struct Name: Encodable, Equatable {
        var id: String
        var title: String
    }
    var list: [WindowAgent] = []
    var removed: [Name] = []
    /// Titles by agent and by the category a report uses, for reviews made by agents that are gone now.
    var titles: [String: String] = [:]
    /// The agent behind each category that reports name.
    var owners: [String: String] = [:]
    var shared = ""
    /// What the app itself tells every agent before that. It is only shown.
    var rules = ""
    var standard: WindowModel?
}

struct WindowProvider: Encodable, Equatable {
    struct Model: Encodable, Equatable {
        var id: String
        var efforts: [String]
        var usual: String?
    }
    var id: String
    var name: String
    var models: [Model]
    var checked = false
    var installed = false
    var ready = false
    var sentence = ""
    var version: String?
    var newer: String?
    var inUse = false
    var canInstall = false
    /// The keys it can take, and whether one is in the keychain.
    var keys: [String] = []
    var hasSavedKey = false
    var locked = false
}

struct WindowAction: Encodable, Equatable {
    var label: String
    var action: String
    var value = ""
}

struct WindowProblem: Encodable, Equatable {
    var title: String
    /// The same in a few words, for the sidebar.
    var short = "Reviews have stopped"
    var detail: String
    var provider: String?
    /// Set when no review can finish until this is fixed.
    var stops: Bool
    var retryAt: String?
    var actions: [WindowAction] = []
}

struct WindowStatus: Encodable, Equatable {
    struct Worktree: Encodable, Equatable {
        /// Where it is. Two can have the same name.
        var id: String
        var name: String
        var last: String?
        /// Git cannot read it, so its commits are not reviewed.
        var broken: Bool
    }
    struct Past: Encodable, Equatable {
        var text: String
        var at: String
        /// A review has finished since.
        var over: Bool
        /// It has passed, whether or not there was anything to review since.
        var passed: Bool
        /// It was only reviewing something again, and the review from before is still there.
        var kept: Bool
    }
    var needsProject = false
    var watching = false
    var project = ""
    var folder = ""
    var problem: WindowProblem?
    /// Things that went wrong once and do not hold anything else up, until they are put right or ignored.
    var unfinished = 0
    var worktrees: [Worktree] = []
    var lastReview: String?
    var today = 0
    var lastProblem: Past?
}

struct WindowSettings: Encodable, Equatable {
    var folder = ""
    var allWorktrees = false
    var atOnce = 1
    var openAtLogin = false
    var showInDock = false
}

func windowProviderKeys(_ provider: AIProvider) -> [ProviderSecret] {
    switch provider {
    case .claude: return [.claudeOAuthToken, .claudeAPIKey]
    case .cursor: return [.cursorAPIKey]
    case .openrouter: return [.openRouterAPIKey]
    case .codex, .antigravity: return []
    }
}

/// An error as a sentence for someone who has never read this code.
extension ReviewHistoryItem {
    /// Whether the watcher gets to this commit by itself. One made since the last check is not on its list yet.
    func isComing(waiting: Set<String>, isWatching: Bool, baseline: Date) -> Bool {
        waiting.contains(sha) || isWatching && (reviewDate(date).map { $0 >= baseline } ?? false)
    }
}

/// Why a commit was skipped, in words. The ledger has some reasons in short.
func plainSkip(_ reason: String) -> String {
    switch reason {
    case "merge commit": return "It is a merge commit."
    case "commit message bypass marker": return "Its commit message asks for no review."
    case "empty reviewable diff": return "It changes no files that are reviewed."
    case _ where reason.contains("above profile limit"): return "It changes more than the size limit for a review allows."
    default: return reason
    }
}

func plainProblem(_ kind: String, engine: AIProvider?, message: String) -> String {
    // Errors from before the engine was kept with them name it in the text.
    let engine = engine ?? AIProvider.allCases.first { message.localizedCaseInsensitiveContains($0.rawValue) }
    let name = engine.map(providerDisplayName) ?? "The provider"
    switch kind {
    case "usage-limit": return "\(name) has reached its limit."
    case "overloaded": return "\(name) is too busy at the moment."
    case "sign-in": return "\(name) is not signed in."
    case "engine-missing": return "\(name) is not installed on this Mac."
    case "keychain-locked": return "Your Mac’s keychain is locked, so the saved key could not be read."
    case "xcode-license": return "Git is waiting for Apple’s Xcode licence to be accepted."
    case "configuration": return "A setting is wrong."
    case "timeout": return "\(name) took too long and was stopped."
    case "review-failed": return "\(name) stopped before it had finished."
    default: return "New commits could not be looked for."
    }
}

// MARK: Building it

/// What the app knows that is not on disk.
struct WindowInput: Sendable {
    var configURL: URL
    var settingsProblem: String?
    /// Why watching could not begin.
    var startProblem: String?
    /// Why the watcher cannot find out what is new.
    var checkProblem: String?
    var isWatching = false
    var reviewing: Set<String> = []
    var queued: Set<String> = []
    var waiting: Set<String> = []
    var health: [AIProvider: ProviderHealth] = [:]
    var opensAtLogin = false
}

/// Reads the ledger, Git and the reports. Slow the first time, so it stays on a queue of its own.
final class WindowStateBuilder: @unchecked Sendable {
    let done: DoneFindings
    private let queue = DispatchQueue(label: "com.ai-reviewer.window", qos: .userInitiated)
    private var history: (signature: String, items: [ReviewHistoryItem], unreadable: Set<String>)?
    private var catalog: (stamp: String, providers: [WindowProvider])?
    private var past: (stamp: String, byPath: [String: String], byBranch: [String: String], last: String?, dates: [String])?

    init(done: DoneFindings) {
        self.done = done
    }

    /// Runs `work` where the reading happens, after whatever is already going on there.
    func perform<Value: Sendable>(_ work: @escaping @Sendable (WindowStateBuilder) -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work(self))
            }
        }
    }

    /// Each part as JSON, so the window is only sent the ones that changed.
    func parts(_ input: WindowInput) -> [String: String] {
        if done.readAgainIfFixed() {
            history = nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func json(_ value: some Encodable) -> String {
            (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        }
        var settings = WindowSettings()
        settings.openAtLogin = input.opensAtLogin
        guard input.settingsProblem == nil, let config = config(input) else {
            var status = WindowStatus()
            status.problem = WindowProblem(
                title: "The settings file could not be read, so nothing is being reviewed.",
                detail: input.settingsProblem ?? "Your saved keys are not affected.", stops: true,
                actions: [WindowAction(label: "Start again with new settings", action: "newSettings"),
                          WindowAction(label: "Show the file", action: "showSettings")]
            )
            return ["reviews": "[]", "agents": json(WindowAgents()), "providers": "[]", "status": json(status),
                    "settings": json(settings)]
        }
        settings.folder = (repoURL(config: config).path as NSString).abbreviatingWithTildeInPath
        settings.allWorktrees = config.shouldWatchAllWorktrees
        settings.atOnce = config.commitReviewConcurrency
        settings.showInDock = !config.shouldHideDockIcon
        let hasProject = !config.repoPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let targets = Result { hasProject ? try configuredWorktreeTargets(config: config) : [] }
        let snapshot = hasProject ? buildActivitySnapshot(config: config, targets: targets) : ActivitySnapshot()
        let providers = self.providers(config: config, input: input)
        let agents = self.agents(config: config)
        return [
            "reviews": json(hasProject ? reviews(config: config, input: input, snapshot: snapshot, targets: (try? targets.get()) ?? []) : []),
            "agents": json(agents),
            "providers": json(providers),
            "status": json(status(
                config: config, input: input, snapshot: snapshot, targets: (try? targets.get()) ?? [], hasProject: hasProject, providers: providers
            )),
            "settings": json(settings)
        ]
    }

    private func config(_ input: WindowInput) -> AppConfig? {
        FileManager.default.fileExists(atPath: input.configURL.path)
            ? try? loadConfig(path: input.configURL.path) : defaultConfig()
    }

    // MARK: Reviews

    private func items(config: AppConfig, input: WindowInput, targets: [WorktreeTarget]) -> [ReviewHistoryItem] {
        let signature = reviewHistoryCacheSignature(
            config: config, targets: targets, runningCommits: input.reviewing, queuedCommits: input.queued
        )
        if let history, history.signature == signature, history.unreadable.isEmpty {
            return history.items
        }
        var unreadable = Set<String>()
        guard let items = try? loadReviewHistory(
            config: config, targets: targets, runningCommits: input.reviewing, queuedCommits: input.queued,
            isOpen: done.isOpen, unreadable: { unreadable.insert($0.path) }
        ) else {
            // What was there a moment ago is better than nothing, as long as it is the same project.
            let project = signature.prefix { $0 != "\u{1F}" } + "\u{1F}"
            history = history.flatMap { $0.signature.hasPrefix(project) ? $0 : nil }
            return history?.items ?? []
        }
        history = (signature, items, unreadable)
        return items
    }

    private func report(of item: ReviewHistoryItem) -> [ReviewFindingLine]? {
        item.reportPaths.lazy.compactMap { ReportCache.shared.findings(at: $0) }.first
    }

    private func reviews(
        config: AppConfig, input: WindowInput, snapshot: ActivitySnapshot, targets: [WorktreeTarget]
    ) -> [WindowReview] {
        let running = Dictionary(snapshot.running.map { ($0.sha, $0) }, uniquingKeysWith: { first, _ in first })
        let problems = Dictionary(
            snapshot.problems.compactMap { problem in problem.sha.map { ($0, problem) } }, uniquingKeysWith: { first, _ in first }
        )
        // Not from the problems: one that is ignored is no longer among them, and is still tried again.
        let failures = (try? ledgerIndexes(config: config))?.failedByCommit ?? [:]
        let inUse = config.enginesInUse()
        let iso = ISO8601DateFormatter()
        let baseline = (try? loadState(config: config))?.ignoreCommitsBefore.flatMap(reviewDate) ?? .distantPast
        return items(config: config, input: input, targets: targets).map { item in
            var review = WindowReview(
                key: item.ledgerKey, short: item.shortSha, subject: item.subject, at: item.date,
                branch: item.worktreeBranch.flatMap { $0.isEmpty ? nil : $0 } ?? item.worktreeID, state: .done
            )
            switch item.status {
            case .running:
                review.state = .running
                for agent in running[item.sha]?.agents ?? [] {
                    review.agents.append(agent.id)
                    review.stages[agent.id] = agent.stage.rawValue
                }
            case .queued:
                review.state = .waiting
            case .pending:
                let isComing = item.isComing(waiting: input.waiting, isWatching: input.isWatching, baseline: baseline)
                review.state = isComing ? .waiting : .missed
                review.reason = input.isWatching || reviewDate(item.date).map { $0 < baseline } ?? false
                    ? "It was already there when AI Reviewer started watching this branch."
                    : "Reviews \(input.startProblem == nil ? "are paused" : "could not start"), so it has not been looked at."
            case .skipped:
                review.state = .skipped
                review.reason = plainSkip(item.detail)
            case .failed:
                review.state = .failed
                let problem = problems[item.sha]
                let failure = failures[item.sha]
                let kind = problem?.kind ?? diagnoseReviewerError(item.detail, sha: item.sha).kind
                review.reason = plainProblem(kind, engine: problem?.engine ?? failure?.engine, message: item.detail)
                review.error = String(item.detail.prefix(4_000))
                if let failure, case .at(let date) = retryDecision(
                    failure, retryAfterSeconds: config.failedReviewRetrySeconds, inUse: inUse
                ) {
                    review.retryAt = iso.string(from: date)
                }
                review.agents = (item.execution ?? [:]).keys.sorted()
            case .completed:
                let findings = report(of: item)
                review.hasReport = findings != nil
                review.agents = (item.execution ?? [:]).keys.sorted()
                if let run = item.laterRun {
                    review.again = run.status.rawValue.lowercased()
                    review.reason = run.status == .skipped ? plainSkip(run.detail) : plainProblem(
                        diagnoseReviewerError(run.detail, sha: item.sha).kind, engine: run.engine, message: run.detail
                    )
                    review.error = run.status == .failed ? String(run.detail.prefix(4_000)) : nil
                }
                let asked = done.asksAbout(reviewed: item.reviewedAt ?? item.date)
                review.settled = true
                for finding in findings ?? [] {
                    let score = finding.score ?? ReviewScore.warn
                    guard score >= ReviewScore.warn else {
                        review.minor += 1
                        continue
                    }
                    review.serious += 1
                    guard !done.contains(DoneFindings.key(item, finding)) else {
                        continue
                    }
                    review.settled = false
                    if asked {
                        if score >= ReviewScore.fail {
                            review.must += 1
                        } else {
                            review.look += 1
                        }
                    }
                }
            }
            let report = item.reportPaths.map { "\($0) \(fileStamp(URL(fileURLWithPath: $0, isDirectory: false)))" }
            review.version = (report + [review.state.rawValue, "\(review.must + review.look + (review.settled ? 0 : 1_000))"]).joined(separator: "|")
            return review
        }
    }

    /// The findings of one review, or nil when its report is gone.
    func findings(key: String) -> [WindowFinding]? {
        guard let item = history?.items.first(where: { $0.ledgerKey == key }), let lines = report(of: item) else {
            return nil
        }
        return lines.map { line in
            let parts = line.parts
            let place = line.location.range(of: #":\d+(?:-\d+)?$"#, options: .regularExpression)
            return WindowFinding(
                id: DoneFindings.key(item, line), score: line.score ?? ReviewScore.warn,
                agents: line.categories,
                path: place.map { String(line.location[..<$0.lowerBound]) } ?? line.location,
                line: place.flatMap { Int(line.location[$0].dropFirst().prefix(while: \.isNumber)) },
                headline: parts.headline, problem: parts.problem, fix: parts.fix, evidence: parts.evidence,
                done: done.contains(DoneFindings.key(item, line))
            )
        }.sorted { $0.score > $1.score }
    }

    func item(key: String) -> ReviewHistoryItem? {
        history?.items.first { $0.ledgerKey == key }
    }

    /// Every finding in the list that is still open.
    func openFindings() -> [String] {
        (history?.items ?? []).filter { $0.status == .completed && done.asksAbout(reviewed: $0.reviewedAt ?? $0.date) }.flatMap { item in
            (report(of: item) ?? []).filter { ($0.score ?? ReviewScore.warn) >= ReviewScore.warn }
                .map { DoneFindings.key(item, $0) }
        }.filter { !done.contains($0) }
    }

    /// The findings as text to hand to whoever will fix them.
    func copyText(key: String, agent: String?) -> String? {
        guard let item = item(key: key), let lines = report(of: item) else {
            return nil
        }
        let wanted = lines.filter { line in
            (agent.map(line.categories.contains) ?? true) && !done.contains(DoneFindings.key(item, line))
        }.sorted { ($0.score ?? 0) > ($1.score ?? 0) }
        guard !wanted.isEmpty else {
            return nil
        }
        var text = ["Review of \(item.shortSha) \(item.subject)"]
        for (name, range) in [("Must fix", ReviewScore.fail...100), ("Worth checking", ReviewScore.warn...(ReviewScore.fail - 1)),
                              ("Minor", 0...(ReviewScore.warn - 1))] {
            let group = wanted.filter { range.contains($0.score ?? ReviewScore.warn) }
            if !group.isEmpty {
                text += ["", "\(name):"] + group.map { line in
                    "- " + (line.location.isEmpty ? "" : "\(line.location) - ") + line.description
                }
            }
        }
        return text.joined(separator: "\n")
    }

    // MARK: Agents and models

    private func agents(config: AppConfig) -> WindowAgents {
        guard let profile = try? loadReviewProfile(config: config) else {
            return WindowAgents()
        }
        let original = profileAgents(config: config)
        let addedAgents = config.instructionSet?.addedAgents ?? []
        var result = WindowAgents()
        result.shared = profile.globalInstructions
        result.rules = builtInReviewRules(category: "category")
        result.standard = WindowModel(config.modelChoice(for: nil, in: profile))
        for agent in original + addedAgents + profile.agents {
            result.titles[agent.category] = agent.title
            result.titles[agent.id] = agent.title
            result.owners[agent.category] = result.owners[agent.category] ?? agent.id
        }
        result.removed = (original + addedAgents).filter { config.instructionSet?.agents?[$0.id]?.removed == true }
            .map { WindowAgents.Name(id: $0.id, title: config.instructionSet?.agents?[$0.id]?.title ?? $0.title) }
        result.list = profile.agents.map { agent in
            let model = WindowModel(config.modelChoice(for: agent, in: profile))
            return WindowAgent(
                id: agent.id, title: agent.title, instructions: agent.instructions, everyCommit: agent.shouldAlwaysRun,
                folders: agent.runIfPathPrefixes ?? [],
                hasOtherRules: !agent.shouldAlwaysRun
                    && (agent.runIfPathContains?.isEmpty == false || agent.runIfDiffContains?.isEmpty == false),
                on: agent.isOn, model: model, ownModel: agent.ownProvider != nil || model != result.standard
            )
        }
        return result
    }

    private func providers(config: AppConfig, input: WindowInput) -> [WindowProvider] {
        let catalogs = [config.codexHome + "/models_cache.json", "~/.claude/cache/model-catalog"]
            .map { fileStamp(URL(fileURLWithPath: expandedPath($0))) }
        let stamp = (catalogs + [fileStamp(appSupportURL().appendingPathComponent("model-lists.json"))]).joined(separator: "|")
        if catalog?.stamp != stamp {
            // Claude's own list first, then the rest in the order they are offered everywhere else.
            catalog = (stamp, [AIProvider.claude, .codex, .antigravity, .cursor, .openrouter].map { provider in
                WindowProvider(
                    id: provider.rawValue, name: providerDisplayName(provider),
                    models: availableModels(for: provider, config: config).map { model in
                        let options = reasoningEffortOptions(provider: provider, config: config, model: model)
                        return WindowProvider.Model(id: model, efforts: options.supported, usual: options.defaultEffort)
                    }
                )
            })
        }
        let inUse = config.enginesInUse()
        return (catalog?.providers ?? []).map { known in
            var shown = known
            guard let provider = AIProvider(rawValue: known.id) else {
                return known
            }
            shown.inUse = inUse.contains(provider)
            shown.canInstall = providerInstallCommand(provider) != nil
            shown.keys = windowProviderKeys(provider).map(\.rawValue)
            if let health = input.health[provider] {
                shown.checked = true
                shown.installed = health.installed
                shown.ready = health.ready
                shown.hasSavedKey = health.hasSavedKey
                shown.locked = health.keychainIsLocked
                shown.sentence = health.installed ? health.signInSummary : "Not installed on this Mac"
                shown.version = health.installedVersion.map(displayVersion)
                shown.newer = health.updateAvailable ? health.latestVersion.map(displayVersion) : nil
            }
            return shown
        }
    }

    // MARK: How things stand

    private func pastReviews(config: AppConfig) -> (byPath: [String: String], byBranch: [String: String], last: String?, dates: [String]) {
        let stamp = fileStamp(stateURL(config: config))
        if let past, past.stamp == stamp {
            return (past.byPath, past.byBranch, past.last, past.dates)
        }
        var byPath: [String: String] = [:]
        var byBranch: [String: String] = [:]
        var dates: [String] = []
        for record in (try? loadState(config: config))?.reviewed.values.map({ $0 }) ?? [] {
            if let path = record.worktreePath.map(standardizedWorktreePath), record.reviewedAt > byPath[path] ?? "" {
                byPath[path] = record.reviewedAt
            }
            if let branch = record.worktreeBranch, record.reviewedAt > byBranch[branch] ?? "" {
                byBranch[branch] = record.reviewedAt
            }
            dates.append(record.reviewedAt)
        }
        dates.sort(by: >)
        let recent = Array(dates.prefix(1_000))
        past = (stamp, byPath, byBranch, dates.first, recent)
        return (byPath, byBranch, dates.first, recent)
    }

    private func status(
        config: AppConfig, input: WindowInput, snapshot: ActivitySnapshot, targets: [WorktreeTarget], hasProject: Bool,
        providers: [WindowProvider]
    ) -> WindowStatus {
        var status = WindowStatus()
        status.needsProject = !hasProject
        status.watching = input.isWatching
        guard hasProject else {
            return status
        }
        let iso = ISO8601DateFormatter()
        let past = pastReviews(config: config)
        status.project = snapshot.repoName
        status.folder = repoURL(config: config).path
        status.lastReview = past.last
        status.today = past.dates.prefix { iso.date(from: $0).map(Calendar.current.isDateInToday) ?? false }.count
        status.worktrees = targets.map { target in
            let branch = target.branch.flatMap { $0.isEmpty ? nil : $0 }
            return WindowStatus.Worktree(
                id: target.path,
                name: branch ?? codexWorktreeID(from: target.path) ?? URL(fileURLWithPath: target.path).lastPathComponent,
                last: past.byPath[standardizedWorktreePath(target.path)] ?? branch.flatMap { past.byBranch[$0] },
                broken: history?.unreadable.contains(target.path) ?? false
            )
        }.sorted { ($1.last ?? "", $0.name) < ($0.last ?? "", $1.name) }
        if let latest = snapshot.problems.filter({ $0.severity != .transient }).max(by: { $0.date < $1.date }) {
            status.lastProblem = WindowStatus.Past(
                text: plainProblem(latest.kind, engine: latest.engine, message: latest.message),
                at: iso.string(from: latest.date), over: snapshot.lastSuccess.map { $0 > latest.date } ?? false, passed: latest.resolved, kept: latest.keepsReview
            )
        }
        status.unfinished = snapshot.problems.filter { $0.sha != nil && $0.needsAction && $0.severity != .blocking }.count
        status.problem = problem(config: config, input: input, snapshot: snapshot, providers: providers)
        return status
    }

    private func problem(
        config: AppConfig, input: WindowInput, snapshot: ActivitySnapshot, providers: [WindowProvider]
    ) -> WindowProblem? {
        if let error = snapshot.worktreeError {
            return WindowProblem(
                title: "\(snapshot.repoName) could not be opened, so nothing is being reviewed.", detail: error, stops: true,
                actions: [WindowAction(label: "Choose the folder", action: "chooseProject")]
            )
        }
        if let error = input.startProblem {
            return WindowProblem(
                title: "Reviews could not start.", short: "Reviews could not start", detail: error, stops: true,
                actions: [WindowAction(label: "Try again", action: "watch")]
            )
        }
        let blocking = snapshot.problems.first { $0.needsAction && $0.severity == .blocking }
        if blocking == nil, let error = snapshot.ledgerError ?? input.checkProblem {
            return WindowProblem(
                title: "New commits cannot be looked for, so nothing is being reviewed.", detail: String(error.prefix(400)),
                stops: true, actions: [WindowAction(label: "Open the log", action: "openLog")]
            )
        }
        guard blocking != nil || snapshot.consecutiveFailures >= 3 else {
            let broken = (history?.unreadable ?? []).map { ($0 as NSString).abbreviatingWithTildeInPath }.sorted()
            if broken.isEmpty {
                return done.problem.map { error in
                    WindowProblem(
                        title: "What you marked as done could not be read, so every finding is shown as open.",
                        short: "Done marks are missing", detail: error, stops: false,
                        actions: [WindowAction(label: "Show the file", action: "showDone"),
                                  WindowAction(label: "Start again from now", action: "newDone")]
                    )
                }
            }
            return WindowProblem(
                title: broken.count == 1 ? "Git cannot read one worktree, so its commits are not being reviewed."
                    : "Git cannot read \(broken.count) worktrees, so their commits are not being reviewed.",
                short: "Not everything is reviewed", detail: "The others carry on. Repair or remove \(broken.joined(separator: ", ")).", stops: false
            )
        }
        // With agents on two providers, the one that failed last is the one to look at.
        let failing = snapshot.problems.filter { $0.needsAction && $0.engine != nil }.max { $0.date < $1.date }
        let engine = blocking?.engine ?? failing?.engine ?? config.resolvedAIProvider
        let name = providerDisplayName(engine)
        let blocked = Set(snapshot.problems.filter { $0.needsAction && $0.severity == .blocking }.compactMap(\.engine))
        let instead = providers.first { other in
            other.ready && other.id != engine.rawValue && !blocked.contains { $0.rawValue == other.id }
        }
        let change = instead.map { WindowAction(label: "Use \($0.name) instead", action: "replaceProvider", value: "\(engine.rawValue):\($0.id)") }
        var problem = WindowProblem(title: "", detail: "", provider: engine.rawValue, stops: true)
        problem.retryAt = blocking?.retryAt.map(ISO8601DateFormatter().string(from:))
        guard let blocking else {
            // Nothing holds the next one up, so this is a warning.
            problem.stops = false
            problem.short = "Recent reviews failed"
            problem.title = "The last \(snapshot.consecutiveFailures) reviews did not finish."
            problem.detail = "\(name) may not be working. The reviews that failed say what happened."
            problem.actions = [change, WindowAction(label: "Show them", action: "showFailed")].compactMap { $0 }
            return problem
        }
        let sentence = plainProblem(blocking.kind, engine: engine, message: blocking.message).dropLast()
        problem.title = "\(sentence), so new commits are not being reviewed."
        var actions: [WindowAction?] = []
        switch blocking.kind {
        case "usage-limit":
            problem.detail = limitReset(blocking.message).map { "It resets \($0)." } ?? "Reviews start again by themselves when it resets."
            actions = [change]
        case "overloaded":
            problem.detail = "There is nothing to fix. Reviews start again by themselves."
            actions = [change]
        case "sign-in":
            if engine == .cursor, providers.contains(where: { $0.id == engine.rawValue && $0.hasSavedKey }) {
                // It is used before the account, so signing in would change nothing.
                problem.title = "Cursor did not accept the saved key, so new commits are not being reviewed."
                problem.detail = "The commits that are waiting are reviewed as soon as this is put right."
                actions = [
                    WindowAction(label: "Use your account instead", action: "useAccount", value: engine.rawValue),
                    WindowAction(label: "Change the key", action: "useKey", value: "cursor:\(ProviderSecret.cursorAPIKey.rawValue)"),
                    change
                ]
                break
            }
            if engine == .cursor, cursorKeyFromEnvironment() != nil {
                problem.title = "Cursor did not accept CURSOR_API_KEY, so new commits are not being reviewed."
                problem.detail = "It comes from the environment AI Reviewer was started in, and is used before your account. "
                    + "Start AI Reviewer without it, or save another key."
                actions = [WindowAction(label: "Save a key", action: "useKey", value: "cursor:\(ProviderSecret.cursorAPIKey.rawValue)"), change]
                break
            }
            problem.detail = "The commits that are waiting are reviewed as soon as you sign in."
            actions = [WindowAction(label: "Sign in", action: "signIn", value: engine.rawValue), change]
        case "engine-missing":
            problem.detail = "Install it, or carry on with another provider."
            actions = [WindowAction(label: "Install \(name)", action: "install", value: engine.rawValue), change]
        case "keychain-locked":
            problem.detail = "Unlock it and reviews carry on."
            actions = [WindowAction(label: "Open Keychain Access", action: "openKeychain"), change]
        case "xcode-license":
            problem.detail = "Accept it once in Terminal and reviews carry on."
            actions = [WindowAction(label: "Open Terminal", action: "acceptLicence")]
        default:
            problem.detail = String(blocking.message.split(separator: "\n").first ?? "").prefix(240).description
            actions = [WindowAction(label: "Open settings", action: "showSettings")]
        }
        problem.actions = actions.compactMap { $0 }
        return problem
    }
}

/// When a limit resets, in the provider's own words, such as "on 23 December at 04:00".
func limitReset(_ message: String) -> String? {
    guard let range = message.range(
        of: #"(?i)(?:resets?|try again)\s+((?:at |on |in )?[A-Z0-9][^.\n·|\]"(]{2,48})"#, options: .regularExpression
    ) else {
        return nil
    }
    let words = message[range].replacingOccurrences(
        of: #"(?i)^(?:resets?|try again)\s+"#, with: "", options: .regularExpression
    ).trimmingCharacters(in: CharacterSet(charactersIn: " ,;:"))
    guard words.contains(where: \.isNumber) else {
        return nil
    }
    if ["at ", "on ", "in "].contains(where: { words.lowercased().hasPrefix($0) }) {
        return words
    }
    return words.first?.isLetter == true ? "on \(words)" : "at \(words)"
}
