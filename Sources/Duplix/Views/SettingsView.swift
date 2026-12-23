import SwiftUI
import DuplixCore

struct SettingsView: View {
    @ObservedObject var model: Assistant
    @State private var showingModels = false
    @State private var confirmErase = false
    @State private var confirmRecoveryErase = false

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
                    Button("回退到上一版已核验配置") { model.rollback() }
                    Text("保存时核对模型和凭据，新配置只用于后续任务。旧版密钥留在钥匙串，供回退使用。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("为后续任务保存本机动作日志", isOn: $model.journalEnabled)
                    Text("记录任务编号、派发与回执状态，保留至手动删除。日志不含截图、语音和输入内容，仅供核实，不能续跑。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("核对最近任务") {
                            do { model.status = try ActionLogs.local.latest() }
                            catch { model.status = "没有可核实的动作日志" }
                        }
                        Button("删除动作日志", role: .destructive) { confirmErase = true }
                    }
                    .confirmationDialog("删除全部动作日志？删除后不能再用日志核实之前的派发。", isPresented: $confirmErase) {
                        Button("删除", role: .destructive) {
                            do { try ActionLogs.local.erase(); model.status = "动作日志已删除" }
                            catch { model.status = "无法删除动作日志" }
                        }
                    }
                    Toggle("保存文字任务的执行记录并允许接续首轮提问", isOn: $model.recoveryEnabled)
                    Text("限已保存独立凭据的配置。保存目标、工具参数和回执，含敏感文字，不存图像、音频或密钥。适用任务的动作日志并入执行记录。24 小时内可接续，文件保留到手动删除。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("接续待答问题") { model.resumeQuestion() }.disabled(!model.recoveryEnabled || model.busy)
                        Button("核对执行记录") {
                            do { model.status = try ActionLogs.recovery.latest() }
                            catch { model.status = "没有可核实的执行记录" }
                        }
                        Button("删除执行记录", role: .destructive) { confirmRecoveryErase = true }.disabled(model.busy)
                    }
                    .confirmationDialog("删除所有执行记录及其中的动作日志？", isPresented: $confirmRecoveryErase) {
                        Button("删除", role: .destructive) {
                            do { try ActionLogs.recovery.erase(); model.status = "执行记录已删除" }
                            catch { model.status = "无法删除执行记录" }
                        }
                    }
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
