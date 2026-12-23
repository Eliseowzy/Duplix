import AppKit
import DuplixCore

MainActor.assumeIsolated {
    if CommandLine.arguments.dropFirst().first == "--inspect-log" {
        let args = CommandLine.arguments
        guard args.count == 4, let task = UUID(uuidString: args[2]) else { exit(64) }
        do {
            let log = try EmbeddedRun.inspect(task: task, journal: URL(fileURLWithPath: args[3]))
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
