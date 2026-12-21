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

/// Runs one conversation and owns observation cleanup. A question or deferred
/// action ends the batch so the model sees fresh context before continuing.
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
    func say(_ audio: Data) { history?.add("补充语音"); speech = (speech ?? Data()) + audio }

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

    private var deadline = ContinuousClock.now
    private var budget = TaskBudget()
    private var steps: Int { budget.steps }
    private var stallGuard = StallGuard()

    private func remaining() throws -> Duration {
        try Task.checkCancellation()
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { throw Failure.limit }
        return left
    }

    private func check() throws { _ = try remaining() }

    private func countStep(invalid: Bool = false) throws {
        guard budget.charge(invalid: invalid) else { throw Failure.limit }
    }

    func run(_ input: Input) async throws -> Outcome {
        defer {
            pause()
            eyes.cleanup()
        }
        deadline = .now + .seconds(seconds)
        budget = TaskBudget()
        stallGuard.reset()
        var shot = try await begin(input)
        var narration = Narration()
        while true {
            let left = try remaining()
            let error: Failure = left < turnTimeout ? .limit : .timeout("模型响应超时，已停止。")
            let events = try await conversation.awaiting(min(left, turnTimeout), onTimeout: error) {
                try await conversation.next()
            }
            try check()
            for event in events {
                switch event {
                case .text(let part), .transcript(let part):
                    narration.output += part
                case .tools(let calls):
                    pause()
                    if !narration.output.isEmpty { history?.add("模型回复", narration.output) }
                    narration = Narration()
                    if let outcome = try await executeBatch(calls, shot: &shot) { return outcome }
                case .end:
                    pause()
                    if let outcome = try await endTurn(&narration, shot: &shot) { return outcome }
                default:
                    break
                }
            }
        }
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

    private func endTurn(_ state: inout Narration, shot: inout Shot) async throws -> Outcome? {
        let audio = takeSpeech()
        let needsNudge: Bool
        switch state.end(speech: audio != nil, steps: steps) {
        case .answer(let answer): return .answer(answer)
        case .stop: throw Failure.stalled("模型未返回后续操作，已停止。")
        case .nudge: needsNudge = true
        case .resume:
            needsNudge = false
            if !state.output.isEmpty {
                history?.add("模型回复", state.output)
                progress(steps, state.output)
            }
            state.output = ""
        }
        shot = try await capture()
        let text = needsNudge ? "Continue the task based on the current screen, or call finish_task when done.\n" + eyes.context() : nil
        try await conversation.send(conversation.wire.turn(text: text, audio: audio, frame: shot.jpeg))
        history?.capture(shot.jpeg)
        watch()
        return nil
    }

    private struct Batch {
        var policy = BatchPolicy()
        var results = [(Call, String)]()
        var actions = [ComputerAction]()
    }

    private func executeBatch(_ calls: [Call], shot: inout Shot) async throws -> Outcome? {
        var batch = Batch()
        for call in calls {
            try check()
            if let reason = batch.policy.skip {
                let title = (try? ComputerAction(call)).map(Self.describe) ?? call.name
                history?.add(title + "（已跳过）", reason, call: call)
                batch.results.append((call, reason))
                continue
            }
            let action: ComputerAction
            do {
                action = try ComputerAction(call)
            } catch let invalid as ComputerAction.Invalid {
                try countStep(invalid: true)
                history?.add("无效动作", invalid.reason, call: call)
                batch.results.append((call, "Not executed: " + invalid.reason))
                try batch.policy.record(nil, call.name == "ask_user" ? .invalidQuestion : .invalid)
                continue
            }
            history?.add(Self.describe(action), call: call)
            if let outcome = try await executeAction(action, call: call, shot: shot, batch: &batch) {
                return outcome
            }
        }
        let previous = shot
        if !batch.policy.inspectionOnly { shot = try await refreshObservation(batch, after: previous) }
        try evaluateProgress(&batch, before: previous, after: shot)
        if !batch.policy.inspectionOnly, let last = batch.results.indices.last {
            batch.results[last].1 += "\n" + eyes.context()
        }
        try check()
        try await conversation.send(conversation.wire.results(batch.results, frame: shot.jpeg, audio: takeSpeech()))
        if !batch.policy.inspectionOnly { history?.capture(shot.jpeg) }
        watch()
        progress(steps, "思考中…")
        return nil
    }

    private func executeAction(_ action: ComputerAction, call: Call, shot: Shot, batch: inout Batch) async throws -> Outcome? {
        let receipt: ActionReceipt
        var status = BatchPolicy.Receipt.performed
        do {
            switch interruption.beginAction(action.scope, capturedAt: shot.capturedAt) {
            case .interrupted:
                hands.releaseAll()
                throw Failure.interrupted
            case .deferFreshFrame(let reason):
                throw DeferredAction(reason: reason)
            case .allow:
                break
            }
            defer { interruption.endAction() }
            guard steps < Self.maxSteps else { throw Failure.limit }
            switch action {
            case .finish(let message, let title, let items):
                try countStep()
                return .finished(message: message, card: items.isEmpty ? nil : ResultCard(title: title, items: items))
            case .ask(let question):
                progress(steps + 1, question)
                let start = ContinuousClock.now
                guard let answer = await ask(question) else { throw Failure.interrupted }
                deadline += start.duration(to: .now)
                receipt = ActionReceipt("User replied: " + answer)
            case .inspectUI(let query):
                progress(steps + 1, Self.describe(action))
                receipt = ActionReceipt(await eyes.inspect(query: query, on: shot))
            default:
                let approval = try await hands.review(action, on: shot)
                if let review = approval {
                    try check()
                    let start = ContinuousClock.now
                    guard await confirm(review.message) else { throw Failure.interrupted }
                    deadline += start.duration(to: .now)
                    try check()
                    guard try await hands.review(action, on: shot) == review else {
                        throw DeferredAction(reason: "The target changed during confirmation. Check the new screen.")
                    }
                    status = .reviewed
                }
                try check()
                progress(steps + 1, Self.describe(action))
                receipt = try await hands.perform(action, on: shot, approval: approval)
            }
            batch.actions.append(action)
        } catch let deferred as DeferredAction {
            try check()
            guard budget.charge(deferred: true) else { throw Failure.limit }
            status = .deferred
            receipt = ActionReceipt("Skipped: " + deferred.reason)
            progress(steps, "画面已变化，重新确认…")
        } catch let refusal as Refusal {
            status = status == .reviewed ? .reviewedRefusal : .refused
            receipt = ActionReceipt("Refused: " + refusal.reason)
        }
        try batch.policy.record(action, status)
        if !batch.policy.deferred {
            try countStep()
        }
        batch.results.append((call, receipt.message))
        history?.result(receipt.message, point: receipt.point)
        return nil
    }

    private func refreshObservation(_ batch: Batch, after shot: Shot) async throws -> Shot {
        try check()
        if batch.policy.deferred {
            let resume = interruption.resumeDeadline(for: .mouseButton, capturedAt: shot.capturedAt)
            let delay = max(deferWait, resume.map { ContinuousClock.now.duration(to: $0) } ?? .zero)
            if delay > .zero { try await Task.sleep(for: delay) }
        } else if batch.policy.settle {
            try await eyes.settle()
        }
        return try await capture()
    }

    private func evaluateProgress(_ batch: inout Batch, before: Shot, after: Shot) throws {
        guard !batch.policy.deferred, !batch.actions.isEmpty, let last = batch.results.indices.last else { return }
        let assessment = stallGuard.record(actions: batch.actions, before: before, after: after)
        var notes = [String]()
        if after.visuallyUnchanged(from: before), batch.actions.contains(where: \.changesScreen) {
            if case .scroll = batch.actions.last {
                notes.append("No visible change on screen; the target may not be scrollable or reached the boundary.")
            } else {
                notes.append("No visible change on screen.")
            }
        }
        if case .warn(let warning) = assessment { notes.append(warning) }
        if !notes.isEmpty {
            batch.results[last].1 += " (" + notes.joined(separator: " ") + ")"
            history?.result(batch.results[last].1)
        }
        if case .stop(let reason) = assessment {
            history?.capture(after.jpeg)
            throw Failure.stalled(reason)
        }
    }
}
