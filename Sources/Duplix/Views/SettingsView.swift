import SwiftUI
import DuplixCore

struct SettingsView: View {
    @ObservedObject var model: Assistant
    @State private var showingModels = false

    private func settingRow(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 10) {
            Text(label).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 38)
        .padding(.horizontal, 12)
        .background(.primary.opacity(0.055))
    }

    private func settingMenu(_ value: String, @ViewBuilder choices: () -> some View) -> some View {
        Menu(value) {
            choices().pickerStyle(.inline)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary).allowsHitTesting(false)
        }
    }

    private func regionMenu(_ selection: Binding<String>) -> some View {
        settingMenu(selection.wrappedValue == "cn-beijing" ? "北京" : "新加坡") {
            Picker("地域", selection: selection) {
                Text("北京").tag("cn-beijing")
                Text("新加坡").tag("ap-southeast-1")
            }.labelsHidden()
        }
    }

    private func effortLabel(_ value: String) -> String {
        switch value {
        case "low": "低（默认）"
        case "high": "高"
        case "max": "极高（深度思考）"
        default: value
        }
    }

    private func effortMenu(_ selection: Binding<String>) -> some View {
        settingMenu(effortLabel(selection.wrappedValue)) {
            Picker("思考强度", selection: selection) {
                ForEach(Profile.effortLevels, id: \.self) { Text(effortLabel($0)).tag($0) }
            }.labelsHidden()
        }
    }

    private var compatibleEffort: some View {
        let levels = model.profile.availableEfforts
        let effort = model.profile.compatibleEffort
        return settingRow("思考强度") {
            if levels.isEmpty {
                Text("此模型不支持调节").foregroundStyle(.secondary)
            } else {
                settingMenu(effort.isEmpty ? "服务默认" : effort) {
                    Picker("思考强度", selection: $model.profile.compatibleEffort) {
                        Text("服务默认").tag("")
                        ForEach(levels, id: \.self) { Text(verbatim: $0).tag($0) }
                    }.labelsHidden()
                }
            }
        }
    }

    var body: some View {
        if showingModels, let url = model.profile.modelsEndpoint {
            ModelPicker(profile: model.profile, draft: model.secret) { item in
                if let item { model.selectDiscoveredModel(item, from: url) }
                showingModels = false
            }
        } else {
            settings
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.profile.service.isRealtime
                         ? "全双工实时模型 · 同时听你说话、看屏幕、操作电脑"
                         : "按轮发送文字和截图 · 可操作电脑，不支持语音输入")
                        .font(.caption).foregroundStyle(.secondary)
                    VStack(spacing: 1) {
                        settingRow("模型服务") {
                            settingMenu(model.profile.service.rawValue) {
                                Picker("模型服务", selection: $model.profile.service) {
                                    ForEach(Service.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }.labelsHidden()
                            }.onChange(of: model.profile.service) { _, value in model.profile.model = value.model }
                        }
                        if model.profile.service == .openAICompatible {
                            settingRow("接口协议") {
                                Picker("接口协议", selection: $model.profile.compatibleAPI) {
                                    ForEach(CompatibleAPI.allCases, id: \.self) { Text($0.title).tag($0) }
                                }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
                            }
                            settingRow("接口地址") { TextField("https://example.com/v1", text: $model.profile.baseURL) }
                        }
                        settingRow("模型 ID") {
                            HStack {
                                TextField("模型 ID", text: $model.profile.model)
                                if model.profile.service == .openAICompatible {
                                    Button("发现模型") { showingModels = true }
                                        .controlSize(.small)
                                        .disabled(model.profile.modelsEndpoint == nil)
                                        .help(model.profile.modelsEndpoint?.absoluteString ?? "请先填写接口地址")
                                }
                            }
                        }
                        if model.profile.service == .qwen {
                            settingRow("地域") { regionMenu($model.profile.region) }
                            settingRow("业务空间") { TextField("可选 · 百炼业务空间 ID", text: $model.profile.workspace) }
                        } else if model.profile.service == .deepSeek {
                            settingRow("思考强度") { effortMenu($model.profile.effort) }
                        } else if model.profile.service == .openAICompatible {
                            compatibleEffort
                        }
                        settingRow("API Key") {
                            SecureField(model.profile.permitsEmptyKey ? "本机可留空，优先使用已保存的密钥" : "留空使用已保存的密钥",
                                        text: $model.secret)
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 10))
                    if let issue = model.configurationIssue {
                        Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    } else if let endpoint = model.profile.endpoint, let host = endpoint.host {
                        Label(model.profile.service == .openAICompatible ? endpoint.absoluteString : host, systemImage: "network")
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .textFieldStyle(.plain)
            }
            if !model.status.isEmpty {
                Text(model.status).textSelection(.enabled)
            } else if model.configurationIssue == nil {
                Text("测试连接会发送一条合成文本，可能产生费用。").font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            HStack(spacing: 10) {
                Button("清除密钥", role: .destructive) { model.forget() }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Button("测试连接") { model.testConnection() }
                Button("保存") { model.save() }.buttonStyle(.borderedProminent)
            }.disabled(model.configurationIssue != nil)
        }.disabled(model.busy)
    }
}
