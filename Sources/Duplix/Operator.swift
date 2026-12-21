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
    static let maxSteps = 100
    static let maxConsecutiveDefers = 20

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
    private var steps = 0
    private var consecutiveDefers = 0
    private var stallGuard = StallGuard()

    private struct Narration {
        var output = ""
        var last = ""
        var count = 0
        var emptyTurns = 0
    }

    private func remaining() throws -> Duration {
        try Task.checkCancellation()
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { throw Failure.limit }
        return left
    }

    private func check() throws { _ = try remaining() }

    private func countStep() throws {
        guard steps < Self.maxSteps else { throw Failure.limit }
        steps += 1
    }

    func run(_ input: Input) async throws -> Outcome {
        defer {
            pause()
            eyes.cleanup()
        }
        deadline = .now + .seconds(seconds)
        steps = 0
        consecutiveDefers = 0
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
        let needsNudge = audio == nil && state.output.isEmpty
        if needsNudge {
            if !state.last.isEmpty || steps == 0 { return .answer(state.last) }
            state.emptyTurns += 1
            guard state.emptyTurns <= 2 else { throw Failure.stalled("模型未返回后续操作，已停止。") }
        } else {
            if audio == nil && state.count >= 3 { return .answer(state.output) }
            state.emptyTurns = 0
            if audio == nil { state.count += 1 }
            if !state.output.isEmpty {
                history?.add("模型回复", state.output)
                progress(steps, state.output)
                state.last = state.output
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
        enum Boundary {
            case deferred, asked, reviewed

            var reason: String {
                switch self {
                case .deferred: "Skipped because the preceding action was skipped; check the next picture."
                case .asked: "Skipped after ask_user. Reconsider this action using the user's answer."
                case .reviewed: "Skipped after local confirmation. Check the new screen before continuing."
                }
            }
        }
        var boundary: Boundary?
        var results = [(Call, String)]()
        var actions = [ComputerAction]()
        var inspectionOnly: Bool {
            boundary == nil && !actions.isEmpty && actions.allSatisfy {
                if case .inspectUI = $0 { return true }
                return false
            }
        }
    }

    private func executeBatch(_ calls: [Call], shot: inout Shot) async throws -> Outcome? {
        var batch = Batch()
        for call in calls {
            try check()
            if let boundary = batch.boundary {
                let title = (try? ComputerAction(call)).map(Self.describe) ?? call.name
                history?.add(title + "（已跳过）", boundary.reason, call: call)
                batch.results.append((call, boundary.reason))
                continue
            }
            let action: ComputerAction
            do {
                action = try ComputerAction(call)
            } catch let invalid as ComputerAction.Invalid {
                try countStep()
                history?.add("无效动作", invalid.reason, call: call)
                batch.results.append((call, "Not executed: " + invalid.reason))
                if call.name == "ask_user" { batch.boundary = .asked }
                continue
            }
            history?.add(Self.describe(action), call: call)
            if let outcome = try await executeAction(action, call: call, shot: shot, batch: &batch) {
                return outcome
            }
        }
        let previous = shot
        if !batch.inspectionOnly { shot = try await refreshObservation(batch, after: previous) }
        try evaluateProgress(&batch, before: previous, after: shot)
        if !batch.inspectionOnly, let last = batch.results.indices.last {
            batch.results[last].1 += "\n" + eyes.context()
        }
        try check()
        try await conversation.send(conversation.wire.results(batch.results, frame: shot.jpeg, audio: takeSpeech()))
        if !batch.inspectionOnly { history?.capture(shot.jpeg) }
        watch()
        progress(steps, "思考中…")
        return nil
    }

    private func executeAction(_ action: ComputerAction, call: Call, shot: Shot, batch: inout Batch) async throws -> Outcome? {
        let receipt: ActionReceipt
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
                batch.boundary = .asked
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
                    batch.boundary = .reviewed
                }
                try check()
                progress(steps + 1, Self.describe(action))
                receipt = try await hands.perform(action, on: shot, approval: approval)
            }
            batch.actions.append(action)
        } catch let deferred as DeferredAction {
            try check()
            consecutiveDefers += 1
            guard consecutiveDefers <= Self.maxConsecutiveDefers else { throw Failure.limit }
            batch.boundary = .deferred
            receipt = ActionReceipt("Skipped: " + deferred.reason)
            progress(steps, "画面已变化，重新确认…")
        } catch let refusal as Refusal {
            receipt = ActionReceipt("Refused: " + refusal.reason)
        }
        if batch.boundary != .deferred {
            try countStep()
            consecutiveDefers = 0
        }
        batch.results.append((call, receipt.message))
        history?.result(receipt.message, point: receipt.point)
        return nil
    }

    private func refreshObservation(_ batch: Batch, after shot: Shot) async throws -> Shot {
        try check()
        if batch.boundary == .deferred {
            let resume = interruption.resumeDeadline(for: .mouseButton, capturedAt: shot.capturedAt)
            let delay = max(deferWait, resume.map { ContinuousClock.now.duration(to: $0) } ?? .zero)
            if delay > .zero { try await Task.sleep(for: delay) }
        } else if batch.actions.contains(where: { action in
            if case .wait = action { return true }
            return action.changesScreen
        }) {
            try await eyes.settle()
        }
        return try await capture()
    }

    private func evaluateProgress(_ batch: inout Batch, before: Shot, after: Shot) throws {
        guard batch.boundary != .deferred, !batch.actions.isEmpty, let last = batch.results.indices.last else { return }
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
