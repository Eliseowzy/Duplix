import Foundation

/// Only template choices and fixed synthetic comparison evidence are durable.
/// Row contents never go to the configuration database.
public struct ReviewPolicy: Sendable {
    public static let local = ReviewPolicy(file: URL.applicationSupportDirectory.appending(path: "Duplix/review-v1.sqlite"))
    public let store: ConfigurationStore
    public init(file: URL) { store = ConfigurationStore(file: file) }

    public struct Snapshot: Decodable, Sendable {
        public let generation: Int
        public let stamp, activation, proposal, approval, report: String?
        public let checklist: Bool
        public let comparison: [Int]?
    }
    public struct Product: Decodable, Sendable {
        public let rows: [String]
        public let matched, expected: Int
        public let verified, repaired: Bool
    }
    private static func request<T: Decodable>(_ request: Object) throws -> T {
        guard let data = Rust.request(["op": "runtime", "request": request]) else { throw EmbeddedRun.Invalid.rejected }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func change(_ value: Object) throws -> Snapshot {
        try FileManager.default.createDirectory(at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try Self.request(["op": "review_policy", "version": 1, "path": store.file.path, "change": value])
    }
    public func view() throws -> Snapshot { try change(["op": "view"]) }
    public func prepare(id: UUID, base: Int, checklist: Bool) throws -> Snapshot {
        try change(["op": "prepare", "proposal": id.uuidString, "base": base, "checklist": checklist])
    }
    public func activate(id: UUID, approval: UUID) throws -> Snapshot {
        try change(["op": "activate", "proposal": id.uuidString, "approval": approval.uuidString])
    }
    public func withdraw(proposal: String) throws -> Snapshot {
        try change(["op": "withdraw", "proposal": proposal])
    }
    public static func evaluate(checklist: Bool, source: [String], rows: [String], complete: Bool) throws -> Product {
        try request(["op": "review_rows", "version": 1, "source": source, "rows": rows,
                     "checklist": checklist, "complete": complete])
    }
}
