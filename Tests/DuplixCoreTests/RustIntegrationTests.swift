import Foundation
import Testing
@testable import DuplixCore

@Test func bridgeRejectsInvalidBuffersAndRecovers() throws {
    for bytes in [Data(), Data([0xff]), Data("{}".utf8), Data(#"{"op":"bad"}"#.utf8),
                  Data(#"{"op":"turn","service":"Gemini Live","audio":"?"}"#.utf8)] {
        #expect(Rust.request(bytes) == nil)
    }
    let args: Object = ["coordinate": [Double.nan, 1]]
    #expect(throws: ComputerAction.Invalid.self) {
        try ComputerAction(Call(id: "1", name: "click", arguments: args))
    }
    #expect(ComputerAction.tools.count == 14)
}

@Test func allActionShapesSurviveBothDirections() throws {
    let actions: [ComputerAction] = [
        .click(x: 1, y: 2, button: .right, count: 2), .clickElement(id: 2),
        .move(x: 1000, y: 0), .drag(fromX: 11, fromY: 22, toX: 33, toY: 44),
        .type("a\u{0}👨‍👨‍👦", enter: false), .typeElement(id: 1, text: "hi", enter: true),
        .key(try KeyCombo("cmd+shift+escape")), .key(try KeyCombo("ctrl+z")),
        .scroll(x: nil, y: nil, dx: 120, dy: 0), .inspectUI(query: nil), .openApp("browser"),
        .wait(1), .ask("问题"), .finish(message: "完成", title: nil, items: [])
    ]
    let shot = Shot(jpeg: Data(), frame: .zero, fingerprint: [80])
    for action in actions {
        var batch = BatchPolicy()
        try batch.record(action, .performed)
        #expect(batch.inspectionOnly == (action == .inspectUI(query: nil)))
        #expect(batch.settle == (action.changesScreen || action == .wait(1)))
        var guardState = StallGuard()
        #expect(guardState.record(actions: [action], before: shot, after: shot) == .ok)
        #expect(action.reviewReason(foldedLabel: "search") != "无法识别操作风险")
    }
}

@Test func concurrentCallsPreserveUnicodeAndEmbeddedNuls() async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for index in 0..<64 {
            group.addTask {
                let value = "👩🏽‍💻\u{0}标记 \(index) \\\""
                let call = Call(id: "item", name: "type", arguments: ["text": value])
                let action = try ComputerAction(call)
                #expect(action == .type(value, enter: false))
                let packet: Object = ["type": "response.text.delta", "delta": value]
                let events = Wire(Profile(service: .openAI)).decode(packet)
                guard case .text(let actual) = events.first else {
                    Issue.record("missing text")
                    return
                }
                #expect(actual == value)
            }
        }
        try await group.waitForAll()
    }
}

@Test func largeMediaAndAudioChunkBoundariesAreLossless() throws {
    let jpeg = Data(repeating: 255, count: 512 * 1024)
    let audio = Data((0..<6401).map { UInt8(truncatingIfNeeded: $0) })
    let events = Wire(Profile(service: .qwen)).turn(audio: audio, frame: jpeg)
    let pieces = events.compactMap { event -> Data? in
        guard let text = event["audio"] as? String else { return nil }
        return Data(base64Encoded: text)
    }
    #expect(pieces.map(\.count) == [3200, 3200, 1])
    #expect(pieces.reduce(Data(), +) == audio)
    let encoded = try #require(events.compactMap { $0["image"] as? String }.first)
    #expect(Data(base64Encoded: encoded) == jpeg)
}

@Test func rankReturnsLiveSourceIndicesAfterFilteringAndDeduplication() {
    let frame = CGRect(x: -1000, y: 0, width: 1000, height: 1000)
    let rect = CGRect(x: -510, y: 490, width: 20, height: 20)
    let raw = [
        RawUIElement(role: "AXSecureTextField", title: "Search", rect: rect, pid: 1),
        RawUIElement(role: "AXGroup", title: "Search", rect: rect, pid: 1),
        RawUIElement(role: "AXButton", title: "Search", rect: rect, pid: 1),
        RawUIElement(role: "AXButton", title: "Search app", layer: "popup", rect: rect.offsetBy(dx: 200, dy: 20), pid: 1),
    ]
    let full = AccessibilityTableBuilder.build(from: raw, displayFrame: frame)
    #expect(full.sourceIndices == [3, 2])
    #expect(full.elements.map(\.id) == [1, 2])
    #expect(full.elements.map(\.centerX) == [700, 500])
    let partial = AccessibilityTableBuilder.build(from: raw, displayFrame: frame, limit: 1)
    #expect(partial.truncated && partial.sourceIndices == [3])
    let filtered = AccessibilityTableBuilder.build(from: raw, displayFrame: frame, query: "app search")
    #expect(filtered.sourceIndices == [3])
}

@Test func copiedStallGuardsHaveIndependentHistories() {
    let shot = Shot(jpeg: Data(), frame: .zero, fingerprint: [8])
    let actions: [ComputerAction] = [.clickElement(id: 3)]
    var first = StallGuard()
    #expect(first.record(actions: actions, before: shot, after: shot) == .ok)
    var second = first
    first.reset()
    #expect(first.record(actions: actions, before: shot, after: shot) == .ok)
    if case .warn = second.record(actions: actions, before: shot, after: shot) {} else {
        Issue.record("copy lost prior state")
    }
}

@Test func profileAndReviewRejectAmbiguousInput() {
    #expect(Profile(service: .openAI, model: "model\n").endpoint == nil)
    #expect(Profile(service: .qwen, workspace: "a\n").endpoint == nil)
    let multiline = ComputerAction.type("x\u{2028}y", enter: false)
    #expect(multiline.reviewReason(foldedLabel: nil, role: "textarea", app: .chat) != nil)
    #expect(multiline.reviewReason(foldedLabel: nil, role: "textarea", app: .other) == nil)
}
