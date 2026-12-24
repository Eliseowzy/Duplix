import SwiftUI
import DuplixCore

struct SettingsView: View {
    static func panelHeight(for service: Service) -> CGFloat {
        service == .openAICompatible ? 504 : 464
    }

    private enum Page: String, CaseIterable {
        case connection = "模型连接"
        case records = "任务记录"

        var icon: String { self == .connection ? "cable.connector" : "clock.arrow.circlepath" }
    }

    @ObservedObject var model: Assistant
    @Environment(\.colorScheme) private var scheme
    @State private var page = Page.connection
    @State private var statusPage = Page.connection
    @State private var showingModels = false
    @State private var confirmRollback = false
    @State private var confirmForget = false

    var body: some View {
        Group {
            if showingModels, let url = model.profile.modelsEndpoint {
                ModelPicker(profile: model.profile, draft: model.secret, close: model.leaveSettings) { item in
                    if let item { model.selectDiscoveredModel(item, from: url) }
                    showingModels = false
                }
                .padding(18)
            } else {
                VStack(spacing: 0) {
                    header
                    tabs.disabled(model.busy)
                    let status = page == statusPage ? model.status : ""
                    switch page {
                    case .connection:
                        ConnectionSettings(model: model, status: status) { showingModels = true }
                    case .records:
                        RecordSettings(model: model, status: status)
                    }
                }
            }
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.08)).allowsHitTesting(false))
        .onChange(of: model.status) { _, _ in statusPage = page }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("模型设置").font(.system(size: 18, weight: .semibold))
            Spacer()
            if page == .connection {
                Menu {
                    Button("回退到上一版已核验配置…", systemImage: "clock.arrow.circlepath") { confirmRollback = true }
                    Button("清除当前密钥…", systemImage: "key", role: .destructive) { confirmForget = true }
                        .disabled(model.configurationIssue != nil)
                } label: {
                    SettingsIcon(symbol: "ellipsis")
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .accessibilityLabel("更多操作").help("回退配置或清除密钥")
                .disabled(model.busy)
            }
            Button(action: model.leaveSettings) { SettingsIcon(symbol: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("关闭设置").help("关闭并放弃未保存的配置")
        }
        .padding(.horizontal, 18).padding(.top, 15).padding(.bottom, 13)
        .confirmationDialog("回退到上一版已核验配置？", isPresented: $confirmRollback) {
            Button("回退") { model.rollback() }
        } message: {
            Text("将核验钥匙串中的旧密钥，回退后用于后续任务。当前未保存的修改会丢失。")
        }
        .confirmationDialog("清除当前模型的密钥？", isPresented: $confirmForget) {
            Button("清除密钥", role: .destructive) { model.forget() }
        } message: {
            Text("只移除本机钥匙串中的当前密钥，不会撤销服务商处的密钥。")
        }
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(Page.allCases, id: \.self) { item in
                let selected = page == item
                Button { page = item } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.icon).foregroundStyle(selected ? Color.accentColor : .secondary)
                        Text(item.rawValue).fontWeight(selected ? .semibold : .medium)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? Color.primary : .secondary)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(scheme == .dark ? Color.white.opacity(0.17) : .white)
                            .shadow(color: .black.opacity(0.12), radius: 1, y: 1)
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.black.opacity(scheme == .dark ? 0.26 : 0.06), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 18)
    }
}

struct SettingsIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 26, height: 26)
            .background(.primary.opacity(0.065), in: Circle())
            .contentShape(Circle())
    }
}

struct SettingsGroup<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var verticalPadding: CGFloat = 0
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 13)
            .padding(.vertical, verticalPadding)
            .background(scheme == .dark ? Color.white.opacity(0.06) : .white, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.055)).allowsHitTesting(false))
    }
}
