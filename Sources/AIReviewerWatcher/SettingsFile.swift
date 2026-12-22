import Foundation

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
