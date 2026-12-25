import Darwin
import Foundation
import NotesCore
import XCTest
@testable import NotesMCP

final class MCPUploadsTests: XCTestCase, @unchecked Sendable {
    private let endpoint = "https://notes.example.ts.net/notescli"
    private let bytes = Data("abc".utf8)
    private let digest = ["algorithm": "sha-256", "value": "ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0"]

    private func params(_ fields: [String: Any] = [:], state: Any? = nil,
                        extra: [String: Any] = [:]) -> [String: Any] {
        var file: [String: Any] = ["id": "file-1", "name": "Review.txt", "mimeType": "text/plain", "size": 3]
        file.merge(fields) { _, new in new }
        var args: [String: Any] = ["file": file, "ref": "note-A", "position": 0]
        args.merge(extra) { _, new in new }
        var value: [String: Any] = ["name": "attach_upload", "arguments": args]
        value["requestState"] = state
        return value
    }

    private func target(_ result: [String: Any]) throws -> (state: String, path: String) {
        XCTAssertEqual(result["resultType"] as? String, "input_required")
        XCTAssertNil(result["inputRequests"])
        XCTAssertNil(result["content"])
        let meta = try XCTUnwrap(result["_meta"] as? [String: Any])
        let files = try XCTUnwrap(meta["io.modelcontextprotocol/files"] as? [String: Any])
        let targets = try XCTUnwrap(files["uploads"] as? [[String: Any]])
        XCTAssertEqual(targets.count, 1)
        let target = try XCTUnwrap(targets.first)
        XCTAssertEqual(target["fileId"] as? String, "file-1")
        XCTAssertEqual(target["method"] as? String, "PUT")
        XCTAssertEqual(target["credentials"] as? String, "include")
        XCTAssertEqual(target["headers"] as? [String: String], ["Content-Type": "application/octet-stream"])
        XCTAssertNil(target["url"])
        XCTAssertNotNil(ISO8601DateFormatter().date(from: try XCTUnwrap(target["expiresAt"] as? String)))
        let state = try XCTUnwrap(result["requestState"] as? String)
        let path = try XCTUnwrap(target["path"] as? String)
        XCTAssertTrue(path.hasPrefix("/uploads/"))
        XCTAssertFalse(path.contains(state))
        XCTAssertFalse(path.contains("Review"))
        return (state, path)
    }

    private func reserve(_ uploads: MCPUploads, _ fields: [String: Any] = [:]) throws -> (state: String, id: String) {
        guard case let .pending(result) = try uploads.prepare(params: params(fields), canUpload: true) else {
            throw NotesError("unexpected_file", "Expected an upload request.")
        }
        let (state, path) = try target(result)
        return (state, try XCTUnwrap(uploads.uploadID(for: path)))
    }

    func testCapabilitiesAndTransportLimits() throws {
        let local = MCPUploads()
        XCTAssertEqual(local.capabilities["maxInlineBytes"] as? Int, 3_000_000)
        XCTAssertNil(local.capabilities["upload"])
        XCTAssertNil(MCPUploads(endpoint: "http://example.com/notescli").capabilities["upload"])
        XCTAssertNil(MCPUploads(endpoint: "https://name:secret@example.com").capabilities["upload"])
        let uploads = MCPUploads(endpoint: endpoint)
        XCTAssertTrue(uploads.capabilities["upload"] is [String: Any])
        let file = MCPUploads.fileSchema
        XCTAssertTrue(JSONSerialization.isValidJSONObject(file))
        XCTAssertEqual((file["x-mcp-file"] as? [String: Any])?["maxSize"] as? Int, 67_108_864)
        XCTAssertEqual(file["additionalProperties"] as? Bool, false)
        XCTAssertEqual(file["required"] as? [String], ["id", "name", "mimeType", "size"])
        XCTAssertThrowsError(try local.prepare(params: params(), canUpload: true)) { XCTAssertTrue($0 is NotesError) }
        XCTAssertThrowsError(try uploads.prepare(params: params(), canUpload: false)) { error in
            let rpc = error as? MCPRPCError
            XCTAssertEqual(rpc?.code, -32021)
            let required = rpc?.data?["requiredCapabilities"] as? [String: Any]
            let extensions = required?["extensions"] as? [String: [String: Any]]
            XCTAssertTrue(extensions?[MCPProtocol.filesExtension]?["upload"] is [String: Any])
        }
    }

