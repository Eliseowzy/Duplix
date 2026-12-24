import AppKit
import DuplixCore

MainActor.assumeIsolated {
    if CommandLine.arguments.dropFirst().first == "--companion-check" {
        // This diagnostic never authorizes a command or loads saved settings.
        let model = Assistant(loadSettings: false)
        let pipe = CompanionPipe(Companion(model: model), model: model, allowed: { _ in false })
        Task { await pipe.serve(); exit(0) }
        dispatchMain()
    }
    let lookup = CommandLine.arguments.dropFirst().first == "--lookup-log"
    if lookup || CommandLine.arguments.dropFirst().first == "--inspect-log" {
        let args = CommandLine.arguments
        guard args.count == (lookup ? 5 : 4), let task = UUID(uuidString: args[2]) else { exit(64) }
        let original = lookup ? UUID(uuidString: args[3]) : nil
        guard !lookup || original != nil else { exit(64) }
        do {
            let log = try EmbeddedRun.inspect(task: task, journal: URL(fileURLWithPath: args[lookup ? 4 : 3]), original: original)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(log))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("无法核实该任务的记录，禁止自动重试。\n".utf8))
            exit(1)
        }
    }
    if CommandLine.arguments.contains("--runtime-self-test") {
        do {
            let run = try EmbeddedRun(task: UUID(), run: UUID(), goal: "synthetic", binding: "self-test", seconds: 5)
            guard try run.fact(["kind": "start"]).first?.kind == "model",
                  try run.fact(["kind": "cancel"]).first?.kind == "cleanup",
                  try run.fact(["kind": "cleaned"]).first?.outcome?.kind == "cancelled" else { exit(1) }
            exit(0)
        } catch { exit(1) }
    }
    let host = Host()
    NSApplication.shared.delegate = host
    withExtendedLifetime(host) { NSApplication.shared.run() }
}
