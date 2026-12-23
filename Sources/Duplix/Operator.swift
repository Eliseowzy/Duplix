import Foundation
import DuplixCore

struct ResultCard: Equatable {
    let title: String?
    let items: [String]
}

enum Outcome: Equatable {
    case answer(String)
    case finished(message: String, card: ResultCard?)
}

enum Input {
    case text(String)
    case audio(Data)
}

/// Native work adapter. All decisions and ordered work originate in the embedded runtime.
@MainActor final class Operator {
    static let maxSteps = TaskBudget.maxSteps
    static let maxConsecutiveDefers = TaskBudget.maxDefers

    private let conversation: Conversation
    private let hands: Hands
    private let eyes: Eyes
    private let seconds: Int
    private let setupTimeout: Duration
    private let turnTimeout: Duration
    private let interruption: InputInterruption
    private let deferWait: Duration
    private var watcher: Task<Void, Never>?
    private var lastShot: Shot?
    var history: RunRecorder?
    private var speech: Data?
    /// Returns the user's reply, or nil if they stopped the task.
    var ask: (String) async -> String? = { _ in nil }
    // Headless clients have no trusted UI and must fail closed.
    var confirm: (String) async -> Bool = { _ in false }
    var progress: (Int, String) -> Void = { _, _ in }

    init(conversation: Conversation, hands: Hands, eyes: Eyes, seconds: Int,
         interruption: InputInterruption = InputInterruption(),
         deferWait: Duration = .milliseconds(250),
         setupTimeout: Duration = .seconds(15),
         turnTimeout: Duration? = nil) {
        self.conversation = conversation
        self.hands = hands
        self.eyes = eyes
        self.seconds = seconds
        self.setupTimeout = setupTimeout
        self.turnTimeout = turnTimeout ?? (conversation.wire.profile.service.isRealtime ? .seconds(45) : .seconds(90))
        self.interruption = interruption
        self.deferWait = deferWait
    }

    /// Speech from the user while the task runs. It joins the next turn so no response is cut off.
    func say(_ audio: Data) {
        history?.add("补充语音")
        speech = (speech ?? Data()) + audio
        if let id = recordingID {
            do { try runtime?.release(id); recordingID = nil } catch { inputFailed = true }
        }
    }

    private func takeSpeech() -> Data? {
        defer { speech = nil }
        return speech
    }

    /// Streams changed frames while the model is thinking. The server queues at most 8 pending inputs per turn.
    private func watch() {
        watcher?.cancel()
        guard conversation.wire.profile.service.isRealtime else { return }
        watcher = Task { [weak self] in
            for _ in 0..<2 {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled,
                      let shot = try? await self.eyes.capture(includeAccessibility: false),
                      !Task.isCancelled else { continue }
                if let last = self.lastShot {
                    if shot.visuallyUnchanged(from: last) || (shot.fingerprint.isEmpty && shot.jpeg == last.jpeg) { continue }
                }
                self.lastShot = shot
                do {
                    try await self.conversation.send(self.conversation.wire.frame(shot.jpeg))
                    if !Task.isCancelled { self.history?.capture(shot.jpeg, extra: true) }
                } catch { continue }
            }
        }
    }

    private func pause() {
        watcher?.cancel()
        watcher = nil
    }

    private func capture() async throws -> Shot {
        try check()
        let shot = try await eyes.capture()
        try check()
        lastShot = shot
        return shot
    }

    private func begin(_ input: Input) async throws -> Shot {
        let left = try remaining()
        let error: Failure = left < setupTimeout ? .limit : .timeout("连接超时，请检查网络、代理或 API Key 设置。")
        try await conversation.awaiting(min(left, setupTimeout), onTimeout: error) {
            try await conversation.setup(Self.instructions, tools: Self.tools)
        }
        let shot = try await capture()
        let wire = conversation.wire
        switch input {
        case .text(let goal):
            try await conversation.send(wire.turn(text: goal + "\n\n" + eyes.context(), frame: shot.jpeg))
        case .audio(let audio):
            guard wire.profile.service.isRealtime else {
                throw Failure.unsupportedVoice
            }
            try await conversation.send(wire.turn(text: eyes.context(), audio: audio, frame: shot.jpeg))
        }
        history?.capture(shot.jpeg)
        watch()
        progress(0, "思考中…")
        return shot
    }

    private var runtime: EmbeddedRun?
    private var calls = [Call]()
    private var results = [(Call, String)]()
    private var output = ""
    private var buffered = [Event]()
    private var approval: ActionReview?
    private var recordingID: UUID?
    private var inputFailed = false
    private var activeScope = false
    private var cleaned = false
    var taskID = UUID()
    var journal: URL?
    let runID = UUID()
    var unsafeToRepeat: Bool { runtime?.unsafeToRepeat ?? false }

    func beginSupplement() {
        guard recordingID == nil else { return }
        let id = UUID()
        recordingID = id
        do { try runtime?.block(id) } catch { inputFailed = true }
    }

    private func remaining() throws -> Duration {
        try Task.checkCancellation()
        guard let runtime, runtime.remaining > .zero else { throw Failure.limit }
        return runtime.remaining
    }