    func testInlineWithoutCapabilityChecksBytesAndCleansPrivateCopy() throws {
        let uploads = MCPUploads()
        func freeze() throws -> URL {
            let input = params(["name": "résumé.TXT", "data": "YWJj", "digest": digest])
            guard case let .ready(frozen) = try uploads.prepare(params: input, canUpload: false) else {
                throw NotesError("unexpected_upload", "Expected an inline file.")
            }
            XCTAssertEqual(frozen.sourceName, "résumé.TXT")
            XCTAssertEqual(try Data(contentsOf: frozen.url), bytes)
            XCTAssertEqual(frozen.byteCount, 3)
            let attributes = try FileManager.default.attributesOfItem(atPath: frozen.url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            return frozen.url
        }
        let url = try freeze()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let data = Data(repeating: 255, count: 3_000_000).base64EncodedString()
        guard case let .ready(frozen) = try uploads.prepare(params: params(["size": 3_000_000, "data": data]), canUpload: false) else {
            return XCTFail("Expected an inline file at the size limit")
        }
        XCTAssertEqual(frozen.byteCount, 3_000_000)
        for fields: [String: Any] in [
            ["size": 3_000_001, "data": data + "YQ=="], ["data": data], ["data": NSNull()],
            ["size": 1, "data": "YR=="], ["size": 2, "data": "YWJj"], ["data": "???="],
            ["data": "YWJj\n"], ["data": "YWJk", "digest": digest], ["size": 0, "data": ""],
        ] {
            XCTAssertThrowsError(try uploads.prepare(params: params(fields), canUpload: true)) { XCTAssertTrue($0 is NotesError) }
        }
    }

    func testRejectsUnsafeNamesAndUnknownOrMalformedFileFieldsBeforeReservation() throws {
        let uploads = MCPUploads(endpoint: endpoint)
        for name in ["", ".", "..", ".hidden.txt", ".\u{301}hidden.txt", "foo/../file.txt", "~user.txt", "foo\\bar.txt", "disk:file.txt",
                     "foo%2fbar.txt", "a\u{0}.txt", "a\n.txt", "a\u{202E}.txt", " a.txt", "x.txt ",
                     "archive", "readme.mystery", "photo.jpg.command", "evil.APP", "file.scpt", "a.mobileconfig",
                     String(repeating: "é", count: 126) + ".txt"] {
            XCTAssertThrowsError(try uploads.prepare(params: params(["name": name]), canUpload: true), name) {
                XCTAssertEqual(($0 as? NotesError)?.code, "invalid_attachment_filename")
            }
        }
        for fields: [String: Any] in [
            ["size": -1], ["size": true], ["size": 3.5], ["size": "3"], ["size": NSNull()],
            ["id": ""], ["id": String(repeating: "x", count: 129)], ["mimeType": "text/plain\r\nX: x"],
            ["name": NSNull()], ["path": "/etc/passwd"], ["url": "file:///anything"],
            ["digest": ["algorithm": "SHA256", "value": digest["value"]!]],
            ["digest": ["algorithm": "sha-256", "value": digest["value"]! + "="]],
            ["digest": digest.merging(["extra": "field"]) { $1 }], ["digest": NSNull()],
        ] {
            XCTAssertThrowsError(try uploads.prepare(params: params(fields), canUpload: true)) {
                XCTAssertEqual(($0 as? MCPRPCError)?.code, -32602)
            }
        }
        for size in [0, 67_108_865] {
            XCTAssertThrowsError(try uploads.prepare(params: params(["size": size]), canUpload: true)) { XCTAssertTrue($0 is NotesError) }
        }
    }

    func testStateBindsEveryArgumentAndCanOnlyBeRedeemedOnce() throws {
        let uploads = MCPUploads(endpoint: endpoint)
        let (state, id) = try reserve(uploads)
        let other = try reserve(uploads)
        XCTAssertNotEqual(other.state, state)
        XCTAssertNotEqual(other.id, id)
        XCTAssertThrowsError(try uploads.prepare(params: params(state: state), canUpload: true)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "upload_incomplete")
        }
        XCTAssertEqual(try uploads.receive(id: id, length: 3) {
            XCTAssertEqual(try uploads.receive(id: id, length: 3) { XCTFail(); return bytes }, 409)
            return bytes
        }, 201)
        XCTAssertEqual(try uploads.receive(id: id, length: 3) { XCTFail(); return bytes }, 409)
        var wrongTool = params(state: state)
        wrongTool["name"] = "other_tool"
        for changed in [wrongTool, params(state: NSNull()), params(state: state + "="), params(state: id),
                        params(state: state, extra: ["ref": "note-B"]), params(state: state, extra: ["position": false]),
                        params(state: state, extra: ["dry_run": true]), params(["name": "other.txt"], state: state),
                        params(["size": 4], state: state), params(["data": "YWJj"], state: state)] {
            XCTAssertThrowsError(try uploads.prepare(params: changed, canUpload: true)) {
                XCTAssertEqual(($0 as? MCPRPCError)?.code, -32602)
            }
        }
        let equivalent = params(["size": 3.0], state: state, extra: ["position": -0.0])
        guard case let .ready(frozen) = try uploads.prepare(params: equivalent, canUpload: true) else {
            return XCTFail("A retry must never issue a second target")
        }
        XCTAssertEqual(try Data(contentsOf: frozen.url), bytes)
        XCTAssertThrowsError(try uploads.prepare(params: equivalent, canUpload: true)) {
            XCTAssertEqual(($0 as? MCPRPCError)?.code, -32602)
        }
        XCTAssertEqual(try uploads.receive(id: id, length: 3) { XCTFail(); return bytes }, 404)
    }

