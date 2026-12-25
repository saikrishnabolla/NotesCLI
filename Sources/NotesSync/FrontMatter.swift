import Foundation

public struct MarkdownFile: Equatable, Sendable {
    public var noteID: String?
    public var title: String
    public var modified: Date?
    public var body: String

    public init(noteID: String?, title: String, modified: Date?, body: String) {
        self.noteID = noteID
        self.title = title
        self.modified = modified
        self.body = body
    }

    private static func split(_ text: String) -> (header: Substring, body: Substring)? {
        guard text.hasPrefix("---\n"), let end = text.range(of: "\n---\n", range: text.index(text.startIndex, offsetBy: 4)..<text.endIndex) else {
            return nil
        }
        return (text[text.index(text.startIndex, offsetBy: 4)..<end.lowerBound], text[end.upperBound...])
    }

    private static func field(_ line: Substring) -> (key: String, value: String)? {
        // Nested fields belong to the user's metadata, even if named notes-id or title.
        guard line.first?.isWhitespace == false, let colon = line.firstIndex(of: ":") else { return nil }
        return (String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
    }

    public static func parse(_ text: String, fallbackTitle: String) -> MarkdownFile {
        parseWithIDCheck(text, fallbackTitle: fallbackTitle).file
    }

    static func parseWithIDCheck(_ text: String, fallbackTitle: String) -> (file: MarkdownFile, duplicateID: Bool) {
        guard let (header, body) = split(text) else {
            return (MarkdownFile(noteID: nil, title: fallbackTitle, modified: nil, body: text), false)
        }
        var values: [String: String] = [:]
        var duplicateID = false
        for line in header.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let (key, value) = field(line) else { continue }
            if key == "notes-id", values[key] != nil { duplicateID = true }
            values[key] = value
        }
        func scalar(_ key: String) -> String? {
            guard let raw = values[key], !raw.isEmpty, raw != "null" else { return nil }
            if raw.hasPrefix("\"") || raw.hasPrefix("[") {
                return (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed])) as? String
            }
            return raw
        }
        let file = MarkdownFile(noteID: duplicateID ? nil : scalar("notes-id"), title: scalar("title") ?? fallbackTitle,
                                modified: scalar("modified").flatMap(ISO8601DateFormatter().date), body: String(body))
        return (file, duplicateID)
    }

    public func rendered() -> String { rendered(preservingHeaderFrom: nil) }

    func rendered(preservingHeaderFrom source: String?) -> String {
        let encoder = JSONEncoder()
        func quoted(_ value: String) -> String {
            String(decoding: (try? encoder.encode(value)) ?? Data("\"\"".utf8), as: UTF8.self)
        }
        let date = modified.map { ISO8601DateFormatter().string(from: $0) } ?? "null"
        let id = noteID.map(quoted) ?? "null"
        let fields = [("notes-id", id), ("title", quoted(title)), ("modified", date)]
        var lines = source.flatMap { Self.split($0)?.header }.map {
            $0.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        } ?? []
        var seen = Set<String>()
        for index in lines.indices {
            guard let (key, _) = Self.field(lines[index][...]), let (_, value) = fields.first(where: { $0.0 == key }) else { continue }
            lines[index] = "\(key): \(value)"
            seen.insert(key)
        }
        for (key, value) in fields where !seen.contains(key) { lines.append("\(key): \(value)") }
        return "---\n" + lines.joined(separator: "\n") + "\n---\n" + body
    }
}
