import Foundation

// Asking OpenRouter, over HTTPS.

func resolvedOpenRouterAPIKey(config: AppConfig) -> String? {
    if let configured = configuredSecret(.openRouterAPIKey, config: config) {
        return configured
    }

    let raw = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let key = raw, !key.isEmpty else {
        return nil
    }
    return key
}

struct OpenRouterChatMessage: Codable {
    let role: String
    let content: String?
}

struct OpenRouterChatResponse: Codable {
    let choices: [OpenRouterChatChoice]?
    let error: OpenRouterAPIError?
}

struct OpenRouterChatChoice: Codable {
    let message: OpenRouterChatMessage?
    let finish_reason: String?
}

struct OpenRouterAPIError: Codable {
    let message: String?
    let code: Int?
}

/// What went wrong in words that say whether it stops every review: a refused key and an empty account do.
func openRouterFailure(status: Int, message: String) -> AIReviewerError {
    switch status {
    case 401: return .commandFailed("OpenRouter is not authenticated, because it refused the key.\n\(message)")
    case 402: return .commandFailed("OpenRouter usage limit reached, because there are no credits left.\n\(message)")
    case 429: return .commandFailed("OpenRouter rate limit reached.\n\(message)")
    default: return .commandFailed("OpenRouter exited with HTTP \(status)\n\(message)")
    }
}

/// The answer in a response. One that was cut short is not an answer: what is missing could be the worst of it.
func openRouterAnswer(in response: Data) throws -> String {
    let decoded = try JSONDecoder().decode(OpenRouterChatResponse.self, from: response)
    if let error = decoded.error {
        throw openRouterFailure(status: error.code ?? 200, message: error.message ?? "It did not say why.")
    }
    let choice = decoded.choices?.first
    if let reason = choice?.finish_reason, reason != "stop" {
        throw AIReviewerError.commandFailed("OpenRouter ended the answer before it was complete (\(reason))")
    }
    guard let content = choice?.message?.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw AIReviewerError.commandFailed("OpenRouter response did not include a review message")
    }
    return content
}

/// The start of a response, for the log. The key goes first, because half of one could not be recognised later.
func openRouterPreview(of response: Data, without key: String) -> String {
    String(removing([key], from: String(decoding: response, as: UTF8.self)).prefix(4_000))
}

/// Only a check on this Mac can stand in for OpenRouter: the key goes along.
private func openRouterEndpoint() -> URL {
    let other = ProcessInfo.processInfo.environment["AI_REVIEWER_OPENROUTER_URL"].flatMap(URL.init(string:))
    return other?.host == "127.0.0.1" ? other! : URL(string: "https://openrouter.ai/api/v1/chat/completions")!
}

private func askOpenRouter(_ body: [String: Any], key: String, before deadline: Date) throws -> (status: Int, data: Data) {
    var request = URLRequest(url: openRouterEndpoint())
    request.httpMethod = "POST"
    request.timeoutInterval = max(1, deadline.timeIntervalSinceNow)
    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("AI Reviewer", forHTTPHeaderField: "X-Title")
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let semaphore = DispatchSemaphore(value: 0)
    let resultBox = URLSessionResultBox()
    let task = URLSession.shared.dataTask(with: request) { data, urlResponse, error in
        resultBox.store(data: data, response: urlResponse, error: error)
        semaphore.signal()
    }
    task.resume()
    if semaphore.wait(timeout: .now() + max(1, deadline.timeIntervalSinceNow)) == .timedOut {
        task.cancel()
        throw AIReviewerError.commandFailed("OpenRouter request timed out")
    }
    let (data, response, error) = resultBox.snapshot()
    if let error {
        throw AIReviewerError.commandFailed("OpenRouter request failed: \(error)")
    }
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
}

/// The other providers' commands use the project tools by themselves. OpenRouter only answers, so here this app runs what
/// the model asks for and sends back what it found, until there is an answer.
func runOpenRouterExecution(
    config: AppConfig,
    projectURL: URL,
    prompt: String,
    model: String?,
    outputURL: URL,
    logURL: URL,
    keys: SuppliedKeys
) throws {
    guard let apiKey = resolvedOpenRouterAPIKey(config: config) else {
        // As for Claude: says so when it is the keychain that is locked.
        _ = try storedSecret(.openRouterAPIKey)
        throw AIReviewerError.invalidConfig(
            "OpenRouter API key not configured. Set OPENROUTER_API_KEY before launching AI Reviewer, or add an OpenRouter API key under Settings, Providers."
        )
    }
    keys.add(apiKey)

    let chosen = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let resolvedModel = chosen.isEmpty ? config.resolvedOpenRouterModel : chosen
    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    var logLines = ["openrouter", "model: \(resolvedModel)", "promptBytes: \(prompt.utf8.count)"]
    defer { try? writeData(Data(logLines.joined(separator: "\n").utf8), to: logURL) }

    let project = ProjectTools(root: projectURL)
    let tools = ProjectTools.definitions.map { tool -> [String: Any] in
        ["type": "function", "function": [
            "name": tool["name"], "description": tool["description"], "parameters": tool["inputSchema"]
        ].compactMapValues { $0 }]
    }
    let deadline = Date().addingTimeInterval(TimeInterval(config.runTimeoutSeconds))
    var messages: [[String: Any]] = [["role": "user", "content": prompt]]
    let mostTurns = 60
    for turn in 1...mostTurns {
        // It has to answer in the end, with what it knows by then.
        let body: [String: Any] = [
            "model": resolvedModel, "messages": messages, "temperature": 0, "tools": tools,
            "tool_choice": turn == mostTurns ? "none" : "auto"
        ]
        let (status, data) = try askOpenRouter(body, key: apiKey, before: deadline)
        logLines.append("turn \(turn): HTTP \(status), \(data.count) bytes")
        guard (200..<300).contains(status) else {
            logLines.append(openRouterPreview(of: data, without: apiKey))
            let error = (try? JSONDecoder().decode(OpenRouterChatResponse.self, from: data))?.error
            let tail = String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(20).joined(separator: "\n")
            throw openRouterFailure(status: status, message: error?.message ?? tail)
        }
        let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let message = (response?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any]
        guard let message, let calls = message["tool_calls"] as? [[String: Any]], !calls.isEmpty else {
            logLines.append(openRouterPreview(of: data, without: apiKey))
            try writeData(Data(openRouterAnswer(in: data).utf8), to: outputURL)
            return
        }
        messages.append(message)
        for call in calls {
            let function = call["function"] as? [String: Any]
            let name = function?["name"] as? String ?? ""
            let given = function?["arguments"] as? String ?? ""
            logLines.append("  \(name) \(given.prefix(300))")
            let arguments = (try? JSONSerialization.jsonObject(with: Data(given.utf8))) as? [String: Any]
            messages.append(["role": "tool", "tool_call_id": call["id"] as? String ?? "", "content": project.answer(name, arguments ?? [:]).text])
        }
    }
    throw AIReviewerError.commandFailed("OpenRouter did not answer after \(mostTurns) turns")
}
