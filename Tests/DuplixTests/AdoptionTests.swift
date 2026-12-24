import Foundation
import Testing
import DuplixCore
@testable import Duplix

@Test @MainActor func guardedDesktopAdoptionSurvivesRollbackWithoutReusingOldGeneration() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = ConfigurationStore(file: root.appending(path: "configuration.sqlite"))
    var a = Profile(service: .qwen)
    a.credentialID = UUID()
    var b = a
    b.credentialID = UUID()
    let credential = try Vault.account(a)
    let one = try settings.activate(a, credential: credential, base: 0)
    let original = try #require(one.current)
    let stamp = try #require(one.selection)
    let task = UUID(), run = UUID()
    let log = root.appending(path: "actions.sqlite")
    let active = try EmbeddedRun(task: task, run: run, goal: "demo", binding: stamp, seconds: 60,
                                 journal: log, configuration: settings)
    #expect(try EmbeddedRun.inspect(task: task, journal: log).adoption == stamp)
    let memory = try EmbeddedRun(task: UUID(), run: UUID(), goal: "demo", binding: stamp, seconds: 60,
                                 configuration: settings)
    let two = try settings.activate(b, credential: Vault.account(b), base: 1)
    #expect(two.authorized[stamp]?.id == original.id)
    let request = UUID()
    let three = try settings.rollback(original, base: 2, requestID: request)
    #expect(three.selection != stamp && three.current?.id == original.id)
    #expect(try settings.rollback(original, base: 2, requestID: request).generation == 3)
    #expect(throws: EmbeddedRun.Invalid.self) {
        try EmbeddedRun(task: UUID(), run: UUID(), goal: "demo", binding: stamp, seconds: 10, configuration: settings)
    }
    #expect(throws: EmbeddedRun.Invalid.self) {
        try EmbeddedRun(task: UUID(), run: UUID(), goal: "demo", binding: stamp, seconds: 10)
    }
    for engine in [active, memory] {
        try engine.fact(["kind": "start"])
        let call: Object = ["id": "a", "name": "type", "arguments": ["text": "x"]]
        try engine.fact(["kind": "tools", "calls": [call], "superseded": false])
        try engine.fact(["kind": "reviewed", "required": false])
    }
    _ = try memory.startAttempt()
    try settings.disable(credential: credential)
    #expect(throws: EmbeddedRun.Invalid.self) { try active.startAttempt() }
    #expect(try EmbeddedRun.inspect(task: task, journal: log).attempts == 0)
    #expect(try active.fact(["kind": "cancel"]).first?.kind == "cleanup")
    #expect(try active.fact(["kind": "cleaned"]).last?.outcome?.kind == "cancelled")
}

@Test @MainActor func retryRequiresAnUnexpiredOriginalCommandAndSafeReceipt() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let logs = ActionLogs(root: root)
    let task = UUID(), run = UUID()
    let journal = try logs.prepare(task: task, run: run)
    let original = ActionLogs.Reference(file: journal, run: run)
    #expect(throws: Failure.self) { try original.verify(task: task) }
    let engine = try EmbeddedRun(task: task, run: run, goal: "test", binding: "a", seconds: 15, journal: journal)
    try original.verify(task: task)
    #expect(throws: Failure.self) { try original.verify(task: UUID()) }
    #expect(throws: Failure.self) { try ActionLogs.Reference(file: journal, run: UUID()).verify(task: task) }
    try engine.fact(["kind": "start"])
    let call: Object = ["id": "a", "name": "type", "arguments": ["text": "x"]]
    try engine.fact(["kind": "tools", "calls": [call]])
    try engine.fact(["kind": "reviewed", "required": false])
    _ = try engine.startAttempt()
    #expect(throws: Failure.self) { try original.verify(task: task) }
    try logs.erase()
    #expect(throws: Failure.self) { try original.verify(task: task) }
    #expect(!FileManager.default.fileExists(atPath: journal.path))
}

@Test @MainActor func staleSettingsEditorCannotRebaseOntoAnotherApproval() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ConfigurationStore(file: root.appending(path: "candidate.sqlite"))
    let editor = Assistant(loadSettings: false)
    editor.editingGeneration = 0
    var profile = Profile(service: .qwen)
    profile.credentialID = UUID()
    let previous = try editor.checkedSettings(store)
    _ = try store.activate(profile, credential: Vault.account(profile), base: previous.generation)
    #expect(throws: Failure.self) { try editor.checkedSettings(store) }
    editor.performSettingsChange("保存失败") { _ = try editor.checkedSettings(store) }
    #expect(editor.status.contains("重新打开模型设置"))
    #expect(try store.view().generation == 1)
}

@Test @MainActor func settingsReportLeaseConflictsWithoutExposingStorageErrors() {
    let editor = Assistant(loadSettings: false)
    let draft = Profile(service: .openAICompatible, model: "local/vision", baseURL: "http://127.0.0.1:1234/v1")
    editor.profile = draft
    let reason = "检测到另一个 Duplix 实例，请先退出旧版本"
    editor.performSettingsChange("保存失败") {
        _ = try DesktopLease(peers: { throw Failure.stalled(reason) })
    }
    #expect(editor.status == reason)
    #expect(editor.profile == draft)
    editor.performSettingsChange("保存失败") { throw Failure.key }
    #expect(editor.status == "保存失败")
}

@Test @MainActor func asyncCommitChecksInputBeforeAndAfterDispatch() async throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let logs = ActionLogs(root: root)
    for stopAt in 1...4 {
        let task = UUID(), run = UUID()
        let journal = try logs.prepare(task: task, run: run)
        let engine = try await EmbeddedRun.open(task: task, run: run, goal: "test", binding: "test",
                                                seconds: 15, journal: journal)
        try await engine.record(["kind": "start"])
        let call: Object = ["id": "a", "name": "type", "arguments": ["text": "x"]]
        try await engine.record(["kind": "tools", "calls": [call]])
        try await engine.record(["kind": "reviewed", "required": false])
        var checks = 0, started = 0
        do {
            _ = try await engine.beginAttempt {
                checks += 1
                if checks == stopAt {
                    try engine.block(UUID())
                    throw Failure.interrupted
                }
            }
            started += 1
        } catch Failure.interrupted {}
        let evidence = try EmbeddedRun.inspect(task: task, journal: journal, original: run)
        #expect(started == (stopAt == 4 ? 1 : 0))
        #expect(evidence.attempts == (stopAt == 1 ? 0 : 1))
        #expect(evidence.unsafe == (stopAt >= 3))
        #expect(try await engine.record(["kind": "cancel"]).first?.kind == "cleanup")
        #expect(try await engine.record(["kind": "cleaned"]).last?.outcome?.kind == "cancelled")
    }
}
