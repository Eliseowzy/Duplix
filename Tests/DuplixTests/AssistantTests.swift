import Testing
import Foundation
import CoreGraphics
import DuplixCore
@testable import Duplix

/// A scripted full-duplex session. Each queue entry is what one server read returns.
@MainActor private final class Live: Conversation {
    var wire: Wire
    var sent = [[Object]]()
    var instructions = ""
    var offered = [String]()
    var finished = false
    var queue = [[Event]]()
    var failRead: Int?
    var sentReads = 0
    var errors = [Int: Failure]()
    var delay: Duration?
    var setupDelay: Duration?
    var onSend: ((Int) async throws -> Void)?
    private var waiter: CheckedContinuation<Void, Error>?
    init(profile: Profile = Profile(service: .qwen)) { self.wire = Wire(profile) }
    func send(_ events: [Object]) async throws {
        sent.append(events)
        try await onSend?(sent.count)
    }
    func setup(_ prompt: String, tools: [Object]) async throws {
        instructions = prompt
        offered = tools.compactMap { $0["name"] as? String }
        if let setupDelay { try await sleepInterruptible(setupDelay) }
    }
    func next() async throws -> [Event] {
        sentReads += 1
        if sentReads == failRead { throw URLError(.networkConnectionLost) }
        if let error = errors[sentReads] { throw error }
        if let delay { try await sleepInterruptible(delay) }
        return queue.isEmpty ? [.text("no more"), .end] : queue.removeFirst()
    }
    func close() {
        finished = true
        let w = waiter
        waiter = nil
        w?.resume(throwing: URLError(.cancelled))
    }
    private func sleepInterruptible(_ duration: Duration) async throws {
        let sleeper = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, !Task.isCancelled else { return }
            let w = self.waiter
            self.waiter = nil
            w?.resume()
        }
        defer { sleeper.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            if finished {
                c.resume(throwing: URLError(.cancelled))
            } else {
                waiter = c
            }
        }
    }
    var types: [[String]] { sent.map { $0.compactMap { $0["type"] as? String } } }
    var outputs: [String] {
        sent.flatMap { $0 }.flatMap { event -> [String] in
            if let item = event["item"] as? Object, item["type"] as? String == "function_call_output",
               let output = item["output"] as? String {
                return [output]
            }
            if let toolResponse = event["toolResponse"] as? Object,
               let responses = toolResponse["functionResponses"] as? [Object] {
                return responses.compactMap { ($0["response"] as? Object)?["result"] as? String }
            }
            return []
        }
    }
}

@MainActor private final class FakeHands: Hands {
    var onReview: ((ComputerAction) -> ActionReview?)?
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? { onReview?(action) }
    var actions = [ComputerAction]()
    var refuse = false
    var releases = 0
    var onPerform: ((ComputerAction) throws -> String?)?
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        if refuse { throw Refusal(reason: "floor") }
        if let custom = try onPerform?(action) {
            actions.append(action)
            return ActionReceipt(custom)
        }
        actions.append(action)
        if case .click(let x, let y, _, _) = action {
            return ActionReceipt("done", point: [x, y])
        }
        return ActionReceipt("done")
    }
    func releaseAll() { releases += 1 }
}

@MainActor private final class FakeEyes: Eyes {
    var captures = 0
    var fingerprints: [[UInt8]] = []
    func capture() async throws -> Shot {
        captures += 1
        let fp: [UInt8] = fingerprints.isEmpty ? [] : fingerprints[min(captures - 1, fingerprints.count - 1)]
        return Shot(jpeg: Data([UInt8(captures % 250)]), frame: CGRect(x: 0, y: 0, width: 1000, height: 500), fingerprint: fp)
    }
    func settle() async throws {}
    func context() -> String { "Frontmost app: Test." }
}

private func tools(_ items: (String, Object)...) -> [Event] {
    [.tools(items.map { Call(id: UUID().uuidString, name: $0.0, arguments: $0.1) })]
}

@MainActor private func testConsent(_ profile: Profile) -> UserDefaults {
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    defaults.set(profile.recipient, forKey: Assistant.consentKey)
    return defaults
}

@MainActor private func make(_ live: Live, profile: Profile = Profile(service: .qwen), hands: FakeHands? = nil, eyes: Eyes? = nil) -> Assistant {
    let assistant = Assistant(connect: { _, _ in live }, hands: hands ?? FakeHands(), eyes: eyes ?? FakeEyes(), consentStore: testConsent(profile), permitted: { true })
    assistant.profile = profile
    assistant.historyEnabled = { false }
    return assistant
}

@MainActor private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<300 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Failure.connection
}

@Test @MainActor func geminiTaskStreamsVideoAndToolResponsesToFinish() async throws {
    let profile = Profile(service: .gemini)
    let live = Live(profile: profile)
    let hands = FakeHands()
    live.queue = [
        tools(("open_app", ["name": "Google Chrome"])),
        tools(("finish_task", ["message": "已打开浏览器", "title": "状态", "items": ["Google Chrome 已就绪"]])),
    ]
    let assistant = make(live, profile: profile, hands: hands)
    var shown: ResultCard?
    assistant.showResults = { shown = $0 }
    assistant.draft = "打开 Chrome"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(hands.actions == [.openApp("Google Chrome")])
    #expect(assistant.answer == "已打开浏览器")
    #expect(shown == ResultCard(title: "状态", items: ["Google Chrome 已就绪"]))
    let firstTurn = live.sent.first?.first?["clientContent"] as? Object
    #expect(firstTurn?["turnComplete"] as? Bool == true)
    let firstParts = ((firstTurn?["turns"] as? [Object])?.first)?["parts"] as? [Object]
    #expect(firstParts?.contains { $0["inlineData"] != nil } == true)
    #expect(firstParts?.contains { ($0["text"] as? String)?.contains("打开 Chrome") == true } == true)
    #expect(live.sent.count == 2)
    let resultFrame = live.sent[1].first?["clientContent"] as? Object
    #expect(resultFrame?["turnComplete"] as? Bool == false)
    let resultParts = ((resultFrame?["turns"] as? [Object])?.first)?["parts"] as? [Object]
    #expect(resultParts?.contains { $0["inlineData"] != nil } == true)
    #expect(live.sent[1].contains { $0["toolResponse"] != nil })
    #expect(live.outputs.first?.hasPrefix("done") == true)
    #expect(live.finished)
}

@Test @MainActor func newsTaskRunsToFinishWithCards() async throws {
    let live = Live()
    let hands = FakeHands()
    live.queue = [
        tools(("open_app", ["name": "Google Chrome"])),
        tools(("hotkey", ["keys": ["cmd", "l"]]), ("type", ["text": "今日新闻", "press_enter": true])),
        tools(("click", ["coordinate": [198, 118]])),
        tools(("scroll", ["direction": "down"])),
        tools(("finish_task", ["message": "已整理 5 条新闻", "title": "12月18日 · 五条新闻", "items": ["一", "二", "三", "四", "五"]])),
    ]
    let assistant = make(live, hands: hands)
    var shown: ResultCard?
    assistant.showResults = { shown = $0 }
    assistant.draft = "搜索5条今日新闻总结成摘要给我"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(hands.actions.count == 5)
    #expect(hands.actions[3] == .click(x: 198, y: 118, button: .left, count: 1))
    #expect(assistant.answer == "已整理 5 条新闻")
    #expect(shown?.items.count == 5)
    #expect(live.offered.contains("click") && live.offered.contains("finish_task"))
    // First turn carries the goal and a frame; every result turn carries a fresh frame and asks for the next response.
    #expect(live.types.first == ["input_audio_buffer.append", "input_image_buffer.append", "conversation.item.create",
                                 "input_audio_buffer.commit", "response.create"])
    let resultTurns = live.sent.filter { batch in
        batch.contains { ($0["type"] as? String) == "input_audio_buffer.commit" } &&
        batch.contains { ($0["item"] as? Object)?["type"] as? String == "function_call_output" }
    }
    #expect(resultTurns.count == 4)
    #expect(live.outputs.count == 5)
    #expect(live.finished)
}

@Test @MainActor func narrationGetsAFreshFrameInsteadOfEndingTheTask() async throws {
    let live = Live()
    let hands = FakeHands()
    live.queue = [tools(("open_app", ["name": "browser"])), [.text("已打开星湾社区的新闻页面，我来查看今天的报道。"), .end],
                  tools(("scroll", ["direction": "down"])), tools(("finish_task", ["message": "好了"]))]
    let assistant = make(live, hands: hands)
    assistant.draft = "搜索星湾社区今日新闻"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(hands.actions.count == 2)
    #expect(assistant.answer == "好了")
    // The narration turn is answered with a frame only: no injected instruction text.
    let narrationReply = live.types[2]
    #expect(narrationReply == ["input_audio_buffer.append", "input_image_buffer.append", "input_audio_buffer.commit", "response.create"])
}

@Test @MainActor func plainReplyEndsAfterTheModelHasNothingMore() async throws {
    let live = Live()
    live.queue = [[.text("你好，"), .text("我是 Duplix"), .end], [.end]]
    let assistant = make(live)
    assistant.draft = "你好"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(assistant.answer == "你好，我是 Duplix")
}

@Test @MainActor func invalidAndRefusedActionsGoBackToTheModel() async throws {
    let live = Live()
    let hands = FakeHands()
    hands.refuse = true
    live.queue = [tools(("click", ["coordinate": [5000, 1]]), ("type", ["text": "secret"])),
                  tools(("finish_task", ["message": "交给你了"]))]
    let assistant = make(live, hands: hands)
    assistant.draft = "登录"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(live.outputs.count == 2)
    #expect(live.outputs[0].hasPrefix("Not executed"))
    #expect(live.outputs[1].hasPrefix("Refused: floor"))
    #expect(assistant.answer == "交给你了")
}

@Test @MainActor func askUserWaitsForTheAnswer() async throws {
    let live = Live()
    let hands = FakeHands()
    live.queue = [tools(("ask_user", ["question": "要发送吗？"])), tools(("finish_task", ["message": "未发送"]))]
    let assistant = make(live, hands: hands)
    assistant.draft = "给张三发消息"
    assistant.submit()
    try await waitFor { assistant.prompt == "要发送吗？" }
    #expect(assistant.busy)
    assistant.answerPrompt("No. The user did not approve this.")
    try await waitFor { !assistant.busy }
    #expect(live.outputs.first?.hasPrefix("User replied: No. The user did not approve this.") == true)
    #expect(hands.actions.isEmpty)
}

@Test @MainActor func stoppingDuringAQuestionEndsTheTask() async throws {
    let live = Live()
    live.queue = [tools(("ask_user", ["question": "继续吗？"]))]
    let assistant = make(live)
    assistant.draft = "做点什么"
    assistant.submit()
    try await waitFor { !assistant.prompt.isEmpty }
    assistant.interrupt("已停止")
    try await Task.sleep(for: .milliseconds(50))
    #expect(!assistant.busy && assistant.prompt.isEmpty)
    #expect(live.finished)
    #expect(live.outputs.isEmpty)
}

