import Darwin
import Foundation

/// Every review engine that is running now, so quitting can stop them instead of leaving them behind.
final class EngineProcesses: @unchecked Sendable {
    static let shared = EngineProcesses()

    private let lock = NSLock()
    private var running: [ObjectIdentifier: EngineGroup] = [:]
    private var stopping = false

    /// Set once the app or the watcher is on its way out. A review cut short by that has not failed:
    /// nothing is recorded for it, so the next start picks it up again.
    var isStopping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping
    }

    fileprivate func start(_ process: Process) throws -> EngineGroup {
        lock.lock()
        defer { lock.unlock() }
        guard !stopping else {
            throw AIReviewerError.interrupted
        }
        try process.run()
        let group = EngineGroup(process)
        running[ObjectIdentifier(process)] = group
        return group
    }

    fileprivate func finished(_ process: Process) {
        lock.lock()
        running[ObjectIdentifier(process)] = nil
        lock.unlock()
    }

    func stopAll() {
        lock.lock()
        stopping = true
        let groups = Array(running.values)
        lock.unlock()
        groups.forEach { $0.signal(SIGTERM) }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, groups.contains(where: \.isAlive) {
            usleep(50_000)
        }
        groups.forEach { $0.signal(SIGKILL) }
    }
}

/// An engine and the helpers it starts. The helpers can outlive it, so they are signalled as a group, which is
/// remembered from the start because it can no longer be looked up once the engine itself has ended.
private struct EngineGroup {
    private let process: Process
    private let target: pid_t

    init(_ process: Process) {
        self.process = process
        let pid = process.processIdentifier
        target = getpgid(pid) == pid ? -pid : pid
    }

    var isAlive: Bool {
        target < 0 ? kill(target, 0) == 0 : process.isRunning
    }

    func signal(_ signal: Int32) {
        if isAlive {
            kill(target, signal)
        }
    }
}

/// Runs one engine to the end and returns its exit status.
///
/// The input is a file, not a pipe: writing a long prompt to a pipe blocks until the engine reads it, which
/// no timeout covered, and an engine that quit first took this process down with a broken-pipe signal.
/// Output goes to files for the same reason.
func runEngineProcess(
    _ name: String,
    executable: String,
    arguments: [String],
    environment: [String: String]? = nil,
    directory: URL,
    input: Data? = nil,
    scratch: URL,
    output: FileHandle,
    errors: FileHandle,
    timeoutSeconds: Int
) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    if let environment {
        process.environment = environment
    }
    process.standardOutput = output
    process.standardError = errors

    var inputHandle = FileHandle.nullDevice
    if let input {
        let inputURL = scratch.appendingPathComponent("engine-input")
        try writePrivateFile(input, to: inputURL)
        inputHandle = try FileHandle(forReadingFrom: inputURL)
    }
    defer {
        if input != nil {
            try? inputHandle.close()
        }
    }
    process.standardInput = inputHandle

    let ended = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in
        ended.signal()
    }
    let group = try EngineProcesses.shared.start(process)
    defer {
        // Nothing an engine started is of use once it has ended.
        group.signal(SIGKILL)
        EngineProcesses.shared.finished(process)
    }

    if ended.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
        group.signal(SIGTERM)
        if ended.wait(timeout: .now() + .seconds(5)) == .timedOut {
            group.signal(SIGKILL)
            _ = ended.wait(timeout: .now() + .seconds(5))
        }
        throw AIReviewerError.commandFailed("\(name) timed out after \(timeoutSeconds) seconds")
    }
    if EngineProcesses.shared.isStopping {
        throw AIReviewerError.interrupted
    }
    return process.terminationStatus
}

/// Opens an empty file for an engine to write into.
func engineOutputFile(_ url: URL) throws -> FileHandle {
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
        throw AIReviewerError.unableToWrite(url.path)
    }
    return try FileHandle(forWritingTo: url)
}