    private func check() throws { _ = try remaining() }

    private func endScope() {
        if activeScope { interruption.endAction(); activeScope = false }
    }

    private func cleanup() {
        guard !cleaned else { return }
        cleaned = true
        pause()
        endScope()
        eyes.cleanup()
        if let runtime, runtime.phase != "terminal", runtime.phase != "cleaning" {
            _ = try? runtime.fact(["kind": "cancel"])
        }
    }

    func run(_ input: Input) async throws -> Outcome {
        guard runtime == nil, seconds > 0 else { throw Failure.limit }
        let lease = hands is Desktop ? try DesktopLease() : nil
        defer { withExtendedLifetime(lease) {} }
        let goal: String
        switch input {
        case .text(let text): goal = text
        case .audio: goal = "voice-" + runID.uuidString
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let binding = try encoder.encode(conversation.wire.profile).base64EncodedString()
        let run = try EmbeddedRun(task: taskID, run: runID, goal: goal, binding: binding, seconds: seconds, journal: journal)
        runtime = run
        defer {
            cleanup()
            if run.phase == "cleaning" { _ = try? run.fact(["kind": "cleaned"]) }
        }
        var work = try run.fact(["kind": "start"])
        var shot = try await begin(input)
        while !work.isEmpty {
            let item = work.removeFirst()
            switch item.kind {
            case "model":
                if item.retry == true {
                    guard try remaining() > .seconds(1) else { throw Failure.limit }
                    try await Task.sleep(for: .seconds(1))
                }
                work += try await receive(run)
            case "refresh":
                if !output.isEmpty {
                    history?.add("模型回复", output)
                    progress(run.steps, output)
                }
                output = ""
                shot = try await capture()
                let text = item.nudge == true ? "Continue the task based on the current screen, or call finish_task when done.\n" + eyes.context() : nil
                try await conversation.send(conversation.wire.turn(text: text, audio: takeSpeech(), frame: shot.jpeg))
                history?.capture(shot.jpeg)
                watch()
            case "ask", "prepare", "confirm", "execute":
                work += try await handle(item, on: shot, run: run)
            case "record":
                guard let i = item.index, calls.indices.contains(i), let message = item.message else { throw Failure.protocolError }
                if item.skipped == true {
                    let title = (try? ComputerAction(calls[i])).map(Self.describe) ?? calls[i].name
                    history?.add(title + "（已跳过）", message, call: calls[i])
                } else if message.hasPrefix("Not executed: ") {
                    history?.add("无效动作", String(message.dropFirst(14)), call: calls[i])
                }
                results.append((calls[i], message))
            case "observe":
                let previous = shot
                if item.deferred == true {
                    let resume = interruption.resumeDeadline(for: .mouseButton, capturedAt: shot.capturedAt)
                    let delay = max(deferWait, resume.map { ContinuousClock.now.duration(to: $0) } ?? .zero)
                    if delay > .zero { try await Task.sleep(for: delay) }
                } else if item.settle == true { try await eyes.settle() }
                if item.inspection != true { shot = try await capture() }
                work += try run.fact(["kind": "observed", "before": observation(previous), "after": observation(shot)])
            case "reply":
                try check()
                guard let last = results.indices.last else { throw Failure.protocolError }
                if let note = item.note, !note.isEmpty {
                    results[last].1 += " (" + note + ")"
                    history?.result(results[last].1)
                }
                if item.inspection != true { results[last].1 += "\n" + eyes.context() }
                try await conversation.send(conversation.wire.results(results, frame: shot.jpeg, audio: takeSpeech()))
                if item.inspection != true { history?.capture(shot.jpeg) }
                watch()
                progress(run.steps, "思考中…")
            case "verify":
                guard let turns = item.turns, !turns.isEmpty else { throw Failure.protocolError }
                let verified = await confirm("请在目标应用核实之前的 \(turns.count) 次敏感操作已达到预期结果。确认后仅结束任务，不会再次执行。")
                try Task.checkCancellation()
                work += try run.fact(["kind": "verified", "confirmed": verified])
            case "cleanup":
                cleanup()
                work += try run.fact(["kind": "cleaned"])
            case "complete":
                try Task.checkCancellation()
                guard let outcome = item.outcome else { throw Failure.protocolError }
                switch outcome.kind {
                case "answer": return .answer(outcome.text ?? "")
                case "finished":
                    guard let i = outcome.index, calls.indices.contains(i), let message = outcome.message else { throw Failure.protocolError }
                    history?.add("完成", call: calls[i])
                    let items = outcome.items ?? []
                    return .finished(message: message, card: items.isEmpty ? nil : ResultCard(title: outcome.title, items: items))
                case "limit": throw Failure.limit
                case "failed": throw Failure.stalled(outcome.reason ?? "任务中止")
                default: throw Failure.interrupted
                }
            default: throw Failure.protocolError
            }
        }
        throw Failure.protocolError
    }

    private func observation(_ shot: Shot) -> Object {
        var value: Object = ["fingerprint": Data(shot.fingerprint).base64EncodedString()]
        if let ui = shot.uiState { value["ui"] = ui }
        return value
    }

    private func receive(_ run: EmbeddedRun) async throws -> [EmbeddedRun.Work] {
        while true {
            let left = try remaining()
            let error: Failure = left < turnTimeout ? .limit : .timeout("模型响应超时，已停止。")
            if buffered.isEmpty {
                do {
                    buffered = try await conversation.awaiting(min(left, turnTimeout), onTimeout: error) {
                        try await conversation.next()
                    }
                } catch Failure.retryable(let status) {
                    do { return try run.fact(["kind": "retry_model", "status": status]) }
                    catch { throw Failure.server(ServiceIssue(code: nil, status: status)) }
                }
            }
            try check()
            guard !buffered.isEmpty else { continue }
            switch buffered.removeFirst() {
            case .failed(let code, _): throw Failure.server(ServiceIssue(code: code))
            case .interrupted: throw Failure.interrupted
            case .text(let part), .transcript(let part): output += part
            case .tools(let batch):
                pause()
                if !output.isEmpty { history?.add("模型回复", output) }
                output = ""
                if inputFailed { throw Failure.interrupted }
                while recordingID != nil {
                    try check()
                    try await Task.sleep(for: .milliseconds(25))
                }
                calls = batch
                results = []
                let proposals: [Object] = batch.map { ["id": $0.id, "name": $0.name, "arguments": $0.arguments] }
                return try run.fact(["kind": "tools", "calls": proposals, "superseded": speech != nil])
            case .end:
                pause()
                while recordingID != nil {
                    try check()
                    try await Task.sleep(for: .milliseconds(25))
                }
                return try run.fact(["kind": "end", "output": output, "speech": speech != nil])
            default: break
            }
        }
    }

    private func handle(_ item: EmbeddedRun.Work, on shot: Shot, run: EmbeddedRun) async throws -> [EmbeddedRun.Work] {
        guard let index = item.index, calls.indices.contains(index) else { throw Failure.protocolError }
        let call = calls[index]
        let action = try ComputerAction(call)
        var status = "performed"
        var receipt: ActionReceipt
        var attempt: Int?
        do {
            if item.kind == "prepare" || item.kind == "ask" {
                try check()
                history?.add(Self.describe(action), call: call)
                switch interruption.beginAction(action.scope, capturedAt: shot.capturedAt) {
                case .interrupted: hands.releaseAll(); throw Failure.interrupted
                case .deferFreshFrame(let reason): throw DeferredAction(reason: reason)
                case .allow: activeScope = true
                }
                if let question = item.question {
                    progress(run.steps + 1, question)
                    guard let answer = await ask(question) else { throw Failure.interrupted }
                    receipt = ActionReceipt("User replied: " + answer)
                } else {
                    guard item.action == action else { throw Failure.protocolError }
                    approval = nil
                    if case .inspectUI = action {} else { approval = try await hands.review(action, on: shot) }
                    try check()
                    if inputFailed || recordingID != nil || speech != nil {
                        throw DeferredAction(reason: "User input pending. Reconsider the batch.")
                    }
                    return try run.fact(["kind": "reviewed", "required": approval != nil])
                }
            } else if item.kind == "confirm" {
                guard let approval else { throw Failure.protocolError }
                let accepted = await confirm(approval.message)
                try Task.checkCancellation()
                if accepted {
                    guard try await hands.review(action, on: shot) == approval else {
                        throw DeferredAction(reason: "The target changed during confirmation. Check the new screen.")
                    }
                    if inputFailed || recordingID != nil || speech != nil { throw DeferredAction(reason: "User input pending.") }
                }
                return try run.fact(["kind": "decision", "approved": accepted])
            } else {
                guard item.action == action, item.reviewed == (approval != nil) else { throw Failure.protocolError }
                try check()
                guard !inputFailed, recordingID == nil, speech == nil else { throw Failure.interrupted }
                if hands is Desktop { try DesktopLease.checkPeers() }
                attempt = try run.startAttempt()
                progress(run.steps + 1, Self.describe(action))
                if approval != nil { status = "reviewed" }
                if case .inspectUI(let query) = action {
                    receipt = ActionReceipt(await eyes.inspect(query: query, on: shot))
                } else {
                    receipt = try await hands.perform(action, on: shot, approval: approval)
                }
            }
        } catch let failure where attempt != nil && (hands as? Desktop)?.postedInput == true {
            // A refusal or takeover after posting input cannot prove non-execution.
            _ = try? run.fact(["kind": "result", "status": status, "message": "partial input",
                               "impact": ["known": 0, "uncertain": 1, "remaining": 0]], attempt: attempt)
            throw failure
        } catch let deferred as DeferredAction {
            status = "deferred"
            receipt = ActionReceipt("Skipped: " + deferred.reason)
            progress(run.steps, "画面已变化，重新确认…")
        } catch let refusal as Refusal {
            status = status == "reviewed" ? "reviewedRefusal" : "refused"
            receipt = ActionReceipt("Refused: " + refusal.reason)
        }
        endScope()
        history?.result(receipt.message, point: receipt.point)
        return try run.fact(["kind": "result", "status": status, "message": receipt.message], attempt: attempt)
    }
}
