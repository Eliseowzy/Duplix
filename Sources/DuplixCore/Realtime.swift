import Foundation

public enum Service: String, Codable, CaseIterable, Sendable {
    case gemini = "Gemini Live"
    case qwen = "Qwen Omni Realtime"
    case openAI = "OpenAI Realtime"
    case openAIResponses = "OpenAI Responses"
    case openAICompatible = "OpenAI 兼容"
    case deepSeek = "DeepSeek"

    public var model: String {
        switch self {
        case .gemini: "gemini-4-live"
        case .qwen: "qwen3.8-omni-flash-realtime"
        case .openAI: "gpt-realtime-2.1"
        case .openAIResponses: "gpt-5.4-mini"
        case .openAICompatible: ""
        case .deepSeek: "deepseek-flash"
        }
    }

    /// Full-duplex realtime WebSocket services support native audio input and continuous frame streaming.
    public var isRealtime: Bool {
        switch self {
        case .gemini, .qwen, .openAI: true
        case .openAIResponses, .openAICompatible, .deepSeek: false
        }
    }
}

public enum CompatibleAPI: String, Codable, CaseIterable, Sendable {
    case chat, responses

    public var title: String {
        switch self {
        case .chat: "Chat Completions"
        case .responses: "Responses API"
        }
    }

    var suffix: String {
        switch self {
        case .chat: "/chat/completions"
        case .responses: "/responses"
        }
    }
}

public struct Profile: Codable, Equatable, Sendable {
    public static let effortLevels = ["low", "high", "max"]

    /// A reference only. Legacy profiles have no version suffix.
    public var credentialID: UUID?
    public var service: Service = .gemini {
        didSet { if service != oldValue { resetCompatibleModel() } }
    }
    public var model = Service.gemini.model {
        didSet { if model != oldValue { resetCompatibleModel() } }
    }
    public var baseURL = "" {
        didSet { if baseURL != oldValue { resetCompatibleModel() } }
    }
    public var compatibleAPI: CompatibleAPI {
        didSet { if compatibleAPI != oldValue { compatibleEffort = ""; credentialID = nil } }
    }
    /// An empty effort leaves the decision to the server. An empty list means no reasoning.
    public var compatibleEffort = ""
    public private(set) var compatibleLevels: [String]?

    private mutating func resetCompatibleModel() {
        credentialID = nil
        compatibleEffort = ""
        compatibleLevels = nil
    }

    public mutating func select(_ item: CompatibleModel) {
        model = item.id
        if let api = item.preferredAPI { compatibleAPI = api }
        compatibleLevels = item.levels
        if !availableEfforts.contains(compatibleEffort) { compatibleEffort = "" }
    }

    public var availableEfforts: [String] {
        compatibleLevels ?? ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
    }
    /// Optional for Qwen: empty uses the region's shared endpoint.
    public var workspace = "" { didSet { if workspace != oldValue { credentialID = nil } } }
    public var region = "cn-beijing" { didSet { if region != oldValue { credentialID = nil } } }
    /// Reasoning effort for DeepSeek Responses API ("low", "high", "max").
    public var effort = "low"

