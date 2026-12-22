// Live end-to-end verification against a configured model service. Not part of CI.
// Usage:
//   GEMINI_API_KEY=... Tests/Live/run.sh --ping
//   DUPLIX_SERVICE=openai-responses OPENAI_API_KEY=... Tests/Live/run.sh --tool-ping
//   DEEPSEEK_API_KEY=... Tests/Live/run.sh --ping
//   DEEPSEEK_API_KEY=... Tests/Live/run.sh --tool-ping
//   DEEPSEEK_API_KEY=... [DUPLIX_EFFORT=low|high|max] Tests/Live/run.sh "提取这条通知的活动名称和时间：星湾社区读书会将于周六下午三点开始。"
//   DUPLIX_SERVICE=qwen DASHSCOPE_API_KEY=... Tests/Live/run.sh "将这两条通知按时间排序：星湾社区周六下午三点举办读书会，上午十点举办绘画课。"
//   DUPLIX_SERVICE=openai OPENAI_API_KEY=... DUPLIX_TRACE_DIR=/tmp/duplix-traces Tests/Live/run.sh "提取这条通知的活动名称和时间：星湾社区读书会将于周六下午三点开始。"
import AppKit
import DuplixCore

@MainActor private final class SyntheticEyes: Eyes {
    private static func blankJPEG() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.5]) ?? Data()
    }
    func capture() async throws -> Shot {
        Shot(jpeg: Self.blankJPEG(), frame: CGRect(x: 0, y: 0, width: 1280, height: 720))
    }
    func settle() async throws {}
    func context() -> String { "Frontmost app: Duplix Test. Window: Synthetic." }
}

@MainActor private final class RecordingHands: Hands {
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? { nil }
    var actions = [ComputerAction]()
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        actions.append(action)
        return ActionReceipt("Executed \(action).")
    }
    func releaseAll() {}
}

