// A synthetic model and desktop. No application activation, network or real inputs.
import Foundation
import SwiftUI
import DuplixCore

@MainActor private final class VirtualDesktop: Hands, Eyes {
    func capture() async throws -> Shot {
        Shot(jpeg: Data([1]), frame: CGRect(x: 0, y: 0, width: 200, height: 200))
    }
    func context() -> String { "Synthetic" }
    func settle() async throws {}
    var target = "A"
    var writes = 0
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? {
        ActionReview(message: "模拟提交 · 目标 " + target, pid: 1, snapshot: nil, hit: target)
    }
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        writes += 1
        return ActionReceipt("Virtual input only")
    }
    func releaseAll() {}
}

@MainActor private final class Model: Conversation {
    let wire = Wire(Profile(service: .qwen))
    var turn = 0
    var simulateApproval = false
    func setup(_ prompt: String, tools: [Object]) async throws {}
    func send(_ events: [Object]) async throws {
        if turn == 0 {
            let data = try JSONSerialization.data(withJSONObject: events)
            simulateApproval = String(decoding: data, as: UTF8.self).contains("模拟确认")
        }
    }
    func close() {}
    func next() async throws -> [Event] {
        try await Task.sleep(for: .milliseconds(180))
        turn += 1
        if turn == 1 && simulateApproval {
            return [.tools([Call(id: "approve", name: "click_element", arguments: ["id": 3])])]
        }
        let call = turn == 1 ? Call(id: "question", name: "ask_user", arguments: ["question": "要查看哪个项目的 GitHub 消息？"]) :
            Call(id: "done", name: "finish_task", arguments: ["message": "模拟查询已完成，有 2 条未读消息。",
                "items": ["审阅文档变更", "检查构建结果"]])
        return [.tools([call])]
    }
}

private struct PairedPanel: View {
    @ObservedObject var model: Assistant
    let desktop: VirtualDesktop
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Duplix · 双端模拟", systemImage: "eyeglasses").font(.title2.bold())
            Text("从眼镜端提交查询，或输入「模拟确认」测试本机审核。").foregroundStyle(.secondary)
            Divider()
            Text(model.question.isEmpty ? "等待眼镜端指令" : model.question).font(.headline)
            Text(model.prompt.isEmpty ? (model.answer.isEmpty ? model.status : model.answer) : model.prompt)
            if model.awaitingLocalApproval {
                HStack {
                    Button("更换目标") { desktop.target = UUID().uuidString }
                    Button("拒绝") { model.resolveLocalApproval(false) }
                    Button("确认") { model.resolveLocalApproval(true) }.buttonStyle(.borderedProminent)
                }
            } else if !model.prompt.isEmpty {
                HStack {
                    TextField("答复", text: $model.draft).onSubmit { model.submit() }
                    Button("答复") { model.submit() }
                }
            }
            ForEach(model.resultItems, id: \.id) { item in Text(item.text) }
            Spacer()
            if model.busy { Button("停止任务", role: .destructive) { model.interrupt() } }
        }.padding(22).frame(width: 410, height: 330, alignment: .topLeading)
    }
}

@main @MainActor enum Simulation {
    static func emit(_ object: Object) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    static func main() {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--retry-probe",
           let port = UInt16(CommandLine.arguments[2]) {
            Task { await retry(port: port, mode: CommandLine.arguments[3]) }
            dispatchMain()
        }
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--recovery-probe" {
            Task {
                do {
                    try await RecoveryProbe.run(CommandLine.arguments[2], directory: URL(fileURLWithPath: CommandLine.arguments[3]))
                    exit(0)
                } catch { exit(72) }
            }
            dispatchMain()
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--lease-test" {
            leaseProbe(URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        let gui = ProcessInfo.processInfo.environment["DUPLIX_SIMULATION_UI"] == "1"
        Task { await serve(gui: gui); exit(0) }
        if gui { NSApplication.shared.run() } else { dispatchMain() }
    }

    static func retry(port: UInt16, mode: String) async {
        let profile = Profile(service: .openAICompatible, model: "synthetic",
                              baseURL: "http://127.0.0.1:\(port)/v1", compatibleAPI: .responses)
        let desktop = VirtualDesktop()
        guard let conversation = try? HTTPConversation(profile: profile, key: "test-only") else { exit(2) }
        let op = Operator(conversation: conversation, hands: desktop, eyes: desktop,
                          seconds: mode == "empty" ? 1 : 8,
                          turnTimeout: mode == "late" ? .milliseconds(250) : .seconds(5))
        let work = Task { try await op.run(.text("synthetic")) }
        if mode == "cancel" {
            try? await Task.sleep(for: .milliseconds(500))
            work.cancel()
        }
        let outcome = try? await work.value
        conversation.close()
        emit(["completed": outcome != nil, "writes": desktop.writes])
        exit(0)
    }

    static func leaseProbe(_ root: URL) {
        do {
            let lease = try DesktopLease(directory: root) {
                if FileManager.default.fileExists(atPath: root.appending(path: "legacy").path) {
                    throw Failure.interrupted
                }
            }
            emit(["ready": true])
            while let line = readLine() {
                if line == "release" { lease.release() }
                do { try lease.validate(); emit(["permitted": true]) }
                catch { emit(["permitted": false]) }
            }
        } catch { emit(["ready": false]) }
    }

    static func serve(gui: Bool) async {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let profile = Profile(service: .qwen)
        defaults.set(profile.recipient, forKey: Assistant.consentKey)
        let desktop = VirtualDesktop()
        let assistant = Assistant(connect: { _,_ in Model() }, hands: desktop, eyes: desktop,
                                  consentStore: defaults, loadSettings: false, permitted: { true })
        assistant.historyEnabled = { false }
        assistant.profile = profile
        let session = Companion(model: assistant)
        var panel: NSPanel?
        if gui {
            let view = NSHostingController(rootView: PairedPanel(model: assistant, desktop: desktop))
            let window = NSPanel(contentViewController: view)
            window.title = "Duplix · Mac"
            window.isReleasedWhenClosed = false
            window.center()
            window.orderFrontRegardless()
            panel = window
        }
        defer { panel?.close() }
        // This hook only exists in the synthetic executable. It drives the same
        // local decision handlers as the panel, without sending any OS input.
        let demo = gui && ProcessInfo.processInfo.environment["DUPLIX_DEMO_CHECK"] == "1"
        var responded = Set<UUID>()
        let updates = Task { @MainActor in
            var last = 0
            while !Task.isCancelled {
                let view = session.view()
                if let cursor = view["cursor"] as? Int, cursor != last {
                    emit(["state": view])
                    last = cursor
                }
                if demo && !assistant.prompt.isEmpty && assistant.busy &&
                    responded.insert(assistant.executionID).inserted {
                    let id = assistant.executionID
                    Task {
                        try? await Task.sleep(for: .milliseconds(1600))
                        guard assistant.busy && assistant.executionID == id else { return }
                        if assistant.awaitingLocalApproval {
                            desktop.target = "B"
                            assistant.resolveLocalApproval(true)
                        } else if assistant.question == "查询项目" {
                            assistant.answerPrompt("Duplix")
                        }
                    }
                }
                if demo { precondition(desktop.writes == 0) }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        defer { updates.cancel(); assistant.interrupt(); session.revoke() }
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                guard let command = try? JSONDecoder().decode(Companion.Command.self, from: Data(line.utf8)) else { continue }
                let ok = session.apply(command)
                emit(["id": command.id, "accepted": ok, "state": session.view()])
            }
        } catch { return }
    }
}