@Test @MainActor func lateReplyAfterStopIsDiscarded() async throws {
    let live = Live()
    live.delay = .milliseconds(300)
    live.queue = [[.text("late"), .end]]
    let assistant = make(live)
    assistant.draft = "慢任务"
    assistant.submit()
    try await waitFor { !live.sent.isEmpty }
    assistant.interrupt("已停止")
    try await Task.sleep(for: .milliseconds(400))
    #expect(assistant.answer.isEmpty)
    #expect(assistant.status == "已停止")
    #expect(live.finished)
}

@Test @MainActor func speechWhileWorkingJoinsTheNextTurn() async throws {
    let live = Live()
    live.delay = .milliseconds(80)
    live.queue = [tools(("wait", ["seconds": 1])), tools(("finish_task", ["message": "好"]))]
    let assistant = make(live)
    assistant.draft = "打开浏览器"
    assistant.submit()
    try await waitFor { live.sent.count == 1 }
    assistant.steer(Data(repeating: 9, count: 6400))
    try await waitFor { !assistant.busy }
    let resultTurn = try #require(live.sent.first { $0.contains { ($0["item"] as? Object)?["type"] as? String == "function_call_output" } })
    let audio = resultTurn.compactMap { $0["type"] as? String == "input_audio_buffer.append" ? $0["audio"] as? String : nil }
    #expect(audio.joined() == Data(repeating: 9, count: 3200).base64EncodedString() + Data(repeating: 9, count: 3200).base64EncodedString())
}

@Test @MainActor func consentIsAskedOnceBeforeTheFirstTask() async throws {
    let live = Live()
    live.queue = [[.text("好"), .end], [.end]]
    let assistant = make(live)
    assistant.revokeConsent()
    assistant.draft = "打开浏览器"
    assistant.submit()
    #expect(assistant.consentNeeded && !assistant.busy && live.sent.isEmpty)
    assistant.acceptConsent()
    try await waitFor { !assistant.busy && !live.sent.isEmpty }
    #expect(assistant.hasConsent)
    #expect(assistant.question == "打开浏览器")
}

@Test @MainActor func runawayGuardStopsTheLoop() async throws {
    let live = Live()
    live.queue = Array(repeating: tools(("wait", ["seconds": 1]), ("wait", ["seconds": 1])), count: 60)
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    assistant.draft = "循环"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(hands.actions.count == Operator.maxSteps)
    #expect(assistant.status.contains("上限"))
}

@Test @MainActor func spokenGoalStartsTheSameSession() async throws {
    let live = Live()
    live.queue = [[.text("北京明天晴"), .end], [.end]]
    let assistant = make(live)
    assistant.start(.audio(Data(repeating: 1, count: 6400)))
    try await waitFor { !assistant.busy && !live.sent.isEmpty }
    let first = live.types[0]
    #expect(first.filter { $0 == "input_audio_buffer.append" }.count == 2)
    #expect(first.contains("input_image_buffer.append"))
    #expect(assistant.answer == "北京明天晴")
}

@Test @MainActor func keyStaysWithItsDestination() {
    let assistant = Assistant()
    assistant.profile = Profile(service: .qwen)
    assistant.secret = "fake-key"
    assistant.profile.workspace = "ws-example"
    #expect(assistant.secret.isEmpty)
    assistant.secret = "fake-key"
    assistant.profile.region = "ap-southeast-1"
    #expect(assistant.secret.isEmpty)
    assistant.secret = "has space"
    #expect(assistant.configurationIssue != nil)
}

@Test @MainActor func compatibleDestinationBindsConsentAndCredentials() throws {
    let profile = Profile(service: .openAICompatible, model: "org/vision:latest", baseURL: "https://example.com/team/v1")
    let assistant = make(Live(profile: profile), profile: profile)
    #expect(assistant.hasConsent)
    assistant.secret = "temporary"
    assistant.profile.compatibleAPI = .responses
    #expect(assistant.secret.isEmpty)
    #expect(!assistant.hasConsent)
    #expect(try Vault.account(assistant.profile) != Vault.account(profile))
    assistant.profile.compatibleAPI = .chat
    #expect(assistant.hasConsent)
    #expect(throws: Failure.self) { try Transport.connect(profile: profile, key: "") }
    for base in ["https://example.com:8080/team/v1", "https://example.com/other/v1", "https://other.example/v1"] {
        assistant.secret = "temporary"
        assistant.profile.baseURL = base
        #expect(assistant.secret.isEmpty)
        #expect(!assistant.hasConsent)
        #expect(try Vault.account(assistant.profile) != Vault.account(profile))
    }
    assistant.profile.baseURL = "http://localhost:8000/v1"
    let local = try Transport.connect(profile: assistant.profile, key: "")
    local.close()
}

@Test @MainActor func workspaceIsOptional() {
    let assistant = Assistant()
    assistant.profile = Profile(service: .qwen)
    #expect(assistant.configurationIssue == nil)
    assistant.profile.workspace = "ws?bad"
    #expect(assistant.configurationIssue == "请检查业务空间 ID 和地域")
}

@Test @MainActor func historyIsOptInAndExportsMatchingFrames() async throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let live = Live()
    let assistant = make(live)
    assistant.historyStore = RunStore(root: temp.appending(path: "history"))
    live.queue = [tools(("finish_task", ["message": "ok"]))]
    assistant.start(.text("未开启"))
    try await waitFor { !assistant.busy }
    #expect(!FileManager.default.fileExists(atPath: temp.path))

    assistant.historyEnabled = { true }
    live.queue = [tools(("click", ["coordinate": [880, 480]])), tools(("finish_task", ["message": "好了"]))]
    assistant.start(.text("下载报表"))
    try await waitFor { !assistant.busy }
    let store = RunStore(root: assistant.historyStore.root)
    let run = try #require(await store.load().first)
    #expect(run.goal == "下载报表" && run.status == "已完成")
    #expect(run.steps.map(\.tool) == [nil, "click", "finish_task"])
    #expect(run.steps[1].point == [880, 480] && run.steps[1].result == "done")
    #expect(run.steps[0].frame == run.steps[1].frame)
    let export = try await store.export(run, to: temp)
    #expect(try await store.load(now: Date().addingTimeInterval(7 * 86400 + 1)).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.folder(run).path))
    #expect(try Data(contentsOf: export.appending(path: #require(run.steps[1].frame))) == Data([2]))
    #expect(try Data(contentsOf: export.appending(path: #require(run.steps[2].frame))) == Data([3]))
    #expect(try String(contentsOf: export.appending(path: "run.json"), encoding: .utf8).contains("下载报表"))
}

@Test @MainActor func historyPreservesRefusalAndTakeover() async throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let live = Live()
    let hands = FakeHands()
    hands.refuse = true
    let assistant = make(live, hands: hands)
    assistant.historyStore = RunStore(root: temp)
    assistant.historyEnabled = { true }
    live.queue = [tools(("click", ["coordinate": [30, 40]])), tools(("ask_user", ["question": "继续？"]))]
    assistant.start(.text("测试"))
    try await waitFor { !assistant.prompt.isEmpty }
    assistant.interrupt("用户接管")
    let run = try #require(await assistant.historyStore.load().first)
    #expect(run.status == "已停止")
    #expect(run.steps[1].result == "Refused: floor")
    #expect(run.steps.last?.result == "用户接管")
}

@Test @MainActor func supplementalFramesDoNotReplaceTheOriginal() async throws {
    let store = RunStore(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.root) }
    let recorder = RunRecorder(store: store, goal: "测试补帧", profile: Profile())
    recorder.capture(Data([1]))
    recorder.capture(Data([2]), extra: true)
    recorder.end("失败", "连接中断")
    let run = try #require(await store.load().first)
    #expect(run.steps.map(\.title) == ["用户指令", "补充画面", "失败"])
    #expect(run.steps[0].frame != run.steps[1].frame)
    #expect(run.steps.last?.frame == run.steps[1].frame)
}

@Test @MainActor func pointerMoveDuringThinkingDoesNotInterruptTask() async throws {
    let live = Live()
    live.delay = .milliseconds(40)
    live.queue = [tools(("type", ["text": "杭州天气", "press_enter": true])),
                  tools(("finish_task", ["message": "已查询", "title": "杭州天气", "items": ["7°C 小雨"]]))]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    var shown: ResultCard?
    assistant.showResults = { shown = $0 }
    assistant.draft = "杭州天气"
    assistant.submit()
    try await waitFor { !live.sent.isEmpty }
    let res = assistant.interruption.record(.pointer)
    #expect(!res.shouldInterrupt)
    try await waitFor { !assistant.busy }
    #expect(hands.actions == [.type("杭州天气", enter: true)])
    #expect(assistant.answer == "已查询")
    #expect(shown == ResultCard(title: "杭州天气", items: ["7°C 小雨"]))
}

@Test @MainActor func pointerMoveAfterFrameDefersClickAndSkipsTrailingBatch() async throws {
    let live = Live()
    live.delay = .milliseconds(60)
    live.queue = [
        tools(("click", ["coordinate": [200, 300]]), ("type", ["text": "杭州天气", "press_enter": true])),
        tools(("click", ["coordinate": [200, 300]])),
        tools(("finish_task", ["message": "完成"])),
    ]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    assistant.draft = "搜索杭州天气"
    assistant.submit()
    try await waitFor { !live.sent.isEmpty }
    #expect(!assistant.interruption.record(.pointer).shouldInterrupt)
    try await waitFor { !assistant.busy }
    #expect(hands.actions == [.click(x: 200, y: 300, button: .left, count: 1)])
    #expect(live.outputs.count == 3)
    #expect(live.outputs[0].hasPrefix("Skipped:"))
    #expect(live.outputs[1].hasPrefix("Skipped because the preceding action was skipped"))
    #expect(live.outputs[2].hasPrefix("done"))
    #expect(assistant.answer == "完成")
}

@Test @MainActor func interruptReleasesHeldInputs() async throws {
    let live = Live()
    live.queue = [tools(("ask_user", ["question": "继续？"]))]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    assistant.draft = "测试"
    assistant.submit()
    try await waitFor { !assistant.prompt.isEmpty }
    let before = hands.releases
    assistant.interrupt("已停止")
    #expect(hands.releases == before + 1)
}

@Test @MainActor func clickInterruptsActiveTaskAndReleases() async throws {
    let live = Live()
    live.queue = [tools(("click", ["coordinate": [100, 100]]), ("type", ["text": "never", "press_enter": true]))]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    hands.onPerform = { _ in
        let res = assistant.interruption.record(.click)
        #expect(res.shouldInterrupt)
        assistant.interrupt("你已接管，已停止。")
        return "done"
    }
    assistant.draft = "测试点击接管"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(assistant.status == "你已接管，已停止。")
    #expect(hands.releases >= 2)
}

