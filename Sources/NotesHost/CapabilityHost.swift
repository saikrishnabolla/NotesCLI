import Darwin
import Foundation
import NotesCore

public enum CapabilityHostRoute: String, Sendable {
    case auto
    case force
    case direct
}

public enum CapabilityHostPaths {
    public static var supportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NotesCLI", isDirectory: true)
    }

    public static var socket: URL { supportDirectory.appendingPathComponent("capability-host.sock") }
    public static let sharedApp = URL(fileURLWithPath: "/Applications/Notes CLI.app", isDirectory: true)
    public static var personalApp: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Notes CLI.app", isDirectory: true)
    }
    public static var app: URL { installedApp(shared: sharedApp, personal: personalApp) }
    public static func installedApp(shared: URL, personal: URL,
                                    exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) -> URL {
        !exists(shared.path) && exists(personal.path) ? personal : shared
    }
    public static var legacyApp: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/NotesCLI Capability Host.app", isDirectory: true)
    }
    public static var launchAgent: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.saikrishnabolla.notescli.capability-host.plist")
    }
}

public struct CapabilityHostRequest: Codable, Sendable {
    public static let currentProtocol = 2
    public static let maximumEncodedBytes = 1_048_576
    public static let allowedEnvironmentKeys: Set<String> = [
        "TERM", "NO_COLOR", "LANG", "LC_ALL", "TZ", "SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT",
        "NOTESCLI_BACKEND", "NOTESCLI_ENGINE", "NOTESCLI_WRITE_FOLDERS", "NOTESCLI_DISABLE_DIRECT_READS", "NOTESCLI_HOME_RECENT",
    ]
    public var protocolVersion: Int
    public var clientVersion: String
    public var arguments: [String]
    public var workingDirectory: String
    public var environment: [String: String]

    package static func isLocal(_ environment: [String: String]) -> Bool {
        environment["SSH_CONNECTION"] == nil && environment["SSH_TTY"] == nil && environment["SSH_CLIENT"] == nil
    }

    public init(arguments: [String], workingDirectory: String) {
        protocolVersion = Self.currentProtocol
        clientVersion = notesCLIVersion
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        environment = Self.allowedEnvironmentKeys.reduce(into: [:]) { values, key in
            if let value = ProcessInfo.processInfo.environment[key], value.utf8.count <= 4_096 { values[key] = value }
        }
    }

    func validate(forHostVersion hostVersion: String = notesCLIVersion) throws {
        guard protocolVersion == Self.currentProtocol else {
            throw CapabilityHostError.protocolFailure(
                "The Notes CLI app does not match this command-line version. Run 'notescli onboard' to update it."
            )
        }
        guard clientVersion == hostVersion else {
            throw CapabilityHostError.protocolFailure(
                "The Notes CLI app is version \(hostVersion), but the command-line client is \(clientVersion). Run 'notescli onboard' to update it."
            )
        }
        guard arguments.count <= 512,
              arguments.allSatisfy({ $0.utf8.count <= 512 * 1024 }),
              environment.count <= 16,
              Set(environment.keys).isSubset(of: Self.allowedEnvironmentKeys),
              environment.allSatisfy({ $0.key.utf8.count <= 128 && $0.value.utf8.count <= 4_096 }) else {
            throw CapabilityHostError.protocolFailure("This Notes CLI request is not supported.")
        }
    }
}

public enum CapabilityHostPolicy {
    // A fixed-path permission check handled inside the signed host, not a CLI subcommand.
    public static let notesAccessProbeArguments = ["__notes-access-probe"]

    private static let allowedCommands: Set<String> = [
        "accounts", "folders", "list", "show", "search", "tags", "recent", "pinned", "capabilities", "help",
        "add", "append", "rename", "move", "delete", "folder", "open", "watch", "engine", "ocr", "image-labels", "map", "scan", "camera", "recording", "quick-note", "settings", "checklist", "pin",
        "unpin", "tag", "link", "collaboration", "deeplink", "text", "format", "attachments", "table", "duplicate", "restore",
        "write", "fetch", "index", "stats", "count", "show-many", "selection", "backlinks", "raw", "deleted",
        "smart-folders", "prepend", "insert-under-heading", "replace-section", "replace-text", "attachment", "exists", "history",
        "diff", "undo", "revert", "journal", "smart-folder", "permissions", "mcp", "anchor", "wait-sync", "editor-template", "editor-note-copy",
        "native-doctor", "native-checklist", "native-pin", "native-tag", "native-link", "native-text", "native-format",
        "native-attachment", "native-table", "native-duplicate", "native-restore", "native-move-folder", "write-markdown",
    ]
    private static let pathOptions: Set<String> = [
        "--file", "--attach", "--output", "--out", "--path", "--save", "--preview", "--svg", "--transcript-path",
        "--transcript-file", "--template", "--assets", "--directory", "--exec", "--source-image",
    ]
    private static let localMCPActions: Set<String> = ["install", "uninstall", "status", "token", "config", "remove"]

