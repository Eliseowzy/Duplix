import Foundation
import DuplixCore

struct DuplixRun: Codable, Identifiable, Sendable {
    struct Step: Codable, Sendable {
        let elapsed: TimeInterval
        let title: String
        var frame: String?
        let tool: String?
        let arguments: String?
        var point: [Int]?
        var result: String
    }

    let id: UUID
    let started: Date
    let goal: String
    let model: String
    var status = "未正常结束"
    var steps = [Step]()
}

struct RunStore: Sendable {
    // All reads, writes, retention and exports share FIFO ordering. A read submitted
    // after end() always observes the final checkpoint and its referenced JPEGs.
    fileprivate static let io = DispatchQueue(label: "app.duplix.history", qos: .utility)

    static func flush() {
        io.sync {}
    }

    private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.io.async { continuation.resume(with: Result { try work() }) }
        }
    }

    static let local = RunStore(root: URL.applicationSupportDirectory.appending(path: "Duplix/History"))
    let root: URL

    func folder(_ run: DuplixRun) -> URL { root.appending(path: run.id.uuidString) }

    func load(now: Date = Date()) async throws -> [DuplixRun] {
        try await background { try scan(now: now, collect: true) }
    }

    func prune(now: Date = Date()) async throws {
        _ = try await background { try scan(now: now, collect: false) }
    }

    private func scan(now: Date, collect: Bool) throws -> [DuplixRun] {
        let files = FileManager.default
        guard files.fileExists(atPath: root.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cutoff = now.addingTimeInterval(-7 * 86400)
        var runs = [DuplixRun]()
        for url in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) {
            if url.lastPathComponent.hasPrefix(".deleting-"),
               UUID(uuidString: String(url.lastPathComponent.dropFirst(10))) != nil {
                try files.removeItem(at: url)
                continue
            }
            guard let id = UUID(uuidString: url.lastPathComponent) else { continue }
            let run = try? decoder.decode(DuplixRun.self, from: Data(contentsOf: url.appending(path: "run.json")))
            let created = try url.resourceValues(forKeys: [.creationDateKey]).creationDate
            if (run?.started ?? created ?? now) < cutoff {
                try retire(url)
            } else if collect, let run, run.id == id {
                runs.append(run)
            }
        }
        return runs.sorted { $0.started > $1.started }
    }

    func export(_ run: DuplixRun, to directory: URL) async throws -> URL {
        try await background {
            let destination = directory.appending(path: "Duplix - " + run.id.uuidString)
            try FileManager.default.copyItem(at: folder(run), to: destination)
            return destination
        }
    }

    private func retire(_ directory: URL) throws {
        let retired = root.appending(path: ".deleting-" + UUID().uuidString)
        try FileManager.default.moveItem(at: directory, to: retired)
        try FileManager.default.removeItem(at: retired)
    }

    func delete(_ runs: [DuplixRun]) async throws {
        try await background {
            for run in runs {
                let dir = folder(run)
                if FileManager.default.fileExists(atPath: dir.path) {
                    try retire(dir)
                }
            }
        }
    }
}

/// The failure flag is accessed only on RunStore.io. Stop on the first disk error
/// so a later manifest never advertises a screenshot that was not written.
private final class RunWriter: @unchecked Sendable {
    let folder: URL
    private var failed = false

    init(folder: URL) {
        self.folder = folder
        enqueue {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
    }

    private func enqueue(_ work: @escaping @Sendable () throws -> Void) {
        RunStore.io.async { [self] in
            guard !failed else { return }
            do { try work() } catch { failed = true }
        }
    }

    func write(_ jpeg: Data, as name: String) {
        enqueue { [folder] in try jpeg.write(to: folder.appending(path: name), options: .atomic) }
    }

    func checkpoint(_ run: DuplixRun) {
        enqueue { [folder] in
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(run).write(to: folder.appending(path: "run.json"), options: .atomic)
        }
    }

    func reportFailure(_ notify: @escaping @MainActor @Sendable () -> Void) {
        RunStore.io.async { [self] in
            if failed { DispatchQueue.main.async { notify() } }
        }
    }
}

@MainActor final class RunRecorder {
    private var run: DuplixRun
    private let writer: RunWriter
    private var pendingSave: Task<Void, Never>?
    private var frame: String?
    private var ended = false

    init(store: RunStore, goal: String, profile: Profile) {
        run = DuplixRun(id: UUID(), started: Date(), goal: goal, model: profile.service.rawValue + " · " + profile.model)
        writer = RunWriter(folder: store.folder(run))
        add("用户指令", goal)
        checkpoint()
    }

    func capture(_ jpeg: Data, extra: Bool = false) {
        guard !ended else { return }
        let file = UUID().uuidString + ".jpg"
        writer.write(jpeg, as: file)
        frame = file
        if run.steps[0].frame == nil {
            run.steps[0].frame = file
            save()
        } else if extra { add("补充画面", "等待模型响应时画面发生变化") }
    }

