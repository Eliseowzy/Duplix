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

    private var conversation: Conversation
    var reconnect: (() throws -> Conversation)?
    private var sessionGeneration = 0
    private var modelDeadline: ContinuousClock.Instant?
    private var context = [String]()
    private var hasAudio = false
    private var disconnected = false
    private let hands: Hands
    private let eyes: Eyes
    private let seconds: Int
    private let setupTimeout: Duration
    private let turnTimeout: Duration
    private let interruption: InputInterruption
    private let deferWait: Duration
    private var watcher: Task<Void, Never>?
    private var observationTask: Task<Shot, Error>?
    private var lastShot: Shot?
    var history: RunRecorder?
    private var speech: Data?
    private var updates = [String]()
    private var needsCapture = false
    private var hasUpdate: Bool { speech != nil || !updates.isEmpty }
    private var inputPending: Bool { inputID != nil || hasUpdate }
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
        hasAudio = true
        history?.add("补充语音")
        speech = (speech ?? Data()) + audio
        releaseInput()
    }

    func abandonSupplement() { releaseInput() }

    // Block dispatch synchronously, including across an in-flight journal commit.
    // Keep this run, its budget, tool receipts and outstanding verification intact.
    func holdForUser() {
        beginSupplement()
        needsCapture = true
        pause()
        observationTask?.cancel()
        conversation.interruptTurn()
    }

    func continueAfterInput(_ text: String) {
        updates.append(text)
        releaseInput()
    }

    private func waitForInput() async throws {
        while inputID != nil {
            try check()
            try await Task.sleep(for: .milliseconds(50))
        }
        try check()
    }

    private func releaseInput() {
        if let id = inputID {
            do { try runtime?.release(id); inputID = nil } catch { inputFailed = true }
        }
    }

    private func takeSpeech() -> Data? {
        defer { speech = nil }
        return speech
    }

    /// Streams changed frames while the model is thinking. The server queues at most 8 pending inputs per turn.
    private enum Packet: Sendable {
        case frame(Data)
        case input(String?, Data?, Data)
        case results([(String, String, String)], Data, Data?, String?)
    }

    // The worker creates an isolated JSON value graph and transfers it once
    // to the transport. No mutable host or capture object crosses this boundary.
    private struct Encoded: @unchecked Sendable { let events: [Object] }

    @discardableResult private func send(_ packet: Packet) async throws -> Bool {
        let generation = sessionGeneration
        let profile = conversation.wire.profile
        let encoded = await Task.detached(priority: .userInitiated) {
            let wire = Wire(profile)
            switch packet {
            case .frame(let bytes):
                return Encoded(events: wire.frame(bytes))
            case .input(let text, let audio, let frame):
                return Encoded(events: wire.turn(text: text, audio: audio, frame: frame))
            case .results(let rows, let frame, let audio, let text):
                let calls = rows.map { (Call(id: $0.0, name: $0.1, arguments: [:]), $0.2) }
                return Encoded(events: wire.results(calls, frame: frame, audio: audio, text: text))
            }
        }.value
        try check()
        guard generation == sessionGeneration, !cleaned, !encoded.events.isEmpty else { throw Failure.interrupted }
        guard !needsCapture else { return false }
        try authorize()
        try await conversation.send(encoded.events)
        return true
    }

    /// A manual pause can land during capture, commit or encoding. Discard the
    /// old frame in each case and pair the new one with the same tool receipts.
    private func sendTurn(on initial: Shot, text: String? = nil, audio: Data? = nil,
                          replying: Bool = false, includeContext: Bool = true) async throws -> Shot {
        var shot = initial
        while true {
            if needsCapture { shot = try await capture() }
            let pending = updates
            let message = ([text].compactMap { $0 } + pending).joined(separator: "\n\n")
            let packet: Packet
            if replying {
                var rows = results.map { ($0.0.id, $0.0.name, $0.1) }
                if includeContext || !pending.isEmpty { rows[rows.count - 1].2 += "\n" + eyes.context() }
                packet = .results(rows, shot.jpeg, audio, message.isEmpty ? nil : message)
            } else {
                let body = includeContext || !pending.isEmpty ? message + "\n\n" + eyes.context() : message
                packet = .input(body.isEmpty ? nil : body, audio, shot.jpeg)
            }
            if try await send(packet) {
                context.append(contentsOf: pending.map { "User update: " + $0 })
                updates.removeFirst(pending.count)
                return shot
            }
        }
    }

    private func watch() {
        watcher?.cancel()
        guard conversation.wire.profile.service.isRealtime, !needsCapture else { return }
        let generation = sessionGeneration
        watcher = Task { [weak self] in
            for _ in 0..<2 {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled, !self.needsCapture,
                      let shot = try? await self.eyes.capture(includeAccessibility: false),
                      !Task.isCancelled, generation == self.sessionGeneration else { continue }
                if let last = self.lastShot {
                    if shot.visuallyUnchanged(from: last) || (shot.fingerprint.isEmpty && shot.jpeg == last.jpeg) { continue }
                }
                self.lastShot = shot
                do {
                    try await self.send(.frame(shot.jpeg))
                    if !Task.isCancelled { self.history?.capture(shot.jpeg, extra: true) }
                } catch { continue }
            }
        }
    }

    private func pause() {
        watcher?.cancel()
        watcher = nil
    }

    private func capture(settle: Bool = false) async throws -> Shot {
        while true {
            try await waitForInput()
            try authorize()
            let shouldSettle = settle && !needsCapture
            needsCapture = false
            let observation = Task { [eyes] in
                try Task.checkCancellation()
                if shouldSettle { try await eyes.settle() }
                try Task.checkCancellation()
                return try await eyes.capture()
            }
            observationTask = observation
            let result = await withTaskCancellationHandler {
                await observation.result
            } onCancel: { observation.cancel() }
            observationTask = nil
            try check()
            if needsCapture { continue }
            let shot = try result.get()
            lastShot = shot
            return shot
        }
    }

    private func begin(_ input: Input) async throws -> Shot {
        let left = try remaining()
        let error: Failure = left < setupTimeout ? .limit : .timeout("连接超时，请检查网络、代理或 API Key 设置。")
        try authorize()
        try await conversation.awaiting(min(left, setupTimeout), onTimeout: error) {
            try await conversation.setup(Self.instructions, tools: Self.tools)
        }
        var shot = try await capture()
        try authorize()
        let wire = conversation.wire
        switch input {
        case .text(let goal):
            shot = try await sendTurn(on: shot, text: goal)
        case .audio(let audio):
            guard wire.profile.service.isRealtime else {
                throw Failure.unsupportedVoice
            }
            shot = try await sendTurn(on: shot, audio: audio)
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
    private var inputID: UUID?
    private var inputFailed = false
    private var activeScope = false
    private var cleaned = false
    var taskID = UUID()
    var journal: URL?
    var runID = UUID()
    var recoverable = false
    var previous: ActionLogs.Reference?
    var didCreate: (() -> Void)?
    var selection: (store: ConfigurationStore, stamp: String)?
    var recovery: (UUID, EmbeddedRun)?
    var authorize: () throws -> Void = {}
    static func binding(_ profile: Profile) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return "desktop-1/operator-1/" + (try encoder.encode(profile).base64EncodedString())
    }
    var unsafeToRepeat: Bool { runtime?.unsafeToRepeat ?? false }

    func beginSupplement() {
        guard inputID == nil else { return }
        let id = UUID()
        inputID = id
        do { try runtime?.block(id) } catch { inputFailed = true }
    }

    private func remaining() throws -> Duration {
        try Task.checkCancellation()
        guard let runtime, runtime.remaining > .zero else { throw Failure.limit }
        return runtime.remaining
    }

    private func check() throws {
        if inputFailed { throw Failure.interrupted }
        _ = try remaining()
    }

    private func endScope() {
        if activeScope { interruption.endAction(); activeScope = false }
    }

    private func cleanup() {
        guard !cleaned else { return }
        cleaned = true
        pause()
        endScope()
        eyes.cleanup()
    }

    func run(_ input: Input) async throws -> Outcome {
        guard runtime == nil, seconds > 0 else { throw Failure.limit }
        let lease = hands is Desktop ? try DesktopLease() : nil
        if let desktop = hands as? Desktop, let lease {
            let enabler = desktop.accessibility?.enabler ?? ManualAccessibilityController.shared
            try enabler.attach(lease)
            enabler.restoreAfterCrash()
            desktop.validateDispatch = { [weak self, weak lease] in
                guard let self, let lease, !self.inputFailed else { throw Failure.interrupted }
                try self.check()
                if self.inputPending { throw DeferredAction(reason: "User input pending. Reconsider the batch.") }
                try lease.validate()
            }
        }
        defer {
            (hands as? Desktop)?.validateDispatch = nil
            withExtendedLifetime(lease) {}
        }
        let goal: String
        switch input {
        case .text(let text): goal = text
        case .audio: hasAudio = true; goal = "voice-" + runID.uuidString
        }
        try authorize()
        try previous?.verify(task: taskID)
        let run: EmbeddedRun
        if let recovery {
            runID = recovery.0
            run = recovery.1
        } else if let selection {
            run = try await EmbeddedRun.open(task: taskID, run: runID, goal: goal, binding: selection.stamp, seconds: seconds,
                                  journal: journal, recoverable: recoverable, configuration: selection.store)
        } else {
            run = try await EmbeddedRun.open(task: taskID, run: runID, goal: goal, binding: Self.binding(conversation.wire.profile),
                                  seconds: seconds, journal: journal, recoverable: recoverable)
        }
        runtime = run
        didCreate?()
        if let inputID { try run.block(inputID) }
        do {
            try check()
            return try await advance(input, goal: goal, run: run)
        } catch {
            cleanup()
            if run.phase != "terminal", run.phase != "cleaning" { _ = try? await run.record(["kind": "cancel"]) }
            if run.phase == "cleaning" { _ = try? await run.record(["kind": "cleaned"]) }
            throw error
        }
    }

    private func advance(_ input: Input, goal: String, run: EmbeddedRun) async throws -> Outcome {
        var work: [EmbeddedRun.Work]
        var shot: Shot
        var reattach: String?
        if let restored = run.restored, let question = restored.question {
            calls = [question]
            work = restored.pending
            reattach = restored.goal
            hasAudio = true // The original session is unavailable for another reconstruction.
            // Wait for a fresh answer before sending any material to the new session.
            shot = Shot(jpeg: Data(), frame: .zero)
        } else {
            work = try await run.record(["kind": "start"])
            shot = try await begin(input)
        }
        while !work.isEmpty {
            try Task.checkCancellation()
            let item = work.removeFirst()
            switch item.kind {
            case "model":
                if needsCapture { try await waitForInput() }
                if item.retry == true {
                    guard try remaining() > .seconds(1) else { throw Failure.limit }
                    try await Task.sleep(for: .seconds(1))
                    try check()
                    try authorize()
                    if disconnected {
                        try await waitForInput()
                        guard let reconnect, !hasAudio else { throw Failure.interrupted }
                        pause()
                        sessionGeneration += 1
                        conversation.close()
                        let fresh = try reconnect()
                        guard fresh.wire.profile == conversation.wire.profile else { fresh.close(); throw Failure.key }
                        conversation = fresh
                        buffered.removeAll()
                        output = ""
                        disconnected = false
                        let prompt = goal + "\nReplan from these recorded tool receipts. Do not repeat them.\n" + context.joined(separator: "\n")
                        shot = try await begin(.text(prompt))
                    }
                } else { modelDeadline = ContinuousClock.now + turnTimeout }
                try authorize()
                do {
                    if disconnected { throw URLError(.networkConnectionLost) }
                    work += try await receive(run)
                } catch let error as URLError where error.code == .networkConnectionLost {
                    pause()
                    try await waitForInput()
                    guard reconnect != nil, !hasAudio, !context.isEmpty, output.isEmpty, inputID == nil,
                          let retry = try? await run.record(["kind": "reconnect"]) else {
                        throw Failure.stalled("连接已断开，无法核实完整上下文，请先检查任务结果")
                    }
                    disconnected = true
                    work += retry
                }
            case "refresh":
                if !output.isEmpty {
                    history?.add("模型回复", output)
                    progress(run.steps, output)
                }
                output = ""
                shot = try await capture()
                let text = item.nudge == true ? "Continue the task based on the current screen, or call finish_task when done." : nil
                try authorize()
                shot = try await sendTurn(on: shot, text: text, audio: takeSpeech(), includeContext: text != nil)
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
                if item.skipped != true {
                    let call = calls[i]
                    let data = try JSONSerialization.data(withJSONObject: call.arguments, options: .sortedKeys)
                    context.append(call.id + " " + call.name + " " + String(decoding: data, as: UTF8.self) + " => " + message)
                }
            case "observe":
                let previous = shot
                if item.deferred == true {
                    let resume = interruption.resumeDeadline(for: .mouseButton, capturedAt: shot.capturedAt)
                    let delay = max(deferWait, resume.map { ContinuousClock.now.duration(to: $0) } ?? .zero)
                    if delay > .zero { try await Task.sleep(for: delay) }
                }
                if item.inspection != true { shot = try await capture(settle: item.settle == true && item.deferred != true) }
                else { shot = shot.withTable(eyes.tableID) }
                work += try await run.record(["kind": "observed", "before": observation(previous), "after": observation(shot)])
            case "reply":
                try check()
                guard let last = results.indices.last else { throw Failure.protocolError }
                if let note = item.note, !note.isEmpty {
                    results[last].1 += " (" + note + ")"
                    history?.result(results[last].1)
                }
                try authorize()
                if let goal = reattach {
                    guard let question = calls.first?.arguments["question"] as? String else { throw Failure.protocolError }
                    reattach = nil
                    shot = try await begin(.text(goal + "\nClarification: " + question + "\n" + results[last].1))
                } else {
                    do {
                        shot = try await sendTurn(on: shot, audio: takeSpeech(), replying: true, includeContext: item.inspection != true)
                    } catch let error as URLError where error.code == .networkConnectionLost { disconnected = true }
                }
                if item.inspection != true { history?.capture(shot.jpeg) }
                if !disconnected { watch() }
                progress(run.steps, "思考中…")
            case "verify":
                guard let turns = item.turns, !turns.isEmpty else { throw Failure.protocolError }
                let verified = await confirm("请在目标应用核实之前的 \(turns.count) 次敏感操作已达到预期结果。确认后仅结束任务，不会再次执行。")
                try Task.checkCancellation()
                work += try await run.record(["kind": "verified", "confirmed": verified])
            case "cleanup":
                cleanup()
                work += try await run.record(["kind": "cleaned"])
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
            if needsCapture, conversation is HTTPConversation, buffered.isEmpty {
                try await waitForInput()
                output = ""
                return try await run.record(["kind": "end", "output": "", "speech": true])
            }
            let left = try remaining()
            let turnLeft = ContinuousClock.now.duration(to: modelDeadline ?? .now)
            let error: Failure = left < turnLeft ? .limit : .timeout("模型响应超时，已停止。")
            guard turnLeft > .zero else { throw error }
            if buffered.isEmpty {
                do {
                    let generation = sessionGeneration
                    let active = conversation
                    let received = try await active.awaiting(min(left, turnLeft), onTimeout: error) {
                        try await active.next()
                    }
                    guard generation == sessionGeneration, active === conversation, !Task.isCancelled else { throw Failure.interrupted }
                    guard received.count <= 256 else { throw Failure.protocolError }
                    buffered = received
                } catch Failure.retryable(let status) {
                    if needsCapture { continue }
                    do { return try await run.record(["kind": "retry_model", "status": status]) }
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
                buffered.removeAll()
                pause()
                if !output.isEmpty { history?.add("模型回复", output) }
                output = ""
                try await waitForInput()
                calls = batch
                results = []
                let proposals: [Object] = batch.map { ["id": $0.id, "name": $0.name, "arguments": $0.arguments] }
                return try await run.record(["kind": "tools", "calls": proposals, "superseded": hasUpdate])
            case .end:
                buffered.removeAll()
                pause()
                try await waitForInput()
                if hasUpdate { output = "" }
                return try await run.record(["kind": "end", "output": output, "speech": hasUpdate])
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
        var performing = false
        do {
            if item.kind != "execute", inputPending {
                throw DeferredAction(reason: "User input pending. Reconsider the batch.")
            }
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
                    if inputPending {
                        throw DeferredAction(reason: "User input pending. Reconsider the batch.")
                    }
                    return try await run.record(["kind": "reviewed", "required": approval != nil])
                }
            } else if item.kind == "confirm" {
                guard let approval else { throw Failure.protocolError }
                let accepted = await confirm(approval.message)
                try Task.checkCancellation()
                if accepted {
                    guard try await hands.review(action, on: shot) == approval else {
                        throw DeferredAction(reason: "The target changed during confirmation. Check the new screen.")
                    }
                    if inputFailed || inputPending { throw DeferredAction(reason: "User input pending.") }
                }
                return try await run.record(["kind": "decision", "approved": accepted])
            } else {
                guard item.action == action, item.reviewed == (approval != nil) else { throw Failure.protocolError }
                attempt = try await run.beginAttempt(while: { !inputPending }) {
                    try check()
                    guard inputPending || interruption.isActiveActionValid() else { throw Failure.interrupted }
                    try authorize()
                    if hands is Desktop { try DesktopLease.checkPeers() }
                }
                if attempt == nil {
                    endScope()
                    try await waitForInput()
                    return try await run.record(["kind": "recheck"])
                }
                if inputPending { throw DeferredAction(reason: "User input pending. Reconsider the batch.") }
                progress(run.steps + 1, Self.describe(action))
                if approval != nil { status = "reviewed" }
                if case .inspectUI(let query) = action {
                    receipt = ActionReceipt(await eyes.inspect(query: query, on: shot))
                } else {
                    performing = true
                    receipt = try await hands.perform(action, on: shot, approval: approval)
                }
            }
        } catch let failure where performing && (hands as? Desktop)?.postedInput == true {
            // A refusal or takeover after posting input cannot prove non-execution.
            if let desktop = hands as? Desktop {
                hands.releaseAll()
                _ = try? await run.record(["kind": "result", "status": status, "message": "partial input",
                                   "impact": desktop.partialImpact], attempt: attempt)
            }
            if inputPending { throw Failure.stalled("操作可能只完成了一部分，已停止。请在目标应用中核对结果。") }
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
        return try await run.record(["kind": "result", "status": status, "message": receipt.message,
                                     "superseded": inputPending], attempt: attempt)
    }
}
