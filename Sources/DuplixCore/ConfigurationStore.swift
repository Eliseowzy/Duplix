import Foundation

/// Configuration storage is independent from Run recording and review history.
/// Values are immutable profile versions and Keychain account references.
public struct ConfigurationStore: Sendable {
    public static let local = ConfigurationStore(file: URL.applicationSupportDirectory.appending(path: "Duplix/configuration-v1.sqlite"))
    public let file: URL
    public init(file: URL) { self.file = file }

    public struct Binding: Decodable {
        public let id, model: String
        public var profile: Profile {
            get throws { try JSONDecoder().decode(Profile.self, from: Data(model.utf8)) }
        }
    }
    public struct View: Decodable {
        public let generation: Int
        public let current, previous: Binding?
        public let disabled: Bool
    }
    private func request(_ change: Object) throws -> View {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let request: Object = ["op": "settings", "version": 1, "path": file.path, "change": change]
        guard let data = Rust.request(["op": "runtime", "request": request]) else { throw EmbeddedRun.Invalid.rejected }
        return try JSONDecoder().decode(View.self, from: data)
    }
    public func view() throws -> View {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return View(generation: 0, current: nil, previous: nil, disabled: false)
        }
        return try request(["op": "view"])
    }
    public func activate(_ profile: Profile, credential: String, base: Int) throws -> View {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(profile), as: UTF8.self)
        return try request(["op": "activate", "id": UUID().uuidString, "base": base,
                            "profile": json, "credential": credential])
    }
    public func rollback(_ binding: Binding, base: Int) throws -> View {
        try request(["op": "rollback", "id": UUID().uuidString, "base": base, "target": binding.id])
    }
    public func disable(credential: String) throws {
        _ = try request(["op": "disable", "credential": credential])
    }
}
