import SwiftUI
import DuplixCore

/// A user-selected, local export. Absence of a repository is a scope gap,
/// whereas an empty array proves that the repository was queried.
struct ReviewArchive: Codable, Sendable {
    struct Pull: Codable, Sendable, Hashable {
        let number: Int
        let reviewer: String
        let requestedAt: Int64
        let title: String
    }
    let repositories: [String]
    let since: Int64
    let through: Int64
    let records: [String: [Pull]]

    func validate() throws {
        guard (1...16).contains(repositories.count), Set(repositories).count == repositories.count,
              repositories.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 160 }),
              since >= 0, through >= since, records.keys.allSatisfy(repositories.contains) else {
            throw Failure.protocolError
        }
        for rows in records.values {
            guard rows.count <= 1000, Set(rows.map(\.number)).count == rows.count,
                  rows.allSatisfy({ $0.number > 0 && !$0.reviewer.isEmpty && $0.title.utf8.count <= 512 }) else {
                throw Failure.protocolError
            }
        }
    }

    static func read(_ url: URL) async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= 2_000_000 else { throw Failure.protocolError }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: 2_000_001), data.count <= 2_000_000 else { throw Failure.protocolError }
            let archive = try JSONDecoder().decode(Self.self, from: data)
            try archive.validate()
            return archive
        }.value
    }

    func matches(in repository: String, for reviewer: String) -> [String]? {
        records[repository]?.filter {
            $0.reviewer == reviewer && (since...through).contains($0.requestedAt)
        }.sorted { $0.number < $1.number }.map { "\(repository)#\($0.number) · \($0.title)" }
    }
}

/// Read-only work never constructs a desktop, microphone, model or permission service.
@MainActor final class ReviewBoard: ObservableObject {
    struct Card: Identifiable {
        let id: UUID
        let runID: UUID
        var questionID: UUID?
        var text: String
        var complete = false
        var lines = [String]()
        var policyGeneration = 0
        var checklist = false
        var evaluation = ""
    }
    private struct Session {
        let engine: EmbeddedRun
        let archive: ReviewArchive
        var work: Task<Void, Never>?
    }
    @Published private(set) var cards = [Card]()
    @Published var selected: UUID?
    private(set) var generation = UUID()
    private var sessions = [UUID: Session]()
    typealias Query = @Sendable (ReviewArchive, String, String) async throws -> [String]?
    private let query: Query
    private let policy: ReviewPolicy?
    @Published private(set) var current: ReviewPolicy.Snapshot?
    private var proposal: (id: UUID, approval: UUID)?
    @Published private(set) var preview = ""

    func reloadPolicy() throws {
        proposal = nil
        preview = ""
        current = try policy?.view()
    }

    func prepareChange() throws {
        guard let policy, let current else { throw Failure.protocolError }
        let id = UUID()
        let result = try policy.prepare(id: id, base: current.generation, checklist: !current.checklist)
        guard result.generation == current.generation else { throw Failure.protocolError }
        if current.checklist {
            preview = "回退到基础模板。仅后续新查询停止自动补齐，已有报告保持原样。"
        } else {
            guard let scores = result.comparison, scores.count == 2 else { throw Failure.protocolError }
            preview = "启用逐项核对。4 份独立合成清单中，原模板完整 \(scores[0]) 份，候选完整 \(scores[1]) 份。仅影响新查询，可回退。"
        }
        proposal = (id, UUID())
    }

    func applyChange() throws {
        guard let policy, let proposal else { throw Failure.protocolError }
        current = try policy.activate(id: proposal.id, approval: proposal.approval)
        self.proposal = nil
        preview = ""
    }

    func withdrawComparison() throws {
        guard let policy, let id = current?.proposal else { throw Failure.protocolError }
        current = try policy.withdraw(proposal: id)
        proposal = nil
        preview = ""
    }

    init(policy: ReviewPolicy? = nil, query: @escaping Query = { archive, repo, reviewer in archive.matches(in: repo, for: reviewer) }) {
        self.policy = policy
        self.query = query
    }

    private func propose(_ engine: EmbeddedRun, _ tool: String, _ args: Object) throws -> [EmbeddedRun.Work] {
        let call: Object = ["name": tool, "id": UUID().uuidString, "arguments": args]
        return try engine.fact(["kind": "tools", "calls": [call]])
    }

