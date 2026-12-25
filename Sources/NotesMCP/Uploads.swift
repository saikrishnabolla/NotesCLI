import CryptoKit
import Foundation
import NotesCore
import NotesNative

/// The Files extension stages one attachment per call. Only a verified retry creates
/// a private file for Notes. Pending bytes never need a filesystem name.
public final class MCPUploads: @unchecked Sendable {
    public enum Outcome {
        case pending([String: Any])
        case ready(FrozenAttachmentInput)
    }

    private static let inlineLimit = 3_000_000
    static let uploadLimit = 64 * 1_024 * 1_024
    private static let pendingLimit = 16
    private static let reservedByteLimit = 128 * 1_024 * 1_024
    private static let uploadWindow = 600
    private static let retryWindow = 300

    public var capabilities: [String: Any] {
        var settings: [String: Any] = ["maxInlineBytes": Self.inlineLimit]
        if supportsPUT { settings["upload"] = [String: Any]() }
        return settings
    }

    public static var fileSchema: [String: Any] {
        [
            "type": "object", "additionalProperties": false,
            "description": "Send up to 3,000,000 bytes as base64 in data. For an HTTP upload, omit data and send up to 64 MiB.",
            "x-mcp-file": ["maxSize": uploadLimit, "accept": extensions.sorted().map { "." + $0 }],
            "required": ["id", "name", "mimeType", "size"],
            "properties": [
                "id": ["type": "string", "minLength": 1, "maxLength": 128],
                "name": ["type": "string", "minLength": 1, "maxLength": 255],
                "mimeType": ["type": "string", "minLength": 1, "maxLength": 255],
                "size": ["type": "integer", "minimum": 0, "maximum": uploadLimit],
                "digest": [
                    "type": "object", "additionalProperties": false, "required": ["algorithm", "value"],
                    "properties": ["algorithm": ["const": "sha-256"],
                                   "value": ["type": "string", "pattern": "^[A-Za-z0-9_-]{43}$"]],
                ],
                "data": ["type": "string", "maxLength": 4_000_000],
            ],
        ]
    }

    private static let extensions: Set<String> = [
        "txt", "md", "markdown", "csv", "tsv", "json", "log", "rtf", "pdf", "epub",
        "docx", "xlsx", "pptx", "pages", "numbers", "key", "odt", "ods", "odp",
        "png", "jpg", "jpeg", "gif", "heic", "heif", "tif", "tiff", "avif", "webp", "bmp",
        "aac", "aif", "aiff", "flac", "m4a", "mp3", "wav", "m4v", "mov", "mp4", "webm", "zip", "bin",
    ]

    private struct File {
        let id: String
        let name: String
        let size: Int
        let digest: Data?

        init(_ file: [String: Any]) throws {
            guard file.keys.allSatisfy(["id", "name", "mimeType", "size", "digest", "data"].contains),
                  let id = file["id"] as? String, (1...128).contains(id.unicodeScalars.count),
                  let name = file["name"] as? String,
                  let mime = file["mimeType"] as? String, mime.utf8.count <= 255,
                  mime.range(of: #"\A[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]*\z"#,
                             options: .regularExpression) != nil,
                  let number = file["size"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let size = number as? Int, size >= 0 else {
                throw invalid("Provide a file id, name, media type and integer size in bytes.")
            }
            guard name.utf8.count <= 255, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                  name.unicodeScalars.first != ".", name.unicodeScalars.first != "~", !name.contains(".."),
                  !name.unicodeScalars.contains(where: {
                      $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0)
                          || CharacterSet.newlines.contains($0) || "/\\:%?*|\"<>".unicodeScalars.contains($0)
                  }),
                  let dot = name.lastIndex(of: "."), extensions.contains(name[name.index(after: dot)...].lowercased()) else {
                throw NotesError("invalid_attachment_filename", "Use a single filename with a supported extension and no path.")
            }
            guard size > 0 else { throw NotesError("empty_attachment", "The file is empty.") }
            guard size <= uploadLimit else { throw NotesError("attachment_too_large", "The file exceeds 64 MiB.") }
            self.id = id
            self.name = name
            self.size = size
            if let raw = file["digest"] {
                guard let object = raw as? [String: Any], object.count == 2,
                      object["algorithm"] as? String == "sha-256", let value = object["value"] as? String,
                      let decoded = decodeBase64URL32(value) else {
                    throw invalid("Use a sha-256 digest with an unpadded base64url value.")
                }
                digest = decoded
            } else {
                digest = nil
            }
        }

        func matches(_ bytes: Data) -> Bool {
            bytes.count == size && (digest == nil || digest == Data(SHA256.hash(data: bytes)))
        }

