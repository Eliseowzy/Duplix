import SwiftUI

struct HistoryView: View {
    let store: RunStore
    @AppStorage("duplix.history") private var enabled = false
    @State private var revision = 0
    @State private var runs = [DuplixRun]()
    @State private var filter = "全部"
    @State private var selection: UUID?
    @State private var index = 0
    @State private var error = ""
    @State private var deleting = false
    @State private var clearingAll = false

    private static let filters = ["全部", "已完成", "已停止", "失败"]

    private var filteredRuns: [DuplixRun] {
        filter == "全部" ? runs : runs.filter { $0.status == filter }
    }

    private var selected: DuplixRun? { filteredRuns.first { $0.id == selection } ?? filteredRuns.first }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("运行历史").font(.title3.bold())
                Spacer()
                Text("截图、指令和操作仅保存在本机 · 保留 7 天").foregroundStyle(.secondary)
                Button { revision += 1 } label: { Image(systemName: "arrow.clockwise") }.help("刷新运行历史")
                if !runs.isEmpty {
                    Button { clearingAll = true } label: { Image(systemName: "trash.slash") }.help("清空全部运行历史")
                }
                Toggle("记录运行历史", isOn: $enabled).toggleStyle(.switch)
            }.padding()
            Divider()
            if !runs.isEmpty {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if runs.count > 1 {
                            Picker("筛选", selection: $filter) {
                                ForEach(Self.filters, id: \.self) { Text($0).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .padding(8)
                            Divider()
                        }
                        List(filteredRuns, selection: $selection) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: item.goal).lineLimit(2)
                                HStack(spacing: 6) {
                                    Text(verbatim: item.status)
                                        .foregroundStyle(statusColor(item.status))
                                    Text("· \(item.started.formatted(date: .numeric, time: .shortened)) · \(item.steps.count) 步")
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption)
                            }.padding(.vertical, 6).tag(item.id)
                        }
                        .onChange(of: selection) { _, _ in index = 0 }
                        .onChange(of: filter) { _, _ in
                            selection = filteredRuns.first?.id
                            index = 0
                        }
                    }.frame(width: 248)
                    Divider()
                    if let run = selected, !run.steps.isEmpty {
                        replay(run, min(index, run.steps.count - 1))
                        Divider()
                        timeline(run)
                    } else {
                        ContentUnavailableView("此筛选条件下暂无记录", systemImage: "line.3.horizontal.decrease.circle")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                ContentUnavailableView(enabled ? "暂无运行历史" : "运行历史已关闭", systemImage: "clock.arrow.circlepath",
                    description: Text(enabled ? "下一次运行后，可以在这里逐步查看操作。" : "开启右上角的开关后，新任务会保存截图、任务文本和操作参数。不会保存录音。"))
            }
        }
        .frame(minWidth: 940, minHeight: 580)
        .task(id: revision) { await reload() }
        .alert("运行历史", isPresented: Binding(get: { !error.isEmpty }, set: { _ in error = "" })) {
            Button("好") {}
        } message: { Text(error) }
        .confirmationDialog("删除这次运行的全部记录和截图？", isPresented: $deleting) {
            Button("删除", role: .destructive) {
                guard let selected else { return }
                delete([selected])
            }
        }
        .confirmationDialog("清空全部 \(runs.count) 条运行历史与截图？此操作不可撤销。", isPresented: $clearingAll) {
            Button("清空全部", role: .destructive) {
                delete(runs)
                filter = "全部"
            }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "已完成": .green
        case "失败": .red
        default: .orange
        }
    }

    private func finishItems(from arguments: String?) -> (title: String?, items: [String])? {
        guard let arguments,
              let obj = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] else { return nil }
        let items = (obj["items"] as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
        guard !items.isEmpty else { return nil }
        return (obj["title"] as? String, items)
    }

    private func delete(_ items: [DuplixRun]) {
        Task {
            do { try await store.delete(items) }
            catch { self.error = error.localizedDescription }
            revision += 1
        }
    }

    private func reload() async {
        do {
            let updated = try await store.load()
            guard !Task.isCancelled else { return }
            runs = updated
            if let selection, filteredRuns.contains(where: { $0.id == selection }) {
                return
            }
            selection = filteredRuns.first?.id
            index = 0
        } catch { self.error = error.localizedDescription }
    }

    private func timeline(_ run: DuplixRun) -> some View {
        VStack(alignment: .leading) {
            Text("交互轨迹").foregroundStyle(.secondary).padding(.leading, 12)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(run.steps.indices, id: \.self) { i in
                            let step = run.steps[i]
                            Button { index = i } label: {
                                HStack {
                                    Text(String(format: "%02d", i + 1)).foregroundStyle(.secondary)
                                    Text(verbatim: step.title).lineLimit(2)
                                    Spacer()
                                    Text(String(format: "%.1fs", step.elapsed)).font(.caption).foregroundStyle(.secondary)
                                }.monospacedDigit().padding(10).contentShape(Rectangle())
                            }.buttonStyle(.plain).background(index == i ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8)).id(i)
                        }
                    }
                }.onChange(of: index) { _, value in reader.scrollTo(value) }
            }.id(run.id)
        }.padding(10).frame(width: 224)
    }

    private func replay(_ run: DuplixRun, _ i: Int) -> some View {
        let step = run.steps[i]
        return VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading) {
                    Text(verbatim: run.goal).font(.headline).lineLimit(2).help(run.goal)
                    Text(verbatim: run.model).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { export(run) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                Button { deleting = true } label: { Image(systemName: "trash") }.help("删除这次运行")
            }
            Group {
                if let name = step.frame {
                    ReplayFrame(url: store.folder(run).appending(path: name)).id(name).overlay {
                        if let p = step.point, p.count == 2 {
                            GeometryReader { geo in
                                Circle().fill(.orange.opacity(0.24)).stroke(.orange, lineWidth: 2)
                                    .frame(width: 28, height: 28).overlay(Circle().fill(.orange).frame(width: 7))
                                    .position(x: geo.size.width * CGFloat(p[0]) / 1000, y: geo.size.height * CGFloat(p[1]) / 1000)
                            }
                        }
                    }
                } else { Text("此步骤没有可用截图").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("‹  上一步") { index = i - 1 }.disabled(i == 0).keyboardShortcut(.leftArrow, modifiers: [])
                Text("\(i + 1) / \(run.steps.count)").monospacedDigit()
                Button("下一步  ›") { index = i + 1 }.disabled(i + 1 == run.steps.count).keyboardShortcut(.rightArrow, modifiers: [])
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: step.title).bold()
                    if let tool = step.tool {
                        Text(verbatim: tool + "  " + (step.arguments ?? "")).font(.system(.body, design: .monospaced))
                    }
                    if !step.result.isEmpty {
                        Text(verbatim: step.result)
                    } else if step.tool != nil {
                        Text("（未返回执行结果，任务在此步骤中断）").foregroundStyle(.secondary)
                    }
                    if step.tool == "finish_task", let card = finishItems(from: step.arguments) {
                        Divider()
                        if let title = card.title, !title.isEmpty {
                            Text(verbatim: title).font(.subheadline.bold())
                        }
                        ForEach(Array(card.items.enumerated()), id: \.offset) { idx, item in
                            Text(verbatim: "\(idx + 1). \(item)").font(.callout)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 140).id("\(run.id)-\(i)")
        }.padding(20)
    }

    private func export(_ run: DuplixRun) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "导出"
        panel.message = "选择保存位置。导出文件夹包含任务文本、操作参数和截图，可能含敏感信息。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let destination = try await store.export(run, to: url)
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ReplayFrame: View {
    let url: URL
    @State private var image: NSImage?
    @State private var missing = false

    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else if missing { Text("此步骤没有可用截图") }
            else { ProgressView() }
        }
        .task {
            let bytes = await Task.detached(priority: .userInitiated) { [url] in try? Data(contentsOf: url) }.value
            guard !Task.isCancelled else { return }
            image = bytes.flatMap { NSImage(data: $0) }
            missing = image == nil
        }
    }
}
