import Foundation
import Security
import DuplixCore

enum Failure: Error {
    case key, connection, protocolError, interrupted, limit, permissions
    case timeout(String)
    case stalled(String)
    case unsupportedVoice
    case server(ServiceIssue)
    case retryable(Int)

    static func userMessage(_ error: Error) -> String {
        switch error {
        case EmbeddedRun.Invalid.host(_, _, "reconcile"): "无法核实提交结果，请先核对原任务记录。"
        case EmbeddedRun.Invalid.host(_, "full", _): "运行队列已满，本次请求未受理。"
        case EmbeddedRun.Invalid.host(_, "denied", _): "执行授权已变更，请重新核对。"
        case Failure.permissions: "需要辅助功能与屏幕录制权限，请在系统设置中授权。"
        case Failure.limit: "已到单次任务时长上限，已停止。"
        case Failure.key: "请先在模型设置中填写 API Key"
        case Failure.interrupted, is CancellationError: "已停止"
        case Failure.timeout(let message): message
        case Failure.stalled(let message): message
        case Failure.unsupportedVoice: "当前模型暂不支持语音输入，请使用文字输入。"
        case Failure.retryable(let status): ServiceIssue(code: nil, status: status).message
        case Failure.server(let issue): issue.message
        case let urlError as URLError:
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost: "网络未连接或已断开，请检查网络或代理。"
            case .timedOut: "连接超时，请检查网络、代理或服务可用性。"
            case .cannotFindHost, .dnsLookupFailed: "无法解析模型服务地址，请检查网络或地域配置。"
            case .cannotConnectToHost, .secureConnectionFailed: "无法连接到模型服务，请检查网络或代理。"
            case .userAuthenticationRequired, .badServerResponse: "模型服务拒绝连接，请检查 API Key 和模型 ID。"
            default: "网络连接中断，请检查服务、代理与模型配置。"
            }
        default: "连接中断或响应不兼容，请检查服务和模型"
        }
    }
}

/// Never retain arbitrary response bodies, error codes or provider messages in
/// a user-facing error. They may echo credentials or private request content.
enum ServiceIssue: Equatable {
    case blocked, unauthorized, rateLimit, unavailable, invalidRequest, incomplete, unknown

    init(code: String?, status: Int? = nil) {
        switch code {
        case "data_inspection_failed", "content_filter": self = .blocked
        case "invalid_api_key", "authentication_error": self = .unauthorized
        case "rate_limit_exceeded", "insufficient_quota": self = .rateLimit
        case "incomplete": self = .incomplete
        default:
            switch status ?? 0 {
            case 401, 403: self = .unauthorized
            case 429: self = .rateLimit
            case 400, 404, 422: self = .invalidRequest
            case 500...599: self = .unavailable
            default: self = .unknown
            }
        }
    }

    var message: String {
        switch self {
        case .blocked: "当前画面或内容被模型服务的安全审核拦截，已停止。"
        case .unauthorized: "模型服务拒绝访问，请检查 API Key 和账户权限。"
        case .rateLimit: "请求过于频繁或额度不足，请检查配额后重试。"
        case .unavailable: "模型服务暂时不可用，请稍后重试。"
        case .invalidRequest: "模型服务无法处理请求，请检查模型 ID 和配置。"
        case .incomplete: "模型响应未完成，请缩短任务后重试。"
        case .unknown: "模型服务返回错误，请检查配置或稍后重试。"
        }
    }
}

