import Foundation
import Combine
import DuplixCore

/// A single trusted transport owns one session. The public view never contains
/// provider messages, local review details, credentials, or media.
@MainActor final class Companion {
    struct Command: Codable, Equatable {
        let session, id, action, value: String
        let version, cursor: Int
        let task: String
        var run: String? = nil
        var questionID: String? = nil
    }
    private let session = UUID().uuidString
    private let model: Assistant
    private var accepted = [String: Command]()
    private var cursor = 0
    private var previous = Data()
    private var owner: UUID?
    private var stopped = false
    private var execution: UUID?
    private var selection: UUID?
    private var revoked = false
    init(model: Assistant) { self.model = model }

    func revoke() {
        guard !revoked else { return }
        revoked = true
        if owner == model.taskID && execution == model.executionID && model.busy { model.interrupt() }
        owner = nil
        execution = nil
        selection = nil
        accepted.removeAll()
        previous = Data()
    }

    func view() -> Object {
        guard !revoked else { return ["kind": "idle", "hints": [String]()] }
        let visible = model.taskID == owner && model.executionID == execution
        var state: Object = ["version": 1, "session": session, "hints": [String](),
                             "task": visible ? model.taskID.uuidString : "", "kind": "idle"]
        if visible {
            state["run"] = model.executionID.uuidString
            if model.closing == execution {
                state["kind"] = "running"
                state["stopping"] = true
                state["title"] = "停止请求已受理"
                state["text"] = "正在释放资源"
            } else if model.busy {
                state["kind"] = "running"
                state["title"] = "Duplix"
                if model.takenOver || model.composing {
                    state["text"] = "任务已暂停，请在 Mac 上继续"
                } else if model.awaitingLocalApproval {
                    state["text"] = "请回到 Mac 核对操作"
                } else if !model.prompt.isEmpty {
                    state["text"] = model.prompt
                    state["question"] = true
                    state["questionID"] = model.questionID?.uuidString
                } else {
                    state["text"] = "正在处理…"
                }
            } else {
                state["kind"] = "card"
                let cancelled = stopped || model.status == "已停止"
                state["title"] = cancelled ? "已停止" : "Duplix"
                state["text"] = cancelled ? "任务已取消" : (model.answer.isEmpty ? "请在 Mac 上查看任务状态" : model.answer)
                if !cancelled && !model.resultItems.isEmpty {
                    if let item = model.resultItems.first(where: { $0.id == selection }) {
                        state["kind"] = "detail"
                        state["item"] = item.id.uuidString
                        state["text"] = item.text
                        state["lines"] = [String]()
                    } else {
                        state["kind"] = "list"
                        state["items"] = model.resultItems.enumerated().map { index, item in
                            ["id": item.id.uuidString, "title": "结果 \(index + 1)", "label": item.text]
                        }
                        state["index"] = 0
                    }
                }
            }
        }
        if let encoded = try? JSONSerialization.data(withJSONObject: state, options: .sortedKeys), encoded != previous {
            previous = encoded
            cursor += 1
        }
        state["cursor"] = cursor
        return state
    }

    func apply(_ c: Command) -> Bool {
        guard !revoked, c.version == 1, c.session == session, !c.id.isEmpty, c.id.utf8.count <= 80,
              c.value.count <= 180 else { return false }
        if let old = accepted[c.id] { return old == c }
        let current = view()
        guard current["task"] as? String == c.task, current["run"] as? String == c.run,
              (c.action == "stop" || accepted.count < 1024) else { return false }
        switch c.action {
        case "stop":
            guard model.busy, owner == model.taskID else { return false }
            stopped = true
            model.interrupt()
        case "select":
            guard c.cursor == cursor, current["kind"] as? String == "list",
                  let item = UUID(uuidString: c.value),
                  model.resultItems.contains(where: { $0.id == item }) else { return false }
            selection = item
        case "back":
            guard c.cursor == cursor, selection != nil else { return false }
            selection = nil
        case "reset":
            guard c.cursor == cursor, !model.busy, model.closing == nil else { return false }
            execution = nil
            owner = nil
            selection = nil
        case "submit":
            let text = c.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard c.cursor == cursor, !text.isEmpty, !model.awaitingLocalApproval, !model.recording,
                  !model.consentNeeded, !model.config, model.closing == nil else { return false }
            if model.busy {
                guard owner == model.taskID, !model.prompt.isEmpty, let question = model.questionID,
                      c.questionID == question.uuidString else { return false }
                model.answerPrompt(text)
            } else {
                guard c.questionID == nil, model.hasConsent else { return false }
                stopped = false
                let task = UUID()
                model.start(.text(text), task: task)
                guard model.busy, model.taskID == task else { return false }
                owner = task
                execution = model.executionID
                selection = nil
            }
        default: return false
        }
        accepted[c.id] = c
        return true
    }
}

// Both the signed host and the isolated demo use this transport. Only the
// launcher's inherited descriptors are used. There is no system-wide listener.
@MainActor final class CompanionPipe {
    private let session: Companion
    private let model: Assistant
    private let allowed: (String) -> Bool
    private var cursor = 0
    private var changes: AnyCancellable?
    private var closed = false
    private let channel = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))

    init(_ session: Companion, model: Assistant, allowed: @escaping (String) -> Bool = { _ in true }) {
        self.session = session
        self.model = model
        self.allowed = allowed
    }

    func revoke() {
        guard !closed else { return }
        closed = true
        changes = nil
        session.revoke()
        channel.continuation.yield(Data("{\"revoked\":true}\n".utf8))
        channel.continuation.finish()
    }

    private func publish(_ reply: Object = [:]) {
        guard !closed else { return }
        let state = session.view()
        guard let next = state["cursor"] as? Int, next > cursor || !reply.isEmpty else { return }
        cursor = next
        var object = reply
        object["state"] = state
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { revoke(); return }
        data.append(10)
        if case .dropped = channel.continuation.yield(data) { revoke() }
    }

    func serve(observe: @escaping @MainActor () -> Void = {}) async {
        let writes = channel.stream
        Task.detached { [weak self] in
            do {
                for await bytes in writes {
                    if await self?.closed != false { break }
                    try FileHandle.standardOutput.write(contentsOf: bytes)
                }
                if await self?.closed != false {
                    try FileHandle.standardOutput.write(contentsOf: Data("{\"revoked\":true}\n".utf8))
                }
            } catch { await self?.revoke() }
        }
        defer { revoke() }
        changes = model.objectWillChange.sink { [weak self] in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                self.publish()
                observe()
            }
        }
        publish()
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                guard !closed, line.utf8.count <= 4096,
                      let command = try? JSONDecoder().decode(Companion.Command.self, from: Data(line.utf8)) else { return }
                let ok = allowed(command.action) && session.apply(command)
                publish(["id": command.id, "accepted": ok])
            }
        } catch { return }
    }
}