    func testByteCountAndSlotQuotasExpireWithoutAClientRetry() throws {
        let clock = LockedValue(ContinuousClock.now)
        let uploads = MCPUploads(endpoint: endpoint, now: { clock.value })
        let large = ["size": 67_108_864]
        let first = try reserve(uploads, large)
        _ = try reserve(uploads, large)
        XCTAssertThrowsError(try reserve(uploads)) { XCTAssertEqual(($0 as? NotesError)?.code, "upload_capacity") }
        XCTAssertEqual(try uploads.receive(id: first.id, length: 67_108_864) { Data(count: 67_108_864) }, 201)
        clock.value += .seconds(601)
        guard case let .ready(frozen) = try uploads.prepare(params: params(large, state: first.state), canUpload: true) else {
            return XCTFail("An uploaded file can still be redeemed after the PUT deadline")
        }
        XCTAssertEqual(frozen.byteCount, 67_108_864)
        uploads.removeAll()
        let items = try (0..<16).map { _ in try reserve(uploads) }
        XCTAssertThrowsError(try reserve(uploads)) { XCTAssertEqual(($0 as? NotesError)?.code, "upload_capacity") }
        XCTAssertEqual(try uploads.receive(id: items[0].id, length: 3) { bytes }, 201)
        clock.value += .seconds(600)
        XCTAssertEqual(try uploads.receive(id: items[1].id, length: 3) { XCTFail(); return bytes }, 404)
        clock.value += .seconds(300)
        XCTAssertThrowsError(try uploads.prepare(params: params(state: items[0].state), canUpload: true)) {
            XCTAssertEqual(($0 as? MCPRPCError)?.code, -32602)
        }
        _ = try reserve(uploads)
    }