    public static func allows(_ arguments: [String]) -> Bool {
        if arguments == notesAccessProbeArguments { return true }
        guard let index = commandIndex(arguments) else { return allowsHome(arguments) }
        let command = arguments[index]
        if command == "doctor" { return arguments == ["doctor", "--for-agent", "--json"] }
        if command == "editor-body-search" {
            let prefix = Array(arguments.dropLast())
            return arguments.last.flatMap(EditorSearchQuery.init) != nil
                && (prefix == [command, "--json", "--"] || prefix == [command, "--json", "--backend", "default", "--"])
        }
        guard allowedCommands.contains(command) else { return false }
        // A single search term after the option terminator is literal text.
        // Keep checking every option before it and all other commands in full.
        let literalSearch = command == "search" && arguments.dropLast().last == "--"
        if containsPathOption(literalSearch ? Array(arguments.dropLast()) : arguments) {
            let lockedAttachmentExport = command == "attachments" &&
                containsOption("--password-stdin", in: arguments) &&
                containsOption("--save", in: arguments) &&
                !containsOption("--preview", in: arguments)
            guard lockedAttachmentExport else { return false }
        }
        if command == "add", !containsOption("--body", in: arguments), !arguments.contains("--stdin") { return false }
        if command == "scan" {
            guard index + 1 < arguments.count,
                  ["state", "filter", "rotate", "crop", "move", "reorder", "correct", "delete"].contains(arguments[index + 1]) else { return false }
        }
        if command == "camera" {
            guard index + 1 < arguments.count,
                  ["devices", "photo", "scan"].contains(arguments[index + 1]) else { return false }
        }
        if command == "recording" {
            guard index + 1 < arguments.count, arguments[index + 1] == "clear-summary" else { return false }
        }
        if command == "attachment" {
            guard index + 1 < arguments.count else { return false }
            if arguments[index + 1] == "delete" { }
            else if arguments[index + 1] == "markup" {
                guard index + 2 < arguments.count,
                      ["inspect", "list", "add", "remove", "copy", "clear"].contains(arguments[index + 2]) else { return false }
            } else { return false }
        }
        if arguments[index] == "mcp", index + 1 < arguments.count,
           localMCPActions.contains(arguments[index + 1]) { return false }
        return true
    }

    private static func allowsHome(_ arguments: [String]) -> Bool {
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--json", "--quiet", "--no-recent", "--read-only": index += 1
            case "--backend", "--engine":
                guard index + 1 < arguments.count else { return false }
                index += 2
            default:
                guard arguments[index].hasPrefix("--backend=") || arguments[index].hasPrefix("--engine=") else { return false }
                index += 1
            }
        }
        return true
    }

    private static func containsPathOption(_ arguments: [String]) -> Bool {
        arguments.contains { argument in
            if pathOptions.contains(argument) { return true }
            guard let equals = argument.firstIndex(of: "=") else { return false }
            return pathOptions.contains(String(argument[..<equals]))
        }
    }

    private static func containsOption(_ option: String, in arguments: [String]) -> Bool {
        arguments.contains { $0 == option || $0.hasPrefix(option + "=") }
    }

    public static func commandIndex(_ arguments: [String]) -> Int? {
        var index = 0
        while index < arguments.count {
            let value = arguments[index]
            if value == "--backend" || value == "--engine" { index += 2; continue }
            if value.hasPrefix("-") { index += 1; continue }
            return index
        }
        return nil
    }
}

public enum HostNotesAccess {
    public static func canReadStoreHeader() -> Bool {
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
        return canReadStoreHeader(at: file)
    }

    static func canReadStoreHeader(at file: URL) -> Bool {
        let sqliteHeader = Data("SQLite format 3\0".utf8)
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: sqliteHeader.count)) == sqliteHeader
    }
}

public struct CapabilityHostReply: Codable, Sendable {
    public var protocolVersion: Int
    public var exitCode: Int32?
    public var error: String?

    public init(exitCode: Int32? = nil, error: String? = nil) {
        protocolVersion = CapabilityHostRequest.currentProtocol
        self.exitCode = exitCode
        self.error = error
    }
}

public enum CapabilityHostError: Error, LocalizedError {
    case unavailable(String)
    case protocolFailure(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let message), .protocolFailure(let message): return message
        }
    }
}

