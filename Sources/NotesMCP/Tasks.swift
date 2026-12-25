import Foundation

/// Tasks belong to one server (one local client or one bearer-token endpoint).
/// IDs are opaque, and there is deliberately no cross-client enumeration method.
final class MCPTasks: @unchecked Sendable {
    private final class Job: @unchecked Sendable {
        let id = UUID().uuidString
        let principal = MCPUploads.principal
        let created = Date()
        let token: MCPRequestCancellation
        let finished = DispatchSemaphore(value: 0)
        let name: String
        var updated = Date()
        var status = "working"
        var message: String
        var result: Result<[String: Any], Error>?
        var ttlMs: Int?
        var exposed = false
        var work: (() throws -> [String: Any])?

        init(name: String, token: MCPRequestCancellation, work: @escaping () throws -> [String: Any]) {
            self.name = name
            self.token = token
            self.work = work
            message = "Running \(name)."
        }

        func fields() -> [String: Any] {
            let iso = ISO8601DateFormatter()
            return ["taskId": id, "status": status, "statusMessage": message,
                    "createdAt": iso.string(from: created), "lastUpdatedAt": iso.string(from: updated),
                    "ttlMs": ttlMs as Any? ?? NSNull(), "pollIntervalMs": 2000]
        }
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private let running = DispatchGroup()
    private var stopping = false
    private let queue = DispatchQueue(label: "notescli.background-tools", qos: .userInitiated, attributes: .concurrent)
    private let delay: TimeInterval
    private let retention: TimeInterval
    init(delay: TimeInterval = 2, retention: TimeInterval = 3600) {
        self.delay = delay
        self.retention = retention
    }

    func perform(name: String, token: MCPRequestCancellation, work: @escaping () throws -> [String: Any]) throws -> [String: Any] {
        let job = Job(name: name, token: token, work: work)
        try lock.withLock {
            guard !stopping, jobs.values.filter({ $0.status == "working" }).count < 8, jobs.count < 128 else {
                throw MCPRPCError(code: -32603, message: "Too many tasks. Try again later.", data: nil)
            }
            running.enter()
            jobs[job.id] = job
        }
        queue.async { [self] in
            defer { running.leave() }
            let outcome = Result { try MCPUploads.withPrincipal(job.principal) { try job.work!() } }
            job.work = nil // Release arguments, including any file bytes, immediately.
            lock.withLock {
                job.updated = Date()
                job.ttlMs = Int(ceil((max(0, job.updated.timeIntervalSince(job.created)) + retention) * 1000))
                job.result = outcome
                switch outcome {
                case .success:
                    job.status = "completed"; job.message = "Finished \(name)."
                case .failure(is MCPRequestCancelled):
                    job.status = "cancelled"; job.message = "Cancelled."
                case .failure:
                    job.status = "failed"; job.message = "Could not finish \(name)."
                }
                if job.exposed { expire(job.id, after: retention) }
            }
            job.finished.signal()
        }
        _ = job.finished.wait(timeout: .now() + delay)
        return try lock.withLock {
            if let result = job.result {
                jobs[job.id] = nil
                return try result.get()
            }
            job.exposed = true
            var fields = job.fields()
            fields["resultType"] = "task"
            return fields
        }
    }

    /// The transport can close after receiving a task ID. Stop queued work, but
    /// keep the process alive until a write finishes its verification and journal.
    func drain() {
        lock.withLock {
            stopping = true
            for job in jobs.values where job.status == "working" { _ = job.token.requestTaskCancellation() }
        }
        running.wait()
    }

    /// Start the expiry clock once the work finishes. A task may outlive its caller.
    private func expire(_ id: String, after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.jobs[id] = nil }
        }
    }

    func handle(_ method: String, id: String?, inputResponses: [String: Any]? = nil) throws -> [String: Any] {
        try lock.withLock {
            guard let id, let job = jobs[id], job.exposed, job.principal == MCPUploads.principal else {
                throw MCPRPCError(code: -32602, message: "Unknown or expired task.", data: nil)
            }
            if method == "tasks/update" {
                guard inputResponses != nil else { throw MCPRPCError(code: -32602, message: "inputResponses must be an object.", data: nil) }
                // This server issues no task input requests. Ignore unmatched responses.
                return [:]
            }
            if method == "tasks/cancel" {
                if job.status == "working" {
                    job.message = job.token.requestTaskCancellation() ? "Cancelling." : "A write is in progress. Waiting for its result."
                    job.updated = Date()
                }
                return [:]
            }
            var value = job.fields()
            if let result = job.result {
                switch result {
                case .success(let body): value["result"] = body
                case .failure(let error as MCPRPCError):
                    var info: [String: Any] = ["code": error.code, "message": error.message]
                    info["data"] = error.data
                    value["error"] = info
                case .failure where job.status != "cancelled": value["error"] = ["code": -32603, "message": job.message]
                default: break
                }
            }
            return value
        }
    }
}