    public init(service: Service = .gemini, model: String? = nil, workspace: String = "",
                region: String = "cn-beijing", effort: String = "low", baseURL: String = "",
                compatibleAPI: CompatibleAPI = .chat) {
        self.service = service
        self.model = model ?? service.model
        self.baseURL = baseURL
        self.compatibleAPI = compatibleAPI
        self.workspace = workspace
        self.region = region
        self.effort = effort
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        credentialID = try c.decodeIfPresent(UUID.self, forKey: .credentialID)
        service = try c.decodeIfPresent(Service.self, forKey: .service) ?? .gemini
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? service.model
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        compatibleAPI = try c.decodeIfPresent(CompatibleAPI.self, forKey: .compatibleAPI) ?? .chat
        compatibleLevels = try c.decodeIfPresent([String].self, forKey: .compatibleLevels)
        compatibleEffort = try c.decodeIfPresent(String.self, forKey: .compatibleEffort) ?? ""
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace) ?? ""
        region = try c.decodeIfPresent(String.self, forKey: .region) ?? "cn-beijing"
        effort = try c.decodeIfPresent(String.self, forKey: .effort) ?? "low"
    }

    fileprivate var fields: Object {
        ["service": service.rawValue, "model": model, "workspace": workspace, "region": region, "effort": effort]
    }

    private var validation: Object {
        Rust.json(["op": "profile", "profile": fields]) ?? [:]
    }

    public var validModelID: Bool { validation["validModel"] as? Bool ?? false }
    public var validEffort: Bool { Self.effortLevels.contains(effort) }
    public var endpoint: URL? {
        if service == .openAICompatible { return validModelID ? compatibleEndpoint : nil }
        return (validation["endpoint"] as? String).flatMap(URL.init(string:))
    }

    private static let loopback = ["localhost", "127.0.0.1", "[::1]"]
    public var permitsEmptyKey: Bool {
        guard service == .openAICompatible, let endpoint = compatibleEndpoint,
              let host = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.host else { return false }
        return Self.loopback.contains(host)
    }

    // Parse custom URLs with the same URL implementation used for the request.
    public var compatibleEndpoint: URL? {
        compatibleURL(suffix: compatibleAPI.suffix)
    }

    public var modelsEndpoint: URL? {
        guard service == .openAICompatible else { return nil }
        return compatibleURL(suffix: "/models")
    }

    private func compatibleURL(suffix: String) -> URL? {
        let raw = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 2048,
              raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.contains("\\"), !raw.contains("%"),
              var parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443),
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || (scheme == "http" && Self.loopback.contains(host))
        else { return nil }
        parts.scheme = scheme
        parts.host = host
        var path = parts.path
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/v1" }
        // An explicitly pasted endpoint can be reused when switching protocols.
        let suffixes = CompatibleAPI.allCases.map(\.suffix) + ["/models"]
        if let previous = suffixes.first(where: { path.hasSuffix($0) }) {
            path.removeLast(previous.count)
        }
        parts.path = path + suffix
        return parts.url
    }
}

public typealias Object = [String: Any]

public struct Call {
    public let id: String
    public let name: String
    public let arguments: Object
    public init(id: String, name: String, arguments: Object) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

public enum Event {
    case ready, end, interrupted
    case failed(code: String? = nil, message: String? = nil)
    case text(String), transcript(String), audio(Data), tools([Call])
}

public struct Wire {
    public let profile: Profile
    public init(_ profile: Profile) { self.profile = profile }
    // Only the codec changes. The original profile owns URL, model validation and credentials.
    private var codec: Service {
        profile.service == .openAICompatible && profile.compatibleAPI == .responses ? .openAIResponses : profile.service
    }
    public var usesChatCompletions: Bool { codec == .openAICompatible }
    public var rate: Double { profile.service == .openAI ? 24000 : 16000 }

    public func setup(instructions: String, functions: [Object]) -> Object {
        var fields = profile.fields
        fields["service"] = codec.rawValue
        if profile.service == .openAICompatible && !profile.compatibleEffort.isEmpty &&
            profile.availableEfforts.contains(profile.compatibleEffort) {
            fields["compatible_effort"] = profile.compatibleEffort
        }
        return Rust.json(["op": "setup", "profile": fields, "instructions": instructions, "functions": functions]) ?? [:]
    }

    public func text(_ value: String) -> [Object] { turn(text: value) }
    public func audio(_ data: Data) -> [Object] { turn(audio: data) }

    public func frame(_ jpeg: Data) -> [Object] {
        Rust.json(["op": "frame", "service": codec.rawValue, "frame": jpeg.base64EncodedString()]) ?? []
    }