@Test @MainActor func keyboardDuringPassiveDefersWithoutKillingWhileActiveKeyboardInterrupts() async throws {
    let live = Live()
    live.queue = [tools(("type", ["text": "abc", "press_enter": false])), tools(("finish_task", ["message": "ok"]))]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    var sawActiveInterrupt = false
    hands.onPerform = { action in
        if case .type = action {
            sawActiveInterrupt = assistant.interruption.record(.keyboard).shouldInterrupt
            assistant.interrupt("你已接管，已停止。")
        }
        return "done"
    }
    assistant.draft = "键盘测试"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(sawActiveInterrupt)
    #expect(assistant.status == "你已接管，已停止。")

    let passive = InputInterruption()
    #expect(!passive.record(.keyboard).shouldInterrupt)
}

@Test @MainActor func deferredActionFromHandsSkipsBatchWithoutStopping() async throws {
    let live = Live()
    live.queue = [
        tools(("click", ["coordinate": [100, 200]]), ("type", ["text": "skip me", "press_enter": false])),
        tools(("click", ["coordinate": [100, 200]])),
        tools(("finish_task", ["message": "重试成功"])),
    ]
    let hands = FakeHands()
    var first = true
    hands.onPerform = { _ in
        if first {
            first = false
            throw DeferredAction(reason: "The user moved the pointer after this frame.")
        }
        return "done"
    }
    let assistant = make(live, hands: hands)
    assistant.draft = "测试延迟动作"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(hands.actions == [.click(x: 100, y: 200, button: .left, count: 1)])
    #expect(live.outputs.count == 3)
    #expect(live.outputs[0].hasPrefix("Skipped:"))
    #expect(live.outputs[1].hasPrefix("Skipped because the preceding action was skipped"))
    #expect(live.outputs[2].hasPrefix("done"))
    #expect(assistant.answer == "重试成功")
}

@Test @MainActor func scrollSchemaRequiresCoordinateAndNoChangeWarnsThenStops() async throws {
    let scrollSchema = try #require(Operator.tools.first { $0["name"] as? String == "scroll" })
    let required = (scrollSchema["parameters"] as? Object)?["required"] as? [String]
    #expect(required == ["direction", "coordinate"])

    let live = Live()
    live.queue = [
        tools(("scroll", ["direction": "down", "coordinate": [500, 500], "amount": 3])),
        tools(("click", ["coordinate": [100, 200]])),
        tools(("click", ["coordinate": [300, 400]])),
        tools(("click", ["coordinate": [500, 600]])),
        tools(("finish_task", ["message": "unreachable"])),
    ]
    let hands = FakeHands()
    let eyes = FakeEyes()
    eyes.fingerprints = [[UInt8](repeating: 90, count: 1440)]
    let assistant = make(live, hands: hands, eyes: eyes)
    assistant.draft = "滚动页面"
    assistant.submit()
    try await waitFor { !assistant.busy }

    #expect(hands.actions.count == 4)
    #expect(live.outputs.count == 3)
    #expect(live.outputs[0].contains("No visible change on screen; the target may not be scrollable or reached the boundary."))
    #expect(live.outputs[1].contains("Warning:"))
    #expect(assistant.status == "画面连续无变化，已停止。")
}

@Test @MainActor func macroCycleStopsEvenWhenScreenAlternates() async throws {
    let home = [UInt8](repeating: 40, count: 1440)
    let popup = [UInt8](repeating: 180, count: 1440)
    let typed = [UInt8](repeating: 220, count: 1440)

    let live = Live()
    live.queue = [
        tools(("click", ["coordinate": [64, 55]])),
        tools(("type", ["text": "星湾社区活动新闻", "press_enter": true])),
        tools(("click", ["coordinate": [54, 180]])),
        tools(("click", ["coordinate": [64, 55]])),
        tools(("type", ["text": "星湾社区新闻", "press_enter": true])),
        tools(("click", ["coordinate": [54, 180]])),
        tools(("click", ["coordinate": [64, 55]])),
        tools(("finish_task", ["message": "unreachable"])),
    ]
    let eyes = FakeEyes()
    // Initial capture + one capture after each executed tool turn.
    eyes.fingerprints = [home, popup, typed, home, popup, typed, home, popup]
    let hands = FakeHands()
    let assistant = make(live, hands: hands, eyes: eyes)
    assistant.draft = "找星湾社区活动新闻"
    assistant.submit()
    try await waitFor { !assistant.busy }

    #expect(hands.actions.count == 7)
    #expect(assistant.status == "检测到重复循环且无进展，已停止。")
    #expect(live.outputs.contains { $0.contains("repeated this same action") })
}

@Test func screenFingerprintIgnoresTopMenuBarAndDetectsContentChange() throws {
    func image(menuBar: UInt8, body: UInt8) throws -> CGImage {
        let w = 128, h = 100
        var pixels = [UInt8](repeating: body, count: w * h)
        for y in 0..<5 {
            for x in 0..<w { pixels[y * w + x] = menuBar }
        }
        let ctx = try #require(CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        return try #require(ctx.makeImage())
    }

    let a = Screen.fingerprint(of: try image(menuBar: 10, body: 120))
    let b = Screen.fingerprint(of: try image(menuBar: 240, body: 120))
    let c = Screen.fingerprint(of: try image(menuBar: 10, body: 200))
    #expect(a.count == 48 * 30)
    #expect(Shot.fingerprintsMatch(a, b))
    #expect(!Shot.fingerprintsMatch(a, c))
}

@Test @MainActor func emptyTurnAfterToolCallNudgesModelInsteadOfFinishingEmpty() async throws {
    let live = Live()
    live.queue = [
        tools(("open_app", ["name": "browser"])),
        [.end],
        tools(("finish_task", ["message": "已整理今日新闻"])),
    ]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    assistant.draft = "整理一下今日新闻"
    assistant.submit()
    try await waitFor { !assistant.busy }

    #expect(hands.actions == [.openApp("browser")])
    #expect(assistant.answer == "已整理今日新闻")
    #expect(live.sent.count == 3)
}

@Test @MainActor func repeatedEmptyTurnsAfterToolCallStopWithReason() async throws {
    let live = Live()
    live.queue = [
        tools(("open_app", ["name": "browser"])),
        [.end],
        [.end],
        [.end],
    ]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    assistant.draft = "整理一下今日新闻"
    assistant.submit()
    try await waitFor { !assistant.busy }

    #expect(assistant.answer.isEmpty)
    #expect(assistant.status == "模型未返回后续操作，已停止。")
}

@Test @MainActor func submitWhileBusyWithoutPromptDoesNotHijackAndAnswerPromptYieldsFocus() async throws {
    let live = Live()
    live.delay = .milliseconds(40)
    live.queue = [
        tools(("ask_user", ["question": "确认继续？"])),
        tools(("finish_task", ["message": "已完成"])),
    ]
    let assistant = make(live)
    var yields = 0
    assistant.yieldFocus = { yields += 1 }
    assistant.draft = "查询迈阿密天气"
    assistant.submit()
    #expect(yields == 1)

    // While busy without an open prompt, an accidental submit must not hijack or cancel the running task.
    assistant.draft = "Miami weather"
    assistant.submit()
    #expect(assistant.question == "查询迈阿密天气")
    #expect(assistant.draft == "Miami weather")
    #expect(yields == 1)

    try await waitFor { assistant.prompt == "确认继续？" }
    assistant.draft = "允许"
    assistant.submit()
    #expect(yields == 2)
    try await waitFor { !assistant.busy }
    #expect(assistant.answer == "已完成")
    #expect(live.outputs.first?.hasPrefix("User replied: 允许") == true)
}

@Test @MainActor func deferredTrailingBatchActionsPreserveBothStepsInHistory() async throws {
    let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let live = Live()
    live.delay = .milliseconds(50)
    live.queue = [
        tools(("click", ["coordinate": [200, 300]]), ("type", ["text": "迈阿密天气", "press_enter": true])),
        tools(("finish_task", ["message": "完成"])),
    ]
    let hands = FakeHands()
    let assistant = make(live, hands: hands)
    assistant.historyStore = RunStore(root: temp)
    assistant.historyEnabled = { true }
    assistant.draft = "搜索天气"
    assistant.submit()
    try await waitFor { !live.sent.isEmpty }
    _ = assistant.interruption.record(.pointer)
    try await waitFor { !assistant.busy }

    let run = try #require(await assistant.historyStore.load().first)
    let toolSteps = run.steps.filter { $0.tool != nil }
    #expect(toolSteps.count == 3)
    #expect(toolSteps[0].tool == "click")
    #expect(toolSteps[0].result.hasPrefix("Skipped: The user moved the pointer"))
    #expect(toolSteps[1].tool == "type")
    #expect(toolSteps[1].title.contains("已跳过"))
    #expect(toolSteps[1].result.hasPrefix("Skipped because the preceding action was skipped"))
    #expect(toolSteps[2].tool == "finish_task")
}

@Test @MainActor func hungSetupAndResponseTimeOutCleanly() async throws {
    let hungSetup = Live()
    hungSetup.setupDelay = .seconds(5)
    let opSetup = Operator(conversation: hungSetup, hands: FakeHands(), eyes: FakeEyes(), seconds: 30,
                           setupTimeout: .milliseconds(80), turnTimeout: .seconds(5))
    do {
        _ = try await opSetup.run(.text("测试连接超时"))
        Issue.record("Expected setup timeout")
    } catch Failure.timeout(let message) {
        #expect(message.contains("超时"))
        #expect(hungSetup.finished)
    }

    let hungTurn = Live()
    hungTurn.delay = .seconds(5)
    hungTurn.queue = [tools(("finish_task", ["message": "never"]))]
    let opTurn = Operator(conversation: hungTurn, hands: FakeHands(), eyes: FakeEyes(), seconds: 30,
                          setupTimeout: .seconds(5), turnTimeout: .milliseconds(80))
    do {
        _ = try await opTurn.run(.text("测试响应超时"))
        Issue.record("Expected turn timeout")
    } catch Failure.timeout(let message) {
        #expect(message.contains("超时"))
        #expect(hungTurn.finished)
    }
}

@Test @MainActor func retryRerunsLastTextGoalAndExplainHandlesNetworkErrors() async throws {
    var attempts = 0
    let assistant = Assistant(connect: { _, _ in
        attempts += 1
        if attempts == 1 { throw URLError(.timedOut) }
        let live = Live()
        live.queue = [tools(("finish_task", ["message": "杭州今天晴 18°C"]))]
        return live
    }, hands: FakeHands(), eyes: FakeEyes(), consentStore: testConsent(Assistant.savedProfile()), permitted: { true })
    assistant.historyEnabled = { false }

    assistant.draft = "杭州天气"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(assistant.status.contains("超时"))
    #expect(assistant.canRetry)

    assistant.retry()
    try await waitFor { !assistant.busy }
    #expect(attempts == 2)
    #expect(assistant.answer == "杭州今天晴 18°C")
    #expect(!assistant.canRetry)

    #expect(Assistant.explain(URLError(.notConnectedToInternet)).contains("网络"))
    #expect(Assistant.explain(URLError(.cannotFindHost)).contains("解析"))
    #expect(Assistant.explain(Failure.timeout("自定义超时")).contains("自定义超时"))
}