        func freeze(_ bytes: Data) throws -> FrozenAttachmentInput {
            do { return try FrozenAttachmentInput(data: bytes, suggestedName: name) }
            catch { throw NotesError("attachment_freeze_failed", "Could not make a private copy of the uploaded file.") }
        }
    }

    private enum Phase { case waiting, receiving, stored(Data) }

    // Only access mutable fields while holding lock. The upload ID is independent
    // of the signed requestState, so learning a PUT path never grants a retry.
    private final class Pending {
        let id = SymmetricKey(size: .bits256).withUnsafeBytes { base64URL(Data($0)) }
        let file: File
        let principal = MCPUploads.principal
        let targetRevision: String?
        let uploadBy: ContinuousClock.Instant
        let expires: ContinuousClock.Instant
        var phase = Phase.waiting
        var cleanup: Task<Void, Never>?

        init(file: File, target: Note?, now: ContinuousClock.Instant) {
            self.file = file
            // The revision covers the stable note ID, folder and contents. A
            // title alone can refer to a different note by the time PUT ends.
            targetRevision = target.map(NoteRevision.value)
            uploadBy = now + .seconds(uploadWindow)
            expires = uploadBy + .seconds(retryWindow)
        }

        deinit { cleanup?.cancel() }
    }

    // A modern handler runs synchronously on its own worker. Scope the identity to
    // that invocation, outside client-supplied params, including during token rotation.
    @TaskLocal static var principal: Data?

    // A background tool can outlive its request. Carry only the authenticated
    // identity into its queue, never the bearer token or any client metadata.
    static func withPrincipal<T>(_ identity: Data?, _ work: () throws -> T) rethrows -> T {
        try $principal.withValue(identity, operation: work)
    }

    static func authenticated<T>(token: String?, _ body: () throws -> T) rethrows -> T {
        try $principal.withValue(token.map { Data(SHA256.hash(data: Data($0.utf8))) }, operation: body)
    }

    private let signingKey = SymmetricKey(size: .bits256)
    private let supportsPUT: Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var pending: [String: Pending] = [:]

    public convenience init(endpoint: String? = nil) {
        self.init(endpoint: endpoint, now: { .now })
    }

