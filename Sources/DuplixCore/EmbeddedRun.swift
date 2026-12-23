import Foundation

/// The native adapter owns one generation. Effects are consumed synchronously
/// in commit order. A repeated command never returns a second start signal.
@MainActor public final class EmbeddedRun {
    public enum Invalid: Error { case rejected }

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
        public let question, message, note: String?
        public let reviewed, skipped, inspection, deferred, settle, retry, nudge: Bool?
        public let outcome: Completion?
    }

    private struct Reply: Decodable {
        let handle, revision, millis, steps: Int
        let phase: String
        let effects: [Work]
        let unsafeToRepeat: Bool
    }
    private let handle: Int
    private var snapshot: Reply
    private var started = Set<Int>()
    private var timestamp = ContinuousClock.now
    private var remainder = Duration.zero
    public var steps: Int { snapshot.steps }
    public var revision: Int { snapshot.revision }
    public var phase: String { snapshot.phase }
    public var unsafeToRepeat: Bool { snapshot.unsafeToRepeat }
    public var remaining: Duration {
        .milliseconds(snapshot.millis) - remainder - timestamp.duration(to: .now)
    }

    private static func send(_ request: Object) throws -> Reply {
        guard let data = Rust.request(["op": "runtime", "request": request]) else { throw Invalid.rejected }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Reply.self, from: data)
    }

    public init(task: UUID, run: UUID, goal: String, binding: String, seconds: Int, journal: URL? = nil) throws {
        guard (1...86400).contains(seconds) else { throw Invalid.rejected }
        let initial: Object = ["rules": 1, "run": run.uuidString, "task": task.uuidString, "goal": goal,
                               "binding": binding, "millis": seconds * 1000, "steps": TaskBudget.maxSteps]
        var request: Object = ["op": "open", "version": 1, "initial": initial]
        if let journal { request["journal"] = journal.path }
        let reply = try Self.send(request)
        handle = reply.handle
        snapshot = reply
    }

    public struct Inspection: Decodable {
        public let run: String
        public let attempts: Int
        public let unsafe: Bool
    }

    public static func inspect(task: UUID, journal: URL) throws -> Inspection {
        let request: Object = ["op": "inspect", "version": 1, "journal": journal.path, "task": task.uuidString]
        guard let data = Rust.request(["op": "runtime", "request": request]) else { throw Invalid.rejected }
        return try JSONDecoder().decode(Inspection.self, from: data)
    }

    deinit {
        _ = Rust.request(["op": "runtime", "request": ["op": "close", "version": 1, "handle": handle] as Object])
    }

    private func command(_ object: Object) throws {
        snapshot = try Self.send(["op": "host", "version": 1, "handle": handle, "command": object])
    }

    @discardableResult public func fact(_ event: Object, attempt: Int? = nil) throws -> [Work] {
        let now = ContinuousClock.now
        let delta = timestamp.duration(to: now) + remainder
        let parts = delta.components
        let millis = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
        var request: Object = ["op": "fact", "id": UUID().uuidString, "parent": revision,
                               "elapsed_ms": millis, "event": event]
        if let attempt { request["attempt"] = attempt }
        try command(request)
        timestamp = now
        remainder = delta - .milliseconds(millis)
        return snapshot.effects
    }

    public func startAttempt() throws -> Int {
        let id = revision
        guard !started.contains(id), remaining > .zero else { throw Invalid.rejected }
        try command(["op": "claim", "revision": id])
        try command(["op": "dispatch", "revision": id])
        guard started.insert(id).inserted else { throw Invalid.rejected }
        return id
    }

    public func block(_ id: UUID) throws { try command(["op": "block", "id": id.uuidString]) }
    public func release(_ id: UUID) throws { try command(["op": "release", "id": id.uuidString]) }
}