private final class MockHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((URLRequest, Data) throws -> (Int, Data))?

    static func install(_ block: @escaping (URLRequest, Data) throws -> (Int, Data)) {
        lock.withLock { handler = block }
    }

    static func reset() {
        lock.withLock { handler = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    fileprivate static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 { data.append(buffer, count: count) } else { break }
        }
        return data
    }

    override func startLoading() {
        let block = Self.lock.withLock { Self.handler }
        guard let block, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, body) = try block(request, Self.readBody(of: request))
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Hold the first Chat Completions request indefinitely. Only a deliberate
/// cancellation can get the assistant to the next turn.
private final class PausedChat: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var bodies = [Data]()
    static var requests: [Data] { lock.withLock { bodies } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = MockHTTPProtocol.readBody(of: request)
        let count = Self.lock.withLock { Self.bodies.append(body); return Self.bodies.count }
        guard count > 1 else { return }
        let data = Data(#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"new","type":"function","function":{"name":"finish_task","arguments":"{\"message\":\"updated\"}"}}]}}]}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test @MainActor func textInterjectionInterruptsPendingChatWithoutStartingANewTask() async throws {
    let profile = Profile(service: .openAICompatible, model: "test", baseURL: "http://127.0.0.1:3425/v1")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PausedChat.self]
    let eyes = FakeEyes()
    let assistant = Assistant(connect: { try HTTPConversation(profile: $0, key: $1 ?? "", configuration: config) },
                              hands: FakeHands(), eyes: eyes, consentStore: testConsent(profile),
                              loadSettings: false, permitted: { true })
    assistant.profile = profile
    assistant.historyEnabled = { false }
    assistant.start(.text("今日新闻"))
    let id = assistant.executionID
    try await waitFor { PausedChat.requests.count == 1 }
    assistant.beginInterjection()
    assistant.draft = "  "
    assistant.sendInterjection()
    try await Task.sleep(for: .milliseconds(100))
    #expect(assistant.composing && eyes.captures == 1 && PausedChat.requests.count == 1)
    assistant.draft = "只看科技"
    assistant.sendInterjection()
    assistant.sendInterjection()
    try await waitFor { !assistant.busy }
    #expect(assistant.answer == "updated" && assistant.executionID == id)
    #expect(assistant.draft.isEmpty && !assistant.composing && eyes.captures == 2)
    #expect(PausedChat.requests.count == 2)
    let body = try #require(try JSONSerialization.jsonObject(with: PausedChat.requests.last!) as? Object)
    let messages = try #require(body["messages"] as? [Object]).filter { $0["role"] as? String == "user" }
    #expect(messages.count == 2)
    let texts = messages.compactMap { ($0["content"] as? [Object])?.first?["text"] as? String }
    #expect(texts.first?.contains("今日新闻") == true)
    #expect(texts.last?.contains("只看科技") == true)
}

@Test @MainActor func submitDuringInterjectionSteersCurrentTaskDirectly() async throws {
    let live = Live(), hands = FakeHands(), eyes = FakeEyes()
    live.delay = .milliseconds(40)
    live.queue = [tools(("click", ["coordinate": [1, 1]]), ("finish_task", ["message": "stale"])),
                  tools(("finish_task", ["message": "updated"]))]
    let assistant = make(live, hands: hands, eyes: eyes)
    assistant.start(.text("今日新闻"))
    let id = assistant.executionID
    try await waitFor { live.sentReads == 1 }
    assistant.beginInterjection()
    assistant.draft = "只看本周"
    assistant.submit()
    try await waitFor { !assistant.busy }
    #expect(assistant.answer == "updated" && assistant.executionID == id)
    #expect(assistant.draft.isEmpty && !assistant.composing && eyes.captures == 2)
    #expect(hands.actions.isEmpty && live.sent.count == 2)
    let texts = try #require(live.sent.last).compactMap { event -> String? in
        let item = (event["item"] as? Object) ?? event
        guard item["role"] as? String == "user" else { return nil }
        return (item["content"] as? [Object])?.first?["text"] as? String
    }
    #expect(texts.contains { $0.contains("只看本周") })
}

@Test @MainActor func responsesTasksReplayReasoningAndRetry() async throws {
    // The HTTP fixture has one shared handler, so exercise the services in sequence.
    for profile in [Profile(service: .deepSeek), Profile(service: .openAIResponses),
                    Profile(service: .openAICompatible, model: "org/vision:latest",
                            baseURL: "https://example.com/gateway/v1", compatibleAPI: .responses)] {
        try await runResponsesTask(profile)
    }
}

