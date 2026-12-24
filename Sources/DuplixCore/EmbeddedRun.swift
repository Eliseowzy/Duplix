import Foundation

/// The native adapter owns one generation. Effects are consumed synchronously
/// in commit order. A repeated command never returns a second start signal.
@MainActor public final class EmbeddedRun {
    public enum Invalid: Error {
        case rejected
        case host(request: String, reason: String, next: String)
    }
    private struct Refusal: Decodable {
        let requestId, error, next: String
    }

    public struct Completion: Decodable {
        public let kind: String
        public let text, message, title, reason: String?
        public let items: [String]?
        public let index: Int?
    }

    public struct Work: Decodable {
        public let kind: String
        public let index: Int?
        public let action: ComputerAction?
        public let turns: [Int]?
        public let turn, id: Int?
        public let query: String?
        public let results: [String?]?
        public let question, message, note: String?
        public let reviewed, skipped, inspection, deferred, settle, retry, nudge: Bool?
        public let outcome: Completion?
    }

    public struct Restored: Decodable {
        public let goal: String
        public let pending: [Work]
        private struct Proposal: Decodable { let id, name: String }
        private let call: Proposal
        public var question: Call? {
            guard pending.count == 1, pending[0].kind == "ask", let text = pending[0].question,
                  call.name == "ask_user" else { return nil }
            return Call(id: call.id, name: call.name, arguments: ["question": text])
        }
    }
    public var restored: Restored? { snapshot.restored }

    private struct Reply: Decodable {
        let handle, revision, millis, steps: Int
        let phase: String
        let effects: [Work]
        let unsafeToRepeat: Bool
        let restored: Restored?
    }
    private let handle: Int
    public let binding: String
    private var snapshot: Reply
    private var started = Set<Int>()
    private var timestamp = ContinuousClock.now
    private var remainder = Duration.zero
    public var steps: Int { snapshot.steps }
    public var revision: Int { snapshot.revision }
    public var phase: String { snapshot.phase }
    public var unsafeToRepeat: Bool { dispatching || blocked || snapshot.unsafeToRepeat }
    public var remaining: Duration {
        let waiting = ["asking", "confirming", "verifying", "cleaning"].contains(snapshot.phase)
        return .milliseconds(snapshot.millis) - remainder - (waiting ? .zero : timestamp.duration(to: .now))
    }

    private static func send(_ request: Object) throws -> Reply {
        guard let data = Rust.request(["op": "runtime", "request": request]) else { throw Invalid.rejected }
        return try decode(data)
    }

    private static func decode(_ data: Data) throws -> Reply {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if let refusal = try? decoder.decode(Refusal.self, from: data) {
            throw Invalid.host(request: refusal.requestId, reason: refusal.error, next: refusal.next)
        }
        return try decoder.decode(Reply.self, from: data)
    }

