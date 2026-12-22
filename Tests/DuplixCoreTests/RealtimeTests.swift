import Foundation
import Testing
import DuplixCore

@Test func profileRejectsEndpointInjection() {
    #expect(Service.openAI.model == "gpt-realtime-2.1")
    #expect(Service.openAIResponses.model == "gpt-5.4-mini")
    #expect(Profile(service: .openAIResponses).endpoint?.absoluteString == "https://api.openai.com/v1/responses")
    #expect(Profile(service: .openAIResponses, model: "x?redirect=host").endpoint == nil)
    #expect(Service.gemini.model == "gemini-4-live")
    let defaultProfile = Profile()
    #expect(defaultProfile.service == .gemini)
    #expect(defaultProfile.endpoint?.host == "generativelanguage.googleapis.com")

    var profile = Profile(service: .qwen)
    #expect(profile.endpoint?.absoluteString == "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime")
    profile.region = "ap-southeast-1"
    #expect(profile.endpoint?.host == "dashscope-intl.aliyuncs.com")
    profile.region = "cn-beijing"
    profile.workspace = "ws-example"
    #expect(profile.endpoint?.host == "ws-example.cn-beijing.maas.aliyuncs.com")
    profile.workspace = "ws?redirect=host"
    #expect(profile.endpoint == nil)
    profile.service = .openAI
    profile.model = "x&param=y"
    #expect(profile.endpoint == nil)
}

@Test func compatibleEndpointsRequireExplicitDestination() throws {
    var profile = Profile(service: .openAICompatible, model: "org/vision:latest")
    #expect(profile.endpoint == nil)
    for (base, expected) in [
        ("https://API.example.com/", "https://api.example.com/v1/chat/completions"),
        ("https://example.com/gateway/v1/", "https://example.com/gateway/v1/chat/completions"),
        ("http://127.0.0.1:1234/v1/chat/completions", "http://127.0.0.1:1234/v1/chat/completions"),
        ("http://[::1]:8080/v1", "http://[::1]:8080/v1/chat/completions"),
        ("http://localhost:11434/v1", "http://localhost:11434/v1/chat/completions")
    ] {
        profile.baseURL = base
        #expect(profile.endpoint?.absoluteString == expected)
        #expect(profile.permitsEmptyKey == base.hasPrefix("http://"), "Unexpected key requirement for \(base)")
        let saved = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(Profile.self, from: saved) == profile)
    }
    for base in ["http://remote.example", "http://localhost.evil.example", "file:///tmp/test",
                 "https://user:key@example.com/v1", "https://example.com?key=x", "https://example.com/#secret",
                 "https://example.com:70000", "https://example.com/../v1", "https://example.com\\@other.com",
                 "https://example.com/\nfoo", "https://example.com/%2F"] {
        profile.baseURL = base
        #expect(profile.endpoint == nil)
    }
    profile.service = .openAIResponses
    #expect(!profile.validModelID)
}

@Test func compatibleAPISwitchPreservesExistingProfilesAndGatewayPaths() throws {
    let old = #"{"service":"OpenAI 兼容","model":"org/vision:latest","baseURL":"https://example.com/gateway/v1/chat/completions/"}"#
    var profile = try JSONDecoder().decode(Profile.self, from: Data(old.utf8))
    #expect(profile.compatibleAPI == .chat)
    #expect(Wire(profile).usesChatCompletions)
    for suffix in ["", "/chat/completions/", "/responses"] {
        profile.baseURL = "https://example.com/gateway/v1" + suffix
        profile.compatibleAPI = .responses
        #expect(profile.endpoint?.absoluteString == "https://example.com/gateway/v1/responses")
        #expect(!Wire(profile).usesChatCompletions)
        let saved = try JSONEncoder().encode(profile)
        #expect(try JSONDecoder().decode(Profile.self, from: saved) == profile)
        profile.compatibleAPI = .chat
        #expect(profile.endpoint?.absoluteString == "https://example.com/gateway/v1/chat/completions")
    }
    profile.compatibleAPI = .responses
    profile.baseURL = "http://127.0.0.1:8080"
    #expect(profile.permitsEmptyKey)
    #expect(profile.endpoint?.absoluteString == "http://127.0.0.1:8080/v1/responses")
    profile.baseURL = "http://remote.example/v1"
    #expect(profile.endpoint == nil)
    profile.service = .deepSeek
    profile.model = Service.deepSeek.model
    #expect(profile.endpoint?.host == "api.deepseek.com")
    #expect(Wire(profile).setup(instructions: "test", functions: [])["reasoning"] != nil)
}