    func add(_ title: String, _ result: String = "", call: Call? = nil) {
        guard !ended else { return }
        let args = call?.arguments
        let json = args.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        run.steps.append(.init(elapsed: Date().timeIntervalSince(run.started), title: title, frame: frame,
                               tool: call?.name, arguments: json.map { String(decoding: $0, as: UTF8.self) },
                               point: nil, result: result))
        save()
    }

    func result(_ text: String, point: [Int]? = nil) {
        guard !ended else { return }
        guard let i = run.steps.lastIndex(where: { $0.tool != nil }) else { return }
        run.steps[i].result = text
        if let point { run.steps[i].point = point }
        save()
    }

    func end(_ status: String, _ message: String, onFailure: (@MainActor @Sendable () -> Void)? = nil) {
        guard !ended else { return }
        run.status = status
        if status == "已完成", run.steps.last?.tool == "finish_task" { result(message) }
        else { add(status, message) }
        ended = true
        checkpoint()
        if let onFailure { writer.reportFailure(onFailure) }
    }

    // Coalesce adjacent add/result/annotation mutations without delaying the final save.
    private func save() {
        guard pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            if !Task.isCancelled { self?.checkpoint() }
        }
    }

    private func checkpoint() {
        pendingSave?.cancel()
        pendingSave = nil
        writer.checkpoint(run)
    }
}

/// This store is separate from optional user history and its seven-day pruning.
struct ActionLogs {
    struct Reference {
        let file: URL
        let run: UUID

        @MainActor func verify(task: UUID) throws {
            guard let receipt = try? EmbeddedRun.inspect(task: task, journal: file, original: run),
                  receipt.run == run.uuidString, !receipt.unsafe else {
                throw Failure.stalled("无法核实上次执行，已停止重试")
            }
        }
    }
    static let local = ActionLogs(root: URL.applicationSupportDirectory.appending(path: "Duplix/ActionLogs-v1"))
    static let recovery = ActionLogs(root: URL.applicationSupportDirectory.appending(path: "Duplix/Recovery-v1"))
    let root: URL

    private var tombstone: URL { root.deletingLastPathComponent().appending(path: "." + root.lastPathComponent + "-deleting") }

    private func finishErase() throws {
        if FileManager.default.fileExists(atPath: tombstone.path) {
            try FileManager.default.removeItem(at: tombstone)
        }
    }

    func prepare(task: UUID, run: UUID) throws -> URL {
        try finishErase()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return root.appending(path: task.uuidString + "_" + run.uuidString + ".sqlite")
    }

    /// Completed and unprovable records cannot become fresh tasks.
    @MainActor func resume(binding: String, now: Date = Date(), configuration: ConfigurationStore? = nil, compatible: Set<String> = []) throws -> (UUID, UUID, EmbeddedRun) {
        try finishErase()
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        let candidates = try files.filter { $0.pathExtension == "sqlite" }.map {
            ($0, try $0.resourceValues(forKeys: [.creationDateKey]).creationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (url, created) in candidates where (0..<86400).contains(now.timeIntervalSince(created)) {
            let ids = url.deletingPathExtension().lastPathComponent.split(separator: "_")
            guard ids.count == 2, let task = UUID(uuidString: String(ids[0])), let run = UUID(uuidString: String(ids[1])),
                  let record = try? EmbeddedRun.inspect(task: task, journal: url), record.run == run.uuidString else { continue }
            let adopted = record.adoption ?? binding
            guard (adopted == binding || compatible.contains(adopted)),
                  let restored = try? EmbeddedRun(recovering: url, task: task, run: run, binding: adopted, configuration: configuration),
                  restored.restored?.question != nil else { continue }
            return (task, run, restored)
        }
        throw Failure.stalled("没有可安全接续的提问，请先核实原任务")
    }

    @MainActor func latest() throws -> String {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        let ordered = try files.filter { $0.pathExtension == "sqlite" }.map {
            ($0, try $0.resourceValues(forKeys: [.creationDateKey]).creationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        guard let url = ordered.first?.0,
              let task = UUID(uuidString: String(url.lastPathComponent.prefix(36))) else { throw Failure.protocolError }
        let summary = try EmbeddedRun.inspect(task: task, journal: url)
        let note = summary.unsafe ? "有已派发操作，请先核对外部结果" : "没有记录到已派发的写入"
        return "任务 \(task.uuidString.prefix(8)) · \(summary.attempts) 次尝试 · " + note
    }

    func erase() throws {
        try finishErase()
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.moveItem(at: root, to: tombstone)
        try FileManager.default.removeItem(at: tombstone)
    }
}
