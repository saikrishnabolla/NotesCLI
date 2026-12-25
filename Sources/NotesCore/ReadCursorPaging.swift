import Foundation

public struct NotePage: Encodable, Sendable {
    public var notes: [NoteSummary]
    public var nextCursor: String?
}

public enum ReadCursorPaging {
    // Date stores seconds since 2001. Converting to Unix seconds before paging can
    // round two adjacent modification dates to the same value.
    private static func dateKey(_ date: Date?) -> String {
        String(date?.timeIntervalSinceReferenceDate ?? -Double.greatestFiniteMagnitude)
    }

    public static func payload(_ note: NoteSummary, sort: NoteSort) -> StableCursorPayload {
        let key: String
        let secondary: String?
        switch sort {
        case .modified: key = dateKey(note.modified); secondary = nil
        case .created: key = dateKey(note.created); secondary = nil
        case .opened: key = dateKey(note.lastOpened); secondary = dateKey(note.modified)
        case .title: key = note.title; secondary = nil
        case .display: key = String(note.displayOrder ?? Double.greatestFiniteMagnitude); secondary = nil
        }
        return StableCursorPayload(sort: sort.rawValue, key: key, secondary: secondary, id: note.id.uuid, version: 2)
    }

    private static func position(_ cursor: String, sort: NoteSort) throws -> StableCursorPayload {
        var value = try StableCursor.decode(cursor)
        guard value.sort == sort.rawValue else { throw NotesError("invalid_cursor", "The cursor uses a different sort order.") }
        guard value.version == nil || value.version == 2 else { throw NotesError("invalid_cursor", "Unknown cursor version.") }
        func date(_ text: String?) throws -> String {
            guard let text, let seconds = Double(text), seconds.isFinite else { throw NotesError("invalid_cursor", "The cursor date is invalid.") }
            return value.version == nil ? dateKey(Date(timeIntervalSince1970: seconds)) : text
        }
        switch sort {
        case .modified, .created: value.key = try date(value.key)
        case .opened:
            value.key = try date(value.key)
            value.secondary = try date(value.secondary)
        case .display:
            guard Double(value.key)?.isFinite == true else { throw NotesError("invalid_cursor", "Invalid display order.") }
        case .title: break
        }
        return value
    }

    public static func page(_ reader: any NotesReading, query: NoteQuery, sort: NoteSort, cursor: String?, limit: Int?) throws -> NotePage {
        var query = query
        let position = try cursor.map { try Self.position($0, sort: sort) }
        let sqliteOrder = reader is any IndexSnapshotSource
        let ordered = sqliteOrder && sort == .modified
        if ordered, let position {
            guard let date = Double(position.key) else { throw NotesError("invalid_cursor", "The cursor date is invalid.") }
            query.afterModified = (date, position.id)
        }
        if (ordered || position == nil), let limit, limit < Int.max { query.limit = limit + 1 }
        var values = try reader.notes(query, sort: sort)
        if let position, !ordered {
            values = values.filter { follows(payload($0, sort: sort), position, ascendingIDs: sqliteOrder) }
        }
        let count = limit ?? values.count
        let selected = Array(values.prefix(count))
        let next = selected.count < values.count ? try selected.last.map { try StableCursor.encode(payload($0, sort: sort)) } : nil
        return NotePage(notes: selected, nextCursor: next)
    }

    public static func fuzzyPage(_ ranked: [(summary: NoteSummary, score: Int)], cursor: String?, limit: Int?) throws -> NotePage {
        func payload(_ value: (summary: NoteSummary, score: Int)) -> StableCursorPayload {
            StableCursorPayload(sort: "fuzzy", key: String(value.score), id: value.summary.id.uuid)
        }
        var values = ranked
        if let cursor {
            let decoded = try StableCursor.decode(cursor)
            guard decoded.sort == "fuzzy", let oldScore = Int(decoded.key) else { throw NotesError("invalid_cursor", "The cursor is not a fuzzy-search cursor.") }
            values = values.filter { value in
                let score = value.score
                return score < oldScore || (score == oldScore && value.summary.id.uuid > decoded.id)
            }
        }
        let selected = Array(values.prefix(limit ?? values.count))
        let next = selected.count < values.count ? try selected.last.map { try StableCursor.encode(payload($0)) } : nil
        return NotePage(notes: selected.map(\.summary), nextCursor: next)
    }

    private static func follows(_ candidate: StableCursorPayload, _ cursor: StableCursorPayload, ascendingIDs: Bool) -> Bool {
        let laterID = ascendingIDs ? candidate.id > cursor.id : candidate.id < cursor.id
        switch NoteSort(rawValue: cursor.sort) ?? .modified {
        case .modified, .created:
            let left = Double(candidate.key) ?? 0, right = Double(cursor.key) ?? 0
            return left < right || (left == right && laterID)
        case .opened:
            let left = Double(candidate.key) ?? 0, right = Double(cursor.key) ?? 0
            let leftSecondary = Double(candidate.secondary ?? "") ?? 0, rightSecondary = Double(cursor.secondary ?? "") ?? 0
            return left < right || (left == right && (leftSecondary < rightSecondary || (leftSecondary == rightSecondary && laterID)))
        case .title:
            let order = NoteTitleOrder.compare(candidate.key, cursor.key)
            return order == .orderedDescending || (order == .orderedSame && candidate.id > cursor.id)
        case .display:
            let left = Double(candidate.key) ?? 0, right = Double(cursor.key) ?? 0
            return left > right || (left == right && candidate.id > cursor.id)
        }
    }
}