@Test func compatibleChatToolsAndImages() throws {
    let wire = Wire(Profile(service: .openAICompatible, model: "demo/vision"))
    let setup = wire.setup(instructions: "test", functions: ComputerAction.tools)
    #expect((setup["messages"] as? [Object])?.first?["role"] as? String == "system")
    let tool = try #require((setup["tools"] as? [Object])?.first)
    #expect(tool["type"] as? String == "function")
    #expect((tool["function"] as? Object)?["parameters"] != nil)
    let shot = Data([255, 216, 255])
    let first = wire.turn(text: "test", frame: shot)
    let result = wire.results([(Call(id: "a", name: "wait", arguments: [:]), "ok")], frame: shot)
    #expect(result.first?["tool_call_id"] as? String == "a")
    #expect(result.last?["role"] as? String == "user")
    let compacted = Wire.compactResponsesInput(first + result, maxImages: 1)
    #expect((compacted.first?["content"] as? [Object])?.last?["type"] as? String == "text")
    let image = try #require((compacted.last?["content"] as? [Object])?.last?["image_url"] as? Object)
    #expect(image["url"] as? String == "data:image/jpeg;base64,/9j/")
}

@Test func providerFrames() throws {
    for service in Service.allCases {
        let profile = Profile(service: service)
        let wire = Wire(profile)
        let setup = wire.setup(instructions: "test", functions: [])
        #expect(JSONSerialization.isValidJSONObject(setup))
        if service == .openAICompatible {
            #expect(!service.isRealtime)
            #expect(wire.frame(Data([1])).isEmpty)
            #expect(wire.audio(Data([1])).isEmpty)
            #expect(setup["messages"] != nil)
            continue
        }
        if service == .deepSeek || service == .openAIResponses {
            #expect(!service.isRealtime)
            #expect(setup["model"] as? String == service.model)
            if service == .deepSeek {
                #expect((setup["reasoning"] as? Object)?["effort"] as? String == "low")
            } else {
                #expect(setup["reasoning"] == nil)
                #expect(setup["store"] as? Bool == false)
            }
            #expect(setup["tools"] == nil)
            #expect(wire.frame(Data([1])).isEmpty)
            #expect(wire.audio(Data(repeating: 1, count: 7200)).isEmpty)
            let turn = wire.turn(text: "hello", frame: Data([255, 216, 255]))
            #expect(JSONSerialization.isValidJSONObject(turn))
            #expect(turn.count == 1)
            let parts = turn.first?["content"] as? [Object]
            #expect(parts?.first?["text"] as? String == "hello")
            #expect(parts?.last?["image_url"] as? String == "data:image/jpeg;base64,/9j/")
            continue
        }
        #expect(service.isRealtime)
        let frames = wire.audio(Data(repeating: 1, count: 7200))
        #expect(JSONSerialization.isValidJSONObject(frames))
        if service == .gemini {
            #expect(setup["setup"] != nil)
            #expect(frames.allSatisfy { $0["realtimeInput"] != nil })
            if case .interrupted = wire.decode(["toolCallCancellation": ["ids": ["id"]]]).first {} else { Issue.record("missing cancellation") }
        } else {
            let types = frames.compactMap { $0["type"] as? String }
            #expect(types.last == "response.create")
            #expect(types.filter { $0 == "input_audio_buffer.commit" }.count == 1)
            #expect(!types.contains("input_image_buffer.append"))
        }
    }
}

