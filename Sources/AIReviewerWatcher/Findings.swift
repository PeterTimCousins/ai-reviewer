import AppKit
import Foundation

/// One line of a review report: `[score|who raised it] path:line - headline. What goes wrong: … How to fix it: …
/// Evidence: …`. Reports from before the labels have one paragraph, and the path can be missing.
struct ReviewFindingLine {
    let score: Int?
    let categories: [String]
    let location: String
    let description: String

    private static let pattern = try? NSRegularExpression(
        pattern: "^\\[([0-9]+)\\|([^\\]]*)\\]\\s+(?:(\\S+|\(RaisedFinding.placeWithSpaces))\\s+-\\s+)?(.*)$"
    )

    init(_ line: String) {
        guard let match = Self.pattern?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            score = nil
            categories = []
            location = ""
            description = line
            return
        }
        func group(_ index: Int) -> String {
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
        score = Int(group(1))
        categories = group(2).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Older reports name the reviewer's own copy of a file; the repository has it without that folder.
        let file = group(3)
        location = file.hasPrefix("snapshots/") ? String(file.dropFirst("snapshots/".count)) : file
        description = group(4)
    }

    struct Parts: Equatable {
        var headline = ""
        /// What goes wrong, or all of it when the report has no labels.
        var problem = ""
        var fix = ""
        var evidence = ""
    }

    var parts: Parts {
        var labels: [(keyPath: WritableKeyPath<Parts, String>, range: Range<String.Index>)] = []
        for (label, keyPath) in [("What goes wrong:", \Parts.problem), ("How to fix it:", \Parts.fix), ("Evidence:", \Parts.evidence)]
            as [(String, WritableKeyPath<Parts, String>)] {
            let start = labels.last?.range.upperBound ?? description.startIndex
            if let range = description.range(of: label, options: .caseInsensitive, range: start..<description.endIndex) {
                labels.append((keyPath, range))
            }
        }
        func tidy(_ text: Substring) -> String {
            text.trimmingCharacters(in: CharacterSet(charactersIn: " *_|"))
        }
        var parts = Parts()
        guard let first = labels.first else {
            // The first sentence stands in for a headline, and the rest follows it.
            let end = description.range(of: #"[.!?](?=\s+[A-Z`"“])"#, options: .regularExpression)?.upperBound
            guard let end, description.distance(from: description.startIndex, to: end) <= 170 else {
                parts.headline = description
                return parts
            }
            parts.headline = tidy(description[..<end])
            parts.problem = tidy(description[end...])
            return parts
        }
        parts.headline = tidy(description[..<first.range.lowerBound])
        for (index, label) in labels.enumerated() {
            let end = index + 1 < labels.count ? labels[index + 1].range.lowerBound : description.endIndex
            parts[keyPath: label.keyPath] = tidy(description[label.range.upperBound..<end])
        }
        if parts.headline.isEmpty {
            parts.headline = parts.problem
            parts.problem = ""
        }
        return parts
    }
}

/// The findings in a report, with ones that several specialists raised brought together. Newer reports are already
/// like that; for older ones it happens here.
func reportFindings(_ report: String) -> [ReviewFindingLine] {
    let raised = report.components(separatedBy: .newlines).filter { $0.hasPrefix("[") }.map(ReviewFindingLine.init)
        .map { line in
            RaisedFinding(
                score: line.score ?? ReviewScore.warn, categories: line.categories,
                text: line.location.isEmpty ? line.description : "\(line.location) - \(line.description)"
            )
        }
    return mergingRepeatedFindings(raised).map { ReviewFindingLine($0.line) }
}

/// Whether a report has what it should: findings, or the verdict that there is nothing. An empty file, or one that lost
/// its findings, says nothing about the commit.
func isWholeReport(_ text: String) -> Bool {
    text.components(separatedBy: .newlines).contains { $0.hasPrefix("[") || $0.hasPrefix("VERDICT: PASS") }
}

/// Reports already read, by path, until the file is changed or gone.
final class ReportCache: @unchecked Sendable {
    static let shared = ReportCache()
    private let lock = NSLock()
    private var reports: [String: (stamp: String, findings: [ReviewFindingLine])] = [:]

    func findings(at path: String?) -> [ReviewFindingLine]? {
        guard let path else {
            return nil
        }
        guard let stamp = FileStamp(URL(fileURLWithPath: path, isDirectory: false))?.text else {
            return nil
        }
        lock.lock()
        let known = reports[path]
        lock.unlock()
        if let known, known.stamp == stamp {
            return known.findings
        }
        guard let text = readTextFileIfPresent(path: path), isWholeReport(text) else {
            return nil
        }
        let findings = reportFindings(text)
        lock.lock()
        reports[path] = (stamp, findings)
        lock.unlock()
        return findings
    }
}

// MARK: Done

/// Findings somebody has dealt with. This only clears them from the list: the report keeps them, and a later review
/// raises them again if they are still there.
final class DoneFindings: @unchecked Sendable {
    private struct Saved: Codable {
        /// Reviews that finished before this were there before findings could be marked, and are not asked about.
        var since: String
        /// Finding keys, oldest first.
        var done: [String]
    }

    private let lock = NSLock()
    private let url: URL
    private var saved: Saved
    private var keys: Set<String>
    private var unreadable: String?
    private var unreadableStamp = ""