    private func encode(text: String?, audio: Data?, frame: Data?, replies: [Object]?) -> [Object] {
        var request: Object = ["op": "turn", "service": codec.rawValue]
        request["text"] = text
        request["audio"] = audio?.base64EncodedString()
        request["frame"] = frame?.base64EncodedString()
        request["replies"] = replies
        return Rust.json(request) ?? []
    }

    public func turn(text: String? = nil, audio: Data? = nil, frame jpeg: Data? = nil) -> [Object] {
        encode(text: text, audio: audio, frame: jpeg, replies: nil)
    }

    public func results(_ calls: [(Call, String)], frame jpeg: Data? = nil, audio: Data? = nil, text: String? = nil) -> [Object] {
        let replies: [Object] = calls.map { ["id": $0.0.id, "name": $0.0.name, "result": $0.1] }
        return encode(text: text, audio: audio, frame: jpeg, replies: replies)
    }

    public func decode(_ packet: Object) -> [Event] {
        guard let events: [Object] = Rust.json(["op": "decode", "service": codec.rawValue, "packet": packet]) else {
            return [.failed()]
        }
        var result = [Event]()
        for event in events {
            switch event["kind"] as? String {
            case "ready": result.append(.ready)
            case "end": result.append(.end)
            case "interrupted": result.append(.interrupted)
            case "failed": return [.failed(code: event["code"] as? String, message: event["message"] as? String)]
            case "text", "transcript":
                guard let text = event["text"] as? String else { return [.failed()] }
                result.append(event["kind"] as? String == "text" ? .text(text) : .transcript(text))
            case "audio":
                if let raw = event["data"] as? String, let data = Data(base64Encoded: raw) { result.append(.audio(data)) }
            case "tools":
                guard let items = event["calls"] as? [Object] else { return [.failed()] }
                var calls = [Call]()
                for item in items {
                    guard let id = item["id"] as? String, let name = item["name"] as? String,
                          let args = item["arguments"] as? Object else { return [.failed()] }
                    calls.append(Call(id: id, name: name, arguments: args))
                }
                result.append(.tools(calls))
            default: return [.failed()]
            }
        }
        return result
    }

    /// Omit oldest screenshots from Responses or Chat Completions histories when over budget.
    public static func compactResponsesInput(_ items: [Object], maxImages: Int = 40,
                                             maxImageBytes: Int = 24_000_000) -> [Object] {
        struct ImageRef { let itemIndex: Int; let key: String; let partIndex: Int; let bytes: Int }
        var refs: [ImageRef] = []
        var totalBytes = 0
        for (i, item) in items.enumerated() {
            for key in ["content", "output"] {
                guard let parts = item[key] as? [Object] else { continue }
                for (j, part) in parts.enumerated() {
                    guard let type = part["type"] as? String, type == "input_image" || type == "image_url" else { continue }
                    let image = part["image_url"] as? String ?? (part["image_url"] as? Object)?["url"] as? String
                    let bytes = image?.utf8.count ?? 0
                    refs.append(ImageRef(itemIndex: i, key: key, partIndex: j, bytes: bytes))
                    totalBytes += bytes
                }
            }
        }
        guard refs.count > maxImages || totalBytes > maxImageBytes else { return items }
        var compacted = items
        var remainingCount = refs.count
        var remainingBytes = totalBytes
        for ref in refs {
            guard remainingCount > maxImages || remainingBytes > maxImageBytes else { break }
            if var parts = compacted[ref.itemIndex][ref.key] as? [Object], ref.partIndex < parts.count {
                let isChat = parts[ref.partIndex]["type"] as? String == "image_url"
                parts[ref.partIndex] = ["type": isChat ? "text" : "input_text", "text": "[earlier screenshot omitted]"]
                compacted[ref.itemIndex][ref.key] = parts
                remainingCount -= 1
                remainingBytes -= ref.bytes
            }
        }
        return compacted
    }

}