/// Credentials are keyed by endpoint and model so a key never follows a changed destination.
enum Vault {
    static func account(_ profile: Profile) throws -> String {
        guard let url = profile.endpoint else { throw Failure.key }
        let destination = url.absoluteString + "#" + profile.model
        guard let version = profile.credentialID else { return destination }
        return "duplix-v1:" + version.uuidString + ":" + destination
    }
    static func query(_ account: String) -> Object {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"app.duplix.mac",
         kSecAttrAccount as String:account,
         kSecAttrSynchronizable as String:false]
    }
    static func secret(for profile: Profile) throws -> String {
        let account = try account(profile)
        guard profile.credentialID != nil else {
            if profile.permitsEmptyKey { return "" }
            throw Failure.key
        }
        guard try !ConfigurationStore.local.view().retired.contains(account) else { throw Failure.key }
        var q = query(account)
        q[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound && profile.permitsEmptyKey { return "" }
        guard status == errSecSuccess,
              let data = value as? Data, let key = String(data:data, encoding:.utf8) else { throw Failure.key }
        return key
    }
    static func forget(_ account: String) throws {
        let result = SecItemDelete(query(account) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw Failure.key }
    }
    static func save(_ key: String, for account: String) throws {
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw Failure.key }
        var q = query(account)
        let data = Data(key.utf8)
        let result = SecItemUpdate(q as CFDictionary, [kSecValueData as String:data] as CFDictionary)
        if result == errSecItemNotFound {
            q[kSecValueData as String] = data
            guard SecItemAdd(q as CFDictionary,nil) == errSecSuccess else { throw Failure.key }
        } else if result != errSecSuccess { throw Failure.key }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Call IDs are unique for the entire session, across all packets.
struct EventValidator {
    private var calls = Set<String>()

    mutating func validate(_ events: [Event]) throws -> [Event] {
        for event in events {
            switch event {
            case .tools(let items):
                for item in items where !calls.insert(item.id).inserted { throw Failure.protocolError }
            case .failed(let code, let message):
                if code != nil || message != nil { throw Failure.server(ServiceIssue(code: code)) }
                throw Failure.protocolError
            case .interrupted: throw Failure.interrupted
            default: break
            }
        }
        return events
    }
}

private func makeSession(configuration: URLSessionConfiguration? = nil) -> URLSession {
    let config = configuration ?? .ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
}

enum ModelDiscovery {
    static func fetch(profile: Profile, draft: String,
                      configuration: URLSessionConfiguration? = nil) async throws -> [CompatibleModel] {
        guard let url = profile.modelsEndpoint else { throw Failure.protocolError }
        var key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.isEmpty && profile.validModelID {
            key = try Vault.secret(for: profile)
        }
        guard (!key.isEmpty || (draft.isEmpty && profile.permitsEmptyKey)),
              !key.contains(where: { $0.isWhitespace }) else { throw Failure.key }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        let session = makeSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.connection }
        guard (200...299).contains(http.statusCode) else {
            throw Failure.server(ServiceIssue(code: nil, status: http.statusCode))
        }
        guard let models = try? CompatibleModel.parse(data) else { throw Failure.protocolError }
        return models
    }
}

@MainActor protocol Conversation: AnyObject {
    var wire: Wire { get }
    func send(_ events: [Object]) async throws
    func next() async throws -> [Event]
    func setup(_ prompt: String, tools: [Object]) async throws
    func interruptTurn()
    func close()
}

extension Conversation {
    // Streaming sessions must drain a response to keep tool call IDs paired.
    func interruptTurn() {}

    /// Bounds any blocking transport wait so stalled connections cannot hang forever.
    func awaiting<T>(_ limit: Duration, onTimeout: Failure, _ body: @MainActor () async throws -> T) async throws -> T {
        var timedOut = false
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            timedOut = true
            self.close()
        }
        defer { watchdog.cancel() }
        do {
            let result = try await body()
            if timedOut { throw onTimeout }
            return result
        } catch {
            if timedOut { throw onTimeout }
            throw error
        }
    }

    func testRoundTrip() async throws {
        let error = Failure.timeout("连接测试超时，请检查网络、代理或 API Key 设置。")
        try await awaiting(wire.profile.service.isRealtime ? .seconds(15) : .seconds(30), onTimeout: error) {
            try await setup("Reply briefly.", tools: [])
            try await send(wire.text("Reply with OK"))
            while true {
                for event in try await next() {
                    if case .end = event { return }
                }
                try Task.checkCancellation()
            }
        }
    }
}

@MainActor
final class Transport: Conversation {
    let wire: Wire
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var validator = EventValidator()

    static func connect(profile: Profile, key: String) throws -> Conversation {
        if profile.service.isRealtime {
            return try Transport(profile: profile, key: key)
        }
        return try HTTPConversation(profile: profile, key: key)
    }

    init(profile: Profile, key: String) throws {
        guard let url = profile.endpoint, !key.isEmpty, !key.contains(where: { $0.isWhitespace }) else { throw Failure.key }
        var request = URLRequest(url:url, timeoutInterval: 8)
        if profile.service == .gemini { request.setValue(key, forHTTPHeaderField:"x-goog-api-key") }
        else { request.setValue("Bearer " + key, forHTTPHeaderField:"Authorization") }
        wire = Wire(profile)
        session = makeSession()
        socket = session.webSocketTask(with:request)
        socket.maximumMessageSize = 2_000_000
    }