    init(url: URL = appSupportURL().appendingPathComponent("done-findings.json"), now: Date = Date()) {
        self.url = url
        saved = Saved(since: ISO8601DateFormatter().string(from: now), done: [])
        keys = []
        guard FileManager.default.fileExists(atPath: url.path) else {
            try? writeData(JSONEncoder().encode(saved), to: url)
            return
        }
        do {
            saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: url))
            keys = Set(saved.done)
        } catch {
            // Starting again by itself would hide every open finding. So until somebody decides, all of them are open,
            // from the first day if that can still be made out.
            let text = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let first = text.range(of: #"(?<="since":")\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ(?=")"#, options: .regularExpression)
            saved.since = first.map { String(text[$0]) } ?? ""
            unreadable = "\(url.path): \(describeDecodingError(error))"
            unreadableStamp = fileStamp(url)
        }
    }

    /// Picks up a file that could not be read and has been put right since. True when it did.
    func readAgainIfFixed() -> Bool {
        lock.withLock {
            guard unreadable != nil, case let stamp = fileStamp(url), stamp != unreadableStamp else {
                return false
            }
            unreadableStamp = stamp
            guard let read = try? JSONDecoder().decode(Saved.self, from: Data(contentsOf: url)) else {
                return false
            }
            saved = read
            keys = Set(read.done)
            unreadable = nil
            return true
        }
    }

    /// Why nothing is known about what was done, if the file is there and cannot be read.
    var problem: String? {
        lock.withLock { unreadable }
    }

    /// From when on reviews are asked about. Empty when that is not known.
    var since: String {
        lock.withLock { saved.since }
    }

    /// Puts a file that cannot be read aside and begins a new one, as on the first day. Returns the name it has now.
    func startAgain(now: Date = Date()) throws -> String {
        try lock.withLock {
            let stamp = ISO8601DateFormatter().string(from: now)
            let aside = url.appendingPathExtension("unreadable-\(stamp.filter(\.isNumber))")
            if unreadable != nil {
                try FileManager.default.copyItem(at: url, to: aside)
            }
            // Only once it is written: if that fails, everything stays open and the window still says why.
            let next = Saved(since: stamp, done: [])
            try writeData(JSONEncoder().encode(next), to: url)
            saved = next
            keys = []
            unreadable = nil
            return aside.lastPathComponent
        }
    }

    /// One finding of one review. When the commit is reviewed again the same finding is a new one.
    static func key(_ item: ReviewHistoryItem, _ finding: ReviewFindingLine) -> String {
        key(sha: item.sha, reviewedAt: item.reviewedAt ?? "", finding)
    }

    private static func key(sha: String, reviewedAt: String, _ finding: ReviewFindingLine) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(reviewedAt) \(finding.location) \(finding.description)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return "\(sha.prefix(12)):\(String(hash, radix: 16))"
    }

    /// Whether a review still has something to check, however long ago it was.
    func isOpen(_ record: ReviewRecord) -> Bool {
        let since = since
        guard record.reviewedAt >= since,
              let findings = reportPaths(record).lazy.compactMap({ ReportCache.shared.findings(at: $0) }).first else {
            return false
        }
        return findings.contains {
            ($0.score ?? ReviewScore.warn) >= ReviewScore.warn
                && !contains(Self.key(sha: record.sha, reviewedAt: record.reviewedAt, $0))
        }
    }

    func contains(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return keys.contains(key)
    }

    /// False for a review so old that nobody is asked about it.
    func asksAbout(reviewed date: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let date = reviewDate(date), let since = reviewDate(saved.since) else {
            return true
        }
        return date >= since
    }

    func set(_ changed: [String], done: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        if let unreadable {
            throw AIReviewerError.commandFailed("What was marked as done could not be read. \(unreadable)")
        }
        var next = saved
        if done {
            next.done += changed.filter { !keys.contains($0) }
            // Years of them. One that is forgotten would come back.
            next.done = Array(next.done.suffix(50_000))
        } else {
            next.done.removeAll(where: Set(changed).contains)
        }
        try writeData(JSONEncoder().encode(next), to: url)
        saved = next
        keys = Set(next.done)
    }
}

/// Hundreds of these are read for every refresh, and this is far quicker than a formatter.
func reviewDate(_ isoDate: String) -> Date? {
    (try? Date(isoDate, strategy: .iso8601)) ?? (try? Date(isoDate, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
}

/// Opens a finding's file at its line in a code editor, or shows it in Finder. The path was written by a model, so
/// it has to lead to a plain file inside the worktree, and is never run or opened by whatever app claims it.
@MainActor
func openFindingLocation(_ location: String, in worktree: String) -> Bool {
    let parts = location.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    let path = parts.first ?? ""
    let line = parts.dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) } ?? 1
    let root = URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path
    let file = URL(fileURLWithPath: root).appendingPathComponent(path).resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard !path.isEmpty, file.path.hasPrefix(root + "/"),
          FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
        return false
    }
    let escaped = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
    for editor in ["vscode", "cursor", "zed"] {
        if let url = URL(string: "\(editor)://file\(escaped):\(line)"), NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            return NSWorkspace.shared.open(url)
        }
    }
    NSWorkspace.shared.activateFileViewerSelecting([file])
    return true
}
