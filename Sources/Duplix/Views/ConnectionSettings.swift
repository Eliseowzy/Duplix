import SwiftUI
import DuplixCore

struct ConnectionSettings: View {
    @ObservedObject var model: Assistant
    let status: String
    let discover: () -> Void

    private var compatible: Bool { model.profile.service == .openAICompatible }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                SettingsGroup {
                    serviceMenu
                    if compatible {
                        Divider()
                        row("接口协议") {
                            menu(model.profile.compatibleAPI.title) {
                                Picker("接口协议", selection: $model.profile.compatibleAPI) {
                                    ForEach(CompatibleAPI.allCases, id: \.self) { Text($0.title).tag($0) }
                                }
                            }
                        }
                        Divider()
                        row("接口地址") {
                            TextField("接口地址", text: $model.profile.baseURL, prompt: Text("https://example.com/v1").foregroundColor(.secondary))
                        }
                    }
                    Divider()
                    row("API Key") {
                        HStack(spacing: 6) {
                            let hint = model.profile.permitsEmptyKey ? "本机可留空，优先使用已存密钥" : "留空使用已保存的密钥"
                            SecureField("API Key", text: $model.secret, prompt: Text(hint).foregroundColor(.secondary))
                                .font(.system(size: 12))
                                .help(hint)
                            Image(systemName: "key").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                    }
                }
                SettingsGroup {
                    row("模型 ID") {
                        HStack(spacing: 6) {
                            TextField("模型 ID", text: $model.profile.model,
                                      prompt: Text(compatible ? "手动输入 ID" : "输入模型 ID").foregroundColor(.secondary))
                                .help("手动修改模型 ID 会清空本次输入的临时密钥")
                            if compatible {
                                Button(action: discover) {
                                    Label("发现模型", systemImage: "magnifyingglass")
                                }
                                .buttonStyle(SettingsActionStyle(primary: !model.profile.validModelID, compact: true))
                                .disabled(model.profile.modelsEndpoint == nil)
                                .help(model.profile.modelsEndpoint?.absoluteString ?? "请先填写接口地址")
                            }
                        }
                    }
                    serviceOptions
                }
            }
            .textFieldStyle(.plain)
            .disabled(model.busy)
            .padding(.top, 14).padding(.horizontal, 18)

            let issue = model.configurationIssue
            ViewThatFits(in: .vertical) {
                feedback(issue).fixedSize(horizontal: false, vertical: true)
                ScrollView { feedback(issue) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 8)

            Divider()
            HStack(spacing: 9) {
                Text("保存后用于后续任务")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .help("保存时核对模型和凭据，旧密钥留在钥匙串中供回退使用。")
                Spacer(minLength: 4)
                Button("测试连接", action: model.testConnection)
                    .buttonStyle(SettingsActionStyle(primary: false))
                Button("保存", action: model.save)
                    .buttonStyle(SettingsActionStyle(primary: true))
            }
            .disabled(model.busy || issue != nil)
            .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 14)
        }
    }

    private var serviceMenu: some View {
        let service = model.profile.service
        return Menu {
            Picker("模型服务", selection: Binding(get: { model.profile.service }, set: model.selectService)) {
                ForEach(Service.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().pickerStyle(.inline)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "square.3.layers.3d")
                    .font(.system(size: 20, weight: .medium)).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.blue.gradient, in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.rawValue).font(.system(size: 15, weight: .semibold))
                    Text(service.isRealtime ? "实时语音与屏幕 · 可操作电脑" : "文字与截图 · 控制电脑 · 无语音输入")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                chevrons
            }
            .frame(height: 64).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("模型服务").accessibilityValue(service.rawValue)
        .help("选择模型服务")
    }

    @ViewBuilder
    private var serviceOptions: some View {
        switch model.profile.service {
        case .qwen:
            Divider()
            row("地域") {
                menu(model.profile.region == "cn-beijing" ? "北京" : "新加坡") {
                    Picker("地域", selection: $model.profile.region) {
                        Text("北京").tag("cn-beijing")
                        Text("新加坡").tag("ap-southeast-1")
                    }
                }
            }
            Divider()
            row("业务空间") {
                TextField("业务空间", text: $model.profile.workspace,
                          prompt: Text("可选，填写百炼业务空间 ID").foregroundColor(.secondary))
            }
        case .deepSeek:
            Divider()
            row("思考强度") {
                menu(effortLabel(model.profile.effort)) {
                    Picker("思考强度", selection: $model.profile.effort) {
                        ForEach(Profile.effortLevels, id: \.self) { Text(effortLabel($0)).tag($0) }
                    }
                }
            }
        case .openAICompatible:
            Divider()
            row("思考强度") {
                let levels = model.profile.availableEfforts
                let effort = model.profile.compatibleEffort
                if levels.isEmpty {
                    Text("此模型不支持调节").foregroundStyle(.secondary)
                } else {
                    menu(effort.isEmpty ? "服务默认" : effort) {
                        Picker("思考强度", selection: $model.profile.compatibleEffort) {
                            Text("服务默认").tag("")
                            ForEach(levels, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                    }
                }
            }
        default:
            EmptyView()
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

    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 40)
    }

    private var chevrons: some View {
        Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
    }

    private func menu(_ value: String, @ViewBuilder choices: () -> some View) -> some View {
        Menu {
            choices().labelsHidden().pickerStyle(.inline)
        } label: {
            HStack {
                Text(verbatim: value).lineLimit(1)
                Spacer()
                chevrons
            }
            .frame(height: 40).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }

    private func feedback(_ issue: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let issue {
                if compatible && model.profile.baseURL.isEmpty {
                    Label("填写接口地址后即可发现模型。", systemImage: "info.circle")
                } else if compatible && model.profile.modelsEndpoint != nil && model.profile.model.isEmpty {
                    Label("请选择支持图像输入和工具调用的模型。", systemImage: "info.circle")
                } else {
                    Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                }
            } else if let endpoint = model.profile.endpoint, let host = endpoint.host {
                EndpointLabel(address: compatible ? endpoint.absoluteString : host)
                if status.isEmpty {
                    Label("测试仅发送示例文字，可能产生费用。", systemImage: "info.circle")
                }
            }
            if !status.isEmpty {
                Text(verbatim: status).textSelection(.enabled).foregroundStyle(.primary)
            }
        }
        .font(.system(size: 12)).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct EndpointLabel: View {
    let address: String
    @State private var expanded = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: address).fixedSize().textSelection(.enabled)
            Button { expanded = true } label: {
                HStack(spacing: 6) {
                    Text(verbatim: address).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
            }
            .buttonStyle(.plain)
            .help("查看完整地址").accessibilityLabel("查看完整地址").accessibilityValue(address)
            .popover(isPresented: $expanded) {
                ScrollView {
                    Text(verbatim: address).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 316, height: 96).padding(14)
                .foregroundStyle(.primary)
            }
        }
        .font(.system(size: 11, design: .monospaced))
    }
}

private struct SettingsActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let primary: Bool
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        let prominent = enabled && primary
        let tint = compact && enabled ? Color.accentColor : Color.primary
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .fixedSize()
            .padding(.horizontal, compact ? 9 : 15)
            .frame(minWidth: compact ? nil : 72, minHeight: compact ? 27 : 32)
            .foregroundStyle(prominent ? .white : tint)
            .background(prominent ? Color.accentColor : tint.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.48 : configuration.isPressed ? 0.7 : 1)
    }
}