    init(endpoint: String?, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
        // A relative target inherits the client's actual MCP address, including
        // a reverse proxy's mount point. Never construct a URL from request headers.
        if let endpoint, let url = URLComponents(string: endpoint), let host = url.host, !host.isEmpty,
           url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
           url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)) {
            supportsPUT = true
        } else {
            supportsPUT = false
        }
    }

    public func prepare(params: [String: Any], canUpload: Bool, target: Note? = nil) throws -> Outcome {
        guard let tool = params["name"] as? String, tool == "attach_upload",
              let arguments = params["arguments"] as? [String: Any],
              let ref = arguments["ref"] as? String, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let input = arguments["file"] as? [String: Any] else {
            throw Self.invalid("attach_upload requires a note reference and a file.")
        }
        if let state = params["requestState"] {
            guard let state = state as? String, input["data"] == nil else { throw Self.badState }
            return try redeem(state, tool: tool, arguments: arguments, canUpload: canUpload, target: target)
        }

        let file = try File(input)
        if let data = input["data"] {
            guard file.size <= Self.inlineLimit else {
                throw NotesError("attachment_too_large", "Inline files may contain up to 3,000,000 bytes.")
            }
            guard let encoded = data as? String, encoded.utf8.count == ((file.size + 2) / 3) * 4,
                  let bytes = Data(base64Encoded: encoded), bytes.base64EncodedString() == encoded,
                  file.matches(bytes) else {
                throw NotesError("invalid_attachment_data", "Check the file's base64 data, size and SHA-256 digest.")
            }
            return .ready(try file.freeze(bytes))
        }
        guard supportsPUT else {
            throw NotesError("attachment_data_required", "This connection requires base64 data for the file.")
        }
        guard canUpload else { throw Self.missingCapability }
        let item = Pending(file: file, target: target, now: now())
        let signed = try Self.message(item, tool: tool, arguments: arguments)
        let state = Self.base64URL(Data(HMAC<SHA256>.authenticationCode(for: signed, using: signingKey)))
        try lock.withLock {
            let current = now()
            pending = pending.filter { $0.value.expires > current }
            guard pending.count < Self.pendingLimit,
                  pending.values.reduce(file.size, { $0 + $1.file.size }) <= Self.reservedByteLimit else {
                throw NotesError("upload_capacity", "Finish a pending upload or wait for it to expire.")
            }
            pending[state] = item
            item.cleanup = Task.detached { [weak self, expires = item.expires] in
                do { try await Task.sleep(until: expires, clock: .continuous) } catch { return }
                self?.discard(state)
            }
        }
        let target: [String: Any] = [
            "fileId": file.id, "path": "/uploads/\(item.id)", "method": "PUT", "credentials": "include",
            "headers": ["Content-Type": "application/octet-stream"],
            "expiresAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(TimeInterval(Self.uploadWindow))),
        ]
        return .pending(["resultType": "input_required", "requestState": state,
                         "_meta": [MCPProtocol.filesExtension: ["uploads": [target]]]])
    }

    func uploadID(for target: String) -> String? {
        guard supportsPUT else { return nil }
        for prefix in ["/uploads/", "/notescli/uploads/"] where target.hasPrefix(prefix) {
            let id = String(target.dropFirst(prefix.count))
            return Self.decodeBase64URL32(id) == nil ? nil : id
        }
        return nil
    }

    /// Called after HTTP authentication and framing checks. Claim the reservation
    /// before reading any bytes, then release the lock for the bounded socket read.
    func receive(id: String, length: Int, read: () throws -> Data) throws -> Int {
        var rejection = 404
        let claimed: (String, Pending)? = lock.withLock {
            guard let (state, item) = pending.first(where: { $0.value.id == id }),
                  item.principal == Self.principal, now() < item.uploadBy else { return nil }
            guard case .waiting = item.phase else { rejection = 409; return nil }
            guard length == item.file.size else { rejection = 400; return nil }
            item.phase = .receiving
            return (state, item)
        }
        guard let (state, item) = claimed else { return rejection }
        var stored = false
        defer { if !stored { discard(state) } }
        let bytes = try read()
        guard item.file.matches(bytes) else { return 400 }
        return lock.withLock {
            guard pending[state] === item, now() < item.expires else { return 404 }
            item.phase = .stored(bytes)
            stored = true
            return 201
        }
    }

    private func redeem(_ state: String, tool: String, arguments: [String: Any], canUpload: Bool, target: Note?) throws -> Outcome {
        guard let tag = Self.decodeBase64URL32(state), let item = lock.withLock({ pending[state] }),
              now() < item.expires, item.principal == Self.principal,
              HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: try Self.message(item, tool: tool, arguments: arguments),
                                                      using: signingKey) else { throw Self.badState }
        guard canUpload else { throw Self.missingCapability }
        guard item.targetRevision == target.map(NoteRevision.value) else {
            discard(state)
            throw NotesError("stale_note", "The upload target changed. Review the note and start a new upload.")
        }
        let bytes = try lock.withLock {
            guard pending[state] === item, now() < item.expires else { throw Self.badState }
            guard case let .stored(bytes) = item.phase, bytes.count == item.file.size else {
                throw NotesError("upload_incomplete", "The file has not finished uploading.")
            }
            pending[state] = nil
            return bytes
        }
        return .ready(try item.file.freeze(bytes))
    }

    private func discard(_ state: String) {
        lock.withLock { pending[state] = nil }
    }

    func removeAll() {
        lock.withLock { pending.removeAll() }
    }

    private static func message(_ item: Pending, tool: String, arguments: [String: Any]) throws -> Data {
        // The random ID identifies the server-side record, including its immutable
        // expiry. Sort JSON keys and normalize integer spellings (including -0).
        func canonical(_ value: Any) -> Any {
            if let object = value as? [String: Any] { return object.mapValues(canonical) }
            if let array = value as? [Any] { return array.map(canonical) }
            if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = n as? Int { return i }
            return value
        }
        let fields: [Any] = [item.id, principal?.base64EncodedString() ?? "", tool, canonical(arguments)]
        guard JSONSerialization.isValidJSONObject(fields),
              let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { throw badState }
        return data
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL32(_ value: String) -> Data? {
        guard value.utf8.count == 43 else { return nil }
        let padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        guard let data = Data(base64Encoded: padded), data.count == 32, base64URL(data) == value else { return nil }
        return data
    }

    private static func invalid(_ message: String) -> MCPRPCError {
        MCPRPCError(code: -32602, message: message, data: nil)
    }

    private static var badState: MCPRPCError {
        invalid("The upload state is invalid, expired, already used or belongs to a different call.")
    }

    private static var missingCapability: MCPRPCError {
        MCPRPCError(code: -32021, message: "The client must declare support for file uploads.",
                    data: ["requiredCapabilities": ["extensions": [MCPProtocol.filesExtension: ["upload": [String: Any]()]]]])
    }
}
