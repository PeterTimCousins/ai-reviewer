import Foundation

// Keeping the cache folder small.

func removeCacheItemDirectly(at url: URL, under root: URL) throws {
    // Checked first: symlinks in the path of something missing resolve differently from those of its folder.
    guard FileManager.default.fileExists(atPath: url.path) else {
        return
    }
    let item = url.resolvingSymlinksInPath().standardizedFileURL
    let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
    guard item.path.hasPrefix(resolvedRoot.path + "/") else {
        throw AIReviewerError.invalidPath(item.path)
    }
    try FileManager.default.removeItem(at: item)
}

func activeRunMarkerURL(runURL: URL) -> URL {
    runURL.appendingPathComponent(".ai-reviewer-active-run")
}

func createActiveRunMarker(runURL: URL) throws {
    try FileManager.default.createDirectory(at: runURL, withIntermediateDirectories: true)
    try Data("\(isoNow())\n\(getpid())".utf8).write(to: activeRunMarkerURL(runURL: runURL), options: .atomic)
}

/// A run folder holds a copy of a sign-in and what the provider printed, so one that a crash left behind goes at once.
func removeAbandonedRuns(under root: URL) {
    for entry in cacheDirectoryEntries(at: root) {
        guard let marker = readTextFileIfPresent(path: activeRunMarkerURL(runURL: entry.url).path),
              let owner = marker.split(separator: "\n").dropFirst().first.flatMap({ pid_t($0) }),
              kill(owner, 0) != 0, errno == ESRCH else {
            continue
        }
        try? removeCacheItemDirectly(at: entry.url, under: root)
    }
}

func cacheDirectoryEntries(at root: URL) -> [(url: URL, date: Date)] {
    guard let urls = try? FileManager.default.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else {
        return []
    }

    return urls.compactMap { url in
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isDirectoryKey]),
              values.isDirectory == true
        else {
            return nil
        }

        return (url: url, date: values.contentModificationDate ?? values.creationDate ?? .distantPast)
    }
}

func hasRecentActiveRunMarker(at url: URL, now: Date, maxAgeSeconds: TimeInterval) -> Bool {
    let markerURL = activeRunMarkerURL(runURL: url)
    guard FileManager.default.fileExists(atPath: markerURL.path),
          let values = try? markerURL.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
    else {
        return false
    }

    let markerDate = values.contentModificationDate ?? values.creationDate ?? .distantPast
    return now.timeIntervalSince(markerDate) <= maxAgeSeconds
}

func trimCacheDirectory(
    _ root: URL,
    keepLatest: Int,
    minimumAgeSeconds: TimeInterval? = nil,
    skipRecentActiveRunMarkers: Bool = false,
    activeRunMarkerMaxAgeSeconds: TimeInterval = 86_400
) throws {
    guard FileManager.default.fileExists(atPath: root.path) else {
        return
    }

    let now = Date()
    let minimumDate = minimumAgeSeconds.map { now.addingTimeInterval(-$0) }
    let entries = cacheDirectoryEntries(at: root)
        .sorted { left, right in
            if left.date == right.date {
                return left.url.lastPathComponent > right.url.lastPathComponent
            }
            return left.date > right.date
        }

    for entry in entries.dropFirst(max(0, keepLatest)) {
        if let minimumDate, entry.date > minimumDate {
            continue
        }
        if skipRecentActiveRunMarkers,
           hasRecentActiveRunMarker(at: entry.url, now: now, maxAgeSeconds: activeRunMarkerMaxAgeSeconds) {
            continue
        }
        try removeCacheItemDirectly(at: entry.url, under: root)
    }
}

func cleanupReviewCache(config: AppConfig) throws {
    let activeRunMarkerMaxAgeSeconds = TimeInterval(config.codexRunTimeoutSeconds + 300)
    removeAbandonedRuns(under: aiRunsURL(config: config))
    for runsURL in [aiRunsURL(config: config), legacyCodexRunsURL(config: config)] {
        try trimCacheDirectory(
            runsURL,
            keepLatest: config.codexRunCacheEntryLimit,
            minimumAgeSeconds: config.codexRunCacheMinimumAgeSeconds,
            skipRecentActiveRunMarkers: true,
            activeRunMarkerMaxAgeSeconds: activeRunMarkerMaxAgeSeconds
        )
    }
    try trimCacheDirectory(bundlesURL(config: config), keepLatest: config.bundleCacheEntryLimit)
    try trimCacheDirectory(finishedAgentsURL(config: config), keepLatest: 50)
    removeStaleReviewLocks()
}

/// Each reviewed commit leaves a small lock file behind. Removes ones untouched for a week that nothing holds.
func removeStaleReviewLocks(olderThan maximumAge: TimeInterval = 7 * 86_400) {
    let directory = reviewCommitLockURL(commit: "x").deletingLastPathComponent()
    guard let urls = try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.contentModificationDateKey],
        options: [.skipsHiddenFiles]
    ) else {
        return
    }

    let cutoff = Date().addingTimeInterval(-maximumAge)
    for url in urls where url.pathExtension == "lock" {
        guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              modified < cutoff else {
            continue
        }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            continue
        }
        // Unlink while holding the lock so a file another process is using is never removed.
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            unlink(url.path)
            _ = flock(fd, LOCK_UN)
        }
        close(fd)
    }
}

final class CacheCleanupCoordinator: @unchecked Sendable {
    static let shared = CacheCleanupCoordinator()

    private let lock = NSLock()
    private var isRunning = false

    func schedule(config: AppConfig) {
        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        isRunning = true
        lock.unlock()

        DispatchQueue.global(qos: .utility).async {
            defer {
                self.lock.lock()
                self.isRunning = false
                self.lock.unlock()
            }

            do {
                try cleanupReviewCache(config: config)
            } catch {
                fputs("cache cleanup warning: \(error)\n", stderr)
            }
        }
    }
}

func scheduleReviewCacheCleanup(config: AppConfig) {
    CacheCleanupCoordinator.shared.schedule(config: config)
}
