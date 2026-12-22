import AppKit
import Foundation

/// One line of a review report: `[score|who raised it] path:line - headline. What goes wrong: … How to fix it: …
/// Evidence: …`. Reports from before the labels have one paragraph, and the path can be missing.
struct ReviewFindingLine {
    let score: Int?
    let categories: [String]
    let location: String
    let description: String

    private static let pattern = try? NSRegularExpression(pattern: #"^\[([0-9]+)\|([^\]]*)\]\s+(?:(\S+)\s+-\s+)?(.*)$"#)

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

    init(url: URL = appSupportURL().appendingPathComponent("done-findings.json"), now: Date = Date()) {
        self.url = url
        let read = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        saved = read ?? Saved(since: ISO8601DateFormatter().string(from: now), done: [])
        keys = Set(saved.done)
        if read == nil {
            try? writeData(JSONEncoder().encode(saved), to: url)
        }
    }

    /// One finding of one review. When the commit is reviewed again the same finding is a new one.
    static func key(_ item: ReviewHistoryItem, _ finding: ReviewFindingLine) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(item.reviewedAt ?? "") \(finding.location) \(finding.description)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return "\(item.sha.prefix(12)):\(String(hash, radix: 16))"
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
        var next = saved
        if done {
            next.done += changed.filter { !keys.contains($0) }
            next.done = Array(next.done.suffix(5_000))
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