@Test func toolCorrelationAndIncompleteCalls() {
    let wire = Wire(Profile(service: .qwen))
    let item = ["type": "function_call", "call_id": "id", "name": "scroll", "arguments": "{}"]
    func event(_ items: [Object]) -> Event? {
        wire.decode(["type": "response.done", "response": ["status": "completed", "output": items] as Object]).first
    }
    #expect(wire.decode(["type": "response.function_call_arguments.delta", "delta": "{"]).isEmpty)
    guard case .tools(let calls) = event([item]) else { Issue.record("missing call"); return }
    let messages = wire.results([(calls[0], "ok")])
    #expect((messages[0]["item"] as? Object)?["call_id"] as? String == "id")
    #expect(messages.count == 2)
    guard case .failed = event([item, item]) else { Issue.record("duplicate accepted"); return }
    var broken = item
    broken["arguments"] = "{"
    guard case .failed = event([broken]) else { Issue.record("incomplete JSON accepted"); return }
}

@Test func geminiCorrelatesToolWithoutResponseCreate() {
    let profile = Profile(service: .gemini)
    let wire = Wire(profile)
    let setup = wire.setup(instructions: "test", functions: [["name": "open_app", "description": "open"]])
    let setupBody = setup["setup"] as? Object
    let generationConfig = setupBody?["generationConfig"] as? Object
    #expect(generationConfig?["mediaResolution"] as? String == "MEDIA_RESOLUTION_HIGH")
    let tools = (setupBody?["tools"] as? [Object])?.first?["functionDeclarations"] as? [Object]
    #expect(tools?.first?["behavior"] as? String == "BLOCKING")

    let textTurn = wire.turn(text: "帮我看下", frame: Data([255, 216, 255]))
    #expect(textTurn.count == 1)
    let clientContent = textTurn[0]["clientContent"] as? Object
    #expect(clientContent?["turnComplete"] as? Bool == true)
    let turnParts = ((clientContent?["turns"] as? [Object])?.first)?["parts"] as? [Object]
    #expect(turnParts?.count == 2)
    #expect(turnParts?[0]["inlineData"] != nil)
    #expect(turnParts?[1]["text"] as? String == "帮我看下")

    let call: Object = ["id": "test", "name": "point", "args": ["ref": "c2"]]
    let events = wire.decode(["toolCall": ["functionCalls": [call]]])
    guard case .tools(let calls) = events.first else { Issue.record("missing call"); return }
    let replies = wire.results([(calls[0], "ok")])
    #expect(replies.count == 1)
    let results = (replies[0]["toolResponse"] as? Object)?["functionResponses"] as? [Object]
    #expect(results?.first?["id"] as? String == "test")

    let withFrame = wire.results([(calls[0], "ok")], frame: Data([255, 216, 255]))
    #expect(withFrame.count == 2)
    let frameContent = withFrame[0]["clientContent"] as? Object
    #expect(frameContent?["turnComplete"] as? Bool == false)
    let frameParts = ((frameContent?["turns"] as? [Object])?.first)?["parts"] as? [Object]
    #expect(frameParts?.first?["inlineData"] != nil)
    #expect(withFrame[1]["toolResponse"] != nil)
    #expect(!withFrame.contains { ($0["realtimeInput"] as? Object)?["activityStart"] != nil })
}

@Test func savedProfileDecodesWithMissingFields() throws {
    let old = #"{"service":"Qwen Omni Realtime","workspace":"ws-example","operatorModel":"qwen3-vl-plus"}"#
    let profile = try JSONDecoder().decode(Profile.self, from: Data(old.utf8))
    #expect(profile.workspace == "ws-example")
    #expect(profile.model == Service.qwen.model)
    #expect(profile.region == "cn-beijing")
}

@Test func serverErrorPreservesCodeAndMessage() {
    let wire = Wire(Profile(service: .qwen))
    let event = wire.decode(["type": "error", "error": ["code": "data_inspection_failed", "message": "blocked"] as Object]).first
    guard case .failed(let code, let message) = event else { Issue.record("expected failed"); return }
    #expect(code == "data_inspection_failed")
    #expect(message == "blocked")
}

