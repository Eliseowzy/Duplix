import Foundation
import Testing
import DuplixCore

@Test func discoveryUsesGatewayRootBeforeAModelIsSelected() {
    var profile = Profile(service: .openAICompatible)
    for suffix in ["", "/chat/completions/", "/responses", "/models/"] {
        profile.baseURL = "https://example.com/gateway/v1" + suffix
        #expect(profile.endpoint == nil)
        #expect(profile.modelsEndpoint?.absoluteString == "https://example.com/gateway/v1/models")
    }
    profile.baseURL = "http://localhost:8080"
    #expect(profile.permitsEmptyKey)
    #expect(profile.modelsEndpoint?.absoluteString == "http://localhost:8080/v1/models")
    for url in ["http://remote.example/v1", "https://example.com?key=bad", "https://example.com/../v1"] {
        profile.baseURL = url
        #expect(profile.modelsEndpoint == nil)
    }
    profile.baseURL = "https://example.com"
    profile.service = .openAI
    #expect(profile.modelsEndpoint == nil)
}

@Test func discoveredLevelsRoundTripAndUseProtocolSpecificFields() throws {
    let data = Data(#"""
    {"object":"list","data":[
      {"id":"codex/gpt-6.3-astra","display_name":"GPT-6.3 Astra","magpie_label":"GPT-6.3 Astra · ChatGPT",
       "modalities":{"input":["text","image","audio"]},"native_endpoints":["/v1/responses"],
       "tool_call":true,"reasoning":true,"reasoning_levels":["low","medium","high","xhigh","max","ultra","persistent"],
       "supported_reasoning_levels":[{"effort":"high"},{"effort":"persistent"}]},
      {"id":"codex/gpt-6.3-astra"},null,{"id":"bad id"},{"id":"no-reasoning","reasoning":false},
      {"id":"third","supported_reasoning_levels":[{"effort":"medium"},{"effort":"custom"}]},
      {"id":"both","native_endpoints":["/v1/chat/completions","/v1/responses"]}
    ]}
    """#.utf8)
    let items = try CompatibleModel.parse(data)
    try #require(items.count == 4)
    let model = items[0]
    #expect(model.name == "GPT-6.3 Astra")
    #expect(model.supportsImages == true && model.supportsTools == true)
    #expect(items[2].levels == ["medium", "custom"])
    #expect(items[3].preferredAPI == nil)
    var profile = Profile(service: .openAICompatible, baseURL: "https://example.com/v1")
    profile.select(model)
    #expect(profile.model == "codex/gpt-6.3-astra")
    #expect(profile.compatibleAPI == .responses)
    #expect(profile.availableEfforts == ["low","medium","high","xhigh","max","ultra","persistent"])
    #expect(Wire(profile).setup(instructions: "test", functions: [])["reasoning"] == nil)
    profile.compatibleEffort = "persistent"
    let saved = try JSONEncoder().encode(profile)
    let restored = try JSONDecoder().decode(Profile.self, from: saved)
    #expect(restored == profile)
    let body = Wire(restored).setup(instructions: "test", functions: [])
    #expect((body["reasoning"] as? Object)?["effort"] as? String == "persistent")
    #expect(body["reasoning_effort"] == nil)
    profile.compatibleAPI = .chat
    #expect(profile.compatibleEffort.isEmpty)
    profile.compatibleEffort = "ultra"
    let chat = Wire(profile).setup(instructions: "test", functions: [])
    #expect(chat["reasoning_effort"] as? String == "ultra")
    #expect(chat["reasoning"] == nil)
    profile.select(items[1])
    #expect(profile.availableEfforts.isEmpty && profile.compatibleEffort.isEmpty)
    profile.compatibleEffort = "medium"
    #expect(Wire(profile).setup(instructions: "test", functions: [])["reasoning_effort"] == nil)
    profile.select(items[2])
    profile.compatibleEffort = "custom"
    #expect(Wire(profile).setup(instructions: "test", functions: [])["reasoning_effort"] as? String == "custom")
    profile.baseURL = "https://new.example/v1"
    #expect(profile.compatibleLevels == nil && profile.compatibleEffort.isEmpty)
}

@Test func compatibleModelFallbackAndOldConfigurations() throws {
    let old = #"{"service":"OpenAI 兼容","effort":"max","model":"demo","baseURL":"https://example.com"}"#
    var profile = try JSONDecoder().decode(Profile.self, from: Data(old.utf8))
    #expect(profile.compatibleEffort.isEmpty)
    #expect(Wire(profile).setup(instructions: "test", functions: [])["reasoning_effort"] == nil)
    let item = try #require(CompatibleModel.parse(Data(#"[{"id":"demo"}]"#.utf8)).first)
    #expect(item.name == "demo" && item.levels == nil)
    profile.select(item)
    #expect(profile.availableEfforts.contains("high"))
    profile.compatibleEffort = "high"
    profile.service = .deepSeek
    let deepSeek = Wire(profile).setup(instructions: "test", functions: [])
    #expect((deepSeek["reasoning"] as? Object)?["effort"] as? String == "max")
    #expect(throws: Error.self) { try CompatibleModel.parse(Data(#"{"error":"hidden"}"#.utf8)) }
}