    // Only an owned envelope crosses the actor boundary. No SQLite operation
    // retains a Swift pointer or needs a callback on the main actor.
    private static func background(_ request: Object) async throws -> Reply {
        let envelope: Object = ["op": "runtime", "request": request]
        guard JSONSerialization.isValidJSONObject(envelope) else { throw Invalid.rejected }
        let bytes = try JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes])
        let result = await Task.detached(priority: .userInitiated) { Rust.request(bytes) }.value
        guard let result else { throw Invalid.rejected }
        return try decode(result)
    }

    private static func creation(task: UUID, run: UUID, goal: String, binding: String, seconds: Int, journal: URL? = nil, recoverable: Bool = false, configuration: ConfigurationStore? = nil) throws -> Object {
        guard (1...86400).contains(seconds) else { throw Invalid.rejected }
        let initial: Object = ["rules": 1, "run": run.uuidString, "task": task.uuidString, "goal": goal,
                               "binding": binding, "millis": seconds * 1000, "steps": TaskBudget.maxSteps]
        var request: Object = ["op": "open", "version": 1, "initial": initial]
        if let journal {
            request = ["op": "retain", "version": 1, "initial": initial, "path": journal.path, "full": recoverable]
        } else if recoverable { throw Invalid.rejected }
        if let configuration {
            request = ["op": "adopt", "version": 1, "initial": initial, "configuration": configuration.file.path, "full": recoverable]
            if let journal { request["journal"] = journal.path }
        }
        return request
    }

    public static func open(task: UUID, run: UUID, goal: String, binding: String, seconds: Int, journal: URL? = nil, recoverable: Bool = false, configuration: ConfigurationStore? = nil) async throws -> EmbeddedRun {
        let request = try creation(task: task, run: run, goal: goal, binding: binding, seconds: seconds, journal: journal, recoverable: recoverable, configuration: configuration)
        let reply = try await background(request)
        return EmbeddedRun(binding: binding, reply: reply)
    }

    public convenience init(task: UUID, run: UUID, goal: String, binding: String, seconds: Int, journal: URL? = nil, recoverable: Bool = false, configuration: ConfigurationStore? = nil) throws {
        let request = try Self.creation(task: task, run: run, goal: goal, binding: binding, seconds: seconds, journal: journal, recoverable: recoverable, configuration: configuration)
        try self.init(binding: binding, reply: Self.send(request))
    }

    private init(binding: String, reply: Reply) {
        self.binding = binding
        handle = reply.handle
        snapshot = reply
    }

    public init(recovering journal: URL, task: UUID, run: UUID, binding: String, configuration: ConfigurationStore? = nil) throws {
        self.binding = binding
        var request: Object = ["op": "recover", "version": 1, "task": task.uuidString,
                               "run": run.uuidString, "path": journal.path, "binding": binding]
        if let configuration { request["configuration"] = configuration.file.path }
        let reply = try Self.send(request)
        handle = reply.handle
        snapshot = reply
    }

    public struct Inspection: Codable {
        public struct Detail: Codable {
            public let revision, turn, index: Int
            public let status: String
            public let reviewed, write: Bool
            public let impact: [String: Int]?
        }
        public let adoption: String?
        public let details: [Detail]
        public let run: String
        public let attempts: Int
        public let unsafe: Bool
    }

    public static func inspect(task: UUID, journal: URL, original: UUID? = nil) throws -> Inspection {
        var request: Object = ["op": "inspect", "version": 1, "journal": journal.path, "task": task.uuidString]
        if let original { request["original"] = original.uuidString }
        guard let data = Rust.request(["op": "runtime", "request": request]) else { throw Invalid.rejected }
        return try JSONDecoder().decode(Inspection.self, from: data)
    }

    deinit {
        _ = Rust.request(["op": "runtime", "request": ["op": "close", "version": 1, "handle": handle] as Object])
    }

    private var writing = false
    private var pendingControls: [Object] = []
    private var blocked = false
    private var dispatching = false

    private func envelope(_ object: Object) -> Object {
        ["op": "host", "version": 1, "handle": handle,
         "request_id": object["id"] as? String ?? UUID().uuidString, "command": object]
    }

    private func command(_ object: Object) throws {
        guard !writing, !blocked else { throw Invalid.rejected }
        snapshot = try Self.send(envelope(object))
    }

    // During a commit the desktop input gate has already closed synchronously.
    // Drain all control edges before exposing work, without waiting on the UI.
    private func control(_ object: Object) throws {
        if !writing { try command(object); return }
        guard pendingControls.count < 16 else { blocked = true; throw Invalid.rejected }
        pendingControls.append(object)
    }

    private func commit(_ object: Object) async throws -> [Work] {
        let kind = (object["event"] as? Object)?["kind"] as? String
        let cleanup = kind == "cancel" || kind == "cleaned"
        guard !writing, !blocked || cleanup else { throw Invalid.rejected }
        writing = true
        defer { writing = false }
        func send(_ body: Object) async throws -> Reply {
            try await Self.background(envelope(body))
        }
        do {
            snapshot = try await send(object)
            let effects = snapshot.effects
            while !pendingControls.isEmpty {
                snapshot = try await send(pendingControls.removeFirst())
            }
            guard !blocked || cleanup else { throw Invalid.rejected }
            return effects
        } catch {
            if case Invalid.host(_, _, "reconcile") = error { blocked = true }
            if !pendingControls.isEmpty { blocked = true; pendingControls.removeAll() }
            throw error
        }
    }

    private func prepare(_ event: Object, attempt: Int?) -> (Object, ContinuousClock.Instant, Duration) {
        let now = ContinuousClock.now
        let waiting = ["asking", "confirming", "verifying", "cleaning"].contains(phase)
        let delta = (waiting ? Duration.zero : timestamp.duration(to: now)) + remainder
        let parts = delta.components
        let millis = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
        var request: Object = ["op": "fact", "id": UUID().uuidString, "parent": revision,
                               "elapsed_ms": millis, "event": event]
        if let attempt { request["attempt"] = attempt }
        return (request, now, delta - .milliseconds(millis))
    }

    @discardableResult public func record(_ event: Object, attempt: Int? = nil) async throws -> [Work] {
        let (request, now, fraction) = prepare(event, attempt: attempt)
        let effects = try await commit(request)
        timestamp = now
        remainder = fraction
        return effects
    }

    @discardableResult public func fact(_ event: Object, attempt: Int? = nil) throws -> [Work] {
        let (request, now, fraction) = prepare(event, attempt: attempt)
        try command(request)
        timestamp = now
        remainder = fraction
        return snapshot.effects
    }

    public func beginAttempt(validate: () throws -> Void) async throws -> Int {
        guard let id = try await beginAttempt(while: { true }, validate: validate) else { throw Invalid.rejected }
        return id
    }

    /// A pause before dispatch leaves an unconsumed claim for Recheck. After
    /// dispatch the caller always needs the attempt ID to file a receipt.
    public func beginAttempt(while current: () -> Bool, validate: () throws -> Void) async throws -> Int? {
        let id = revision
        guard !dispatching, !started.contains(id), remaining > .zero else { throw Invalid.rejected }
        guard current() else { return nil }
        try validate()
        _ = try await commit(["op": "claim", "revision": id])
        guard current() else { return nil }
        try validate()
        guard remaining > .zero, id == revision else { throw Invalid.rejected }
        dispatching = true
        defer { dispatching = false }
        do { _ = try await commit(["op": "dispatch", "revision": id]) }
        catch { blocked = true; throw error }
        guard started.insert(id).inserted else { throw Invalid.rejected }
        try validate()
        return id
    }

    public func startAttempt() throws -> Int {
        let id = revision
        guard !started.contains(id), remaining > .zero else { throw Invalid.rejected }
        try command(["op": "claim", "revision": id])
        guard remaining > .zero else { throw Invalid.rejected }
        try command(["op": "dispatch", "revision": id])
        guard started.insert(id).inserted else { throw Invalid.rejected }
        return id
    }

    public func revoke() throws { try control(["op": "revoke"]) }
    public func block(_ id: UUID) throws { try control(["op": "block", "id": id.uuidString]) }
    public func release(_ id: UUID) throws { try control(["op": "release", "id": id.uuidString]) }
}