private func socketAddress(_ path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < capacity else {
        throw CapabilityHostError.protocolFailure("The capability-host socket path is too long.")
    }
    address.sun_family = sa_family_t(AF_UNIX)
    _ = withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { buffer in
            path.withCString { source in strcpy(buffer, source) }
        }
    }
    return address
}

private func closeDescriptors(_ descriptors: [Int32]) {
    for descriptor in descriptors where descriptor >= 0 { close(descriptor) }
}

private func alignedControlSize(_ size: Int) -> Int { (size + 3) & ~3 }
private var controlHeaderSize: Int { alignedControlSize(MemoryLayout<cmsghdr>.size) }

public enum CapabilityHostClient {
    public struct CapturedCommand: Sendable {
        public var exitCode: Int32
        public var stdout: Data
        public var stderr: Data
    }

    public static func isAvailable(socketURL: URL = CapabilityHostPaths.socket) -> Bool {
        var metadata = stat()
        guard lstat(socketURL.path, &metadata) == 0
            && metadata.st_mode & S_IFMT == S_IFSOCK
            && metadata.st_uid == getuid()
            && metadata.st_mode & 0o077 == 0
        else { return false }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0, var address = try? socketAddress(socketURL.path) else { return false }
        defer { close(descriptor) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    public static func run(arguments: [String], socketURL: URL = CapabilityHostPaths.socket,
                           descriptors: [Int32] = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO],
                           replyTimeoutSeconds: Int? = nil, expectedPeer: pid_t? = nil) throws -> Int32 {
        guard descriptors.count == 3 else { throw CapabilityHostError.protocolFailure("Three standard descriptors are required.") }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw CapabilityHostError.unavailable("Could not connect to Notes CLI.") }
        defer { close(descriptor) }
        if let seconds = replyTimeoutSeconds {
            var timeout = timeval(tv_sec: seconds, tv_usec: 0)
            guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { throw CapabilityHostError.unavailable("Could not set the Notes CLI probe timeout.") }
        }
        var address = try socketAddress(socketURL.path)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            throw CapabilityHostError.unavailable("Notes CLI is not running. Open Notes CLI or run 'notescli onboard' to repair it.")
        }
        if let expectedPeer {
            var peer: pid_t = 0
            var length = socklen_t(MemoryLayout.size(ofValue: peer))
            guard expectedPeer > 0, getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0,
                  length == MemoryLayout<pid_t>.size, peer == expectedPeer else {
                throw CapabilityHostError.unavailable("The running copy of Notes CLI doesn’t match the installed background service.")
            }
        }
        var data = try JSONEncoder().encode(CapabilityHostRequest(
            arguments: arguments,
            workingDirectory: FileManager.default.currentDirectoryPath
        ))
        data.append(0x0a)
        try sendRequest(data, descriptors: descriptors, socket: descriptor)
        let response = try readReply(socket: descriptor)
        guard response.protocolVersion == CapabilityHostRequest.currentProtocol else {
            throw CapabilityHostError.protocolFailure(
                "The Notes CLI app does not match this command-line version. Run 'notescli onboard' to update it."
            )
        }
        if let error = response.error { throw CapabilityHostError.protocolFailure(error) }
        guard let exitCode = response.exitCode else {
            throw CapabilityHostError.protocolFailure("Notes CLI returned no exit status.")
        }
        return exitCode
    }

    public static func notesAccessReady(socketURL: URL = CapabilityHostPaths.socket, expectedPeer: pid_t? = nil) -> Bool? {
        guard let null = FileHandle(forUpdatingAtPath: "/dev/null") else { return nil }
        defer { try? null.close() }
        let status = try? run(arguments: CapabilityHostPolicy.notesAccessProbeArguments, socketURL: socketURL,
                              descriptors: Array(repeating: null.fileDescriptor, count: 3), replyTimeoutSeconds: 2, expectedPeer: expectedPeer)
        switch status {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }

    public static func capture(arguments: [String], socketURL: URL = CapabilityHostPaths.socket,
                               replyTimeoutSeconds: Int? = nil, expectedPeer: pid_t? = nil) throws -> CapturedCommand {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notescli-host-capture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("stdout")
        let errorURL = directory.appendingPathComponent("stderr")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]),
              FileManager.default.createFile(atPath: errorURL.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]),
              let input = FileHandle(forReadingAtPath: "/dev/null"),
              let output = FileHandle(forWritingAtPath: outputURL.path),
              let error = FileHandle(forWritingAtPath: errorURL.path) else {
            throw CapabilityHostError.unavailable("Could not prepare Notes CLI output capture.")
        }
        defer {
            try? input.close()
            try? output.close()
            try? error.close()
        }
        let status = try run(arguments: arguments, socketURL: socketURL,
                             descriptors: [input.fileDescriptor, output.fileDescriptor, error.fileDescriptor],
                             replyTimeoutSeconds: replyTimeoutSeconds, expectedPeer: expectedPeer)
        try output.synchronize()
        try error.synchronize()
        return CapturedCommand(exitCode: status, stdout: try Data(contentsOf: outputURL),
                               stderr: try Data(contentsOf: errorURL))
    }

    private static func sendRequest(_ data: Data, descriptors: [Int32], socket: Int32) throws {
        guard data.count <= CapabilityHostRequest.maximumEncodedBytes else {
            throw CapabilityHostError.protocolFailure("The Notes CLI request is too large.")
        }
        let payloadSize = MemoryLayout<Int32>.size * descriptors.count
        let controlSize = controlHeaderSize + alignedControlSize(payloadSize)
        var control = [UInt8](repeating: 0, count: controlSize)
        let sent = data.withUnsafeBytes { bytes -> Int in
            var vector = iovec(iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
            return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                control.withUnsafeMutableBytes { controlBytes -> Int in
                    guard let base = controlBytes.baseAddress else { return -1 }
                    let header = base.assumingMemoryBound(to: cmsghdr.self)
                    header.pointee.cmsg_level = SOL_SOCKET
                    header.pointee.cmsg_type = SCM_RIGHTS
                    header.pointee.cmsg_len = socklen_t(controlHeaderSize + payloadSize)
                    let payload = base.advanced(by: controlHeaderSize)
                    descriptors.withUnsafeBytes { source in
                        if let sourceAddress = source.baseAddress { memcpy(payload, sourceAddress, source.count) }
                    }
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vectorPointer, msg_iovlen: 1,
                                         msg_control: base, msg_controllen: socklen_t(controlBytes.count), msg_flags: 0)
                    return sendmsg(socket, &message, MSG_NOSIGNAL)
                }
            }
        }
        guard sent > 0 else {
            throw CapabilityHostError.unavailable("Could not send the command to Notes CLI.")
        }
        var offset = sent
        while offset < data.count {
            let count = data.withUnsafeBytes { bytes in
                Darwin.send(socket, bytes.baseAddress?.advanced(by: offset), data.count - offset, MSG_NOSIGNAL)
            }
            if count > 0 { offset += count }
            else if count < 0, errno == EINTR { continue }
            else { throw CapabilityHostError.unavailable("Could not send the command to Notes CLI.") }
        }
    }

    private static func readReply(socket: Int32) throws -> CapabilityHostReply {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= 64 * 1024 {
            let count = recv(socket, &buffer, buffer.count, 0)
            if count == 0 { break }
            guard count > 0 else {
                if errno == EINTR { continue }
                if !data.isEmpty {
                    throw CapabilityHostError.protocolFailure("Notes CLI returned an incomplete reply.")
                }
                throw CapabilityHostError.unavailable("Notes CLI disconnected.")
            }
            data.append(contentsOf: buffer.prefix(count))
            if data.contains(0x0a) { break }
        }
        guard !data.isEmpty else {
            throw CapabilityHostError.unavailable("Notes CLI disconnected.")
        }
        guard let newline = data.firstIndex(of: 0x0a) else {
            throw CapabilityHostError.protocolFailure("Notes CLI returned an invalid reply.")
        }
        return try JSONDecoder().decode(CapabilityHostReply.self, from: Data(data[..<newline]))
    }
}

