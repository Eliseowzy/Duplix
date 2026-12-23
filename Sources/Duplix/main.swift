import AppKit
import DuplixCore

MainActor.assumeIsolated {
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
