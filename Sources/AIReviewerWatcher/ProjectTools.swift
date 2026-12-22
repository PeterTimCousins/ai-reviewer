import Foundation

// What an agent can look at besides its prompt: the project as it was at the commit. Every provider gets these same three
// tools and no others, so they all see the same and none can reach further.

struct ProjectTools {
    struct Failure: Error {
        let message: String
    }

    /// Less than any provider cuts off by itself, so an agent is always told when there is more.
    static let outputLimit = 60_000
    static let names = ["list_files", "search_files", "read_file"]
    static let serverName = "project"

    private let root: String
    /// Every ordinary file, by its path in the project. Links are left out: one could point anywhere.
    private let files: [String]

    init(root url: URL) {
        root = url.path
        var found: [String] = []
        let entries = FileManager.default.enumerator(atPath: root)
        while let path = entries?.nextObject() as? String {
            if entries?.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
                found.append(path)
            }
        }
        files = found.sorted()
    }

    static var definitions: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: [String: Any]], required: [String]) -> [String: Any] {
            [
                "name": name, "description": description,
                "inputSchema": [
                    "type": "object", "properties": properties, "required": required, "additionalProperties": false
                ] as [String: Any],
                "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]
            ]
        }
        let glob: [String: Any] = [
            "type": "string",
            "description": "Only files that match, such as migrations/*.sql, src/**/*.test.ts or *.md. Leave out for all files."
        ]
        return [
            tool("list_files", "List the paths of the project's files.", ["glob": glob], required: []),
            tool(
                "search_files", "Search the project's files for a pattern. Returns path:line:text for each match.",
                [
                    "pattern": ["type": "string", "description": "An extended regular expression, matched line by line."],
                    "glob": glob,
                    "ignore_case": ["type": "boolean"],
                    "context_lines": ["type": "integer", "description": "Lines to show around each match, 0 to 20."],
                    "paths_only": ["type": "boolean", "description": "Return only the paths of the files that match."]
                ],
                required: ["pattern"]
            ),
            tool(
                "read_file", "Read a file of the project, with line numbers. A long file comes in parts.",
                [
                    "path": ["type": "string", "description": "The file's path in the project."],
                    "start_line": ["type": "integer", "description": "The first line to read, 1 if left out."],
                    "line_count": ["type": "integer", "description": "How many lines to read, as many as fit if left out."]
                ],
                required: ["path"]
            )
        ]
    }

    /// What a model gets back. An error is told in words too, so that it can try something else.
    func answer(_ name: String, _ arguments: [String: Any]) -> (text: String, isError: Bool) {
        do {
            return (try call(name, arguments), false)
        } catch {
            return ((error as? Failure)?.message ?? error.localizedDescription, true)
        }
    }

    private func call(_ name: String, _ arguments: [String: Any]) throws -> String {
        func number(_ key: String) -> Int? {
            (arguments[key] as? NSNumber)?.intValue
        }
        func text(_ key: String) -> String? {
            (arguments[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        func required(_ key: String) throws -> String {
            guard let value = text(key) else {
                throw Failure(message: "\(name) needs \(key).")
            }
            return value
        }

        let schema = Self.definitions.first { $0["name"] as? String == name }?["inputSchema"] as? [String: Any]
        let known = (schema?["properties"] as? [String: Any])?.keys.sorted() ?? []
        // Said, because one that is ignored looks as if it worked.
        if !known.isEmpty, let unknown = arguments.keys.sorted().first(where: { !known.contains($0) }) {
            throw Failure(message: "\(name) has no \(unknown). It takes \(known.joined(separator: ", ")).")
        }

        switch name {
        case "list_files":
            let matches = matching(text("glob"))
            return matches.isEmpty ? "No files match." : fitted(matches, hint: "Use a narrower glob.")
        case "search_files":
            return try search(
                try required("pattern"), in: matching(text("glob")), ignoreCase: arguments["ignore_case"] as? Bool == true,
                context: min(20, max(0, number("context_lines") ?? 0)), pathsOnly: arguments["paths_only"] as? Bool == true
            )
        case "read_file":
            return try read(try required("path"), from: max(1, number("start_line") ?? 1), count: number("line_count").map { max(1, $0) })
        default:
            throw Failure(message: "There is no tool called \(name). There are \(Self.names.joined(separator: ", ")).")
        }
    }

    private func matching(_ glob: String?) -> [String] {
        guard var glob else {
            return files
        }
        if glob.hasPrefix("./") {
            glob.removeFirst(2)
        }
        if glob.hasSuffix("/") {
            glob += "*"
        }
        // `**/` also stands for no folder at all, which the system's own matching does not know.
        let patterns = [glob, glob.replacingOccurrences(of: "**/", with: "")]
        let byName = !glob.contains("/")
        return files.filter { path in
            let candidate = byName ? (path as NSString).lastPathComponent : path
            return patterns.contains { fnmatch($0, candidate, 0) == 0 }
        }
    }

    /// Whole lines, as many as fit, and what to do about the rest.
    private func fitted(_ lines: [String], hint: String) -> String {
        var size = 0
        var kept: [String] = []
        for line in lines {
            size += line.utf8.count + 1
            guard size <= Self.outputLimit else {
                return kept.joined(separator: "\n") + "\n(There is more. \(hint))"
            }
            kept.append(line)
        }
        return kept.joined(separator: "\n")
    }

    private func search(_ pattern: String, in files: [String], ignoreCase: Bool, context: Int, pathsOnly: Bool) throws -> String {
        var options = ["-nHIE"]
        if ignoreCase { options.append("-i") }
        if pathsOnly { options.append("-l") }
        if context > 0, !pathsOnly { options += ["-C", "\(context)"] }

        // In parts, side by side: an agent searches dozens of times, and there is a limit to the length of a command.
        let size = min(2_000, max(100, files.count / 8 + 1))
        let parts = stride(from: 0, to: files.count, by: size).map { Array(files[$0..<min(files.count, $0 + size)]) }
        let command = options + ["-e", pattern, "--"]
        let lines = try inParallel(parts) { part in Result { try runGrep(command + part) } }.flatMap { output in
            try output.get().split(separator: "\n").map { $0.utf8.count > 400 && $0.count > 400 ? $0.prefix(400) + "…" : String($0) }
        }
        return lines.isEmpty ? "No matches." : fitted(lines, hint: "Use a narrower pattern or glob.")
    }

    private func runGrep(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.environment = ["LC_ALL": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()

        let deadline = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: deadline)
        defer { deadline.cancel() }
        var data = Data()
        while case let part = output.fileHandleForReading.availableData, !part.isEmpty {
            data.append(part)
            if data.count > 4 * Self.outputLimit {
                // Closed as well, because a search that nobody reads would wait to write for ever.
                try? output.fileHandleForReading.close()
                process.terminate()
                break
            }
        }
        let problem = data.isEmpty ? String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) : ""
        process.waitUntilExit()
        // 1 means that nothing matched.
        if data.isEmpty, process.terminationReason == .uncaughtSignal {
            throw Failure(message: "The search took too long. Use a simpler pattern or a narrower glob.")
        }
        if data.isEmpty, process.terminationStatus > 1 {
            throw Failure(message: "The search failed. \(problem.prefix(300))")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func read(_ path: String, from start: Int, count: Int?) throws -> String {
        // Only a path from the list is opened, so `..`, full paths and links lead nowhere.
        let names = [path, path.hasPrefix("./") ? String(path.dropFirst(2)) : path]
        guard let file = names.first(where: { name in files.contains(name) }) else {
            throw Failure(message: "There is no file \(path) in the project at this commit.")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(file))
        guard !data.prefix(8_000).contains(0) else {
            throw Failure(message: "\(file) is not a text file.")
        }
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        guard start <= lines.count else {
            throw Failure(message: "\(file) has \(lines.count) lines.")
        }

        var size = 0
        var shown: [String] = []
        for index in (start - 1)..<min(lines.count, start - 1 + (count ?? lines.count)) {
            let line = "\(index + 1)\t\(lines[index].prefix(4_000))"
            size += line.utf8.count + 1
            guard size <= Self.outputLimit else { break }
            shown.append(line)
        }
        let last = start - 1 + shown.count
        return shown.joined(separator: "\n") + (last < lines.count ? "\n(Line \(last) of \(lines.count).)" : "")
    }
}

/// The command that offers the tools, for a provider to start. It runs inside the provider's own sandbox.
struct ProjectToolServer {
    let command = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).path
    let arguments: [String]

    init(projectURL: URL) {
        arguments = ["project-tools", projectURL.path]
    }

    /// Where a provider starts: a folder of the run with nothing in it. Some take a file such as AGENTS.md in the folder
    /// they start in for instructions, and the project's own would then steer its review.
    static func emptyFolder(in runURL: URL) throws -> URL {
        let folder = runURL.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// In the form that Claude, Cursor and Antigravity share.
    func configuration(_ extra: [String: Any] = [:]) throws -> Data {
        let server = ["command": command, "args": arguments].merging(extra) { $1 }
        return try JSONSerialization.data(
            withJSONObject: ["mcpServers": [ProjectTools.serverName: server]], options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }
}

/// Offers the tools to the provider's command that started this process, as an MCP server on its input and output.
func runProjectToolServer(root: String) {
    let tools = ProjectTools(root: URL(fileURLWithPath: root))
    func send(_ id: Any, _ content: [String: Any]) {
        let message = ["jsonrpc": "2.0", "id": id].merging(content) { $1 }
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else {
            return
        }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }

    while let line = readLine() {
        // A message without an id is a notice, which gets no answer.
        guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let method = message["method"] as? String, let id = message["id"] else {
            continue
        }
        let parameters = message["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            send(id, ["result": [
                "protocolVersion": "2025-06-18", "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": ProjectTools.serverName, "version": "1"]
            ] as [String: Any]])
        case "ping":
            send(id, ["result": [String: Any]()])
        case "tools/list":
            send(id, ["result": ["tools": ProjectTools.definitions]])
        case "tools/call":
            let (text, isError) = tools.answer(parameters["name"] as? String ?? "", parameters["arguments"] as? [String: Any] ?? [:])
            send(id, ["result": ["content": [["type": "text", "text": text]], "isError": isError] as [String: Any]])
        default:
            send(id, ["error": ["code": -32601, "message": "There is no \(method)."] as [String: Any]])
        }
    }
}