public final class CapabilityHostServer: @unchecked Sendable {
    public typealias Launcher = @Sendable (CapabilityHostRequest, [Int32], Int32) -> Void
    private let socketURL: URL
    private let launcher: Launcher
    private let queue = DispatchQueue(label: "com.saikrishnabolla.notescli.capability-host", attributes: .concurrent)
    private var listener: Int32 = -1
    private var ownsSocket = false
    private var source: DispatchSourceRead?

    public init(socketURL: URL = CapabilityHostPaths.socket, launcher: @escaping Launcher) {
        self.socketURL = socketURL
        self.launcher = launcher
    }

    deinit { stop() }

    public func start() throws {
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if FileManager.default.fileExists(atPath: socketURL.path) {
            if CapabilityHostClient.isAvailable(socketURL: socketURL) {
                throw CapabilityHostError.unavailable("Notes CLI is already running.")
            }
            try FileManager.default.removeItem(at: socketURL)
        }
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw CapabilityHostError.unavailable("Could not create the capability-host listener.") }
        var address = try socketAddress(socketURL.path)
        let didBind = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        ownsSocket = didBind == 0
        guard didBind == 0, chmod(socketURL.path, 0o600) == 0, listen(listener, 32) == 0 else {
            let message = String(cString: strerror(errno))
            stop()
            throw CapabilityHostError.unavailable("Could not start Notes CLI: \(message)")
        }
        let newSource = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        newSource.setEventHandler { [weak self] in self?.acceptConnections() }
        newSource.setCancelHandler { [weak self] in
            guard let self, self.listener >= 0 else { return }
            close(self.listener)
            self.listener = -1
        }
        source = newSource
        newSource.resume()
    }

    public func stop() {
        source?.cancel()
        source = nil
        if listener >= 0 { close(listener); listener = -1 }
        if ownsSocket {
            ownsSocket = false
            try? FileManager.default.removeItem(at: socketURL)
        }
    }

    private func acceptConnections() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                break
            }
            queue.async { [launcher] in
                do {
                    let (request, descriptors) = try Self.receiveRequest(socket: client)
                    launcher(request, descriptors, client)
                } catch {
                    Self.reply(CapabilityHostReply(error: error.localizedDescription), socket: client)
                    close(client)
                }
            }
        }
    }

    private static func receiveRequest(socket: Int32) throws -> (CapabilityHostRequest, [Int32]) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(socket, &uid, &gid) == 0, uid == getuid() else {
            throw CapabilityHostError.protocolFailure("The capability-host client has the wrong owner.")
        }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let controlSize = controlHeaderSize + alignedControlSize(MemoryLayout<Int32>.size * 3)
        var control = [UInt8](repeating: 0, count: controlSize)
        let received: (Int, Int, Int32) = bytes.withUnsafeMutableBytes { body in
            var vector = iovec(iov_base: body.baseAddress, iov_len: body.count)
            return withUnsafeMutablePointer(to: &vector) { vectorPointer in
                control.withUnsafeMutableBytes { ancillary in
                    var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vectorPointer, msg_iovlen: 1,
                                         msg_control: ancillary.baseAddress, msg_controllen: socklen_t(ancillary.count), msg_flags: 0)
                    let count = recvmsg(socket, &message, 0)
                    return (count, Int(message.msg_controllen), message.msg_flags)
                }
            }
        }
        let count = received.0
        guard count > 0, received.2 & MSG_CTRUNC == 0 else {
            throw CapabilityHostError.protocolFailure("The capability-host request is invalid.")
        }
        var descriptors: [Int32] = []
        control.withUnsafeMutableBytes { ancillary in
            guard received.1 >= MemoryLayout<cmsghdr>.size, let base = ancillary.baseAddress else { return }
            let header = base.assumingMemoryBound(to: cmsghdr.self)
            if header.pointee.cmsg_level == SOL_SOCKET, header.pointee.cmsg_type == SCM_RIGHTS,
               Int(header.pointee.cmsg_len) >= controlHeaderSize + MemoryLayout<Int32>.size * 3 {
                let payload = UnsafeRawPointer(base).advanced(by: controlHeaderSize)
                descriptors = Array(UnsafeBufferPointer(start: payload.assumingMemoryBound(to: Int32.self), count: 3))
            }
        }
        guard descriptors.count == 3 else {
            closeDescriptors(descriptors)
            throw CapabilityHostError.protocolFailure("The capability-host request is missing standard descriptors.")
        }
        do {
            var data = Data(bytes.prefix(count))
            while !data.contains(0x0a), data.count < CapabilityHostRequest.maximumEncodedBytes {
                let remaining = CapabilityHostRequest.maximumEncodedBytes - data.count
                let next = recv(socket, &bytes, min(bytes.count, remaining), 0)
                if next > 0 { data.append(contentsOf: bytes.prefix(next)); continue }
                if next < 0, errno == EINTR { continue }
                throw CapabilityHostError.protocolFailure("The capability-host request is incomplete.")
            }
            guard let newline = data.firstIndex(of: 0x0a) else {
                throw CapabilityHostError.protocolFailure("The capability-host request is too large.")
            }
            let request = try JSONDecoder().decode(CapabilityHostRequest.self, from: Data(data[..<newline]))
            try request.validate()
            return (request, descriptors)
        } catch {
            closeDescriptors(descriptors)
            throw error
        }
    }

    public static func reply(_ reply: CapabilityHostReply, socket: Int32) {
        guard var data = try? JSONEncoder().encode(reply) else { return }
        data.append(0x0a)
        data.withUnsafeBytes { pointer in
            _ = send(socket, pointer.baseAddress, pointer.count, MSG_NOSIGNAL)
        }
    }
}