@main @MainActor enum Live {
    private static func resolveService(_ raw: String?, env: [String: String]) -> Service? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "":
            if !(env["DEEPSEEK_API_KEY"] ?? "").isEmpty { return .deepSeek }
            if !(env["GEMINI_API_KEY"] ?? "").isEmpty || !(env["GOOGLE_API_KEY"] ?? "").isEmpty { return .gemini }
            if !(env["DASHSCOPE_API_KEY"] ?? "").isEmpty { return .qwen }
            if !(env["OPENAI_API_KEY"] ?? "").isEmpty { return .openAI }
            return .gemini
        case "gemini", "google": return .gemini
        case "qwen", "dashscope": return .qwen
        case "openai", "gpt": return .openAI
        case "openai-responses": return .openAIResponses
        case "openai-compatible": return .openAICompatible
        case "deepseek", "ds": return .deepSeek
        default: return nil
        }
    }

    private static func resolveKey(for service: Service, env: [String: String]) -> String? {
        let candidates: [String] = switch service {
        case .gemini: ["DUPLIX_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY"]
        case .qwen: ["DUPLIX_API_KEY", "DASHSCOPE_API_KEY"]
        case .openAI, .openAIResponses: ["DUPLIX_API_KEY", "OPENAI_API_KEY"]
        case .openAICompatible: ["DUPLIX_COMPATIBLE_API_KEY"]
        case .deepSeek: ["DUPLIX_API_KEY", "DEEPSEEK_API_KEY"]
        }
        return candidates.compactMap { env[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    static func main() async {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 2,
              let service = resolveService(env["DUPLIX_SERVICE"], env: env) else {
            print("usage: [DUPLIX_SERVICE=gemini|qwen|openai|openai-responses|openai-compatible|deepseek] [DUPLIX_BASE_URL=...] [DUPLIX_MODEL=...] [DUPLIX_EFFORT=...] [DUPLIX_TRACE_DIR=...] <API_KEY>=... live (--models | --ping | --tool-ping | <goal>)")
            exit(2)
        }

        var profile = Profile(service: service)
        profile.model = env["DUPLIX_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? service.model
        if let region = env["DUPLIX_REGION"], !region.isEmpty { profile.region = region }
        if let workspace = env["DUPLIX_WORKSPACE"], !workspace.isEmpty { profile.workspace = workspace }
        if service == .openAICompatible {
            guard let api = CompatibleAPI(rawValue: env["DUPLIX_COMPATIBLE_API"] ?? "chat") else {
                print("DUPLIX_COMPATIBLE_API 必须为 chat 或 responses")
                exit(2)
            }
            profile.compatibleAPI = api
            profile.baseURL = env["DUPLIX_BASE_URL"] ?? ""
            print("API \(api.title)")
        }
        if let effort = env["DUPLIX_EFFORT"], !effort.isEmpty {
            if service == .openAICompatible {
                guard profile.availableEfforts.contains(effort) else {
                    print("不支持的思考强度")
                    exit(2)
                }
                profile.compatibleEffort = effort
            } else {
                profile.effort = effort
            }
        }
        let key = resolveKey(for: service, env: env) ?? ""
        let arg = CommandLine.arguments[1]
        if arg == "--models" {
            guard profile.modelsEndpoint != nil, !key.isEmpty || profile.permitsEmptyKey else {
                print("请设置 openai-compatible、接口地址及对应的密钥。")
                exit(2)
            }
            do {
                let models = try await ModelDiscovery.fetch(profile: profile, draft: key)
                for item in models {
                    print(item.id, item.preferredAPI?.rawValue ?? "-", item.levels?.joined(separator: ",") ?? "-")
                }
                exit(models.isEmpty ? 1 : 0)
            } catch {
                print("FAIL models:", Failure.userMessage(error))
                exit(1)
            }
        }
        guard profile.endpoint != nil, !key.isEmpty || profile.permitsEmptyKey else {
            print("请检查模型 ID、服务地址和对应的 API Key。")
            exit(2)
        }

        let extra = profile.service == .deepSeek ? " · effort=\(profile.effort)" : ""
        print("MODEL \(profile.service.rawValue) · \(profile.model)\(extra)")

        if arg == "--ping" {
            do {
                let started = Date()
                let transport = try Transport.connect(profile: profile, key: key)
                defer { transport.close() }
                try await transport.setup("Reply briefly in plain words.", tools: [])
                try await transport.send(transport.wire.text("Reply with OK"))
                var reply = ""
                var audioBytes = 0
                var done = false
                while !done {
                    for event in try await transport.next() {
                        switch event {
                        case .text(let t), .transcript(let t): reply += t
                        case .audio(let data): audioBytes += data.count
                        case .end: done = true
                        default: break
                        }
                    }
                }
                print(String(format: "PASS ping in %.1fs · reply=\"%@\" · audio=%dB",
                             Date().timeIntervalSince(started),
                             reply.trimmingCharacters(in: .whitespacesAndNewlines), audioBytes))
                exit(0)
            } catch {
                print("FAIL ping:", Failure.userMessage(error))
                exit(1)
            }
        }

        if arg == "--tool-ping" {
            do {
                let started = Date()
                let transport = try Transport.connect(profile: profile, key: key)
                defer { transport.close() }
                let hands = RecordingHands()
                let op = Operator(conversation: transport, hands: hands, eyes: SyntheticEyes(), seconds: 60)
                op.progress = { step, text in print(String(format: "%5.1fs", Date().timeIntervalSince(started)), "step \(step):", text) }
                let outcome = try await op.run(.text("First call move with coordinate [500, 500]. After you receive the tool result and the next frame, call finish_task with message 'Ready' and items ['Duplix', 'Live']."))
                switch outcome {
                case .finished(let message, let card):
                    guard !hands.actions.isEmpty else {
                        print("FAIL tool-ping expected at least one action before finish_task")
                        exit(1)
                    }
                    print(String(format: "PASS tool-ping in %.1fs · actions=%d · message=\"%@\" · items=%@",
                                 Date().timeIntervalSince(started), hands.actions.count, message, (card?.items ?? []).description))
                    exit(0)
                case .answer(let text):
                    print("FAIL tool-ping expected finish_task, got plain answer:", text)
                    exit(1)
                }
            } catch {
                print("FAIL tool-ping:", Failure.userMessage(error))
                exit(1)
            }
        }

        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { print("FAIL permissions"); exit(12) }

        var recorder: RunRecorder?
        if let traceDir = env["DUPLIX_TRACE_DIR"], !traceDir.isEmpty {
            let store = RunStore(root: URL(fileURLWithPath: traceDir))
            recorder = RunRecorder(store: store, goal: arg, profile: profile)
            if recorder != nil { print("TRACE_DIR \(traceDir)") }
        }

        do {
            let transport = try Transport.connect(profile: profile, key: key)
            defer { transport.close() }
            let started = Date()
            let ax = AccessibilityContext()
            let screen = Screen(accessibility: ax)
            screen.maxBytes = profile.service == .qwen ? 180_000 : 360_000
            let op = Operator(conversation: transport, hands: Desktop(accessibility: ax), eyes: screen, seconds: 300)
            op.confirm = { _ in
                print("此操作需要本机确认，请改用 Duplix 应用。")
                return false
            }
            op.history = recorder
            op.progress = { step, text in print(String(format: "%5.1fs", Date().timeIntervalSince(started)), "step \(step):", text) }
            op.ask = { question in print("ASK", question); return nil }
            let outcome = try await op.run(.text(arg))
            print(String(format: "DONE in %.0fs", Date().timeIntervalSince(started)))
            switch outcome {
            case .answer(let text):
                recorder?.end("已完成", text)
                print("ANSWER", text)
            case .finished(let message, let card):
                recorder?.end("已完成", message)
                print("FINISH", message)
                if let card { print(card.title ?? ""); card.items.enumerated().forEach { print(" \($0.offset + 1).", $0.element) } }
            }
            RunStore.flush()
            exit(0)
        } catch {
            recorder?.end("失败", Failure.userMessage(error))
            RunStore.flush()
            print("FAIL", Failure.userMessage(error)); exit(1)
        }
    }
}