    @discardableResult func open(_ archive: ReviewArchive) throws -> Card {
        try archive.validate()
        guard sessions.count < 8 else { throw Failure.stalled("最多同时进行 8 个本地查询") }
        let id = UUID(), run = UUID()
        let chosen = try policy?.view()
        guard policy == nil || chosen?.stamp != nil else { throw Failure.stalled("模板依据已撤回，请先复核或回退") }
        let engine = try EmbeddedRun(task: id, run: run, goal: "待评审 PR", binding: chosen?.stamp ?? "local-review-v1",
                                     seconds: 60, configuration: policy?.store)
        try engine.fact(["kind": "start"])
        let work = try propose(engine, "ask_user", ["question": "要查询哪位评审人的待办？"])
        guard let prompt = work.first?.question else { throw Failure.protocolError }
        let card = Card(id: id, runID: run, questionID: UUID(), text: prompt,
                        policyGeneration: chosen?.generation ?? 0, checklist: chosen?.checklist ?? false)
        sessions[id] = Session(engine: engine, archive: archive)
        if cards.count >= 32, let oldest = cards.firstIndex(where: \.complete) { cards.remove(at: oldest) }
        cards.append(card)
        selected = id
        return card
    }

    func answer(_ request: Card, reviewer: String) throws {
        let name = reviewer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = cards.firstIndex(where: { $0.id == request.id && $0.runID == request.runID }),
              let question = cards[index].questionID, question == request.questionID,
              let session = sessions[request.id], !name.isEmpty, name.utf8.count <= 128 else { throw Failure.protocolError }
        let approved = cards[index]
        let engine = session.engine
        let archive = session.archive
        let observation: Object = ["fingerprint": ""]
        do {
            try engine.fact(["kind": "result", "status": "performed", "message": name])
            try engine.fact(["kind": "observed", "before": observation, "after": observation])
            let reads = try engine.fact(["kind": "reads", "queries": archive.repositories])
            cards[index].questionID = nil
            cards[index].text = "正在查询 \(reads.count) 个仓库…"
            sessions[request.id]?.work = Task { [weak self] in
                do {
                    try await self?.collect(approved, jobs: reads, archive: archive, reviewer: name, engine: engine)
                } catch { self?.stop(request.id, message: "查询失败，结果未确认") }
            }
        } catch {
            stop(request.id, message: "无法提交查询")
            throw error
        }
    }

    private func collect(_ request: Card, jobs: [EmbeddedRun.Work], archive: ReviewArchive,
                         reviewer: String, engine: EmbeddedRun) async throws {
        let query = self.query
        var joined: [String?]?
        try await withThrowingTaskGroup(of: (Int, [String]?).self) { group in
            for job in jobs {
                guard job.kind == "read", let id = job.id, let repo = job.query else { throw Failure.protocolError }
                group.addTask { (id, try? await query(archive, repo, reviewer)) }
            }
            for try await (id, result) in group {
                try Task.checkCancellation()
                guard sessions[request.id]?.engine === engine else { throw Failure.interrupted }
                var event: Object = ["kind": "read_result", "id": id]
                if let result { event["value"] = String(decoding: try JSONEncoder().encode(result), as: UTF8.self) }
                for effect in try engine.fact(event) where effect.kind == "joined" {
                    guard joined == nil else { throw Failure.protocolError }
                    joined = effect.results
                }
            }
        }
        guard let joined, joined.count == archive.repositories.count,
              cards.contains(where: { $0.id == request.id }), !Task.isCancelled else {
            throw Failure.protocolError
        }
        var lines = [String](), gaps = [String]()
        for (repo, result) in zip(archive.repositories, joined) {
            if let result { lines += try JSONDecoder().decode([String].self, from: Data(result.utf8)) }
            else { gaps.append(repo) }
        }
        let complete = gaps.isEmpty
        let product = try await Task.detached { [lines] in
            let source = archive.repositories.flatMap { archive.matches(in: $0, for: reviewer) ?? [] }
            return try ReviewPolicy.evaluate(checklist: request.checklist, source: source, rows: lines, complete: complete)
        }.value
        guard sessions[request.id]?.engine === engine, !Task.isCancelled,
              let index = cards.firstIndex(where: { $0.id == request.id }) else { throw Failure.interrupted }
        lines = product.rows
        let scope = gaps.isEmpty ? "已覆盖全部仓库" : "未覆盖 " + gaps.joined(separator: "、")
        let summary = "\(reviewer) · \(lines.count) 项待评审 · " + scope
        let finish = try propose(engine, "finish_task", ["message": summary, "items": Array(lines.prefix(12))])
        guard finish.last?.kind == "cleanup",
              try engine.fact(["kind": "cleaned"]).last?.outcome?.kind == "finished" else { throw Failure.protocolError }
        cards[index].text = summary
        let prefix = "第 \(request.policyGeneration) 代 · K1 · "
        let result = !complete ? "来源不全，无法核实完整性" :
            "\(product.matched)/\(product.expected) 条匹配" + (product.verified ? " · 完整" : " · 需复核")
        cards[index].evaluation = prefix + result + (product.repaired ? " · 已按来源清单修正" : "")
        cards[index].lines = lines
        cards[index].complete = true
        sessions.removeValue(forKey: request.id)
    }