@MainActor private func runResponsesTask(_ profile: Profile) async throws {
    let lock = NSLock()
    var requests = [Object]()
    var authHeaders = [String]()
    var attempt = 0

    MockHTTPProtocol.install { request, body in
        #expect(request.httpMethod == "POST")
        #expect(request.url == profile.endpoint)
        let parsed = try JSONSerialization.jsonObject(with: body) as? Object ?? [:]
        let current = lock.withLock { () -> Int in
            attempt += 1
            requests.append(parsed)
            authHeaders.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
            return attempt
        }
        if current == 1 {
            let reply: Object = [
                "id": "resp_1",
                "status": "completed",
                "error": NSNull(),
                "output": [
                    ["type": "reasoning", "id": "rs_1", "encrypted_content": "opaque", "summary": [["type": "summary_text", "text": "open chrome"]]] as Object,
                    ["type": "function_call", "call_id": "fc_1", "name": "open_app", "arguments": #"{"name":"Google Chrome"}"#] as Object
                ]
            ]
            return (200, try JSONSerialization.data(withJSONObject: reply))
        }
        if current == 2 {
            // Simulate a transient 503 to verify single-step retry without losing task state.
            return (503, Data(#"{"error":{"code":"overloaded","message":"busy"}}"#.utf8))
        }
        let finish: Object = [
            "id": "resp_2",
            "status": "completed",
            "error": NSNull(),
            "output": [
                ["type": "function_call", "call_id": "fc_2", "name": "finish_task",
                 "arguments": #"{"message":"已打开浏览器","title":"结果","items":["Google Chrome 已就绪"]}"#] as Object
            ]
        ]
        return (200, try JSONSerialization.data(withJSONObject: finish))
    }
    defer { MockHTTPProtocol.reset() }

    let hands = FakeHands()
    let eyes = FakeEyes()
    let assistant = Assistant(connect: { profile, _ in
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHTTPProtocol.self]
        return try HTTPConversation(profile: profile, key: "test-only", configuration: config)
    }, hands: hands, eyes: eyes, consentStore: testConsent(profile), permitted: { true })
    assistant.profile = profile
    assistant.historyEnabled = { false }

    var shown: ResultCard?
    assistant.showResults = { shown = $0 }
    assistant.draft = "打开 Chrome"
    assistant.submit()
    try await waitFor { !assistant.busy }

    #expect(hands.actions == [.openApp("Google Chrome")])
    #expect(assistant.answer == "已打开浏览器")
    #expect(shown == ResultCard(title: "结果", items: ["Google Chrome 已就绪"]))

    let capturedRequests = lock.withLock { requests }
    let capturedAuth = lock.withLock { authHeaders }
    try #require(capturedRequests.count == 3)
    #expect(capturedAuth.allSatisfy { $0 == "Bearer test-only" })
    #expect(capturedRequests[0]["model"] as? String == profile.model)
    #expect(capturedRequests[0]["messages"] == nil)
    let original = (capturedRequests[0]["input"] as? [Object])?.first
    #expect((original?["content"] as? [Object])?.last?["type"] as? String == "input_image")
    if profile.service == .deepSeek {
        #expect((capturedRequests[0]["reasoning"] as? Object)?["effort"] as? String == "low")
    } else {
        #expect(capturedRequests.allSatisfy { $0["store"] as? Bool == false })
        #expect(capturedRequests[0]["include"] as? [String] == ["reasoning.encrypted_content"])
    }
    let secondInput = capturedRequests[2]["input"] as? [Object] ?? []
    #expect(secondInput.contains { $0["type"] as? String == "reasoning" && $0["id"] as? String == "rs_1" && $0["encrypted_content"] as? String == "opaque" })
    #expect(secondInput.contains { $0["type"] as? String == "function_call" && $0["call_id"] as? String == "fc_1" })
    let toolOut = secondInput.first { $0["type"] as? String == "function_call_output" }
    let outParts = toolOut?["output"] as? [Object]
    #expect(outParts?.contains { $0["type"] as? String == "input_image" } == true)
}

@Test(arguments: [Service.deepSeek, .openAIResponses])
@MainActor func responsesServicesBlockVoiceInputCleanly(service: Service) {
    let live = Live(profile: Profile(service: service))
    let assistant = make(live, profile: Profile(service: service))
    assistant.beginVoice(automatic: true)
    #expect(!assistant.recording)
    #expect(assistant.status.contains("不支持语音"))

    assistant.start(.audio(Data(repeating: 1, count: 6400)))
    #expect(!assistant.busy)
    #expect(assistant.status.contains("不支持语音"))
    #expect(!assistant.steer(Data(repeating: 1, count: 3200)))
}

@Test @MainActor func questionEndsBatchEvenIfAnswerIsAffirmative() async throws {
    for answer in ["不要发送", "Yes, approved."] {
        let live = Live()
        let hands = FakeHands()
        let eyes = FakeEyes()
        live.queue = [
            tools(("ask_user", ["question": "要发送吗？"]), ("click", ["coordinate": [50, 50]]),
                  ("finish_task", ["message": "premature"])),
            tools(("finish_task", ["message": "replanned"])),
        ]
        let op = Operator(conversation: live, hands: hands, eyes: eyes, seconds: 10)
        op.ask = { _ in answer }
        let outcome = try await op.run(.text("test"))
        #expect(outcome == .finished(message: "replanned", card: nil))
        #expect(hands.actions.isEmpty)
        #expect(eyes.captures == 2)
        #expect(live.outputs.count == 3)
        #expect(live.outputs.first == "User replied: " + answer)
        #expect(live.outputs.dropFirst().allSatisfy { $0.hasPrefix("Skipped") })
    }
}

@MainActor private final class SuspendedEyes: Eyes {
    var log = [String]()
    var pending: CheckedContinuation<Void, Never>?
    func capture() async throws -> Shot {
        log.append("capture")
        if log.count == 1 {
            await withCheckedContinuation { pending = $0 }
        }
        return Shot(jpeg: Data([1]), frame: .zero)
    }
    func cleanup() { log.append("cleanup") }
    func settle() async throws {}
    func context() -> String { "fake" }
}

@Test @MainActor func manualTakeoverDiscardsInFlightCaptureAndKeepsOverlayClicksLocal() async throws {
    let eyes = SuspendedEyes(), live = Live()
    live.queue = [tools(("finish_task", ["message": "done"]))]
    let assistant = make(live, eyes: eyes)
    let monitor = InputMonitor(interruption: assistant.interruption, sharedPointer: assistant.sharedPointer)
    monitor.isBusy = { assistant.busy && !assistant.takenOver }
    monitor.ownWindowQuartzFrames = { [CGRect(x: 0, y: 0, width: 396, height: 146)] }
    monitor.onTakeover = { assistant.takeOver() }
    func click(_ p: CGPoint) throws {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                         mouseCursorPosition: p, mouseButton: .left))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        monitor.process(event: event, type: .leftMouseDown, allowRewrite: false)
    }
    assistant.start(.text("original"))
    try await waitFor { eyes.pending != nil }
    try click(CGPoint(x: 40, y: 110))
    #expect(!assistant.takenOver)
    try click(CGPoint(x: 500, y: 300))
    eyes.pending?.resume()
    try await Task.sleep(for: .milliseconds(100))
    #expect(assistant.takenOver && live.sent.isEmpty && eyes.log == ["capture"])
    assistant.resumeTask()
    try await waitFor { !assistant.busy }
    #expect(eyes.log == ["capture", "capture", "cleanup"])
    #expect(live.sent.count == 1 && assistant.answer == "done")
}

@Test @MainActor func restartingWaitsForOldCaptureAndCleansUpExactlyOnce() async throws {
    let eyes = SuspendedEyes()
    let first = Live(), second = Live()
    second.queue = [tools(("finish_task", ["message": "second"]))]
    var sessions = [first, second]
    let assistant = Assistant(connect: { _, _ in sessions.removeFirst() }, hands: FakeHands(), eyes: eyes, consentStore: testConsent(Assistant.savedProfile()), permitted: { true })
    assistant.historyEnabled = { false }
    assistant.start(.text("first"))
    try await waitFor { eyes.pending != nil }
    assistant.interrupt()
    assistant.start(.text("second"))
    await Task.yield()
    eyes.pending?.resume()
    try await waitFor { !assistant.busy }
    #expect(eyes.log == ["capture", "cleanup", "capture", "cleanup"])
    #expect(first.sent.isEmpty)
    #expect(assistant.answer == "second")
}

@Test @MainActor func cancelledConsentCannotReplayPendingAudio() {
    let assistant = make(Live())
    assistant.revokeConsent()
    assistant.start(.audio(Data(repeating: 1, count: 6400)))
    #expect(assistant.consentNeeded)
    assistant.clear()
    assistant.acceptConsent()
    #expect(!assistant.busy)
    #expect(!assistant.hasConsent)
}

@Test @MainActor func connectionTestNeverCapturesDesktopAndCanBeCancelled() async throws {
    let live = Live()
    live.delay = .seconds(5)
    let eyes = FakeEyes()
    let assistant = make(live, eyes: eyes)
    assistant.testConnection()
    try await waitFor { !live.sent.isEmpty }
    assistant.interrupt("cancelled")
    #expect(live.finished)
    #expect(eyes.captures == 0)
    #expect(live.offered.isEmpty)
    #expect(!assistant.busy)
    #expect(assistant.status == "cancelled")
}

@Test @MainActor func invalidQuestionAlsoBlocksTrailingClick() async throws {
    let live = Live()
    live.queue = [tools(("ask_user", [:]), ("click", ["coordinate": [100, 50]])),
                  tools(("finish_task", ["message": "done"]))]
    let hands = FakeHands()
    let op = Operator(conversation: live, hands: hands, eyes: FakeEyes(), seconds: 10)
    _ = try await op.run(.text("test"))
    #expect(hands.actions.isEmpty)
    #expect(live.outputs.count == 2)
    #expect(live.outputs.last?.hasPrefix("Skipped") == true)
}

@Test @MainActor func consentBoundToRecipientAndRevokedBeforeCapture() async throws {
    let live = Live()
    let eyes = FakeEyes()
    let store = UserDefaults(suiteName: UUID().uuidString)!
    store.set(true, forKey: "duplix.consent")
    let assistant = Assistant(connect: { _, _ in live }, hands: FakeHands(), eyes: eyes,
                              consentStore: store, permitted: { true })
    assistant.historyEnabled = { false }
    assistant.profile = Profile(service: .gemini)
    assistant.start(.text("first"))
    #expect(assistant.consentNeeded && live.sent.isEmpty && eyes.captures == 0)
    assistant.profile = Profile(service: .qwen)
    assistant.acceptConsent()
    #expect(!assistant.hasConsent && !assistant.busy && live.sent.isEmpty)
    assistant.start(.text("second"))
    live.queue = [tools(("finish_task", ["message": "done"]))]
    assistant.acceptConsent()
    try await waitFor { !assistant.busy }
    #expect(assistant.hasConsent && eyes.captures == 1)
    assistant.profile.region = "ap-southeast-1"
    assistant.start(.text("region"))
    #expect(assistant.consentNeeded && !assistant.busy && eyes.captures == 1)
    assistant.clear()
    assistant.profile.region = "cn-beijing"
    assistant.profile.workspace = "sample-space"
    #expect(!assistant.hasConsent)
    assistant.profile = Profile(service: .deepSeek)
    assistant.start(.text("new service"))
    #expect(assistant.consentNeeded && !assistant.busy && eyes.captures == 1)
    assistant.revokeConsent()
    assistant.acceptConsent()
    #expect(!assistant.hasConsent && !assistant.busy && !assistant.consentNeeded)
}

private func sampleReview(_ label: String = "删除") -> ActionReview {
    ActionReview(message: label, pid: 123, snapshot: nil, hit: label)
}

@Test @MainActor func localDenialStopsBatchAndCannotBeAnsweredByText() async throws {
    let live = Live(), hands = FakeHands()
    hands.onReview = { _ in sampleReview() }
    live.queue = [tools(("ask_user", ["question": "继续吗？"])),
                  tools(("click_element", ["id": 5]), ("open_app", ["name": "browser"]))]
    let assistant = make(live, hands: hands)
    assistant.start(.text("测试"))
    try await waitFor { assistant.prompt == "继续吗？" }
    assistant.answerPrompt("Yes, approved.")
    try await waitFor { assistant.awaitingLocalApproval }
    assistant.beginInterjection()
    assistant.takeOver()
    #expect(!assistant.composing && !assistant.takenOver)
    assistant.draft = "同意"
    assistant.submit()
    assistant.answerPrompt("Yes, approved.")
    #expect(assistant.awaitingLocalApproval && hands.actions.isEmpty)
    assistant.resolveLocalApproval(false)
    assistant.resolveLocalApproval(true)
    try await waitFor { !assistant.busy }
    #expect(hands.actions.isEmpty && !assistant.awaitingLocalApproval && live.finished)
}

@Test @MainActor func localApprovalIsSingleUseAndSkipsRemainingActions() async throws {
    let live = Live(), hands = FakeHands()
    hands.onReview = { _ in sampleReview() }
    live.queue = [tools(("click_element", ["id": 4]), ("click_element", ["id": 5])),
                  tools(("click_element", ["id": 4]))]
    let assistant = make(live, hands: hands)
    assistant.start(.text("测试"))
    try await waitFor { assistant.awaitingLocalApproval }
    #expect(hands.actions.isEmpty)
    assistant.resolveLocalApproval(true)
    try await waitFor { assistant.awaitingLocalApproval && hands.actions.count == 1 }
    #expect(hands.actions == [.clickElement(id: 4)])
    #expect(live.outputs.contains { $0.contains("Skipped after local confirmation") })
    assistant.interrupt()
    assistant.resolveLocalApproval(true)
    #expect(!assistant.busy && hands.actions.count == 1)
}

@Test @MainActor func changedReviewTargetCannotConsumeApproval() async throws {
    let live = Live(), hands = FakeHands()
    var target = "发送"
    hands.onReview = { _ in sampleReview(target) }
    live.queue = [tools(("click", ["coordinate": [50, 50]])), tools(("finish_task", ["message": "done"]))]
    let assistant = make(live, hands: hands)
    assistant.start(.text("测试"))
    try await waitFor { assistant.awaitingLocalApproval }
    target = "删除"
    assistant.resolveLocalApproval(true)
    try await waitFor { !assistant.busy }
    #expect(hands.actions.isEmpty)
    #expect(live.outputs.contains { $0.contains("target changed") })
}

@Test @MainActor func headlessReviewDeniesByDefault() async throws {
    let live = Live(), hands = FakeHands()
    hands.onReview = { _ in sampleReview() }
    live.queue = [tools(("click_element", ["id": 1]))]
    let op = Operator(conversation: live, hands: hands, eyes: FakeEyes(), seconds: 5)
    await #expect(throws: Failure.self) { _ = try await op.run(.text("测试")) }
    #expect(hands.actions.isEmpty)
}

@Test @MainActor func providerDetailsCannotReachUIOrHistory() async throws {
    let marker = "private-response-example"
    var validator = EventValidator()
    do {
        _ = try validator.validate([.failed(code: marker, message: "Bearer " + marker)])
        Issue.record("Expected provider failure")
    } catch {
        #expect(!String(describing: error).contains(marker))
        #expect(!Assistant.explain(error).contains(marker))
    }
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = RunStore(root: dir)
    let profile = Profile(service: .deepSeek)
    let assistant = Assistant(connect: { _, _ in
        throw Failure.server(ServiceIssue(code: marker, status: 401))
    }, hands: FakeHands(), eyes: FakeEyes(), consentStore: testConsent(profile), permitted: { true })
    assistant.profile = profile
    assistant.historyStore = store
    assistant.historyEnabled = { true }
    assistant.start(.text("测试"))
    try await waitFor { !assistant.busy }
    #expect(assistant.status.contains("API Key"))
    let run = try #require(await store.load().first)
    #expect(run.steps.last?.result == assistant.status)
    #expect(!String(decoding: try JSONEncoder().encode(run), as: UTF8.self).contains(marker))
}

private final class RejectedRequestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("private-reply-content".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test @MainActor func rawHTTPErrorBodyIsDiscardedBeforePresentation() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RejectedRequestProtocol.self]
    let transport = try HTTPConversation(profile: Profile(service: .deepSeek), key: "test-only", configuration: config)
    defer { transport.close() }
    do {
        try await transport.testRoundTrip()
        Issue.record("Expected a rejected request")
    } catch {
        #expect(!String(describing: error).contains("private-reply-content"))
        #expect(Assistant.explain(error) == ServiceIssue.invalidRequest.message)
    }
}