    func close() {
        socket.cancel(with:.goingAway, reason:nil)
        session.invalidateAndCancel()
    }

    func send(_ events: [Object]) async throws {
        try Task.checkCancellation()
        if socket.state == .suspended { socket.resume() }
        for event in events {
            try Task.checkCancellation()
            let data = try JSONSerialization.data(withJSONObject:event)
            try await socket.send(.string(String(decoding:data, as:UTF8.self)))
        }
    }

    func next() async throws -> [Event] {
        try Task.checkCancellation()
        let data: Data
        switch try await socket.receive() {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: throw Failure.protocolError
        }
        guard let object = try JSONSerialization.jsonObject(with:data) as? Object else { throw Failure.protocolError }
        return try validator.validate(wire.decode(object))
    }

    func setup(_ prompt: String, tools: [Object]) async throws {
        try await send([wire.setup(instructions:prompt, functions:tools)])
        while true {
            for event in try await next() {
                if case .ready = event { return }
                throw Failure.protocolError
            }
        }
    }
}

/// Responses and Chat Completions both replay history locally over HTTP.
@MainActor
final class HTTPConversation: Conversation {
    let wire: Wire
    private let url: URL
    private let key: String
    private let session: URLSession
    private var baseRequest: Object = [:]
    private var history: [Object] = []
    private var validator = EventValidator()
    private var closed = false
    private var pendingTurn: Task<(Data, URLResponse), Error>?

    func interruptTurn() {
        // No response has entered the local history yet. Keep the session and
        // all earlier receipts, and let the operator request a fresh turn.
        pendingTurn?.cancel()
    }

    init(profile: Profile, key: String, configuration: URLSessionConfiguration? = nil) throws {
        guard let url = profile.endpoint, !profile.service.isRealtime,
              (!key.isEmpty || profile.permitsEmptyKey), !key.contains(where: { $0.isWhitespace }) else {
            throw Failure.key
        }
        self.url = url
        self.key = key
        self.wire = Wire(profile)
        session = makeSession(configuration: configuration)
    }

    func close() {
        closed = true
        session.invalidateAndCancel()
    }

    func setup(_ prompt: String, tools: [Object]) async throws {
        try Task.checkCancellation()
        guard !closed else { throw Failure.interrupted }
        baseRequest = wire.setup(instructions: prompt, functions: tools)
        if wire.usesChatCompletions {
            guard let initial = baseRequest.removeValue(forKey: "messages") as? [Object] else { throw Failure.protocolError }
            history = initial
        }
    }

    func send(_ events: [Object]) async throws {
        try Task.checkCancellation()
        guard !closed else { throw Failure.interrupted }
        history.append(contentsOf: events)
    }

    func next() async throws -> [Event] {
        try Task.checkCancellation()
        guard !closed else { throw Failure.interrupted }
        history = Wire.compactResponsesInput(history)
        var body = baseRequest
        body[wire.usesChatCompletions ? "messages" : "input"] = history
        let payload = try JSONSerialization.data(withJSONObject: body)
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload

        let read = Task { [session] in try await session.data(for: request) }
        pendingTurn = read
        defer { pendingTurn = nil }
        let result = await withTaskCancellationHandler {
            await read.result
        } onCancel: { read.cancel() }
        try Task.checkCancellation()
        guard !closed else { throw Failure.interrupted }
        if read.isCancelled { return [.end] }
        let (data, response) = try result.get()
        guard let http = response as? HTTPURLResponse else { throw Failure.connection }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? Object

        if [429, 500, 502, 503, 504].contains(http.statusCode) { throw Failure.retryable(http.statusCode) }
        if !(200...299).contains(http.statusCode) {
            let code = (object?["error"] as? Object)?["code"] as? String
            throw Failure.server(ServiceIssue(code: code, status: http.statusCode))
        }

        guard let object else { throw Failure.protocolError }
        let events = try validator.validate(wire.decode(object))
        if wire.usesChatCompletions {
            guard let message = (object["choices"] as? [Object])?.first?["message"] as? Object else {
                throw Failure.protocolError
            }
            history.append(message.filter { ["role", "content", "tool_calls", "reasoning_content"].contains($0.key) })
        } else if let output = object["output"] as? [Object] {
            history.append(contentsOf: output)
        }
        return events
    }
}