@Test func deepSeekResponsesWireHandlesMultimodalToolsReasoningAndCompaction() {
    var profile = Profile(service: .deepSeek)
    #expect(profile.model == "deepseek-flash")
    #expect(profile.effort == "low")
    #expect(profile.endpoint?.absoluteString == "https://api.deepseek.com/responses")
    profile.effort = "high"
    #expect(profile.endpoint != nil)
    profile.effort = "max"
    #expect(profile.endpoint != nil)
    profile.effort = "none"
    #expect(profile.endpoint == nil)
    profile.effort = "low"

    let wire = Wire(profile)
    let setup = wire.setup(instructions: "operate the computer", functions: [["name": "click", "description": "click"]])
    let tools = setup["tools"] as? [Object]
    #expect(tools?.count == 1)
    #expect(tools?.first?["type"] as? String == "function")
    #expect(tools?.first?["name"] as? String == "click")

    let decoded = wire.decode([
        "id": "resp_1",
        "status": "completed",
        "error": NSNull(),
        "output": [
            ["type": "reasoning", "id": "rs_1", "summary": [] as [Object]] as Object,
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "准备点击"]] as [Object]] as Object,
            ["type": "function_call", "call_id": "fc_1", "name": "click", "arguments": #"{"coordinate":[500,500]}"#] as Object,
            ["type": "function_call", "call_id": "fc_2", "name": "wait", "arguments": #"{"seconds":1}"#] as Object,
        ]
    ])
    #expect(decoded.count == 2)
    guard case .text(let narration) = decoded[0], narration == "准备点击",
          case .tools(let calls) = decoded[1], calls.count == 2 else {
        Issue.record("expected narration + two tool calls")
        return
    }
    let replyItems = wire.results([(calls[0], "clicked"), (calls[1], "waited")], frame: Data([255, 216, 255]))
    #expect(replyItems.count == 2)
    #expect(replyItems[0]["output"] as? String == "clicked")
    let lastParts = replyItems[1]["output"] as? [Object]
    #expect(lastParts?.count == 2)
    #expect(lastParts?[0]["text"] as? String == "waited")
    #expect(lastParts?[1]["type"] as? String == "input_image")
    #expect(lastParts?[1]["detail"] as? String == "high")

    let textOnly = wire.decode([
        "status": "completed",
        "error": NSNull(),
        "output": [
            ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "OK"]] as [Object]] as Object
        ]
    ])
    #expect(textOnly.count == 2)
    if case .text("OK") = textOnly[0], case .end = textOnly[1] {} else { Issue.record("expected text + end") }

    let incomplete = wire.decode(["status": "incomplete", "incomplete_details": ["reason": "max_output_tokens"] as Object])
    guard case .failed(let code, let message) = incomplete.first else { Issue.record("expected incomplete failure"); return }
    #expect(code == "incomplete" && message == "max_output_tokens")

    // Compaction leaves small histories untouched and only omits oldest screenshots when over limit.
    let history: [Object] = [
        wire.turn(text: "step 0", frame: Data(repeating: 1, count: 100))[0],
        ["type": "reasoning", "id": "rs_keep"] as Object,
        wire.results([(calls[0], "step 1")], frame: Data(repeating: 2, count: 100))[0],
        wire.results([(calls[1], "step 2")], frame: Data(repeating: 3, count: 100))[0],
    ]
    let untouched = Wire.compactResponsesInput(history, maxImages: 3, maxImageBytes: 100_000)
    #expect(((untouched[0]["content"] as? [Object])?[1]["type"] as? String) == "input_image")

    let compacted = Wire.compactResponsesInput(history, maxImages: 1, maxImageBytes: 100_000)
    #expect(((compacted[0]["content"] as? [Object])?[1]["type"] as? String) == "input_text")
    #expect(((compacted[1]["type"]) as? String) == "reasoning")
    #expect(((compacted[2]["output"] as? [Object])?[1]["type"] as? String) == "input_text")
    #expect(((compacted[3]["output"] as? [Object])?[1]["type"] as? String) == "input_image")
}