@Test @MainActor func browserSearchRunsThroughUntilFirstRiskyAction() async throws {
    let live = Live(), hands = FakeHands()
    hands.onReview = { action in
        let isPayment = action == .clickElement(id: 7)
        let label = isPayment ? "确认付款" : "地址栏和搜索栏"
        let reason = ActionReview.reason(for: action, label: label, role: isPayment ? "button" : "input",
                                         bundleID: "com.google.Chrome")
        return reason.map { sampleReview($0) }
    }
    live.queue = [
        tools(("hotkey", ["keys": ["cmd", "t"]]), ("hotkey", ["keys": ["cmd", "l"]]),
              ("type", ["text": "支付流程", "press_enter": true])),
        tools(("click_element", ["id": 7]), ("press_key", ["key": "return"]))
    ]
    let assistant = make(live, hands: hands)
    assistant.start(.text("测试浏览器搜索"))
    try await waitFor { assistant.awaitingLocalApproval }
    let expected: [ComputerAction] = [.key(try KeyCombo("cmd+t")), .key(try KeyCombo("cmd+l")), .type("支付流程", enter: true)]
    #expect(hands.actions == expected)
    assistant.resolveLocalApproval(false)
    try await waitFor { !assistant.busy }
    #expect(hands.actions == expected)
}

@Test @MainActor func supplementInvalidatesUnstartedBatchAndFinish() async throws {
    let live = Live()
    live.queue = [tools(("click", ["coordinate": [50, 50]]), ("finish_task", ["message": "stale"])),
                  tools(("finish_task", ["message": "replanned"]))]
    let hands = FakeHands()
    let op = Operator(conversation: live, hands: hands, eyes: FakeEyes(), seconds: 30, deferWait: .zero)
    op.say(Data(repeating: 7, count: 3200))
    let outcome = try await op.run(.text("query"))
    #expect(hands.actions.isEmpty)
    #expect(outcome == .finished(message: "replanned", card: nil))
    #expect(live.outputs.count == 2)
}

@Test @MainActor func typedUpdateSupersedesOldBatchAndUsesUserRoleAcrossServices() async throws {
    for profile in [Profile(service: .openAIResponses), Profile(service: .gemini), Profile(service: .openAI),
                    Profile(service: .qwen), Profile(service: .deepSeek),
                    Profile(service: .openAICompatible, model: "test", baseURL: "https://example.com/v1")] {
        let live = Live(profile: profile), hands = FakeHands(), eyes = FakeEyes()
        live.delay = .milliseconds(40)
        live.queue = [tools(("click", ["coordinate": [1, 1]]), ("finish_task", ["message": "stale"])),
                      tools(("finish_task", ["message": "updated"]))]
        let assistant = make(live, profile: profile, hands: hands, eyes: eyes)
        assistant.start(.text("新闻"))
        try await waitFor { live.sentReads == 1 }
        assistant.beginInterjection()
        try await Task.sleep(for: .milliseconds(70))
        #expect(assistant.composing && hands.actions.isEmpty && live.sent.count == 1 && eyes.captures == 1)
        assistant.draft = "只看本周"
        assistant.sendInterjection()
        try await waitFor { !assistant.busy }
        #expect(assistant.answer == "updated" && hands.actions.isEmpty && live.sent.count == 2)
        let texts = try #require(live.sent.last).flatMap { event -> [String] in
            let gemini = ((event["clientContent"] as? Object)?["turns"] as? [Object])?.first
            let item = gemini ?? (event["item"] as? Object) ?? event
            guard item["role"] as? String == "user" else { return [] }
            let parts = (item["parts"] ?? item["content"]) as? [Object]
            return parts?.compactMap { $0["text"] as? String } ?? []
        }
        #expect(texts.filter { $0.contains("只看本周") }.count == 1, "\(profile.service)")
    }
}

@Test @MainActor func takeoverPreservesCompletedActionsAndRequiresExplicitContinuation() async throws {
    let live = Live(), hands = FakeHands(), eyes = FakeEyes()
    live.queue = [tools(("type", ["text": "done"])),
                  tools(("click", ["coordinate": [1, 1]]), ("type", ["text": "stale"])),
                  tools(("type", ["text": "remaining"])), tools(("finish_task", ["message": "complete"]))]
    let assistant = make(live, hands: hands, eyes: eyes)
    hands.onReview = { [weak assistant] action in
        if case .click = action, let assistant {
            #expect(assistant.interruption.record(.click).shouldInterrupt)
            assistant.takeOver()
        }
        return nil
    }
    assistant.start(.text("complete both steps"))
    let id = assistant.executionID
    try await waitFor { assistant.takenOver }
    assistant.beginInterjection()
    assistant.draft = "private draft"
    assistant.cancelInterjection()
    try await Task.sleep(for: .milliseconds(350))
    #expect(assistant.takenOver && assistant.busy && hands.releases >= 2)
    #expect(eyes.captures == 2 && live.sent.count == 2 && hands.actions == [.type("done", enter: false)])
    assistant.resumeTask()
    assistant.resumeTask()
    try await waitFor { !assistant.busy }
    #expect(assistant.executionID == id && assistant.answer == "complete")
    #expect(!assistant.takenOver && !assistant.canRetry)
    #expect(eyes.captures >= 4 && hands.actions == [.type("done", enter: false), .type("remaining", enter: false)])
    #expect(!String(describing: live.sent).contains("private draft"))
    #expect(String(describing: live.sent).contains("handed control back"))
}

@Test @MainActor func takeoverDuringActionKeepsReceiptAndSkipsSameBatchFinish() async throws {
    let live = Live(), hands = FakeHands(), eyes = FakeEyes()
    live.queue = [tools(("type", ["text": "draft"]), ("finish_task", ["message": "stale"])),
                  tools(("finish_task", ["message": "checked"]))]
    let assistant = make(live, hands: hands, eyes: eyes)
    hands.onPerform = { [weak assistant] _ in
        assistant?.takeOver()
        return "draft entered"
    }
    assistant.start(.text("draft and check"))
    try await waitFor { assistant.takenOver }
    try await Task.sleep(for: .milliseconds(80))
    #expect(assistant.busy && live.sent.count == 1 && eyes.captures == 1)
    assistant.resumeTask()
    try await waitFor { !assistant.busy }
    #expect(assistant.answer == "checked" && hands.actions == [.type("draft", enter: false)])
    #expect(live.outputs.first == "draft entered" && live.outputs.last?.hasPrefix("Skipped") == true)
}

@Test @MainActor func pausedTaskCannotBeResumedAfterStopOrAuthorizationChanges() async throws {
    for reason in ["stop", "revoke", "change", "clear"] {
        let live = Live(), hands = FakeHands(), eyes = FakeEyes()
        live.delay = .milliseconds(60)
        live.queue = [tools(("type", ["text": "never"]))]
        let assistant = make(live, hands: hands, eyes: eyes)
        assistant.start(.text("test"))
        try await waitFor { live.sentReads == 1 }
        assistant.takeOver()
        switch reason {
        case "stop": assistant.interrupt()
        case "revoke": assistant.revokeConsent()
        case "change": assistant.profile = Profile(service: .gemini)
        default: assistant.clear()
        }
        assistant.resumeTask()
        try await waitFor { !assistant.busy && assistant.closing == nil }
        #expect(!assistant.takenOver && !assistant.canRetry && eyes.captures == 1)
        #expect(live.finished && hands.actions.isEmpty && live.sent.count == 1)
    }
}

@Test @MainActor func completedWriteDisablesBlindRetryOnDisconnect() async throws {
    let live = Live()
    live.queue = [tools(("type", ["text": "draft"])), [.failed(code: nil)]]
    let assistant = make(live)
    assistant.start(.text("write"))
    try await waitFor { !assistant.busy }
    #expect(!assistant.canRetry)
}

@Test @MainActor func restorationIntentRejectsOverflowOrUnwritableLocation() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "record")
    let item = FlippedAXAttribute(process: ProcessIdentity(pid: 0, startSec: 1, startUsec: 0),
                                  attribute: .enhancedUserInterface)
    #expect(ManualAccessibilityController.persist([item], to: file))
    #expect(!ManualAccessibilityController.persist([item], to: file.appending(path: "child")))
    #expect(!ManualAccessibilityController.persist(Array(repeating: item, count: 65), to: file))
    #expect(ManualAccessibilityLedger.decodeFlipped(try Data(contentsOf: file)) == [item])
}

@Test @MainActor func journalBoundToTaskOmitsGoalAndArguments() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let logs = ActionLogs(root: dir)
    let op = Operator(conversation: Live(), hands: FakeHands(), eyes: FakeEyes(), seconds: 15)
    let path = try logs.prepare(task: op.taskID, run: op.runID)
    let run = try EmbeddedRun(task: op.taskID, run: op.runID, goal: "private-goal", binding: "v1", seconds: 15, journal: path)
    try run.fact(["kind": "start"])
    let call: Object = ["id": "a", "name": "type", "arguments": ["text": "private-payload"]]
    try run.fact(["kind": "tools", "calls": [call]])
    try run.fact(["kind": "reviewed", "required": false])
    let attempt = try run.startAttempt()
    #expect(throws: EmbeddedRun.Invalid.self) { try run.startAttempt() }
    #expect(try EmbeddedRun.inspect(task: op.taskID, journal: path).unsafe)
    #expect(throws: EmbeddedRun.Invalid.self) { try EmbeddedRun.inspect(task: UUID(), journal: path) }
    try run.fact(["kind": "result", "status": "performed", "message": "private-receipt"], attempt: attempt)
    #expect(try logs.latest().contains("已派发"))
    #expect(try Data(contentsOf: path).range(of: Data("private-".utf8)) == nil)
    try logs.erase()
    #expect(throws: EmbeddedRun.Invalid.self) { try EmbeddedRun.inspect(task: op.taskID, journal: path) }
}

