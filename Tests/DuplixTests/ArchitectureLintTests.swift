import Foundation
import CoreGraphics
import Testing
import DuplixCore
@testable import Duplix

/// Executable architecture and contract invariants enforced on every `swift test`.
/// Keeps tool schemas, action parsing, UI descriptions, privacy boundaries, and AX/Operator flows in lockstep.

@Test @MainActor func toolSchemasAndActionParserStayInStrictSync() throws {
    let sampleArgs: [String: Object] = [
        "click_element": ["id": 1],
        "type_element": ["id": 2, "text": "hello", "press_enter": true],
        "inspect_ui": ["query": "search"],
        "click": ["coordinate": [500, 500], "button": "left", "count": 1],
        "move": ["coordinate": [400, 300]],
        "drag": ["from": [100, 100], "to": [200, 200]],
        "type": ["text": "hello", "press_enter": false],
        "press_key": ["key": "return"],
        "hotkey": ["keys": ["cmd", "l"]],
        "scroll": ["direction": "down", "coordinate": [500, 500], "amount": 3],
        "open_app": ["name": "Google Chrome"],
        "wait": ["seconds": 1],
        "ask_user": ["question": "继续吗？"],
        "finish_task": ["message": "完成", "title": "结果", "items": ["第一项"]],
    ]

    let declaredNames = Operator.tools.compactMap { $0["name"] as? String }
    #expect(Set(declaredNames).count == declaredNames.count, "Duplicate tool names in Operator.tools")
    #expect(Set(declaredNames) == Set(sampleArgs.keys), "Operator.tools and sample action registry drifted out of sync")

    for schema in Operator.tools {
        let name = try #require(schema["name"] as? String)
        let description = try #require(schema["description"] as? String)
        #expect(!description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Tool \(name) has empty description")
        let params = try #require(schema["parameters"] as? Object)
        let properties = try #require(params["properties"] as? Object)
        let required = try #require(params["required"] as? [String])
        for req in required {
            #expect(properties[req] != nil, "Required parameter \(req) missing from properties of \(name)")
        }

        let args = try #require(sampleArgs[name])
        let action = try ComputerAction(Call(id: UUID().uuidString, name: name, arguments: args))
        #expect(!Operator.describe(action).isEmpty, "Operator.describe returned empty label for \(name)")
    }
}

@Test @MainActor func privacyHardFloorCoversScreenHiddenAndAccessibility() {
    for hiddenApp in Screen.hidden {
        #expect(AccessibilityPrivacy.isBlocked(bundleID: hiddenApp), "\(hiddenApp) is hidden from Screen but not blocked from AX")
    }
    for blocked in Floor.blockedApps {
        #expect(AccessibilityPrivacy.isBlocked(bundleID: blocked), "\(blocked) is in Floor.blockedApps but not blocked from AX")
    }
    for pm in AccessibilityPrivacy.passwordManagers {
        #expect(Screen.hidden.contains(pm), "Password manager \(pm) must be excluded from screen capture")
        #expect(AccessibilityPrivacy.isBlocked(bundleID: pm), "Password manager \(pm) must be excluded from AX")
    }
}

@MainActor private final class ScriptedConversation: Conversation {
    var wire: Wire
    var sent = [[Object]]()
    var queue = [[Event]]()
    init(profile: Profile = Profile(service: .deepSeek)) { self.wire = Wire(profile) }
    func send(_ events: [Object]) async throws { sent.append(events) }
    func setup(_ prompt: String, tools: [Object]) async throws {}
    func next() async throws -> [Event] {
        queue.isEmpty ? [.end] : queue.removeFirst()
    }
    func close() {}
    var outputs: [String] {
        sent.flatMap { $0 }.compactMap { event -> String? in
            guard event["type"] as? String == "function_call_output" else { return nil }
            if let text = event["output"] as? String { return text }
            if let parts = event["output"] as? [Object],
               let first = parts.first(where: { $0["type"] as? String == "input_text" }) {
                return first["text"] as? String
            }
            return nil
        }
    }
}

