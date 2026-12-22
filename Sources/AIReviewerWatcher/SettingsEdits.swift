import Foundation

// The window never writes "everything the form shows" to the config. It works out what the person changed since
// the form was filled in and applies only that to the file as it is now. Opening a page therefore changes nothing,
// and a setting changed in Terminal meanwhile survives.

/// A config as plain keys and values, which is what edits are compared by.
func settingsObject(_ config: AppConfig) -> [String: Any] {
    guard let data = try? JSONEncoder().encode(config),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return [:]
    }
    return object
}

func sameSettings(_ first: Any?, _ second: Any?) -> Bool {
    switch (first, second) {
    case (nil, nil):
        return true
    case (let first?, let second?):
        return (first as AnyObject).isEqual(second as AnyObject)
    default:
        return false
    }
}

/// `current` with every difference between `base` and `edited` applied to it, key by key at any depth.
func applyingEdits(from base: [String: Any], to edited: [String: Any], onto current: [String: Any]) -> [String: Any] {
    var result = current
    for key in Set(base.keys).union(edited.keys) where !sameSettings(base[key], edited[key]) {
        let before = base[key] as? [String: Any]
        let after = edited[key] as? [String: Any]
        if before != nil || after != nil, before != nil || base[key] == nil, after != nil || edited[key] == nil {
            let merged = applyingEdits(from: before ?? [:], to: after ?? [:], onto: current[key] as? [String: Any] ?? [:])
            result[key] = merged.isEmpty ? nil : merged
        } else {
            result[key] = edited[key]
        }
    }
    return result
}

func configFromSettings(_ object: [String: Any]) throws -> AppConfig {
    do {
        return try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: object))
    } catch {
        throw AIReviewerError.invalidConfig(describeDecodingError(error))
    }
}

/// Which setting is wrong, instead of "the data isn't in the correct format".
func describeDecodingError(_ error: Error) -> String {
    func place(_ context: DecodingError.Context) -> String {
        context.codingPath.isEmpty ? "the file" : "'" + context.codingPath.map(\.stringValue).joined(separator: ".") + "'"
    }
    switch error {
    case DecodingError.typeMismatch(let type, let context):
        return "\(place(context)) should be \(type)"
    case DecodingError.valueNotFound(_, let context):
        return "\(place(context)) has no value"
    case DecodingError.keyNotFound(let key, _):
        return "'\(key.stringValue)' is missing"
    case DecodingError.dataCorrupted(let context):
        let detail = (context.underlyingError as NSError?)?.userInfo["NSDebugDescription"] as? String
        return "\(place(context)) is not valid JSON" + (detail.map { " (\($0))" } ?? "")
    default:
        return error.localizedDescription
    }
}

/// Puts an unreadable config aside, so that starting over never destroys it.
func setAsideConfig(_ url: URL) throws -> URL {
    let copy = url.deletingLastPathComponent()
        .appendingPathComponent("\(url.lastPathComponent).unreadable-\(timestampForFilename())")
    try FileManager.default.moveItem(at: url, to: copy)
    return copy
}