@Test @MainActor func companionRaceAndLocalApprovalRedaction() async throws {
    let live = Live(), hands = FakeHands()
    hands.onReview = { _ in sampleReview("private-target") }
    live.queue = [tools(("ask_user", ["question": "project?"])), tools(("click_element", ["id": 4]))]
    let model = make(live, hands: hands)
    let remote = Companion(model: model)
    func command(_ id: String, _ text: String) throws -> Companion.Command {
        let view = remote.view()
        return Companion.Command(session: try #require(view["session"] as? String), id: id, action: "submit",
                                 value: text, version: 1, cursor: try #require(view["cursor"] as? Int),
                                 task: try #require(view["task"] as? String), run: view["run"] as? String, questionID: view["questionID"] as? String)
    }
    let start = try command("a", "query")
    #expect(remote.apply(start))
    try await waitFor { !model.prompt.isEmpty }
    let reply = try command("b", "stale")
    model.answerPrompt("mac")
    #expect(!remote.apply(reply))
    try await waitFor { model.awaitingLocalApproval }
    let view = try JSONSerialization.data(withJSONObject: remote.view())
    #expect(!String(decoding: view, as: UTF8.self).contains("private-target"))
    let forbidden = try command("c", "yes")
    #expect(!remote.apply(forbidden))
    remote.revoke()
    #expect(!remote.apply(start))
    #expect(remote.view()["task"] == nil)
    model.resolveLocalApproval(false)
    #expect(hands.actions.isEmpty)
}

@Test @MainActor func configurationGenerationAndCredentialIsolation() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = ConfigurationStore(file: folder.appending(path: "configuration.sqlite"))
    var a = Profile(service: .qwen)
    a.credentialID = UUID()
    var b = a
    b.credentialID = UUID()
    let first = try Vault.account(a)
    let second = try Vault.account(b)
    #expect(first != second)
    let one = try store.activate(a, credential: first, base: 0)
    #expect(try one.current?.profile == a)
    #expect(throws: EmbeddedRun.Invalid.self) { try store.activate(b, credential: second, base: 0) }
    let two = try store.activate(b, credential: second, base: 1)
    let old = try #require(two.previous)
    #expect(try old.profile == a)
    let three = try store.rollback(old, base: two.generation)
    #expect(three.generation == 3)
    #expect(try store.view().current?.profile == a)
    try store.disable(credential: second)
    #expect(try store.view().previous?.id != two.current?.id)
    try store.disable(credential: first)
    #expect(try store.view().disabled)
    b.workspace = "new"
    #expect(b.credentialID == nil)
}

@Test @MainActor func finishCannotProveReviewedActionSucceeded() async throws {
    let live = Live(), hands = FakeHands()
    live.queue = [tools(("click", ["coordinate": [50, 50]])), tools(("finish_task", ["message": "sent"]))]
    hands.onReview = { _ in sampleReview("发送") }
    let op = Operator(conversation: live, hands: hands, eyes: FakeEyes(), seconds: 20)
    var approvals = 0
    op.confirm = { _ in approvals += 1; return approvals == 1 }
    await #expect(throws: Failure.self) { _ = try await op.run(.text("synthetic")) }
    #expect(approvals == 2)
    #expect(hands.actions.count == 1)
    #expect(op.unsafeToRepeat)
}

@Test @MainActor func recoverFirstQuestionRequiresLiveBindingAndNewAnswer() async throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ActionLogs(root: directory)
    let live = Live()
    let binding = try Operator.binding(live.wire.profile)
    let task = UUID(), id = UUID()
    let path = try store.prepare(task: task, run: id)
    do {
        let r = try EmbeddedRun(task: task, run: id, goal: "synthetic", binding: binding,
                                seconds: 60, journal: path, recoverable: true)
        try r.fact(["kind": "start"])
        let call: Object = ["id": "q", "name": "ask_user", "arguments": ["question": "Which file?"]]
        try r.fact(["kind": "tools", "calls": [call]])
        #expect(r.phase == "asking")
    }
    #expect(throws: Failure.self) { try store.resume(binding: "changed") }
    #expect(throws: Failure.self) { try store.resume(binding: binding, now: Date().addingTimeInterval(86410)) }
    let (same, original, restored) = try store.resume(binding: binding)
    #expect(same == task && original == id && restored.revision == 2)
    let hands = FakeHands()
    let op = Operator(conversation: live, hands: hands, eyes: FakeEyes(), seconds: 60)
    op.taskID = same
    op.recovery = (original, restored)
    op.ask = { question in
        #expect(question == "Which file?")
        #expect(live.sent.isEmpty)
        return "README"
    }
    live.queue = [tools(("finish_task", ["message": "ok"]))]
    let result = try await op.run(.text("synthetic"))
    #expect(result == .finished(message: "ok", card: nil))
    #expect(restored.phase == "terminal" && hands.actions.isEmpty)
    #expect(throws: Failure.self) { try store.resume(binding: binding) }
}

@Test @MainActor func recoveryRejectsPendingVoiceAndRevocation() throws {
    for revoked in [false, true] {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ActionLogs(root: directory)
        let task = UUID(), run = UUID()
        let file = try store.prepare(task: task, run: run)
        let r = try EmbeddedRun(task: task, run: run, goal: "test", binding: "v", seconds: 45, journal: file, recoverable: true)
        try r.fact(["kind": "start"])
        let call: Object = ["id": "q", "name": "ask_user", "arguments": ["question": "Which?"]]
        try r.fact(["kind": "tools", "calls": [call]])
        if revoked { try r.revoke() } else { try r.block(UUID()) }
        #expect(throws: Failure.self) { try store.resume(binding: "v") }
    }
}

@Test @MainActor func reconnectedSessionsRejectChangedProviderIds() async throws {
    for service in [Service.qwen, .deepSeek] {
        let profile = Profile(service: service)
        let old = Live(profile: profile), new = Live(profile: profile)
        let hands = FakeHands()
        old.queue = [tools(("type", ["text": "once"])) + [.text("late"), .end],
                     tools(("type", ["text": "old session"]))]
        hands.onPerform = { _ in old.failRead = 2; return "original receipt" }
        new.queue = [tools(("type", ["text": "once"]))]
        let op = Operator(conversation: old, hands: hands, eyes: FakeEyes(), seconds: 10)
        op.reconnect = { new }
        do {
            _ = try await op.run(.text("synthetic"))
            Issue.record("duplicate was not detected")
        } catch Failure.stalled(let reason) {
            #expect(reason.contains("重复操作"))
        }
        #expect(old.finished && old.sentReads == 2)
        #expect(new.sentReads == 1 && new.sent.count == 1)
        #expect(hands.actions == [.type("once", enter: false)])
        #expect(op.unsafeToRepeat)
    }
}

@Test @MainActor func reconnectRequiresContextAndSingleTurnDeadline() async throws {
    let old = Live(), new = Live()
    old.failRead = 1
    let op = Operator(conversation: old, hands: FakeHands(), eyes: FakeEyes(), seconds: 10)
    op.reconnect = { new }
    await #expect(throws: Failure.self) { try await op.run(.text("synthetic")) }
    #expect(new.sentReads == 0)
    let stream = Live()
    stream.delay = .milliseconds(60)
    stream.queue = Array(repeating: [.text("slow")], count: 12)
    let slow = Operator(conversation: stream, hands: FakeHands(), eyes: FakeEyes(), seconds: 10, turnTimeout: .milliseconds(145))
    await #expect(throws: Failure.self) { try await slow.run(.text("synthetic")) }
    #expect(stream.sentReads < 5)
}

@Test @MainActor func retryBudgetAndBackoffCancellation() async throws {
    for cancel in [true, false] {
        let live = Live(profile: Profile(service: .deepSeek))
        live.errors = [1: .retryable(503), 2: .retryable(429)]
        let op = Operator(conversation: live, hands: FakeHands(), eyes: FakeEyes(), seconds: 12)
        let task = Task { try await op.run(.text("synthetic")) }
        try await waitFor { live.sentReads == 1 }
        if cancel { task.cancel() }
        _ = try? await task.value
        #expect(live.sentReads == (cancel ? 1 : 2))
    }
}

@Test @MainActor func segmentedTakeoverReleasesKeysAndPreservesEvidence() async throws {
    for lost in [false, true] {
        let posting = TextPosting(String(repeating: "a", count: 40), enter: true)
        var sends = 0, keys = 0, returns = 0
        do {
            try await posting.perform(validate: {
                if sends == 2 { throw Failure.interrupted }
            }, send: { segment in
                keys += 1
                defer { keys -= 1 }
                if segment == .enter { returns += 1 }
                sends += 1
                if lost && sends == 2 { throw Failure.interrupted }
                return true
            })
            Issue.record("Should stop before Return")
        } catch Failure.interrupted {}
        #expect(returns == 0 && keys == 0)
        #expect(posting.impact == ["known": lost ? 1 : 2, "uncertain": lost ? 1 : 0, "remaining": 1])
        await #expect(throws: Failure.self) { try await posting.perform(validate: {}, send: { _ in sends += 1; return true }) }
        #expect(sends == 2)
    }
}

@Test @MainActor func deletionAfterRenameDoesNotRestoreOldJournal() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let logs = ActionLogs(root: root.appending(path: "Log"))
    let file = try logs.prepare(task: UUID(), run: UUID())
    try Data("retired".utf8).write(to: file)
    let pending = root.appending(path: ".Log-deleting")
    try FileManager.default.moveItem(at: logs.root, to: pending)
    _ = try ActionLogs(root: logs.root).prepare(task: UUID(), run: UUID())
    #expect(!FileManager.default.fileExists(atPath: pending.path))
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func recoveryRequiresProcessIncarnationOwnershipAndReadback() {
    let pid = ProcessIdentity(pid: 7, startSec: 10, startUsec: 0)
    let reused = ProcessIdentity(pid: 7, startSec: 11, startUsec: 0)
    let row = FlippedAXAttribute(process: pid, attribute: .manualAccessibility)
    var writes = 0
    var enabled: Bool? = true
    func pending(_ current: ProcessIdentity, owned: Bool, success: Bool = false) -> Bool {
        ManualAccessibilityController.needsRecovery(row, current: current, owned: owned, read: { enabled }, restore: {
            writes += 1
            if success { enabled = false }
        })
    }
    #expect(!pending(reused, owned: true))
    #expect(pending(pid, owned: false))
    enabled = nil
    #expect(pending(pid, owned: true))
    #expect(writes == 0)
    enabled = true
    #expect(pending(pid, owned: true))
    #expect(!pending(pid, owned: true, success: true))
    #expect(!pending(pid, owned: true, success: true))
    #expect(writes == 2)
}

@Test func failedKeychainCandidateSurvivesCleanupInterruptionWithoutReuse() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(path: "settings.sqlite")
    let settings = ConfigurationStore(file: file)
    var a = Profile(service: .qwen)
    a.credentialID = UUID()
    let old = try Vault.account(a)
    _ = try settings.activate(a, credential: old, base: 0)
    var b = a
    b.credentialID = UUID()
    let candidate = try Vault.account(b)
    var keychain = Set([old])
    try settings.stage(candidate)
    keychain.insert(candidate)
    #expect(throws: EmbeddedRun.Invalid.self) { try settings.activate(b, credential: candidate, base: 0) }
    let reopened = ConfigurationStore(file: file)
    #expect(try reopened.view().current?.profile == a)
    #expect(throws: Failure.self) { try reopened.collect { _ in throw Failure.key } }
    #expect(throws: EmbeddedRun.Invalid.self) { try reopened.activate(b, credential: candidate, base: 1) }
    try ConfigurationStore(file: file).collect { keychain.remove($0) }
    #expect(keychain == [old])
    #expect(try reopened.view().staged.isEmpty)
    try reopened.disable(credential: old)
    #expect(try reopened.view().disabled)
    #expect(throws: EmbeddedRun.Invalid.self) { try reopened.activate(a, credential: old, base: 1) }
}

