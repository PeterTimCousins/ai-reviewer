import Foundation

// Reading what the agents found, merging it, and the report made of it.

/// One finding as a specialist wrote it, with its score found wherever the model put it.
///
/// The prompt asks for `[40|category] file:line - explanation`. Models drift from that, for example to
/// `[40] file`, `[category] file - Score 40.` or `- **[40|category]** file`, and a finding must never be
/// lost over its punctuation.
func parsedFinding(_ rawLine: String) -> (score: Int, category: String, text: String)? {
    func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    let number = #"(\d{1,3})(?:\.\d+)?\s*(?:%|/\s*100)?"#
    // A list, quote, heading or table mark may come first. `[text](link)` and `[x]` are not tags.
    guard let line = groups(
        #"^\s*(?:(?:[>*+•|–—-]|#{1,6}|\d{1,2}[.)])\s*)*[*_`]*\[([^\[\]]{1,60})\](?!\()[*_`]*:?\s*\|?\s*(.+?)[\s|]*$"#, rawLine
    ), !["x", ""].contains(line[0].trimmingCharacters(in: .whitespaces).lowercased()) else {
        return nil
    }
    var tag = line[0].components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    var text = line[1]
    var score = tag.lazy.compactMap { groups("^(?:score)?[\\s:=]*\(number)$", $0).flatMap { Int($0[0]) } }.first
    if score != nil, tag.count == 1, let second = groups(#"^\[([a-z][\w /-]*)\][*_`]*:?\s+(.+)$"#, text) {
        tag.append(second[0])
        text = second[1]
    }
    let category = tag.last { $0.rangeOfCharacter(from: .decimalDigits) == nil && $0.lowercased() != "score" } ?? ""

    if score == nil, let leading = groups(#"^(\d{1,3})\s+(\S*[./]\S*.*)$"#, text) {
        score = Int(leading[0])
        text = leading[1]
    }
    // A score in the tag makes it a finding. A lone small number is a footnote, and without a score at all only a
    // line that names a file is one.
    let scored = score.map { tag.count > 1 || (ReviewScore.lowest...ReviewScore.highest).contains($0) } ?? false
    guard scored || groups(#"^([`*]*[\w@.()\[\]$-]*[./]\S*)\s"#, text) != nil else {
        return nil
    }
    // In the text, "score 95 is written to the log" is about the code; "Score 95." and "Score: 95" are not.
    let spoken = "score\\s*[:=]\\s*\(number)|score\\s+\(number)(?=\\s*(?:[.:,;)–—-]|$))"
    if score == nil,
       let inline = groups("^(\\S+)\\s+[-–—:]+\\s+(?:\\[\\s*(?:score[\\s:]*)?\(number)\\s*\\]|\(spoken)|(\\d{1,3})(?=\\s*[:–—-]\\s))[\\s.:,;–—-]*(.+)$", text) {
        score = inline[1...4].lazy.compactMap { Int($0) }.first
        text = "\(inline[0]) - \(inline[5])"
    }
    if score == nil {
        score = groups("\\bscored?[\\s:=]*\(number)[\\s.)\\]*_]*$", text).flatMap { Int($0[0]) }
    }
    if text.hasPrefix("snapshots/") {
        // The bundle keeps file copies under snapshots/; the repository does not.
        text.removeFirst("snapshots/".count)
    }
    guard let score else {
        // Without a score it could be anything, so it is raised as something to look at.
        return (ReviewScore.warn, category, "\(text) (the reviewer gave no score)")
    }
    return (min(ReviewScore.highest, max(ReviewScore.lowest, score)), category, text)
}

func requiredFindings(from outputs: [(agent: ReviewAgentProfile, output: String)]) -> [String] {
    var findings: [RaisedFinding] = []

    for item in outputs {
        for rawLine in item.output.split(whereSeparator: \.isNewline) {
            guard let parsed = parsedFinding(String(rawLine)) else {
                continue
            }
            // The label is the specialist's own category, whatever the model wrote, so findings group by who raised them.
            let category = item.agent.category.trimmingCharacters(in: .whitespaces)
            findings.append(RaisedFinding(
                score: parsed.score, categories: [category.isEmpty ? parsed.category : category], text: parsed.text
            ))
        }
    }
    // Highest score first; equal scores stay in the order the specialists reported them.
    return mergingRepeatedFindings(findings).enumerated()
        .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
        .map(\.element.line)
}

/// A finding and the categories of the specialists that raised it.
struct RaisedFinding {
    var score: Int
    var categories: [String]
    var text: String
    var line: String { "[\(score)|\(categories.joined(separator: ", "))] \(text)" }

