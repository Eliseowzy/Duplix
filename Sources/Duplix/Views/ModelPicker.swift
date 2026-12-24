import SwiftUI
import DuplixCore

struct ModelPicker: View {
    let profile: Profile
    let draft: String
    let close: () -> Void
    let finish: (CompatibleModel?) -> Void
    @State private var query = ""
    @State private var models = [CompatibleModel]()
    @State private var loading = true
    @State private var error = ""
    @State private var refresh = 0

    private var matches: [CompatibleModel] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return models }
        return models.filter { $0.name.localizedCaseInsensitiveContains(term) || $0.id.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { finish(nil) } label: { SettingsIcon(symbol: "chevron.left") }
                    .buttonStyle(.plain).accessibilityLabel("返回")
                Text("发现模型").font(.system(size: 18, weight: .semibold))
                Spacer()
                Button { refresh += 1 } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(loading)
                Button(action: close) { SettingsIcon(symbol: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("关闭设置")
            }
            if let endpoint = profile.modelsEndpoint {
                EndpointLabel(address: endpoint.absoluteString).foregroundStyle(.secondary)
            }
            if loading {
                ProgressView("正在获取模型…").controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !error.isEmpty {
                ContentUnavailableView("无法获取模型", systemImage: "exclamationmark.triangle",
                                       description: Text(error + " 可返回手动填写模型 ID。"))
            } else {
                TextField("搜索模型名称或 ID", text: $query).textFieldStyle(.roundedBorder)
                let results = matches
                HStack {
                    Text("共 \(results.count) 个模型")
                    Spacer()
                    Text("桌面任务需要图像输入和工具调用")
                }.font(.caption).foregroundStyle(.secondary)
                if results.isEmpty {
                    ContentUnavailableView("未找到匹配的模型", systemImage: "magnifyingglass")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(results) { item in
                                Button { finish(item) } label: { row(item) }.buttonStyle(.plain)
                                Divider()
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: refresh) {
            loading = true
            error = ""
            do {
                let fetched = try await ModelDiscovery.fetch(profile: profile, draft: draft)
                guard !Task.isCancelled else { return }
                models = fetched
                if models.isEmpty { error = "接口未返回有效的模型 ID。" }
            } catch let failure {
                guard !Task.isCancelled else { return }
                error = Failure.userMessage(failure)
            }
            loading = false
        }
    }

    private func row(_ item: CompatibleModel) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.name).fontWeight(.medium).lineLimit(1)
                if item.name != item.id {
                    Text(verbatim: item.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    if let api = item.preferredAPI { Text(api.title) }
                    if let levels = item.levels, !levels.isEmpty { Text("\(levels.count) 档思考强度") }
                    if item.supportsImages == false { Text("不支持图像").foregroundStyle(.orange) }
                    if item.supportsTools == false { Text("不支持工具").foregroundStyle(.orange) }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if item.id == profile.model { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
        }
        .padding(.vertical, 8).padding(.horizontal, 4).contentShape(Rectangle())
        .help(item.id)
    }
}
