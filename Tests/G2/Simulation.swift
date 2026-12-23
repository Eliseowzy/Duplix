// A synthetic model and desktop. No application activation, network or real inputs.
import Foundation
import DuplixCore

@MainActor private final class VirtualDesktop: Hands, Eyes {
    func capture() async throws -> Shot {
        Shot(jpeg: Data([1]), frame: CGRect(x: 0, y: 0, width: 200, height: 200))
    }
    func context() -> String { "Synthetic" }
    func settle() async throws {}
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? { nil }
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        throw Failure.interrupted
    }
    func releaseAll() {}
}

@MainActor private final class Model: Conversation {
    let wire = Wire(Profile(service: .qwen))
    var turn = 0
    func setup(_ prompt: String, tools: [Object]) async throws {}
    func send(_ events: [Object]) async throws {}
    func close() {}
    func next() async throws -> [Event] {
        try await Task.sleep(for: .milliseconds(180))
        turn += 1
        let call = turn == 1 ? Call(id: "question", name: "ask_user", arguments: ["question": "要查看哪个项目的 GitHub 消息？"]) :
            Call(id: "done", name: "finish_task", arguments: ["message": "模拟查询已完成，有 2 条未读消息。"])
        return [.tools([call])]
    }
}

@main @MainActor enum Simulation {
    static func emit(_ object: Object) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    static func main() async {
        let name = UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let profile = Profile(service: .qwen)
        defaults.set(profile.recipient, forKey: Assistant.consentKey)
        let desktop = VirtualDesktop()
        let assistant = Assistant(connect: { _,_ in Model() }, hands: desktop, eyes: desktop,
                                  consentStore: defaults, permitted: { true })
        assistant.historyEnabled = { false }
        assistant.profile = profile
        let session = Companion(model: assistant)
        let updates = Task { @MainActor in
            var last = 0
            while !Task.isCancelled {
                let view = session.view()
                if let cursor = view["cursor"] as? Int, cursor != last {
                    emit(["state": view])
                    last = cursor
                }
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
