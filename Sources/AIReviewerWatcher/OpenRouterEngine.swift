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

struct OpenRouterChatRequest: Codable {
    let model: String
    let messages: [OpenRouterChatMessage]
    let temperature: Double
}

struct OpenRouterChatMessage: Codable {
    let role: String
    let content: String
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

func runOpenRouterExecution(
    config: AppConfig,
    bundleURL: URL,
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

    let resolvedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        ? model!.trimmingCharacters(in: .whitespacesAndNewlines)
        : config.resolvedOpenRouterModel
    guard let endpointURL = URL(string: "https://openrouter.ai/api/v1/chat/completions") else {
        throw AIReviewerError.invalidConfig("OpenRouter endpoint URL is invalid")
    }

    try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let requestPayload = OpenRouterChatRequest(
        model: resolvedModel,
        messages: [
            OpenRouterChatMessage(role: "user", content: prompt)
        ],
        temperature: 0
    )
    let requestData = try JSONEncoder().encode(requestPayload)

    var request = URLRequest(url: endpointURL)
    request.httpMethod = "POST"
    request.timeoutInterval = TimeInterval(config.runTimeoutSeconds)
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("AI Reviewer", forHTTPHeaderField: "X-Title")
    request.httpBody = requestData

    var logLines = [
        "openrouter",
        "endpoint: \(endpointURL.absoluteString)",
        "model: \(resolvedModel)",
        "promptBytes: \(prompt.utf8.count)"
    ]

    let semaphore = DispatchSemaphore(value: 0)
    let resultBox = URLSessionResultBox()
    let task = URLSession.shared.dataTask(with: request) { data, urlResponse, error in
        resultBox.store(data: data, response: urlResponse, error: error)
        semaphore.signal()
    }

    task.resume()
    if semaphore.wait(timeout: .now() + .seconds(config.runTimeoutSeconds)) == .timedOut {
        task.cancel()
        logLines.append("error: OpenRouter request timed out after \(config.runTimeoutSeconds) seconds")
        try writeData(Data(logLines.joined(separator: "\n").utf8), to: logURL)
        throw AIReviewerError.commandFailed("OpenRouter request timed out after \(config.runTimeoutSeconds) seconds")
    }

    let (responseData, response, responseError) = resultBox.snapshot()
    if let responseError {
        logLines.append("error: \(responseError)")
        try writeData(Data(logLines.joined(separator: "\n").utf8), to: logURL)
        throw AIReviewerError.commandFailed("OpenRouter request failed: \(responseError)")
    }

    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
    logLines.append("status: \(statusCode)")
    if !responseData.isEmpty {
        logLines.append("responseBytes: \(responseData.count)")
        logLines.append(openRouterPreview(of: responseData, without: apiKey))
    }
    try writeData(Data(logLines.joined(separator: "\n").utf8), to: logURL)

    guard (200..<300).contains(statusCode) else {
        let body = String(data: responseData, encoding: .utf8) ?? ""
        let tail = body.split(separator: "\n").suffix(20).joined(separator: "\n")
        let error = (try? JSONDecoder().decode(OpenRouterChatResponse.self, from: responseData))?.error
        throw openRouterFailure(status: statusCode, message: error?.message ?? tail)
    }

    try writeData(Data(openRouterAnswer(in: responseData).utf8), to: outputURL)
    guard FileManager.default.fileExists(atPath: outputURL.path) else {
        throw AIReviewerError.missingPath(outputURL.path)
    }
}
