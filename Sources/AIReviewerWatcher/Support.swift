import Foundation

// Small things everything else uses: locks, errors, files, dates and logs.

final class FileLock {
    private let url: URL
    private var descriptor: Int32 = -1

    init(url: URL) {
        self.url = url
    }

    deinit {
        unlock()
    }

    func tryLock() throws -> Bool {
        if descriptor >= 0 {
            return true
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw AIReviewerError.unableToWrite(url.path)
        }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            descriptor = fd
            let payload = "\(ProcessInfo.processInfo.processIdentifier)\n"
            _ = ftruncate(fd, 0)
            _ = write(fd, payload, payload.utf8.count)
            return true
        }

        close(fd)
        return false
    }

    func unlock() {
        guard descriptor >= 0 else {
            return
        }

        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    func lock() throws {
        if descriptor >= 0 {
            return
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw AIReviewerError.unableToWrite(url.path)
        }

        if flock(fd, LOCK_EX) == 0 {
            descriptor = fd
            let payload = "\(ProcessInfo.processInfo.processIdentifier)\n"
            _ = ftruncate(fd, 0)
            _ = write(fd, payload, payload.utf8.count)
            return
        }

        close(fd)
        throw AIReviewerError.unableToWrite(url.path)
    }
}

final class ReviewExecutionCoordinator: @unchecked Sendable {
    static let shared = ReviewExecutionCoordinator()

    private let condition = NSCondition()
    private var activeReviewCount = 0

    private init() {}

    func withSlot<T>(limit: Int, _ work: () throws -> T) rethrows -> T {
        acquire(limit: limit)
        defer {
            release()
        }
        return try work()
    }

    private func acquire(limit: Int) {
        let slotLimit = max(1, limit)
        condition.lock()
        while activeReviewCount >= slotLimit {
            condition.wait()
        }
        activeReviewCount += 1
        condition.unlock()
    }

    private func release() {
        condition.lock()
        activeReviewCount = max(0, activeReviewCount - 1)
        condition.signal()
        condition.unlock()
    }
}

final class PipeBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var exceededLimit = false

    func append(_ nextData: Data) {
        guard !nextData.isEmpty else {
            return
        }

        lock.lock()
        data.append(nextData)
        lock.unlock()
    }

    func append(_ nextData: Data, maxBytes: Int) -> Bool {
        guard !nextData.isEmpty else {
            return true
        }

        lock.lock()
        defer {
            lock.unlock()
        }

        guard !exceededLimit else {
            return false
        }

        let remaining = maxBytes - data.count
        if remaining <= 0 {
            exceededLimit = true
            return false
        }

        if nextData.count > remaining {
            data.append(nextData.prefix(remaining))
            exceededLimit = true
            return false
        }

        data.append(nextData)
        return true
    }

    var didExceedLimit: Bool {
        lock.lock()
        defer {
            lock.unlock()
        }

        return exceededLimit
    }

    func snapshot() -> Data {
        lock.lock()
        defer {
            lock.unlock()
        }

        return data
    }
}

/// Does the same to every item at the same time and returns the results in their order.
func inParallel<Item: Sendable, Value: Sendable>(_ items: [Item], _ work: @Sendable (Item) -> Value) -> [Value] {
    let lock = NSLock()
    nonisolated(unsafe) var values = [Value?](repeating: nil, count: items.count)
    DispatchQueue.concurrentPerform(iterations: items.count) { index in
        let value = work(items[index])
        lock.lock()
        values[index] = value
        lock.unlock()
    }
    return values.compactMap { $0 }
}

/// Enough to read many worktrees at once without starting a process for each at the same moment.
let gitSlots = DispatchSemaphore(value: 8)

final class URLSessionResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var response: URLResponse?
    private var error: Error?

    func store(data: Data?, response: URLResponse?, error: Error?) {
        lock.lock()
        self.data = data ?? Data()
        self.response = response
        self.error = error
        lock.unlock()
    }

    func snapshot() -> (Data, URLResponse?, Error?) {
        lock.lock()
        let result = (data, response, error)
        lock.unlock()
        return result
    }
}

enum AIReviewerError: Error, CustomStringConvertible {
    case missingArgument(String)
    case unreadableConfig(String)
    case invalidConfig(String)
    case invalidPath(String)
    case missingPath(String)
    case permanentReviewSkip(String)
    case commandFailed(String)
    /// Agents did not finish. The engine is the one whose failure explains it.
    case engineFailed(AIProvider?, String)
    case unableToWrite(String)
    case reviewNotFound(String)
    case ambiguousReview(String)
    case invalidReviewFilter(String)
    case invalidReviewOption(String)
    case reviewAlreadyRunning(String)
    /// The reviewer is quitting; the review did not fail.
    case interrupted