@Test @MainActor func escapeTargetsDesktopWhileAnotherCardIsWaiting() async throws {
    let live = Live(), hands = FakeHands()
    live.delay = .seconds(5)
    let desktop = make(live, hands: hands)
    desktop.start(.text("synthetic"))
    try await waitFor { live.sentReads == 1 }
    let board = ReviewBoard { _, _, _ in try await Task.sleep(for: .milliseconds(60)); return [] }
    let archive = ReviewArchive(repositories: ["one"], since: 0, through: 100, records: ["one": []])
    let query = try board.open(archive)
    try board.answer(query, reviewer: "user")
    let waiting = try board.open(archive)
    let monitor = InputMonitor(interruption: desktop.interruption, sharedPointer: desktop.sharedPointer)
    monitor.isBusy = { desktop.busy }
    monitor.isPromptOpen = { true }
    monitor.onDoubleEscape = { desktop.clear() }
    for stamp: UInt64 in [2_000_000_000, 2_210_000_000] {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        event.timestamp = stamp
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        monitor.process(event: event, type: .keyDown, allowRewrite: false)
    }
    #expect(!desktop.busy && hands.actions.isEmpty && live.finished)
    try await waitFor { board.cards.first?.complete == true }
    #expect(board.cards[0].text.contains("已覆盖全部仓库"))
    #expect(board.selected == waiting.id && board.cards.last?.questionID == waiting.questionID)
    board.close()
}

@Test @MainActor func migrationRequiresExplicitAdoptionAndSeparatesOldSettings() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let suite = "test-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }
    let file = directory.appending(path: "new.sqlite")
    let store = ConfigurationStore(file: file)
    #expect(try Assistant.Source.read(defaults, store: store).legacyMinutes == nil)
    defaults.set(false, forKey: "duplix.history")
    defaults.set(Data("damaged".utf8), forKey: "duplix.profile")
    #expect(throws: (any Error).self) { try Assistant.Source.read(defaults, store: store) }
    let old = Profile(service: .qwen)
    let encoded = try JSONEncoder().encode(old)
    defaults.set(encoded, forKey: "duplix.profile")
    defaults.set(20, forKey: "duplix.minutes")
    defaults.set(old.recipient, forKey: "duplix.approvedRecipient.v2")
    let source = try Assistant.Source.read(defaults, store: store)
    #expect(source.profile == old && source.legacyMinutes == 20)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    var current = old
    current.credentialID = UUID()
    let account = try Vault.account(current)
    try store.stage(account)
    #expect(try ConfigurationStore(file: file).view().generation == 0)
    #expect(throws: EmbeddedRun.Invalid.self) { try store.activate(current, credential: account, base: 0, importedMinutes: 99) }
    #expect(try store.view().generation == 0)
    let request = UUID()
    let reference = try Vault.account(old)
    let active = try store.activate(current, credential: account, base: 0, importedMinutes: source.legacyMinutes,
                                    legacyReference: reference, requestID: request)
    #expect(active.import_receipt?.source == "0.4.0")
    #expect(active.import_receipt?.activation == request.uuidString)
    #expect(active.import_receipt?.legacy_reference == reference && reference != account)
    #expect(try store.activate(current, credential: account, base: 0, importedMinutes: 20,
                               legacyReference: reference, requestID: request).generation == 1)
    #expect(throws: EmbeddedRun.Invalid.self) {
        try store.activate(current, credential: account, base: 0, importedMinutes: 20,
                           legacyReference: "other", requestID: request)
    }
    #expect(active.imported_minutes == 20 && active.generation == 1 && active.staged.isEmpty)
    #expect(defaults.data(forKey: "duplix.profile") == encoded)
    #expect(defaults.object(forKey: Assistant.consentKey) == nil && !defaults.bool(forKey: "duplix.history"))
    defaults.set(Data("modified by old copy".utf8), forKey: "duplix.profile")
    let reopened = try Assistant.Source.read(defaults, store: ConfigurationStore(file: file))
    #expect(reopened.profile == current && reopened.legacyMinutes == nil)
    #expect(reopened.importedMinutes == 20 && reopened.generation == active.generation)
    #expect(try store.view().generation == 1)
}

@Test @MainActor func repeatedHostIdentityRejectedWhileActive() throws {
    let task = UUID()
    let first = try EmbeddedRun(task: task, run: UUID(), goal: "test", binding: "v", seconds: 15)
    #expect(throws: EmbeddedRun.Invalid.self) {
        try EmbeddedRun(task: task, run: UUID(), goal: "other", binding: "v", seconds: 15)
    }
    try first.fact(["kind": "start"])
    try first.fact(["kind": "cancel"])
    try first.fact(["kind": "cleaned"])
    #expect(first.phase == "terminal")
}

@Test @MainActor func queryAndVirtualDesktopAgreeOnReviewIdentities() async throws {
    let source = ReviewArchive(repositories: ["a", "b"], since: 1, through: 5, records: [
        "a": [.init(number: 11, reviewer: "me", requestedAt: 2, title: "Docs")],
        "b": [.init(number: 20, reviewer: "me", requestedAt: 5, title: "Build"),
              .init(number: 21, reviewer: "other", requestedAt: 3, title: "Other")]
    ])
    let board = ReviewBoard()
    let card = try board.open(source)
    try board.answer(card, reviewer: "me")
    try await waitFor { board.cards[0].complete }
    let virtual = Live(), hands = FakeHands(), eyes = FakeEyes()
    let expected = ["a#11 · Docs", "b#20 · Build"]
    virtual.queue = [tools(("inspect_ui", [:])), tools(("finish_task", ["message": "me · 2", "items": expected]))]
    let outcome = try await Operator(conversation: virtual, hands: hands, eyes: eyes, seconds: 60).run(.text("me · a,b · 1...5"))
    guard case .finished(_, let result) = outcome else { Issue.record("no desktop result"); return }
    #expect(board.cards[0].lines == result?.items)
    #expect(eyes.captures > 0 && hands.actions.isEmpty)
}

@Test @MainActor func abandoningOneRecordingDoesNotAuthorizeALateMicrophoneCallback() async throws {
    let live = Live(), hands = FakeHands()
    live.delay = .milliseconds(100)
    live.queue = [tools(("type", ["text": "draft"])), tools(("finish_task", ["message": "done"]))]
    let assistant = make(live, hands: hands)
    var grants = [CheckedContinuation<Bool, Never>]()
    assistant.requestMicrophone = { await withCheckedContinuation { grants.append($0) } }
    assistant.start(.text("query"))
    try await waitFor { live.sentReads == 1 }
    assistant.beginVoice()
    try await waitFor { grants.count == 1 }
    try await Task.sleep(for: .milliseconds(150))
    #expect(hands.actions.isEmpty)
    assistant.abandonSupplement()
    assistant.beginVoice()
    try await waitFor { grants.count == 2 }
    grants[0].resume(returning: false)
    try await Task.sleep(for: .milliseconds(50))
    #expect(assistant.busy && assistant.requesting && hands.actions.isEmpty)
    assistant.abandonSupplement()
    grants[1].resume(returning: false)
    try await waitFor { !assistant.busy }
    #expect(hands.actions.count == 1)
    #expect(!assistant.requesting && !assistant.recording)
}

@Test @MainActor func reusedControlThreeRequiresNewTableObservationAndReview() {
    let process = ProcessIdentity(pid: 1, startSec: 100, startUsec: 2)
    let reused = ProcessIdentity(pid: 1, startSec: 101, startUsec: 2)
    let frame = Shot(jpeg: Data([1]), frame: .zero)
    let a = frame.withTable(UUID())
    let b = frame.withTable(UUID())
    let table = AccessibilityContext.ControlTable(generation: b.tableID!, observed: frame.capturedAt, owner: process)
    let rows = [3: "new target"]
    var effects = [String]()
    func click(_ shot: Shot, _ front: ProcessIdentity, approved: String) {
        guard table.matches(shot, foreground: front), let target = rows[3], target == approved else { return }
        effects.append(target)
    }
    click(a, process, approved: "new target")
    click(b, process, approved: "old target")
    click(b, reused, approved: "new target")
    click(frame, process, approved: "new target")
    #expect(effects.isEmpty)
    click(b, process, approved: "new target")
    #expect(effects == ["new target"])
}

@MainActor private final class CapturedVoice: AudioCapture {
    var ended = false
    var started = false
    var empty = false
    func start(rate: Double, automatic: Bool) throws { started = true }
    func stop() -> Data? {
        defer { started = false }
        return started && !empty ? Data(repeating: 1, count: 6400) : nil
    }
}

@Test @MainActor func recordingAndInterpretationKeepTheOldBatchStopped() async throws {
    for stage in ["empty", "timeout", "ended", "upload", "interpret"] {
        let audio = CapturedVoice(), live = Live(), hands = FakeHands()
        let profile = Profile(service: .qwen)
        live.delay = .milliseconds(85)
        live.queue = [tools(("type", ["text":"send"])),tools(("finish_task", ["message":"replanned"]))]
        let assistant = Assistant(connect: { _, _ in live }, hands: hands, eyes: FakeEyes(),
                                  consentStore: testConsent(profile), loadSettings: false, microphone: audio,
                                  recordingLimit: stage == "timeout" ? .milliseconds(150) : .seconds(5), permitted: { true })
        assistant.profile = profile
        assistant.historyEnabled = { false }
        assistant.requestMicrophone = { true }
        assistant.start(.text("synthetic"))
        try await waitFor { live.sentReads == 1 }
        assistant.beginVoice()
        try await waitFor { assistant.recording }
        let id = assistant.executionID
        let board = ReviewBoard()
        let card = try board.open(ReviewArchive(repositories: ["u"], since: 0, through: 1, records: [:]))
        try await Task.sleep(for: .milliseconds(110))
        #expect(hands.actions.isEmpty && board.selected == card.id)
        switch stage {
        case "timeout": break
        case "empty": audio.empty = true; assistant.endVoice()
        case "ended": assistant.interrupt(); assistant.endVoice()
        case "upload":
            live.onSend = { if $0 > 1 { try await Task.sleep(for: .seconds(2)) } }
            assistant.endVoice()
            try await waitFor { live.sent.count >= 2 }
            assistant.interrupt()
        default:
            assistant.endVoice()
            assistant.endVoice()
            try await waitFor { live.sentReads == 2 }
            #expect(hands.actions.isEmpty)
        }
        try await waitFor { !assistant.busy && assistant.closing == nil }
        #expect(assistant.executionID == id && hands.actions.isEmpty && !audio.started)
        if stage == "interpret" { #expect(assistant.answer == "replanned") }
        else { #expect(assistant.answer.isEmpty) }
        board.close()
    }
}