    var place: (file: Substring, line: Int?) {
        let parts = text[..<locationEnd].split(separator: ":", omittingEmptySubsequences: false)
        return (parts.first ?? "", parts.dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) })
    }

    /// Where the place it is about stops: the first word, or a name with spaces up to its line number.
    var locationEnd: String.Index {
        let word = text.firstIndex(of: " ") ?? text.endIndex
        return text[word...].hasPrefix(" - ") ? word
            : text.range(of: "^\(Self.placeWithSpaces)(?=\\s+-\\s)", options: .regularExpression)?.upperBound ?? word
    }

    /// Only with a line number, and never past a comma or colon, so a sentence is not taken for a file.
    static let placeWithSpaces = #"[^,;:]+:\d+(?:-\d+)?"#
}

/// Specialists often raise the same thing about nearby lines. It is reported once, in the words of the higher
/// score, with everyone who raised it. One specialist's findings are never merged with each other, only dropped
/// when repeated word for word.
func mergingRepeatedFindings(_ findings: [RaisedFinding]) -> [RaisedFinding] {
    var kept: [RaisedFinding] = []
    for finding in findings {
        let twin = kept.firstIndex { other in
            other.text == finding.text
                || (Set(other.categories).isDisjoint(with: finding.categories) && findingsDescribeTheSameThing(other, finding))
        }
        guard let twin else {
            kept.append(finding)
            continue
        }
        let isBetter = finding.score > kept[twin].score
        let (best, other) = isBetter ? (finding, kept[twin]) : (kept[twin], finding)
        kept[twin] = best
        kept[twin].categories += other.categories.filter { !best.categories.contains($0) }
    }
    return kept
}

/// Compares the wording of two findings about the same file. On 340 real reviews, separate wordings of one issue
/// within a few lines share two in five of their longer words; further apart they have to agree on more. Short ones
/// can share a word or two by chance, and showing a point twice is better than losing one, so those stay apart.
func findingsDescribeTheSameThing(_ first: RaisedFinding, _ second: RaisedFinding) -> Bool {
    let (left, right) = (first.place, second.place)
    guard left.file == right.file else {
        return false
    }
    let needed: Double
    switch (left.line, right.line) {
    case (let one?, let other?) where one == other: needed = 0.35
    case (let one?, let other?) where abs(one - other) <= 12: needed = 0.42
    case (let one?, let other?) where abs(one - other) <= 60: needed = 0.5
    case (nil, nil): needed = 0.42
    default: needed = 0.6
    }
    func words(_ finding: RaisedFinding) -> Set<String> {
        let text = finding.text[finding.locationEnd...]
        // Without the file name, which both share, and the labels every finding has.
        let explanation = text.lowercased()
            .replacingOccurrences(of: "what goes wrong:", with: "").replacingOccurrences(of: "how to fix it:", with: "")
            .replacingOccurrences(of: "evidence:", with: "")
        return Set(explanation.split { !$0.isLetter && $0 != "_" }.filter { $0.count >= 4 }.map(String.init))
            .subtracting(["this", "that", "with", "from", "when", "still", "which", "their", "there", "have", "into",
                          "only", "same", "does", "they", "than", "then", "also", "after", "before", "because",
                          "would", "should", "could"])
    }
    let (one, other) = (words(first), words(second))
    let shared = one.intersection(other).count
    return shared >= (left.line == right.line ? 3 : 5) && Double(shared) / Double(min(one.count, other.count)) >= needed
}

/// Findings are scored from 10 to 100. Only the two thresholds change the verdict;
/// anything lower is a note that is reported all the same.
enum ReviewScore {
    static let lowest = 10
    static let highest = 100
    static let warn = 80
    static let fail = 95
}

func findingScore(_ finding: String) -> Int? {
    guard finding.hasPrefix("["), let pipe = finding.firstIndex(of: "|") else {
        return nil
    }
    return Int(finding[finding.index(after: finding.startIndex)..<pipe])
}

func reviewVerdict(findings: [String]) -> String {
    let highest = findings.compactMap(findingScore).max() ?? 0
    return highest >= ReviewScore.fail ? "FAIL" : (highest >= ReviewScore.warn ? "WARN" : "PASS")
}

func profileReviewText(manifest: BundleManifest, profile: ReviewProfile, agents: [ReviewAgentProfile], findings: [String]) -> String {
    let verdict = reviewVerdict(findings: findings)
    let files = manifest.changedFiles.map(\.path).joined(separator: ", ")
    let body = findings.isEmpty ? "" : "\n\n" + findings.joined(separator: "\n")
    let agentList = agents.map(\.id).joined(separator: ", ")

    return """
    REVIEW sha:\(manifest.shortCommit) date:\(String(manifest.createdAt.prefix(10)))
    PROFILE: \(profile.name)
    AGENTS: \(agentList.isEmpty ? "(none)" : agentList)
    FILES: \(files.isEmpty ? "(none)" : files)
    VERDICT: \(verdict)\(body)
    """
}
