import Foundation
import NotesCore

enum InstalledFileCategory: String, Codable {
    case config
    case runtime
}

struct MCPInstallRecord: Codable, Equatable {
    var client: String
    var readOnly: Bool
    var allowNative: Bool
    var entry: MCPEntryOwnership?
    var mode: String?
}

struct MCPEntryOwnership: Codable, Equatable {
    var format: String
    var canonicalValue: String
}

struct InstalledFileRecord: Codable, Equatable {
    var path: String
    var category: InstalledFileCategory
}

struct InstallManifestDocument: Codable {
    var schemaVersion = 1
    var owner = "NotesCLI"
    var mcpClients: [MCPInstallRecord] = []
    var files: [InstalledFileRecord] = []
}

enum InstallManifest {
    static func url(in home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/NotesCLI/install-manifest.json")
    }

    static var url: URL { url(in: MCPConfiguration.home) }
    static var applicationSupport: URL { url.deletingLastPathComponent() }

    static func recordMCPClient(_ client: MCPClient, readOnly: Bool, allowNative: Bool,
                                entry: MCPEntryOwnership? = nil, mode: String? = nil) throws {
        var manifest = try load()
        manifest.mcpClients.removeAll { $0.client == client.rawValue }
        manifest.mcpClients.append(MCPInstallRecord(client: client.rawValue, readOnly: readOnly,
                                                    allowNative: allowNative, entry: entry, mode: mode))
        manifest.mcpClients.sort { $0.client < $1.client }
        try save(manifest)
    }

    static func ownsMCPClient(_ client: MCPClient) throws -> Bool {
        try mcpClientRecord(client) != nil
    }

    static func mcpClientRecord(_ client: MCPClient, at path: URL = url) throws -> MCPInstallRecord? {
        try load(from: path).mcpClients.first { $0.client == client.rawValue }
    }

    static func removeMCPClient(_ record: MCPInstallRecord, at path: URL = url) throws {
        // A client command may have taken long enough for another setup to replace the record.
        var manifest = try load(from: path)
        guard let index = manifest.mcpClients.firstIndex(of: record) else {
            throw NotesError("removal_changed", "The connection record changed. Review what will be removed and try again.")
        }
        manifest.mcpClients.remove(at: index)
        try save(manifest, to: path)
    }

    static func recordFile(_ file: URL, category: InstalledFileCategory) throws {
        let path = try validatedOwnedPath(file)
        var manifest = try load()
        manifest.files.removeAll { $0.path == path }
        manifest.files.append(InstalledFileRecord(path: path, category: category))
        manifest.files.sort { $0.path < $1.path }
        try save(manifest)
    }

    static func filesToRemove(keepConfig: Bool, home: URL = MCPConfiguration.home) throws -> [InstalledFileRecord] {
        let manifest = try load(from: url(in: home))
        return try manifest.files.filter { !keepConfig || $0.category != .config }.map { record in
            var record = record
            record.path = try validatedOwnedPath(URL(fileURLWithPath: record.path), home: home)
            return record
        }
    }

    static func removeRecordedFile(_ record: InstalledFileRecord, home: URL = MCPConfiguration.home, fileManager: FileManager = .default) throws {
        let manifestURL = url(in: home)
        var manifest = try load(from: manifestURL)
        guard manifest.files.contains(record) else {
            throw NotesError("uninstall_not_owned", "Refusing to remove a file not recorded by NotesCLI.")
        }
        let path = try validatedOwnedPath(URL(fileURLWithPath: record.path), home: home)
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else {
                throw NotesError("uninstall_path_refused", "Refusing to remove a directory from the install manifest.")
            }
            try fileManager.removeItem(atPath: path)
        }
        manifest.files.removeAll { $0 == record }
        try save(manifest, to: manifestURL)
    }

    static func removeManifestIfEmpty(keepConfig: Bool, home: URL = MCPConfiguration.home, fileManager: FileManager = .default) throws {
        guard !keepConfig else { return }
        let manifestURL = url(in: home)
        let manifest = try load(from: manifestURL)
        guard manifest.mcpClients.isEmpty, manifest.files.isEmpty else { return }
        if fileManager.fileExists(atPath: manifestURL.path) { try fileManager.removeItem(at: manifestURL) }
    }

    static func load(from path: URL = url) throws -> InstallManifestDocument {
        let data: Data
        do { data = try Data(contentsOf: path) }
        catch CocoaError.fileReadNoSuchFile { return InstallManifestDocument() }
        let value = try JSONDecoder().decode(InstallManifestDocument.self, from: data)
        guard value.owner == "NotesCLI", value.schemaVersion == 1 else {
            throw NotesError("invalid_install_manifest", "The NotesCLI install manifest has an unknown owner or version.")
        }
        return value
    }

    private static func save(_ manifest: InstallManifestDocument, to path: URL = url) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try (try encoder.encode(manifest) + Data("\n".utf8)).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    private static func validatedOwnedPath(_ file: URL, home: URL = MCPConfiguration.home) throws -> String {
        let path = file.standardizedFileURL.path
        let manifestURL = url(in: home).standardizedFileURL
        let support = manifestURL.deletingLastPathComponent().path + "/"
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .standardizedFileURL.path + "/"
        let mcpLog = home.appendingPathComponent("Library/Logs/notescli-mcp-http.log")
            .standardizedFileURL.path
        let isSupportFile = path.hasPrefix(support) && path != manifestURL.path
        let name = URL(fileURLWithPath: path).lastPathComponent
        let isLaunchAgent = path.hasPrefix(launchAgents) && name.hasPrefix("com.saikrishnabolla.notescli") && name.hasSuffix(".plist")
        guard isSupportFile || isLaunchAgent || path == mcpLog else {
            throw NotesError("uninstall_path_refused", "Refusing a path outside NotesCLI-owned locations.")
        }
        return path
    }
}
