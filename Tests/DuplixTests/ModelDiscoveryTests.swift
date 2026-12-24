import Foundation
import Testing
import DuplixCore
@testable import Duplix

@Test @MainActor func manualServiceChangesOnlyResetTheModelWhenTheServiceChanges() {
    let assistant = Assistant(loadSettings: false)
    let custom = Profile(service: .openAICompatible, model: "org/vision", baseURL: "https://example.com/v1")
    assistant.profile = custom
    assistant.secret = "test-only"
    assistant.selectService(.openAICompatible)
    #expect(assistant.profile == custom)
    #expect(assistant.secret == "test-only")

    assistant.selectService(.qwen)
    #expect(assistant.profile.service == .qwen)
    #expect(assistant.profile.model == Service.qwen.model)
    #expect(assistant.secret.isEmpty)

    assistant.selectService(.openAICompatible)
    #expect(assistant.profile.model.isEmpty)
    #expect(assistant.profile.modelsEndpoint?.absoluteString == "https://example.com/v1/models")
    #expect(assistant.configurationIssue != nil)
}

private final class CatalogProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let local = url.host == "localhost"
        let valid = request.httpMethod == "GET" && request.httpBody == nil && request.httpBodyStream == nil
            && request.value(forHTTPHeaderField: "Authorization") == (local ? nil : "Bearer test-only")
            && url.path == "/gateway/v1/models"
        let status = valid ? 200 : 403
        let body = valid ? #"{"data":[{"id":"org/vision","native_endpoints":["/v1/responses"],"reasoning_levels":["high"]}]}"#
                         : #"{"error":{"message":"private-service-error"}}"#
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test @MainActor func discoverAndSelectWithoutAModelID() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CatalogProtocol.self]
    let profile = Profile(service: .openAICompatible, baseURL: "https://example.com/gateway/v1/chat/completions")
    let assistant = Assistant()
    assistant.profile = profile
    assistant.secret = "test-only"
    let fetched = try await ModelDiscovery.fetch(profile: profile, draft: assistant.secret, configuration: config)
    let model = try #require(fetched.first)
    let source = try #require(profile.modelsEndpoint)
    assistant.selectDiscoveredModel(model, from: source)
    #expect(assistant.profile.model == "org/vision")
    #expect(assistant.profile.endpoint?.absoluteString == "https://example.com/gateway/v1/responses")
    #expect(assistant.profile.availableEfforts == ["high"])
    #expect(assistant.secret == "test-only")
    assistant.profile.compatibleEffort = "high"
    #expect(assistant.secret == "test-only" && assistant.configurationIssue == nil)
    assistant.profile = Profile(service: .openAICompatible, baseURL: "http://localhost:1234/gateway/v1")
    assistant.selectDiscoveredModel(model, from: source)
    #expect(assistant.profile.model.isEmpty && assistant.secret.isEmpty)
    let local = try await ModelDiscovery.fetch(profile: assistant.profile, draft: "", configuration: config)
    #expect(local.first?.id == "org/vision")
    do {
        _ = try await ModelDiscovery.fetch(profile: profile, draft: "invalid", configuration: config)
        Issue.record("Expected a rejected key")
    } catch {
        #expect(Assistant.explain(error) == ServiceIssue.unauthorized.message)
        #expect(!String(describing: error).contains("private-service-error"))
    }
}
