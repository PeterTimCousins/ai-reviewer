import AppKit
import ServiceManagement

// The app: the menu bar icon, the watcher it runs, the reviews asked for by hand, and the window's requests.

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private enum Badge {
        case healthy, reviewing, attention, blocked, paused

        var words: String {
            switch self {
            case .healthy: return "watching, nothing needs attention"
            case .reviewing: return "reviewing"
            case .attention: return "something needs a look"
            case .blocked: return "reviews cannot run"
            case .paused: return "not watching"
            }
        }

        var look: (color: NSColor, symbol: String) {
            switch self {
            case .healthy: return (.systemGreen, "checkmark")
            case .reviewing: return (.systemBlue, "ellipsis")
            case .attention: return (.systemOrange, "exclamationmark")
            case .blocked: return (.systemRed, "xmark")
            case .paused: return (.systemGray, "pause.fill")
            }
        }
    }

    private let configURL: URL
    /// Drawing or checking the window on a copy of the settings: no watcher, no menu bar, nothing opened.
    private let isTrial: Bool
    let builder: WindowStateBuilder
    private(set) var ui: AppWindow!
    private var statusItem: NSStatusItem?
    private let statusLine = NSMenuItem(title: "Not watching", action: nil, keyEquivalent: "")
    private let problemLine = NSMenuItem(title: "", action: #selector(showWindow), keyEquivalent: "")
    private let pauseLine = NSMenuItem(title: "", action: #selector(pauseOrResume), keyEquivalent: "")
    private var shownBadge: Badge?

    private let watcher = ReviewWatcher()
    private let watcherLock = FileLock(url: watcherLockURL())
    private var update = WatcherUpdate(status: "Not watching", isRunning: false)
    private var isWatching = false
    private var isStopping = false
    private var startAfterStopping = false
    private var watcherRun = 0
    private var startProblem: String?
    private var terminationSignals: [DispatchSourceSignal] = []

    private var queued: [ManualReviewRequest] = []
    private var active = Set<String>()
    private var running: Set<String> { active.union(update.reviewing) }

    private var settingsProblem: String?
    private var savedConfig: (stamp: String, config: AppConfig)?
    private var health: [AIProvider: ProviderHealth] = [:]
    private var healthCheckedAt: Date?
    private var latestCheckedAt: Date?
    private var looking: Task<Void, Never>?
    private var asking: Task<Void, Never>?
    /// Providers whose sign-in, installation or update was started in Terminal.
    /// What was opened in Terminal, with the sign-in there was before when that is what it was for.
    private var inTerminal: [AIProvider: String] = [:]

    private var refreshTimer: Timer?
    private var isRefreshing = false
    private var needsRefresh = false

    init(configURL: URL = defaultAppConfigURL(), isTrial: Bool = false, done: DoneFindings = DoneFindings()) {
        self.configURL = configURL
        self.isTrial = isTrial
        builder = WindowStateBuilder(done: done)
        super.init()
        ui = AppWindow { [weak self] request in
            try await self?.perform(request)
        }
        ui.window.delegate = self
    }

    // MARK: Starting and stopping

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildStatusItem()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleCLICommand(_:)), name: appCLICommandNotification, object: nil
        )
        readSettingsAtLaunch()
        applyActivationPolicy(windowVisible: false)
        // Reopen where the window was left; centre it the first time.
        if !ui.window.setFrameUsingName("AIReviewerMainWindow") {
            ui.window.center()
        }
        ui.window.setFrameAutosaveName("AIReviewerMainWindow")
        terminationSignals = onTerminationSignal {
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
        if settingsProblem == nil, let config = try? currentConfig(), config.shouldStartWatcherOnLaunch,
           !config.repoPath.trimmingCharacters(in: .whitespaces).isEmpty {
            beginWatching()
        } else {
            showWindow()
        }
        refreshHealth(includeLatest: false, force: true)
        refresh()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self)
        watcher.stop()
        // Reviews cut short here are not recorded as failures; the next start picks them up again.
        EngineProcesses.shared.stopAll()
        watcherLock.unlock()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        useSettingsIfFixed()
        // Coming back from a sign-in or an update in Terminal: see what changed.
        let cameBack = inTerminal
        inTerminal = cameBack.filter { !$0.value.isEmpty }
        guard ui.window.isVisible || !cameBack.isEmpty else {
            return
        }
        Task {
            // Otherwise little can have changed since a moment ago.
            if !cameBack.isEmpty || Date().timeIntervalSince(healthCheckedAt ?? .distantPast) > 60 {
                await lookAtProviders()
            }
            // Coming back is not proof. The sign-in has to be another one, and until it is, the next time counts too.
            for (provider, before) in inTerminal where health[provider]?.ready == true {
                guard let config = try? currentConfig(),
                      await Task.detached(operation: { signInStamp(provider, config: config) }).value != before else {
                    continue
                }
                inTerminal[provider] = nil
                startAgain(provider)
            }
            await askForLatest(force: false)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    // MARK: The window

    @objc func showWindow() {
        applyActivationPolicy(windowVisible: true)
        ui.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        keepRefreshing()
    }

    private func keepRefreshing() {
        refresh()
        guard refreshTimer == nil else {
            return
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshIfShown()
            }
        }
    }

    private func refreshIfShown() {
        guard ui.window.isVisible, !ui.window.isMiniaturized else {
            refreshTimer?.invalidate()
            refreshTimer = nil
            return
        }
        if ui.window.occlusionState.contains(.visible) {
            refresh()
            refreshHealth(includeLatest: true, force: false)
        }
    }

    func windowWillClose(_ notification: Notification) {
        applyActivationPolicy(windowVisible: false)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        applyActivationPolicy(windowVisible: false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        applyActivationPolicy(windowVisible: true)
        keepRefreshing()
    }

    private func applyActivationPolicy(windowVisible: Bool? = nil) {
        guard !isTrial else {
            return
        }
        let visible = windowVisible ?? (ui.window.isVisible && !ui.window.isMiniaturized)
        let hides = (try? currentConfig())?.shouldHideDockIcon ?? true
        NSApp.setActivationPolicy(hides && !visible ? .accessory : .regular)
    }

    /// Works out what the window shows, off the main thread. Asking again meanwhile means once more afterwards.
    func refresh() {
        guard !isRefreshing else {
            needsRefresh = true
            return
        }
        isRefreshing = true
        Task {
            repeat {
                needsRefresh = false
                await refreshOnce()
            } while needsRefresh
            isRefreshing = false
        }
    }

    func refreshOnce() async {
        var input = WindowInput(configURL: configURL, settingsProblem: settingsProblem)
        input.isWatching = isWatching
        input.startProblem = isWatching ? nil : startProblem
        input.checkProblem = watcher.checkProblem
        input.reviewing = running
        input.queued = Set(queued.map(\.ledgerKey))
        input.waiting = Set(update.waiting)
        input.health = health
        input.opensAtLogin = [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
        let asked = input
        var parts = await builder.perform { $0.parts(asked) }
        parts["checked"] = watcher.lastChecked.map { "\(Int($0.timeIntervalSince1970 * 1000))" } ?? "null"
        ui.show(parts)
    }

    // MARK: Settings

    private func currentConfig() throws -> AppConfig {
        let stamp = fileStamp(configURL)
        if let savedConfig, savedConfig.stamp == stamp {
            return savedConfig.config
        }
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return defaultConfig()
        }
        let config = try loadConfig(path: configURL.path)
        savedConfig = (fileStamp(configURL), config)
        return config
    }

    private func readSettingsAtLaunch() {
        defer {
            updateMenuBar()
        }
        settingsProblem = nil
        restrictConfigFilePermissions(configURL: configURL)
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return
        }
        do {
            var config = try loadConfig(path: configURL.path)
            if !config.holdsSecrets {
                removeSecretsFromConfigBackups(configURL: configURL)
            }
            // Settings from an older version are rewritten once.
            if let instructions = config.instructionSet {
                let current = migrateInstructionSet(instructions, for: config.resolvedAIProvider)
                if try instructionSetJSON(current) != instructionSetJSON(removingIncompatibleModels(from: instructions)) {
                    config.instructionSet = current
                    try saveConfig(config, to: configURL)
                }
            }
        } catch {
            settingsProblem = "\(error)"
        }
    }

    /// Picks up a settings file that could not be read and has been corrected since.
    private func useSettingsIfFixed() {
        guard settingsProblem != nil, (try? loadConfig(path: configURL.path)) != nil else {
            return
        }
        readSettingsAtLaunch()
        ui.say("The settings file can be read again.")
        beginWatching()
        refresh()
    }

    /// Every change is saved at once, on top of whatever is in the file now.
    private func change(_ edit: (inout AppConfig) throws -> Void) async throws {
        guard settingsProblem == nil else {
            throw AIReviewerError.invalidConfig("The settings file could not be read, so nothing was changed.")
        }
        let exists = FileManager.default.fileExists(atPath: configURL.path)
        var config = exists ? try loadConfig(path: configURL.path) : defaultConfig()
        try edit(&config)
        try saveConfig(config, to: configURL)
        applyActivationPolicy()
        if isWatching {
            watcher.checkNow()
        }
        drainQueue()
        await refreshOnce()
    }

    // MARK: What the window asks for

    private func perform(_ request: [String: Any]) async throws -> Any? {
        func text(_ name: String) -> String {
            request[name] as? String ?? ""
        }
        func provider(_ name: String = "provider") throws -> AIProvider {
            guard let provider = AIProvider(rawValue: text(name)) else {
                throw AIReviewerError.invalidConfig("There is no provider called \(text(name)).")
            }
            return provider
        }
        /// A model as the window sends it: `{provider, model, effort}`, or nil for the same one as the others.
        func choice() throws -> ModelChoice? {
            guard let chosen = request["choice"] as? [String: Any] else {
                return nil
            }
            let model = chosen["model"] as? String
            guard let provider = (chosen["provider"] as? String).flatMap(AIProvider.init(rawValue:)),
                  model == nil || modelIsCompatible(model, with: provider) else {
                throw AIReviewerError.invalidConfig("That model is not available.")
            }
            return ModelChoice(provider: provider, model: model, effort: chosen["effort"] as? String)
        }

        switch text("do") {
        // Reviews
        case "findings":
            let key = text("key")
            return try await builder.perform { builder in
                Result { try JSONEncoder().encode(builder.findings(key: key)) }
            }.map { String(decoding: $0, as: UTF8.self) }.get()
        case "done":
            try builder.done.set(request["ids"] as? [String] ?? [], done: request["done"] as? Bool ?? true)
            await refreshOnce()
            return nil
        case "openFindings":
            return await builder.perform { $0.openFindings() }
        case "copy":
            let (key, agent) = (text("key"), request["agent"] as? String)
            guard let copied = await builder.perform({ $0.copyText(key: key, agent: agent) }) else {
                throw AIReviewerError.commandFailed("There is nothing left to copy.")
            }
            if !isTrial {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copied, forType: .string)
            }
            return copied
        case "review":
            let key = text("key")
            guard let item = await builder.perform({ $0.item(key: key) }) else {
                throw AIReviewerError.reviewNotFound(key)
            }
            try enqueue(item, config: currentConfig())
            await refreshOnce()
            return nil
        case "reviewAll":
            try await queueFailedAndPending(only: Set(request["keys"] as? [String] ?? []))
            await refreshOnce()
            return nil
        case "ignoreFailed":
            try dismissActivityErrors()
            if isWatching {
                watcher.checkNow()
            }
            await refreshOnce()
            return nil
        case "openFile":
            let key = text("key")
            guard let item = await builder.perform({ $0.item(key: key) }), !isTrial else {
                return nil
            }
            let line = (request["line"] as? NSNumber).map { ":\($0.intValue)" } ?? ""
            guard openFindingLocation(text("path") + line, in: item.worktreePath) else {
                throw AIReviewerError.commandFailed("That file is not in this worktree any more.")
            }
            return nil
        case "openReport":
            let key = text("key")
            guard let item = await builder.perform({ $0.item(key: key) }), case let artifact = reviewArtifactInfo(for: item),
                  artifact.text != nil, let path = artifact.path else {
                throw AIReviewerError.commandFailed("The report is missing or incomplete.")
            }
            open(URL(fileURLWithPath: path))
            return path

        // Agents
        case "setModel":
            let chosen = try choice()
            let agent = request["agent"] as? String
            try await change { config in
                if let agent {
                    config.setModel(chosen, forAgent: agent)
                } else if let chosen {
                    config.setModelForEveryAgent(chosen)
                }
            }
            return nil
        case "saveAgent":
            let chosen = try choice()
            var saved = text("id")
            try await change { config in
                if saved.isEmpty {
                    let title = text("title").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else {
                        throw AIReviewerError.invalidConfig("Give the agent a name.")
                    }
                    saved = config.addAgent(title: title, instructions: text("instructions"))
                }
                try config.saveAgent(
                    saved, title: text("title"), instructions: text("instructions"),
                    changingWhen: request["changingWhen"] as? Bool ?? false, folders: request["folders"] as? [String]
                )
                if request["changingModel"] as? Bool == true {
                    config.setModel(chosen, forAgent: saved)
                }
            }
            return saved
        case "switchAgent":
            let on = request["on"] as? Bool ?? true
            try await change { config in
                let usual = profileAgents(config: config).first { $0.id == text("id") }?.isOn ?? true
                config.editAgent(text("id")) { $0.enabled = on == usual ? nil : on }
            }
            return nil
        case "removeAgent":
            try await change { $0.removeAgent(text("id")) }
            return nil
        case "restoreAgent":
            try await change { config in
                config.editAgent(text("id")) { $0.removed = nil }
            }
            return nil
        case "saveShared":
            let shared = text("text").trimmingCharacters(in: .whitespacesAndNewlines)
            try await change { config in
                var instructions = config.instructionSet ?? InstructionSet()
                var plain = config
                plain.instructionSet = nil
                let original = try loadReviewProfile(path: config.reviewProfilePath, config: plain).globalInstructions
                instructions.globalInstructions = shared.isEmpty || shared == original ? nil : shared
                config.instructionSet = instructions
            }
            return nil
        case "chooseFolder":
            return try chooseFolder(prompt: "Add", inProject: true)

        // Providers
        case "replaceProvider":
            let names = text("value").split(separator: ":").map(String.init)
            guard names.count == 2, let old = AIProvider(rawValue: names[0]), let new = AIProvider(rawValue: names[1]) else {
                throw AIReviewerError.invalidConfig("Unknown provider")
            }
            try await change { $0.switchEngine(from: old, to: new) }
            return nil
        case "terminal":
            try await openTerminal(for: provider(), purpose: text("purpose"))
            return nil
        case "saveKey":
            let provider = try provider()
            guard let secret = windowProviderKeys(provider).first(where: { $0.rawValue == text("name") }) else {
                throw AIReviewerError.invalidConfig("\(providerDisplayName(provider)) does not take that key.")
            }
            let value = text("value")
            try await Task.detached { () throws in
                try value.isEmpty ? deleteStoredSecret(secret) : chooseSecret(value, as: secret)
            }.value
            await keyChanged(provider, saved: !value.isEmpty)
            return nil
        case "useAccount":
            // The key was used before the account. True when the account can take over, and then what waited goes ahead.
            let provider = try provider()
            guard provider != .cursor || cursorKeyFromEnvironment() == nil else {
                throw AIReviewerError.commandFailed(
                    "Cursor would use CURSOR_API_KEY from the environment instead. Start AI Reviewer without it first."
                )
            }
            try await Task.detached { () throws in
                try windowProviderKeys(provider).forEach(deleteStoredSecret)
            }.value
            await keyChanged(provider, saved: false)
            guard health[provider]?.ready == true else {
                return false
            }
            startAgain(provider)
            return true
        case "checkProviders":
            await checkHealthOnce(includeLatest: true, force: true)
            return nil
        case "openKeyPage":
            open(URL(string: "https://openrouter.ai/keys")!)
            return nil
        case "openKeychain":
            // macOS has moved it before, so ask where it is.
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.keychainaccess") else {
                throw AIReviewerError.commandFailed("Keychain Access was not found on this Mac. Lock and unlock your Mac instead.")
            }
            open(app)
            return nil
        case "acceptLicence":
            try await runInTerminal("sudo xcodebuild -license", title: "accept the Xcode licence")
            return nil

        // The app
        case "watch":
            if request["on"] as? Bool ?? true {
                beginWatching()
                if let startProblem {
                    throw AIReviewerError.commandFailed(startProblem)
                }
            } else {
                stopWatching()
            }
            return nil
        case "chooseProject":
            guard let folder = isTrial ? text("folder") : try chooseFolder(prompt: "Choose", inProject: false) else {
                return nil
            }
            try await setProject(folder)
            return folder
        case "setting":
            try await setSetting(text("name"), to: request["value"])
            return nil
        case "newSettings":
            let copy = try setAsideConfig(configURL)
            readSettingsAtLaunch()
            await refreshOnce()
            return copy.lastPathComponent
        case "showSettings":
            if !isTrial {
                NSWorkspace.shared.activateFileViewerSelecting([configURL])
            }
            return nil
        case "newDone":
            let aside = try builder.done.startAgain()
            await refreshOnce()
            return aside
        case "showDone":
            if !isTrial {
                NSWorkspace.shared.activateFileViewerSelecting([appSupportURL().appendingPathComponent("done-findings.json")])
            }
            return nil
        case "openLog":
            open(appLogsURL())
            return nil
        default:
            throw AIReviewerError.invalidConfig("The window asked for something unknown: \(text("do"))")
        }
    }

    private func open(_ url: URL) {
        if !isTrial {
            NSWorkspace.shared.open(url)
        }
    }

    /// A folder chosen in the usual dialog. Inside the project it comes back as the reviews see it: `packages/shop/`.
    private func chooseFolder(prompt: String, inProject: Bool) throws -> String? {
        guard !isTrial else {
            return nil
        }
        let project = repoURL(config: try currentConfig()).resolvingSymlinksInPath().path
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = prompt
        if inProject {
            panel.directoryURL = URL(fileURLWithPath: project)
        }
        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }
        guard inProject else {
            return url.path
        }
        let chosen = url.resolvingSymlinksInPath().path
        guard chosen.hasPrefix(project + "/") else {
            throw AIReviewerError.invalidConfig("Choose a folder inside the project.")
        }
        return chosen.dropFirst(project.count + 1) + "/"
    }

    func setProject(_ folder: String) async throws {
        guard let root = try? runGit(repoPath: folder, arguments: ["rev-parse", "--show-toplevel"])
            .trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
            throw AIReviewerError.invalidConfig("That folder is not a Git project.")
        }
        try await change { try $0.moveToRepository(root) }
        if !isWatching {
            beginWatching()
        }
    }

    private func setSetting(_ name: String, to value: Any?) async throws {
        let on = value as? Bool ?? false
        switch name {
        case "allWorktrees":
            try await change { $0.watchAllWorktrees = on }
        case "atOnce":
            let count = max(1, min(8, (value as? NSNumber)?.intValue ?? 1))
            try await change { $0.maxParallelCommitReviews = count }
        case "showInDock":
            try await change { $0.hideDockIcon = !on }
        case "openAtLogin":
            guard !isTrial else {
                return
            }
            if on {
                try SMAppService.mainApp.register()
            } else {
                try await SMAppService.mainApp.unregister()
            }
            await refreshOnce()
            if on, SMAppService.mainApp.status == .requiresApproval {
                throw AIReviewerError.commandFailed("Allow AI Reviewer under System Settings, General, Login Items.")
            }
        default:
            throw AIReviewerError.invalidConfig("There is no setting called \(name).")
        }
    }

    // MARK: Providers

    private func openTerminal(for provider: AIProvider, purpose: String) async throws {
        let name = providerDisplayName(provider)
        let command: String?
        switch purpose {
        case "signIn": command = providerSignInCommand(provider)
        case "install": command = providerInstallCommand(provider)
        case "update": command = providerUpdateCommand(provider, executablePath: health[provider]?.executablePath)
        default: command = nil
        }
        guard let command else {
            throw AIReviewerError.commandFailed("\(name) has nothing to run in Terminal.")
        }
        if !isTrial {
            let config = try currentConfig()
            inTerminal[provider] = purpose == "signIn"
                ? await Task.detached { signInStamp(provider, config: config) }.value : ""
            try await runInTerminal(command, title: "\(purpose == "signIn" ? "sign in to" : purpose) \(name)")
        }
    }

    private func refreshHealth(includeLatest: Bool, force: Bool) {
        if !force, let healthCheckedAt, Date().timeIntervalSince(healthCheckedAt) < 600 {
            return
        }
        Task {
            await checkHealthOnce(includeLatest: includeLatest)
        }
    }

    /// A provider was put right, so whatever waited for it goes ahead now.
    private func startAgain(_ provider: AIProvider) {
        EnginePauses.shared.noteFixed(provider)
        if isWatching {
            watcher.checkNow()
        }
        refresh()
    }

    private func keyChanged(_ provider: AIProvider, saved: Bool) async {
        savedConfig = nil
        if saved {
            startAgain(provider)
        }
        await checkHealthOnce(includeLatest: false)
    }

    /// What is on this Mac first, then the newest published versions. Those are asked for every half hour at most,
    /// unless `force` says somebody wants to know now.
    func checkHealthOnce(includeLatest: Bool, force: Bool = false) async {
        await lookAtProviders()
        if includeLatest, !isTrial {
            await askForLatest(force: force)
        }
    }

    /// Looks at every provider off the main thread. One look at a time, and always a new one: whoever asks has just
    /// changed something that a look already under way may have missed.
    private func lookAtProviders() async {
        while let looking {
            await looking.value
        }
        guard let config = try? currentConfig() else {
            return
        }
        healthCheckedAt = Date()
        let look = Task {
            let found = await Task.detached {
                await withTaskGroup(of: ProviderHealth.self) { group in
                    for provider in AIProvider.allCases {
                        group.addTask { inspectProvider(provider, config: config) }
                    }
                    return await group.reduce(into: [ProviderHealth]()) { $0.append($1) }
                }
            }.value
            let nowReady = found.filter { $0.ready && health[$0.provider]?.ready == false }.map(\.provider)
            for var provider in found {
                provider.latestVersion = health[provider.provider]?.latestVersion
                health[provider.provider] = provider
            }
            looking = nil
            for provider in nowReady {
                startAgain(provider)
            }
        }
        looking = look
        await look.value
        await refreshOnce()
    }

    /// The published versions and the model lists, from the network, one round at a time.
    private func askForLatest(force: Bool) async {
        while let asking {
            await asking.value
        }
        guard let config = try? currentConfig() else {
            return
        }
        let installed = health.values.filter { $0.executablePath != nil }.map(\.provider)
        let wantsVersions = force || latestCheckedAt.map { Date().timeIntervalSince($0) > 1_800 } ?? true
        if wantsVersions {
            latestCheckedAt = Date()
        }
        let ask = Task {
            let latest = await Task.detached { () -> [AIProvider: String] in
                for provider in installed where force || modelListNeedsRefresh(for: provider) {
                    refreshModelList(for: provider, config: config)
                }
                return !wantsVersions ? [:] : installed.reduce(into: [:]) { $0[$1] = fetchLatestProviderVersion($1) }
            }.value
            for (provider, version) in latest {
                health[provider]?.latestVersion = version
            }
            asking = nil
        }
        asking = ask
        await ask.value
        await refreshOnce()
    }

    // MARK: Watching

    @objc private func pauseOrResume() {
        isWatching ? stopWatching() : beginWatching()
    }

    private func beginWatching() {
        guard !isTrial, !isWatching else {
            startAfterStopping = isStopping
            return
        }
        startProblem = nil
        do {
            guard settingsProblem == nil else {
                throw AIReviewerError.invalidConfig("The settings file could not be read.")
            }
            _ = try currentConfig()
            guard try watcherLock.tryLock() else {
                throw AIReviewerError.commandFailed("Another copy of AI Reviewer is already watching.")
            }
            isWatching = true
            watcherRun += 1
            let run = watcherRun
            watcher.start(configURL: configURL) { [weak self] update in
                DispatchQueue.main.async {
                    if let self, self.watcherRun == run {
                        self.apply(update)
                    }
                }
            }
        } catch {
            startProblem = "\(error)"
            showWindow()
            ui.say("\(error)")
        }
        updateMenuBar()
        refresh()
    }

    private func stopWatching() {
        // The watcher reports that it has stopped, and `apply` then releases the lock.
        isStopping = isWatching
        startAfterStopping = false
        watcher.stop()
    }

    private func apply(_ latest: WatcherUpdate) {
        let commitsChanged = update.reviewing != latest.reviewing
        update = latest
        isWatching = latest.isRunning
        if !latest.isRunning {
            watcherLock.unlock()
            isStopping = false
            if startAfterStopping {
                startAfterStopping = false
                beginWatching()
            }
        }
        updateMenuBar()
        if ui.window.isVisible {
            refresh()
        }
        if commitsChanged {
            drainQueue()
        }
    }

    // MARK: Reviews asked for by hand

    private func enqueue(
        _ item: ReviewHistoryItem, config: AppConfig, prepared: PreparedReview? = nil, command: ReviewCommand? = nil
    ) throws {
        guard !running.contains(item.ledgerKey), !running.contains(item.sha),
              !queued.contains(where: { $0.ledgerKey == item.ledgerKey || $0.sha == item.sha }) else {
            throw AIReviewerError.invalidConfig("\(item.shortSha) is already waiting or being reviewed.")
        }
        guard !isTrial else {
            return
        }
        queued.append(ManualReviewRequest(
            sha: item.sha, shortSha: item.shortSha, worktreePath: item.worktreePath, ledgerKey: item.ledgerKey,
            config: config, command: command, prepared: prepared
        ))
        drainQueue()
        updateMenuBar()
        refresh()
    }

    private func drainQueue() {
        guard !queued.isEmpty, let config = try? currentConfig() else {
            return
        }
        while running.count < config.commitReviewConcurrency, !queued.isEmpty {
            let request = queued.removeFirst()
            active.insert(request.ledgerKey)
            let sameProject = stateURL(config: config) == stateURL(config: request.config)
            run(request, config: sameProject ? config : request.config)
        }
        updateMenuBar()
    }

    private func run(_ request: ManualReviewRequest, config: AppConfig) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var problem: String?
            do {
                _ = try reviewAsAsked(request, project: config)
            } catch {
                problem = "\(error)"
                // A lock race or a vanished checkout can fail before the ledger is writable.
                if let command = request.command, FileManager.default.fileExists(atPath: command.receipt.path),
                   (try? loadState(config: config).failed[request.ledgerKey]?.requestID) != command.id {
                    try? writeData(Data("\(error)".utf8), to: command.receipt)
                }
            }
            let failure = problem
            DispatchQueue.main.async { [weak self] in
                self?.finished(request, problem: failure)
            }
        }
    }

    private func finished(_ request: ManualReviewRequest, problem: String?) {
        active.remove(request.ledgerKey)
        // It may have failed, or fixed an earlier failure; the watcher works out what that means now.
        watcher.checkNow()
        if ui.window.isVisible, problem != nil {
            ui.say("The review of \(request.shortSha) did not finish.")
        }
        drainQueue()
        updateMenuBar()
        refresh()
    }

    /// Everything that failed, and everything that is not going to be looked at by itself, or those of them in `only`.
    private func queueFailedAndPending(only keys: Set<String>? = nil) async throws {
        let config = try currentConfig()
        let (reviewing, waiting) = (running, Set(queued.map(\.ledgerKey)))
        let (coming, watching) = (Set(update.waiting), isWatching)
        let baseline = try loadState(config: config).ignoreCommitsBefore.flatMap(reviewDate) ?? .distantPast
        let items = try await builder.perform { _ in
            Result { try loadReviewHistory(config: config, runningCommits: reviewing, queuedCommits: waiting) }
        }.get().filter {
            $0.status == .failed || $0.status == .pending && !$0.isComing(waiting: coming, isWatching: watching, baseline: baseline)
        }
        for item in items where keys?.contains(item.ledgerKey) ?? true {
            try? enqueue(item, config: config)
        }
    }

    /// A review asked for in Terminal. Finding the commit reads the whole history, so that happens in the background.
    private func submit(_ command: ReviewCommand) {
        let config = Result { try currentConfig() }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = Result {
                let config = try config.get()
                let (item, prepared) = try acceptReview(command, config: config)
                return (config: config, item: item, prepared: prepared)
            }
            DispatchQueue.main.async { [weak self] in
                var reply = "accepted"
                do {
                    guard let self else {
                        throw AIReviewerError.interrupted
                    }
                    let found = try found.get()
                    try self.enqueue(found.item, config: found.config, prepared: found.prepared, command: command)
                } catch {
                    reply = "\(error)"
                }
                try? writeData(Data(reply.utf8), to: command.receipt)
            }
        }
    }

    /// A review asked for by the start of its commit ID.
    private func review(commit: String) async throws {
        let config = try currentConfig()
        let (reviewing, waiting) = (running, Set(queued.map(\.ledgerKey)))
        let matches = try await builder.perform { _ in
            Result { try loadReviewHistory(config: config, runningCommits: reviewing, queuedCommits: waiting) }
        }.get().filter { $0.sha.lowercased().hasPrefix(commit.lowercased()) }
        guard matches.count == 1, let item = matches.first else {
            throw AIReviewerError.invalidConfig(
                matches.isEmpty ? "No commit here starts with \(commit)." : "More than one commit starts with \(commit)."
            )
        }
        try enqueue(item, config: config)
    }

    // MARK: Commands from Terminal

    @objc private func handleCLICommand(_ notification: Notification) {
        guard let action = notification.userInfo?["action"] as? String else {
            return
        }
        let value = notification.userInfo?["value"] as? String
        DispatchQueue.main.async { [weak self] in
            self?.obey(action, value)
        }
    }

    private func obey(_ action: String, _ value: String?) {
        switch action {
        case "show":
            showWindow()
        case "tab":
            showWindow()
            go(to: value ?? "reviews")
        case "refresh":
            watcher.checkNow()
            refresh()
        case "quit":
            NSApp.terminate(nil)
        case "reload-config":
            useSettingsIfFixed()
            applyActivationPolicy()
            refresh()
        case "key-saved", "key-removed":
            if let provider = AIProvider.allCases.first(where: { windowProviderKeys($0).contains { $0.rawValue == value } }) {
                Task {
                    await keyChanged(provider, saved: action == "key-saved")
                }
            }
        case "watcher-start":
            beginWatching()
        case "watcher-stop":
            stopWatching()
        case "reviews-queue-pending":
            Task { [self] in
                try? await queueFailedAndPending()
            }
        case "reviews-submit":
            if let value, let command = try? JSONDecoder().decode(ReviewCommand.self, from: Data(value.utf8)), command.isPending {
                submit(command)
            }
        case "reviews-rerun":
            Task {
                do {
                    try await review(commit: value ?? "")
                } catch {
                    ui.say("\(error)")
                }
            }
        default:
            break
        }
    }

    /// Opens a page of the window by the name Terminal uses for it.
    private func go(to page: String) {
        ui.afterLoading { [ui] in
            ui?.run("goTo(page)", ["page": page])
        }
    }

    // MARK: Menus

    private func buildMenu() {
        func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let holder = NSMenuItem()
            holder.submenu = NSMenu(title: title)
            items.forEach(holder.submenu!.addItem)
            return holder
        }
        func item(_ title: String, _ action: Selector, _ key: String, _ page: String? = nil, shift: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.representedObject = page
            if shift {
                item.keyEquivalentModifierMask = [.command, .shift]
            }
            return item
        }
        let main = NSMenu()
        main.addItem(menu("AI Reviewer", [
            item("Settings…", #selector(openPage), ",", "settings"), .separator(),
            item("Hide AI Reviewer", #selector(NSApplication.hide(_:)), "h"), .separator(),
            item("Quit AI Reviewer", #selector(NSApplication.terminate(_:)), "q")
        ]))
        main.addItem(menu("File", [
            item("Check for New Commits", #selector(checkNow), "r"), item("Find a Review", #selector(openPage), "f", "find"),
            .separator(), item("Close Window", #selector(NSWindow.performClose(_:)), "w")
        ]))
        main.addItem(menu("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", shift: true), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSResponder.selectAll(_:)), "a")
        ]))
        main.addItem(menu("Window", [
            item("Reviews", #selector(openPage), "1", "reviews"), item("Agents", #selector(openPage), "2", "agents"),
            item("Worktrees", #selector(openPage), "3", "status"), .separator(),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        ]))
        NSApp.mainMenu = main
    }

    @objc private func openPage(_ sender: NSMenuItem) {
        showWindow()
        go(to: sender.representedObject as? String ?? "reviews")
    }

    @objc private func checkNow() {
        watcher.checkNow()
        refresh()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item != statusLine
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageOnly
        let menu = NSMenu()
        let open = NSMenuItem(title: "Open AI Reviewer", action: #selector(showWindow), keyEquivalent: "")
        problemLine.isHidden = true
        for line in [statusLine, problemLine, .separator(), open, pauseLine] {
            line.target = line.action == nil ? nil : self
            menu.addItem(line)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit AI Reviewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
        updateMenuBar()
    }

    /// Red when no review can run, orange when something needs a look, green when nothing does. Blue while anything is
    /// being reviewed, and grey while not watching.
    private var badge: Badge {
        if isWatching, update.health == .blocked {
            return .blocked
        }
        if !running.isEmpty || !queued.isEmpty {
            return .reviewing
        }
        guard isWatching else {
            return couldNotStart ? .blocked : .paused
        }
        return update.health == .ok ? .healthy : .attention
    }

    /// Not watching, and not because somebody paused it.
    private var couldNotStart: Bool {
        settingsProblem != nil || startProblem != nil || watcher.checkProblem != nil
    }

    private func updateMenuBar() {
        guard let button = statusItem?.button else {
            return
        }
        let problem = settingsProblem ?? startProblem ?? update.lastError
            ?? (isWatching && update.health != .ok ? update.healthSummary : nil)
        let first = problem?.split(separator: "\n").first.map(String.init) ?? ""
        problemLine.title = first.count > 90 ? "\(first.prefix(88))…" : first
        problemLine.toolTip = problem
        problemLine.isHidden = first.isEmpty
        statusLine.title = isWatching ? update.status : couldNotStart ? "Reviews could not start" : "Reviews are paused"
        pauseLine.title = isWatching ? "Pause Reviews" : "Start Watching"
        button.toolTip = ["AI Reviewer: \(statusLine.title)", problem].compactMap { $0 }.joined(separator: "\n")
        let badge = badge
        if badge != shownBadge {
            shownBadge = badge
            button.image = picture(of: badge)
            button.setAccessibilityLabel("AI Reviewer, \(badge.words)")
        }
    }

    private func picture(of badge: Badge) -> NSImage {
        let icon = NSImage(named: "AppIcon")
            ?? Bundle.main.resourceURL.flatMap { NSImage(contentsOf: $0.appendingPathComponent("AppIcon.icns")) }
        let glyph = NSImage(systemSymbolName: badge.look.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 6.5, weight: .heavy).applying(.init(paletteColors: [.white]))
        )
        let color = badge.look.color
        // Drawn on demand, so it is sharp on every display.
        let image = NSImage(size: NSSize(width: 24, height: 22), flipped: false) { _ in
            let base = NSRect(x: 0, y: 1, width: 20, height: 20)
            if let icon {
                icon.draw(in: base)
            } else {
                NSColor.labelColor.setFill()
                NSBezierPath(roundedRect: base, xRadius: 4, yRadius: 4).fill()
            }
            let spot = NSRect(x: 12.5, y: 0.5, width: 11, height: 11)
            color.setFill()
            NSBezierPath(ovalIn: spot).fill()
            glyph?.draw(in: NSRect(
                x: spot.midX - (glyph?.size.width ?? 0) / 2, y: spot.midY - (glyph?.size.height ?? 0) / 2,
                width: glyph?.size.width ?? 0, height: glyph?.size.height ?? 0
            ))
            return true
        }
        image.isTemplate = false
        return image
    }
}

// MARK: Running it

private nonisolated(unsafe) var keptForTheApp: [Any] = []

@MainActor
func runApp() {
    let appLock = FileLock(url: appInstanceLockURL())
    do {
        guard try appLock.tryLock() else {
            fputs("AI Reviewer is already running.\n", stderr)
            return
        }
    } catch {
        fputs("Unable to acquire AI Reviewer app lock: \(error)\n", stderr)
        return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    keptForTheApp = [appLock, delegate]
    app.run()
}

/// `window-check <config> <script>`: loads the real window on that settings file without watching or opening
/// anything, runs the script in it, and prints what it returns.
@MainActor
func runWindowCheck(configPath: String, scriptPath: String, dark: Bool, size: NSSize?) {
    runTrial(configURL: URL(fileURLWithPath: configPath)) { delegate in
        if let size {
            delegate.ui.window.setContentSize(size)
        }
        delegate.ui.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let script = try String(contentsOfFile: scriptPath, encoding: .utf8)
        print(try await delegate.ui.evaluate(script) as? String ?? "The script returned nothing")
    }
}

/// `ui-snapshot <directory>`: draws the window to PNG files from a copy of the settings, in light and dark.
@MainActor
func runWindowSnapshot(outputPath: String) {
    let folder = URL(fileURLWithPath: expandedPath(outputPath))
    let copy = FileManager.default.temporaryDirectory.appendingPathComponent("ai-reviewer-snapshot-\(UUID().uuidString).json")
    if let data = try? Data(contentsOf: defaultAppConfigURL()) {
        try? writePrivateFile(data, to: copy)
    }
    let scenes: [(name: String, size: NSSize, script: String)] = [
        ("reviews", NSSize(width: 1290, height: 820), "goTo('reviews')"),
        ("review", NSSize(width: 1290, height: 820), "act('open:' + (data.reviews.find((r) => r.must + r.look > 1) ?? data.reviews.find((r) => r.serious)).key)"),
        ("reviewed-again", NSSize(width: 1290, height: 820), """
            const shown = data.reviews.find((r) => r.must + r.look > 1) ?? data.reviews.find((r) => r.serious);
            Object.assign(shown, { again: 'failed', reason: 'Claude has reached its limit.', error: 'Usage limit reached' }); act('open:' + shown.key)
            """),
        ("review-small", NSSize(width: 860, height: 640), "act('open:' + (data.reviews.find((r) => r.must + r.look > 1) ?? data.reviews.find((r) => r.serious)).key)"),
        ("mark-all", NSSize(width: 1290, height: 820), "act('open:' + data.reviews.find((r) => r.must + r.look).key); act('tab:check'); act('askAllDone')"),
        ("agents", NSSize(width: 1290, height: 820), "goTo('agents')"),
        ("agent", NSSize(width: 1290, height: 820), "goTo('agents'); act('edit:' + data.agents.list.at(-1).id)"),
        ("told", NSSize(width: 1290, height: 820), "goTo('agents'); act('editShared'); document.querySelector('.rules').open = true"),
        ("model", NSSize(width: 1290, height: 820), "goTo('agents'); document.querySelector('[data-a=\"pop:standard\"]').click()"),
        ("providers", NSSize(width: 1290, height: 820), "goTo('providers')"),
        ("project", NSSize(width: 1290, height: 820), "goTo('settings'); act('set:project')"),
        ("status", NSSize(width: 1290, height: 820), "goTo('status')"),
        ("problem", NSSize(width: 1290, height: 820), """
            goTo('reviews'); show({ status: { ...data.status, problem: {
              short: 'Claude has reached its limit', title: 'Claude has reached its limit, so new commits are not being reviewed.', stops: true, provider: 'claude',
              detail: 'It resets on 23 December at 04:00.',
              actions: [{ label: 'Use Codex instead', action: 'replaceProvider', value: 'claude:codex' }] } } })
            """),
        ("first-time", NSSize(width: 1290, height: 820), "show({ reviews: [], status: { ...data.status, needsProject: true } })")
    ]
    let done = copy.appendingPathExtension("done")
    // As if first opened a day ago, so there is something to check in the pictures.
    runTrial(configURL: copy, done: DoneFindings(url: done, now: Date().addingTimeInterval(-86_400))) { delegate in
        defer {
            try? FileManager.default.removeItem(at: copy)
            try? FileManager.default.removeItem(at: done)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await Task.sleep(for: .milliseconds(300))
        _ = try await delegate.ui.evaluate("document.head.insertAdjacentHTML('beforeend', '<style>* { animation: none !important; transition: none !important }</style>')")
        let original = try await delegate.ui.evaluate("return JSON.stringify(data)") as? String ?? "{}"
        for scene in scenes {
            delegate.ui.window.setContentSize(scene.size)
            _ = try await delegate.ui.evaluate(
                "reset(); show(JSON.parse(original)); show({ status: { ...data.status, watching: true, problem: null }, checked: Date.now() - 4000 }); "
                    + scene.script, ["original": original])
            for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                delegate.ui.window.appearance = NSAppearance(named: name)
                try await Task.sleep(for: .milliseconds(350))
                let url = folder.appendingPathComponent("\(scene.name)-\(look).png")
                try await delegate.ui.picture(to: url)
                print(url.path)
            }
        }
    }
}

@MainActor
private func runTrial(
    configURL: URL, done: DoneFindings = DoneFindings(), _ work: @escaping @MainActor (AppDelegate) async throws -> Void
) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(configURL: configURL, isTrial: true, done: done)
    keptForTheApp = [delegate]
    let window = delegate.ui.window
    // On no screen, but in the window list: WebKit does not draw a page that nothing shows.
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.orderFrontRegardless()
    delegate.ui.afterLoading {
        Task {
            var status: Int32 = 0
            do {
                await delegate.refreshOnce()
                await delegate.checkHealthOnce(includeLatest: false)
                try await work(delegate)
            } catch {
                print("failed: \((error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? error)")
                status = 1
            }
            exit(status)
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
        print("failed: the window did not finish in 45 seconds")
        exit(1)
    }
    app.run()
}
