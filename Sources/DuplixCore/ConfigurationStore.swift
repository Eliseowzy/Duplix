import Foundation

/// Configuration storage is independent from Run recording and review history.
/// Values are immutable profile versions and Keychain account references.
public struct ConfigurationStore: Sendable {
    public static let local = ConfigurationStore(file: URL.applicationSupportDirectory.appending(path: "Duplix/configuration-v1.sqlite"))
    public let file: URL
    public init(file: URL) { self.file = file }

    public struct Binding: Decodable {
        public let id, model: String
        public let credential_ref: String
        public var profile: Profile {
            get throws { try JSONDecoder().decode(Profile.self, from: Data(model.utf8)) }
        }
    }
    public struct ImportReceipt: Decodable {
        public let source, activation, legacy_reference: String
    }
    public struct View: Decodable {
        public let import_receipt: ImportReceipt?
        public let generation: Int
        public let selection: String?
        public let authorized: [String: Binding]
        public let current, previous: Binding?
        public let disabled: Bool
        public let staged, retired: [String]
        public let imported_minutes: Int?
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
            return View(import_receipt: nil, generation: 0, selection: nil, authorized: [:], current: nil, previous: nil, disabled: false, staged: [], retired: [], imported_minutes: nil)
        }
        return try request(["op": "view"])
    }
    public func stage(_ credential: String) throws {
        _ = try request(["op": "stage", "credential": credential])
    }
    /// Retire in SQLite before removing a Keychain item. A crash at either
    /// boundary leaves an idempotent cleanup request and no usable candidate.
    public func collect(_ remove: (String) throws -> Void) throws {
        for account in try view().staged {
            let fields = account.split(separator: ":", maxSplits: 2)
            guard fields.count == 3, fields[0] == "duplix-v1", UUID(uuidString: String(fields[1])) != nil else {
                throw EmbeddedRun.Invalid.rejected
            }
            _ = try request(["op": "retire", "credential": account])
            try remove(account)
            _ = try request(["op": "collected", "credential": account])
        }
    }

    public func activate(_ profile: Profile, credential: String, base: Int, importedMinutes: Int? = nil, legacyReference: String? = nil, requestID: UUID = UUID()) throws -> View {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(profile), as: UTF8.self)
        var change: Object = ["op": "activate", "id": requestID.uuidString, "base": base,
                              "profile": json, "credential": credential]
        if let importedMinutes { change["imported_minutes"] = importedMinutes }
        if let legacyReference { change["legacy_reference"] = legacyReference }
        return try request(change)
    }
    public func rollback(_ binding: Binding, base: Int, requestID: UUID = UUID()) throws -> View {
        try request(["op": "rollback", "id": requestID.uuidString, "base": base, "target": binding.id])
    }
    public func disable(credential: String) throws {
        _ = try request(["op": "disable", "credential": credential])
    }
}
