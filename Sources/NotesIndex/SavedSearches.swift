import Foundation
import NotesCore
import Darwin

/// Separate from the derived index so clearing or rebuilding it keeps the user's searches.
public struct SavedSearches: Sendable {
    private let directory: URL
    public init(directory: URL) { self.directory = directory }
    private let file = "searches.json"

    public func list() throws -> [String: String] {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dir < 0 && errno == ENOENT { return [:] }
        guard dir >= 0 else { throw NotesError("search_read_failed", "Cannot open the saved searches directory.") }
        defer { close(dir) }
        return try read(in: dir)
    }

    private func read(in dir: Int32) throws -> [String: String] {
        let fd = openat(dir, file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return [:] }
        guard fd >= 0 else { throw NotesError("search_read_failed", "Cannot open saved searches.") }
        defer { close(fd) }
        guard isOwnedFile(fd) else { throw NotesError("search_read_failed", "Expected a regular saved searches file owned by this user.") }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    private func isOwnedFile(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1
    }

    public func query(named name: String) throws -> String {
        guard let query = try list()[name] else { throw NotesError("search_not_found", "No saved search named \(name).") }
        return query
    }

    public func set(_ name: String, query: String?) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 100,
              !name.contains(where: \.isNewline), !name.utf8.contains(0), (query?.utf8.count ?? 0) <= 8192 else {
            throw NotesError("invalid_search", "Use a name of 1 to 100 characters and a query of up to 8 KB.")
        }
        if let query { try LocalNotesIndex.validateQuery(query) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw NotesError("search_save_failed", "Cannot open the saved searches directory.") }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), fchmod(dir, 0o700) == 0 else {
            throw NotesError("search_save_failed", "Cannot make the saved searches directory private.")
        }
        let fd = openat(dir, "searches.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw NotesError("search_save_failed", "Cannot open the saved searches lock.") }
        defer { close(fd) }
        guard isOwnedFile(fd), fchmod(fd, 0o600) == 0, flock(fd, LOCK_EX) == 0 else {
            throw NotesError("search_save_failed", "Cannot lock saved searches.")
        }
        var values = try read(in: dir)
        if query == nil && values[name] == nil { throw NotesError("search_not_found", "No saved search named \(name).") }
        values[name] = query
        let data = try JSONEncoder().encode(values)
        // Give the temporary file its final permissions before writing any queries.
        let temp = ".searches-\(UUID().uuidString).tmp"
        let output = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw NotesError("search_save_failed", "Cannot create a private saved searches file.") }
        defer { unlinkat(dir, temp, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(dir, temp, dir, file) == 0 else { throw NotesError("search_save_failed", "Cannot replace saved searches.") }
    }
}