    func testConcurrentRetriesYieldExactlyOnePrivateCopy() throws {
        let uploads = MCPUploads(endpoint: endpoint)
        let ticket = try reserve(uploads)
        XCTAssertEqual(try uploads.receive(id: ticket.id, length: 3) { bytes }, 201)
        let results = LockedValue([Int]())
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            do {
                guard case .ready = try uploads.prepare(params: self.params(state: ticket.state), canUpload: true) else {
                    return XCTFail("Unexpected second target")
                }
                results.update { $0.append(0) }
            } catch { results.update { $0.append((error as? MCPRPCError)?.code ?? -1) } }
        }
        XCTAssertEqual(results.value.sorted(), Array(repeating: -32602, count: 11) + [0])
    }

    // AF_UNIX keeps the transport tests inside this process, with no network listener.
    private func exchange(_ server: HTTPMCPServer, _ request: String, eof: Bool = false) throws -> String {
        var pair: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(pair[0]); Darwin.close(pair[1]) }
        let client = FileHandle(fileDescriptor: pair[0], closeOnDealloc: false)
        try client.write(contentsOf: Data(request.utf8))
        if eof { Darwin.shutdown(pair[0], SHUT_WR) }
        server.processConnection(pair[1])
        Darwin.shutdown(pair[1], SHUT_WR)
        return String(decoding: try client.readToEnd() ?? Data(), as: UTF8.self)
    }

    private func server(_ uploads: MCPUploads? = nil, token: @escaping HTTPMCPServer.TokenProvider = { "alpha" }) throws -> HTTPMCPServer {
        let config = try HTTPMCPServer.Configuration(tokenProvider: token, allowedHosts: ["localhost"],
            allowedOrigins: ["https://notes.example.ts.net"], maximumBodyBytes: 1_024, bodyTimeout: 0.05)
        guard let uploads else {
            return HTTPMCPServer(configuration: config) {
                { _ in ["jsonrpc": "2.0", "id": 1, "result": ["ok": true]] }
            }
        }
        let notes = InMemoryNotes.sample()
        let mcp = MCPServer(reader: notes, writer: notes, allowNative: true, nativeHandler: { _, _ in
            XCTFail("A dry run must not write to Notes")
            throw NotesError("unexpected_write", "Unexpected native write.")
        }, exposureProfile: .remote, uploads: uploads)
        return HTTPMCPServer(configuration: config, uploads: uploads) {
            let connection = mcp.makeConnection()
            return { mcp.handle($0, connection: connection) }
        }
    }

    private func post(_ server: HTTPMCPServer, _ params: [String: Any], method: String = "tools/call",
                      name: String? = "attach_upload", token: String = "alpha") throws -> String {
        var parameters = params
        parameters["_meta"] = [MCPProtocol.protocolVersionKey: MCPProtocol.modernVersion,
                               MCPProtocol.clientCapabilitiesKey: ["extensions": [MCPProtocol.filesExtension: ["upload": [:]]]]]
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": parameters]
        let body = try JSONSerialization.data(withJSONObject: request)
        let header = name.map { "Mcp-Name: \($0)\r\n" } ?? ""
        return try exchange(server, "POST /notescli HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\n"
            + "Content-Type: application/json\r\nAccept: application/json, text/event-stream\r\n"
            + "MCP-Protocol-Version: 2026-07-28\r\nMcp-Method: \(method)\r\n\(header)"
            + "Content-Length: \(body.count)\r\n\r\n" + String(decoding: body, as: UTF8.self))
    }

    private func issue(_ server: HTTPMCPServer, params: [String: Any]? = nil) throws -> (state: String, path: String) {
        let response = try post(server, params ?? preview())
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"))
        XCTAssertFalse(response.contains("alpha"))
        let body = try XCTUnwrap(response.components(separatedBy: "\r\n\r\n").last)
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        return try target(XCTUnwrap(rpc["result"] as? [String: Any]))
    }

    private func preview(_ state: String? = nil) -> [String: Any] {
        params(["digest": digest], state: state, extra: ["ref": "welcome", "dry_run": true])
    }

    private func put(_ path: String, token: String = "alpha", host: String = "localhost", extra: String = "",
                     length: Int? = 3, body: String = "") -> String {
        let size = length.map { "Content-Length: \($0)\r\n" } ?? ""
        return "PUT \(path) HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(token)\r\n"
            + "Content-Type: application/octet-stream\r\n\(extra)\(size)\r\n\(body)"
    }

    func testPUTRequiresBearerHostOriginAndExactFramingBeforeReading() throws {
        let token = LockedValue("alpha")
        let http = try server(MCPUploads(endpoint: endpoint), token: { token.value })
        let (state, path) = try issue(http)
        for (request, status) in [
            (put(path, token: "wrong"), 401), (put(path, extra: "Authorization: Bearer alpha\r\n"), 401),
            (put(path, host: "bad.example"), 403), (put(path, extra: "Origin: https://bad.example\r\n"), 403),
            (put(path + "/other"), 404), (put(path + "?secret=1"), 404),
            (put(path).replacingOccurrences(of: "PUT ", with: "GET "), 405),
            (put(path, extra: "Transfer-Encoding: chunked\r\n"), 400), (put(path, extra: "Expect: 100-continue\r\n"), 400),
            (put(path, extra: "Content-Length: 3\r\n"), 400), (put(path, length: nil), 411),
            (put(path, length: 4), 400), (put(path, length: 67_108_865), 413),
            (put(path, extra: "Content-Type: text/plain\r\n"), 415), (put(path, extra: "Content-Encoding: gzip\r\n"), 415),
            (put(path, extra: "Content-Range: bytes 0-2/3\r\n"), 415),
        ] {
            let reply = try exchange(http, request)
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 \(status) "), reply)
            XCTAssertFalse(reply.contains(path))
            XCTAssertFalse(reply.contains(state))
        }
        XCTAssertTrue(try exchange(server(), put(path)).hasPrefix("HTTP/1.1 404"))
        token.value = "beta"
        XCTAssertTrue(try exchange(http, put(path)).hasPrefix("HTTP/1.1 401"))
        XCTAssertTrue(try exchange(http, put(path, token: "beta")).hasPrefix("HTTP/1.1 404"))
        token.value = "alpha"
        XCTAssertTrue(try exchange(http, put("/notescli" + path, extra: "Origin: https://notes.example.ts.net\r\n", body: "abc")).hasPrefix("HTTP/1.1 201"))
        XCTAssertTrue(try exchange(http, put(path)).hasPrefix("HTTP/1.1 409"))
        let retry = preview(state)
        token.value = "beta"
        XCTAssertTrue(try post(http, retry, token: "beta").contains("-32602"))
        token.value = "alpha"
        let result = try post(http, retry)
        XCTAssertTrue(result.contains("\"file_bytes\":3"))
        XCTAssertFalse(result.contains(state))
        XCTAssertFalse(result.contains(path))
        XCTAssertFalse(result.contains("notescli-attachment-"))
        XCTAssertTrue(try post(http, retry).contains("-32602"))
    }

    func testFailedPUTDiscardsReservationForBadChecksumTruncationAndTimeout() throws {
        let http = try server(MCPUploads(endpoint: endpoint))
        for (body, eof, status) in [("abd", false, 400), ("a", true, 400), ("a", false, 408)] {
            let (state, path) = try issue(http)
            XCTAssertTrue(try exchange(http, put(path, body: body), eof: eof).hasPrefix("HTTP/1.1 \(status)"))
            XCTAssertTrue(try exchange(http, put(path)).hasPrefix("HTTP/1.1 404"))
            XCTAssertTrue(try post(http, preview(state)).contains("-32602"))
        }
    }

    func testOnlyTheReservedPUTCanExceedTheJSONBodyLimit() throws {
        let http = try server(MCPUploads(endpoint: endpoint))
        let body = String(repeating: "x", count: 4_096)
        let dryRun: [String: Any] = ["ref": "welcome", "dry_run": true]
        var request = params(["size": body.utf8.count], extra: dryRun)
        let (state, path) = try issue(http, params: request)
        let oversized = params(["size": body.utf8.count, "data": Data(body.utf8).base64EncodedString()], extra: dryRun)
        XCTAssertTrue(try post(http, oversized).hasPrefix("HTTP/1.1 413"))
        XCTAssertTrue(try exchange(http, put(path, length: body.utf8.count, body: body)).hasPrefix("HTTP/1.1 201"))
        request["requestState"] = state
        XCTAssertTrue(try post(http, request).contains("\"file_bytes\":4096"))
    }

    func testModernTaskHeadersAndSkillsGet() throws {
        let http = try server()
        for method in ["tasks/get", "tasks/cancel", "tasks/update"] {
            let args = ["taskId": "job-1"]
            XCTAssertTrue(try post(http, args, method: method, name: "job-1").hasPrefix("HTTP/1.1 200"))
            for name: String? in [nil, "wrong", "job-1\r\nMcp-Name: job-1", "=?base64?bad!?="] {
                XCTAssertTrue(try post(http, args, method: method, name: name).contains("-32020"))
            }
            XCTAssertTrue(try post(http, [:], method: method, name: nil).contains("-32020"))
            let encoded = "=?base64?" + Data("tâche".utf8).base64EncodedString() + "?="
            XCTAssertTrue(try post(http, ["taskId": "tâche"], method: method, name: encoded).hasPrefix("HTTP/1.1 200"))
        }
        XCTAssertTrue(try post(http, ["uri": "skill://notes/SKILL.md"], method: "skills/get", name: nil).hasPrefix("HTTP/1.1 200"))
    }
}

private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
    func update(_ body: (inout T) -> Void) { lock.withLock { body(&storage) } }
}