    var description: String {
        switch self {
        case .missingArgument(let message):
            return message
        case .unreadableConfig(let path):
            return "Unable to read config at \(path)"
        case .invalidConfig(let message):
            return "Invalid config: \(message)"
        case .invalidPath(let message):
            return "Invalid path: \(message)"
        case .missingPath(let path):
            return "Missing path: \(path)"
        case .permanentReviewSkip(let message):
            return message
        case .commandFailed(let message), .engineFailed(_, let message):
            return message
        case .unableToWrite(let path):
            return "Unable to write: \(path)"
        case .reviewNotFound(let query):
            return "No review found for '\(query)'"
        case .ambiguousReview(let query):
            return "Review query '\(query)' matches multiple commits or worktrees"
        case .invalidReviewFilter(let filter):
            return "Invalid review status filter '\(filter)'. Expected all, completed, failed, skipped, queued, running, or pending."
        case .invalidReviewOption(let message):
            return "Invalid review query option: \(message)"
        case .reviewAlreadyRunning(let shortCommit):
            return "Review for \(shortCommit) is already running."
        case .interrupted:
            return "The reviewer was stopped before the review finished."
        }
    }
}

func expandedPath(_ path: String) -> String {
    NSString(string: path).expandingTildeInPath
}

func appSupportURL() -> URL {
    FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.ai-reviewer")
}

func appInstanceLockURL() -> URL {
    appSupportURL().appendingPathComponent("app.lock")
}

func watcherLockURL() -> URL {
    appSupportURL().appendingPathComponent("watcher.lock")
}

func stateMutationLockURL() -> URL {
    appSupportURL().appendingPathComponent("state.lock")
}

func reviewCommitLockURL(commit: String) -> URL {
    appSupportURL()
        .appendingPathComponent("review-locks", isDirectory: true)
        .appendingPathComponent("\(commit).lock")
}

func activeReviewLockDetails(for commits: [String]) -> [String: String] {
    var details: [String: String] = [:]

    for commit in commits {
        let url = reviewCommitLockURL(commit: commit)
        guard FileManager.default.fileExists(atPath: url.path) else {
            continue
        }

        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else {
            continue
        }

        // Shared, so that looking never gets in the way of another look.
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            continue
        }

        let lockErrno = errno
        close(fd)

        guard lockErrno == EWOULDBLOCK || lockErrno == EAGAIN else {
            continue
        }

        let owner = (try? String(contentsOf: url, encoding: .utf8))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? ""
        if owner.isEmpty {
            details[commit] = "Review is currently running in another AI Reviewer process."
        } else {
            details[commit] = "Review is currently running in process \(owner)."
        }
    }

    return details
}

func appLogsURL() -> URL {
    FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/com.ai-reviewer")
}

func watcherLogURL() -> URL {
    appLogsURL().appendingPathComponent("watcher.log")
}

func installedAppURL() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/AI Reviewer.app", isDirectory: true)
}

func isoNow() -> String {
    Date().ISO8601Format()
}

func isoDate(_ value: String) -> Date? {
    (try? Date(value, strategy: .iso8601)) ?? (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
}

extension Array {
    /// The highest first. The keys are taken once and only positions move, which counts for long lists of large records.
    func newestFirst(_ key: (Element) -> String) -> [Element] {
        let keys = map(key)
        return indices.sorted { keys[$0] > keys[$1] }.map { self[$0] }
    }
}

func timestampForFilename() -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter.string(from: Date())
}

func sanitizedReportFilenameComponent(_ value: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
    var result = ""
    var previousWasSeparator = false

    for scalar in value.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
        if allowed.contains(scalar) {
            result.unicodeScalars.append(scalar)
            previousWasSeparator = false
        } else if !previousWasSeparator {
            result.append("-")
            previousWasSeparator = true
        }
    }

    let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-._"))
    return trimmed.isEmpty ? "worktree" : String(trimmed.prefix(64))
}

func writeData(_ data: Data, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
        try data.write(to: url, options: .atomic)
    } catch {
        throw AIReviewerError.unableToWrite(url.path)
    }
}

func readTextFileIfPresent(path: String?) -> String? {
    guard let path, !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
        return nil
    }

    return try? String(contentsOfFile: path, encoding: .utf8)
}

func readFileTail(url: URL, maxBytes: Int) throws -> (data: Data, startsMidFile: Bool) {
    let handle = try FileHandle(forReadingFrom: url)
    defer {
        try? handle.close()
    }

    let fileSize = try handle.seekToEnd()
    let requestedBytes = UInt64(max(1, maxBytes))
    let startOffset = fileSize > requestedBytes ? fileSize - requestedBytes : 0
    try handle.seek(toOffset: startOffset)
    return (try handle.readToEnd() ?? Data(), startOffset > 0)
}

func completeUTF8LogTail(_ tail: (data: Data, startsMidFile: Bool)) -> String {
    var text = String(decoding: tail.data, as: UTF8.self)
    if tail.startsMidFile, let firstNewline = text.firstIndex(of: "\n") {
        text.removeSubrange(text.startIndex...firstNewline)
    }
    return text
}

func readLogText(lineLimit: Int = 250) -> String {
    let logURL = watcherLogURL()
    guard FileManager.default.fileExists(atPath: logURL.path),
          let tail = try? readFileTail(url: logURL, maxBytes: 1_048_576) else {
        return "No watcher log has been written yet."
    }

    let text = completeUTF8LogTail(tail)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(lineLimit)
    return lines.joined(separator: "\n")
}

func trimWatcherLogIfNeeded(url: URL, maxBytes: Int = 5_242_880, keepBytes: Int = 1_048_576) throws {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
    guard fileSize > maxBytes else {
        return
    }

    let tail = try readFileTail(url: url, maxBytes: keepBytes)
    let text = completeUTF8LogTail(tail)
    try writeData(Data(text.utf8), to: url)
}