@MainActor private final class InspectableEyes: Eyes {
    var captures = 0
    var axCaptures = 0
    var settles = 0
    var inspects = [String?]()
    var cleanups = 0
    func capture() async throws -> Shot { try await capture(includeAccessibility: true) }
    func capture(includeAccessibility: Bool) async throws -> Shot {
        captures += 1
        if includeAccessibility { axCaptures += 1 }
        return Shot(jpeg: Data([UInt8(captures % 250)]),
                    frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    fingerprint: [UInt8](repeating: 80, count: 1440),
                    uiState: "state-\(captures)")
    }
    func settle() async throws { settles += 1 }
    func context() -> String {
        "Frontmost app: Google Chrome. Window: 示例公司招聘.\nURL: jobs.example.com/openings\n#1 link \"平台组-API 研发工程师-远程\" @367,710"
    }
    func inspect(query: String?, on shot: Shot) async -> String {
        inspects.append(query)
        return "UI Inspection — App: Google Chrome | Filter: \(query ?? "all")\n#1 link \"平台组-API 研发工程师-远程\" @367,710 -> jobs.example.com/openings/detail?id=42"
    }
    func cleanup() { cleanups += 1 }
}

@MainActor private final class ElementRecordingHands: Hands {
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? { nil }
    var actions = [ComputerAction]()
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        actions.append(action)
        switch action {
        case .clickElement(let id):
            return ActionReceipt("Clicked #\(id) link \"平台组-API 研发工程师-远程\" (no coordinate text).", point: [367, 710])
        case .typeElement(let id, let text, let enter):
            return ActionReceipt("Typed into #\(id) search \"输入关键词\"\(enter ? " and pressed Return" : "") @400,490: \(text)", point: [400, 490])
        default:
            return ActionReceipt("done")
        }
    }
    func releaseAll() {}
}

@Test @MainActor func operatorSupportsInspectUIAndElementActionsWithoutStallFalsePositivesAndCleansUp() async throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }

    let conv = ScriptedConversation()
    conv.queue = [
        [.tools([Call(id: "c1", name: "inspect_ui", arguments: ["query": "研发工程师"])])],
        [.tools([Call(id: "c2", name: "click_element", arguments: ["id": 1])])],
        [.tools([Call(id: "c3", name: "type_element", arguments: ["id": 2, "text": "api", "press_enter": true])])],
        [.tools([Call(id: "c4", name: "finish_task", arguments: ["message": "已找到岗位详情"])])],
    ]
    let eyes = InspectableEyes()
    let hands = ElementRecordingHands()
    let store = RunStore(root: temp)
    let recorder = RunRecorder(store: store, goal: "查找示例公司的远程研发岗位", profile: Profile(service: .deepSeek))

    let op = Operator(conversation: conv, hands: hands, eyes: eyes, seconds: 60)
    op.history = recorder
    let outcome = try await op.run(.text("查找示例公司的远程研发岗位"))
    if case .finished(let message, _) = outcome {
        recorder.end("已完成", message)
    } else {
        Issue.record("Expected finished outcome")
    }

    // Pure inspect_ui turn skips settle() and skips redundant capture() so filtered #id table stays intact.
    #expect(eyes.inspects == ["研发工程师"])
    #expect(eyes.settles == 2) // only click_element and type_element settled
    #expect(eyes.captures == 3) // initial + after click_element + after type_element
    #expect(eyes.cleanups >= 1)
    #expect(hands.actions == [.clickElement(id: 1), .typeElement(id: 2, text: "api", enter: true)])

    // inspect_ui output must NOT get falsely flagged with "No visible change on screen."
    #expect(conv.outputs.count == 3)
    #expect(conv.outputs[0].contains("UI Inspection"))
    #expect(!conv.outputs[0].contains("No visible change on screen"))

    // History uses structured points from element action receipts so replay overlays the target circle.
    let saved = try #require(await store.load().first)
    let inspectStep = try #require(saved.steps.first { $0.tool == "inspect_ui" })
    #expect(inspectStep.point == nil)
    let clickStep = try #require(saved.steps.first { $0.tool == "click_element" })
    #expect(clickStep.point == [367, 710])
    let typeStep = try #require(saved.steps.first { $0.tool == "type_element" })
    #expect(typeStep.point == [400, 490])
}
