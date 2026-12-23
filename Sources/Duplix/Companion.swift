import Foundation
import DuplixCore

/// A single trusted transport owns one session. The public view never contains
/// provider messages, local review details, credentials, or media.
@MainActor final class Companion {
    struct Command: Codable, Equatable {
        let session, id, action, value: String
        let version, cursor: Int
        let task: String
        var run: String? = nil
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
        revoked = true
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
                if model.awaitingLocalApproval {
                    state["text"] = "请回到 Mac 核对操作"
                } else if !model.prompt.isEmpty {
                    state["text"] = model.prompt
                    state["question"] = true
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
                guard owner == model.taskID, !model.prompt.isEmpty else { return false }
                model.answerPrompt(text)
            } else {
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