    func stop(_ id: UUID, message: String = "已停止") {
        guard let session = sessions.removeValue(forKey: id) else { return }
        session.work?.cancel()
        _ = try? session.engine.fact(["kind": "cancel"])
        _ = try? session.engine.fact(["kind": "cleaned"])
        if let i = cards.firstIndex(where: { $0.id == id }) {
            cards[i].complete = true
            cards[i].text = message
            cards[i].questionID = nil
        }
    }

    func close() {
        generation = UUID()
        for id in Array(sessions.keys) { stop(id) }
        selected = nil
        proposal = nil
        preview = ""
        cards.removeAll()
    }
}

struct ReviewWindow: View {
    @ObservedObject var model: ReviewBoard
    @State private var draft = ""
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("本地评审查询").font(.title2.bold())
                Spacer()
                if let current = model.current {
                    Menu(current.stamp == nil ? "依据已撤回，需回退" : "模板 · 第 \(current.generation) 代") {
                        Button(current.checklist ? "核验回退到基础模板" : "比较逐项核对模板") {
                            do { try model.prepareChange(); error = "" } catch { self.error = "配置已改变，请重新核验" }
                        }
                        if current.checklist && current.stamp != nil {
                            Button("撤回比较报告并暂停新查询") {
                                do { try model.withdrawComparison() } catch { self.error = "撤回未生效" }
                            }
                        }
                    }.fixedSize()
                }
                Button("打开 PR 清单…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    let generation = model.generation
                    panel.begin { response in
                        guard response == .OK, let file = panel.url else { return }
                        Task {
                            do {
                                let archive = try await ReviewArchive.read(file)
                                guard generation == model.generation else { return }
                                try model.open(archive)
                                error = ""
                            }
                            catch { if generation == model.generation { self.error = "无法读取清单，请检查文件格式和仓库范围" } }
                        }
                    }
                }
            }
            Text("从本机 JSON 清单查询，不采集屏幕，不调用模型。关闭窗口后清除查询内容。")
                .foregroundStyle(.secondary)
            if !model.preview.isEmpty {
                HStack {
                    Text(model.preview)
                    Button("批准并应用") {
                        do { try model.applyChange(); error = "" }
                        catch { try? model.reloadPolicy(); self.error = "配置或依据已变化，请重新核验" }
                    }
                    Button("取消") { try? model.reloadPolicy() }
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack(alignment: .top) {
                List(model.cards, selection: $model.selected) { card in
                    Text(card.text).lineLimit(2).tag(card.id)
                }.frame(width: 225)
                if let card = model.cards.first(where: { $0.id == model.selected }) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(card.text).font(.headline)
                        if !card.evaluation.isEmpty { Text(card.evaluation).font(.caption) }
                        if card.questionID != nil {
                            TextField("评审人账号", text: $draft)
                            Button("查询") {
                                do {
                                    try model.answer(card, reviewer: draft)
                                    draft = ""
                                    error = ""
                                }
                                catch { self.error = "问题已失效或评审人账号不正确" }
                            }.disabled(draft.isEmpty)
                        }
                        if !card.complete { Button("停止此查询") { model.stop(card.id) } }
                        List(card.lines, id: \.self) { Text($0).textSelection(.enabled) }
                    }
                }
            }
        }.padding(20).frame(width: 720, height: 440)
        .onAppear {
            do { try model.reloadPolicy() } catch { self.error = "无法核实评审配置" }
        }
        .onChange(of: model.selected) { _, _ in draft = "" }
    }
}
