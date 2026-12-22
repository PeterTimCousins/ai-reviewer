import Foundation

// Where each engine's model list comes from. Codex and Claude Code keep their own list on disk, which is read directly.
// Antigravity and Cursor only print theirs, so the last good answer is saved beside the config. The built-in lists in
// ModelChoices.swift are used only until an engine has reported its own.

// MARK: Claude Code

private struct ClaudeModelCatalogFile: Decodable {
    struct Catalog: Decodable {
        let config: Config?
    }
    struct Config: Decodable {
        let models: [ClaudeCatalogModel]?
    }
    let fetchedAt: Double?
    let catalog: Catalog?
}

struct ClaudeCatalogModel: Decodable {
    struct Runtime: Decodable {
        let effortLevels: [String]?

        enum CodingKeys: String, CodingKey {
            case effortLevels = "effort_levels"
        }
    }
    let id: String
    let disabled: Bool?
    let runtime: Runtime?
}

/// The models Claude Code last fetched for its own picker, or an empty list. The file is undocumented, so anything
/// unexpected counts as "no list" and the caller falls back. With several accounts, the newest list wins.
func claudeCatalogModels() -> [ClaudeCatalogModel] {
    let directory = URL(fileURLWithPath: expandedPath("~/.claude/cache/model-catalog"), isDirectory: true)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    let catalogs = names.filter { $0.hasSuffix("-cc.json") }.compactMap { name -> (Double, [ClaudeCatalogModel])? in
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
              let file = try? JSONDecoder().decode(ClaudeModelCatalogFile.self, from: data) else {
            return nil
        }
        let models = (file.catalog?.config?.models ?? []).filter { $0.id.hasPrefix("claude-") && $0.disabled != true }
        return models.isEmpty ? nil : (file.fetchedAt ?? 0, models)
    }
    return catalogs.max { $0.0 < $1.0 }?.1 ?? []
}

// MARK: Lists printed by a command

private struct SavedModelList: Codable {
    var fetchedAt: Date
    var models: [String]
}

private func savedModelListsURL() -> URL {
    appSupportURL().appendingPathComponent("model-lists.json")
}

private func savedModelLists() -> [String: SavedModelList] {
    guard let data = try? Data(contentsOf: savedModelListsURL()) else {
        return [:]
    }
    return (try? JSONDecoder().decode([String: SavedModelList].self, from: data)) ?? [:]
}

func savedModels(for provider: AIProvider) -> [String]? {
    guard let models = savedModelLists()[provider.rawValue]?.models, !models.isEmpty else {
        return nil
    }
    return models
}

/// The engine's own model IDs from text with one `id  description` per line. Other vendors' models and any headings
/// are dropped.
func modelIDs(inListing text: String, for provider: AIProvider) -> [String] {
    var seen = Set<String>()
    return text.split(whereSeparator: \.isNewline).compactMap { line in
        guard let id = line.split(whereSeparator: \.isWhitespace).first.map(String.init),
              id.range(of: #"^[a-z0-9][a-z0-9.-]*$"#, options: .regularExpression) != nil,
              modelIsCompatible(id, with: provider),
              seen.insert(id).inserted else {
            return nil
        }
        return id
    }
}

func modelListNeedsRefresh(for provider: AIProvider) -> Bool {
    guard provider == .antigravity || provider == .cursor else {
        return false
    }
    guard let saved = savedModelLists()[provider.rawValue] else {
        return true
    }
    return abs(saved.fetchedAt.timeIntervalSinceNow) > 600
}

/// Asks the engine's command for its models and saves them. Can take several seconds, so call it off the main thread.
/// A failure keeps the previous list. Signed-out engines are not asked, because the command could open a sign-in page.
func refreshModelList(for provider: AIProvider, config: AppConfig) {
    let listing: String?
    switch provider {
    case .antigravity:
        guard antigravitySignInExists(), let executable = try? resolveAntigravityExecutable() else {
            return
        }
        listing = captureCommandOutput(executable, ["models"])
    case .cursor:
        let apiKey = resolvedCursorAPIKey(config: config)
        guard apiKey != nil || cursorAuthMaterialExists(at: config.resolvedCursorHome),
              let executable = try? resolveCursorAgentExecutable() else {
            return
        }
        var environment = ["CURSOR_HOME": expandedPath(config.resolvedCursorHome)]
        environment["CURSOR_API_KEY"] = apiKey
        listing = captureCommandOutput(executable, ["models"], environment: environment)
    case .codex, .claude, .openrouter:
        return
    }

    let models = modelIDs(inListing: listing ?? "", for: provider)
    guard !models.isEmpty else {
        return
    }
    var lists = savedModelLists()
    lists[provider.rawValue] = SavedModelList(fetchedAt: Date(), models: models)
    if let data = try? JSONEncoder().encode(lists) {
        try? FileManager.default.createDirectory(at: appSupportURL(), withIntermediateDirectories: true)
        try? writePrivateFile(data, to: savedModelListsURL())
    }
}

/// The list for a command-line caller, which can wait. Naming models only asks the engine again when one of them is
/// missing, so a model released since the last check is accepted without slowing down every other call.
func currentModels(for provider: AIProvider, config: AppConfig, naming names: [String]? = nil) -> [String] {
    let known = availableModels(for: provider, config: config)
    let shouldRefresh: Bool
    if let names {
        shouldRefresh = names.contains { modelIsCompatible($0, with: provider) && !known.contains($0) }
    } else {
        shouldRefresh = modelListNeedsRefresh(for: provider)
    }
    guard shouldRefresh else {
        return known
    }
    refreshModelList(for: provider, config: config)
    return availableModels(for: provider, config: config)
}
