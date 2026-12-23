import Foundation
import DuplixCore

/// Uses only the test's private directory and in-process substitutes for
/// target identity and AX values. Each invocation has a fresh desktop lease.
@MainActor enum RecoveryProbe {
    static func run(_ stage: String, directory root: URL) async throws {
        let lease = try DesktopLease(directory: root, peers: {})
        defer { withExtendedLifetime(lease) {} }
        let intent = root.appending(path: "intent.json")
        let value = root.appending(path: "virtual-attribute")
        let target = ProcessIdentity(pid: 7777, startSec: 90, startUsec: 1)
        let files = FileManager.default
        let task = UUID(uuidString: "1434EFCB-32CC-4011-8910-D1229B275CBF")!
        let run = UUID(uuidString: "ECDBB086-5B88-41F0-A72B-A5D39113DF8D")!
        let store = ActionLogs(root: root.appending(path: "recovery"))
        let history = RunStore(root: root.appending(path: "history"))
        let journal = ActionLogs(root: root.appending(path: "journal"))
        switch stage {
        case "retire-history":
            let recorder = RunRecorder(store: history, goal: "synthetic", profile: Profile())
            recorder.capture(Data([7,8,9]))
            recorder.end("done","ok")
            RunStore.flush()
            guard let row = try await history.load().first else { throw Failure.protocolError }
            let engine = try EmbeddedRun(task: task, run: run, goal: "journal", binding: "v1", seconds: 10,
                                         journal: journal.prepare(task: task, run: run))
            try engine.fact(["kind": "start"])
            try files.moveItem(at: history.folder(row), to: history.root.appending(path: ".deleting-" + UUID().uuidString))
            exit(73)
        case "retire-journal":
            guard try await history.load().isEmpty,
                  try files.contentsOfDirectory(atPath: history.root.path).isEmpty else { throw Failure.protocolError }
            _ = try journal.latest()
            try files.moveItem(at: journal.root, to: root.appending(path: ".journal-deleting"))
            exit(73)
        case "verify-retired":
            _ = try journal.prepare(task: task, run: run)
            guard (try? journal.latest()) == nil,
                  !files.fileExists(atPath: root.appending(path: ".journal-deleting").path),
                  try await history.load().isEmpty else { throw Failure.protocolError }
            _ = try store.latest()
        case "write-failure", "unconfirmed", "confirmed":
            let item = FlippedAXAttribute(process: target, attribute: .manualAccessibility, owner: lease.generation)
            let path = stage == "write-failure" ? root : intent
            guard ManualAccessibilityController.persist([item], to: path) else {
                if stage == "write-failure" { return }
                throw Failure.protocolError
            }
            try lease.validate()
            // The test target exposes an ownership receipt only in the positive control.
            let receipt = stage == "confirmed" ? lease.generation.uuidString : "unknown"
            try Data(receipt.utf8).write(to: value, options: .atomic)
            exit(73)
        case "restore", "restore-failure", "pid-reused":
            let rows = try JSONDecoder().decode([FlippedAXAttribute].self, from: Data(contentsOf: intent))
            guard let item = rows.first else { return }
            let current = stage == "pid-reused" ? ProcessIdentity(pid: 7777, startSec: 91, startUsec: 1) : target
            let proof = try String(contentsOf: value, encoding: .utf8)
            let retain = ManualAccessibilityController.needsRecovery(item, current: current,
                owned: item.owner?.uuidString == proof,
                read: { (try? String(contentsOf: value, encoding: .utf8)).map { $0 != "disabled" } },
                restore: {
                    if stage != "restore-failure" {
                        try? Data("disabled".utf8).write(to: value, options: .atomic)
                        files.createFile(atPath: root.appending(path: UUID().uuidString + ".restored").path, contents: nil)
                    }
                })
            if !retain && !ManualAccessibilityController.persist([], to: intent) { throw Failure.protocolError }
        case "ask", "blocked":
            let engine = try EmbeddedRun(task: task, run: run, goal: "synthetic", binding: "test-v1", seconds: 60,
                journal: store.prepare(task: task, run: run), recoverable: true)
            try engine.fact(["kind": "start"])
            let ask: Object = ["name": "ask_user", "id": "q", "arguments": ["question": "Which?"]]
            try engine.fact(["kind": "tools", "calls": [ask]])
            if stage == "blocked" { try engine.block(UUID()) }
            exit(73)
        case "answer":
            let (t, r, engine) = try store.resume(binding: "test-v1")
            guard t == task, r == run, engine.revision == 2, engine.restored?.question?.id == "q" else { throw Failure.protocolError }
            try engine.fact(["kind": "result", "status": "performed", "message": "answer"])
            try engine.fact(["kind": "cancel"])
            try engine.fact(["kind": "cleaned"])
        case "delete-start":
            try files.moveItem(at: store.root, to: root.appending(path: ".recovery-deleting"))
            exit(73)
        case "delete-finish":
            _ = try store.prepare(task: task, run: run)
        default: throw Failure.protocolError
        }
    }
}
