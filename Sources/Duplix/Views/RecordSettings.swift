import SwiftUI

struct RecordSettings: View {
    @ObservedObject var model: Assistant
    let status: String
    @State private var confirmErase = false
    @State private var confirmRecoveryErase = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(verticalPadding: 12) {
                recordToggle("本机动作日志", isOn: $model.journalEnabled)
                description("只记录任务编号、派发与回执状态，不含截图、语音或输入内容。仅供核对，无法接续任务。")
                HStack {
                    Button("核对最近任务") {
                        do { model.status = try ActionLogs.local.latest() }
                        catch { model.status = "没有可核实的动作日志" }
                    }.foregroundStyle(.tint)
                    Spacer()
                    Button("删除日志", role: .destructive) { confirmErase = true }
                        .foregroundStyle(.red).accessibilityLabel("删除动作日志")
                }
                .confirmationDialog("删除全部动作日志？删除后不能再用日志核实之前的派发。", isPresented: $confirmErase) {
                    Button("删除", role: .destructive) {
                        do { try ActionLogs.local.erase(); model.status = "动作日志已删除" }
                        catch { model.status = "无法删除动作日志" }
                    }
                }
            }
            SettingsGroup(verticalPadding: 12) {
                recordToggle("文字任务记录与接续", isOn: $model.recoveryEnabled)
                description("需已保存独立凭据。目标、工具参数和回执可能含敏感文字，不含图像、音频或密钥。动作日志合并保存，24 小时内可接续首轮提问。")
                HStack(spacing: 12) {
                    Button("接续待答问题") { model.resumeQuestion() }
                        .foregroundStyle(model.recoveryEnabled ? Color.accentColor : .secondary)
                        .disabled(!model.recoveryEnabled)
                    Button("核对记录") {
                        do { model.status = try ActionLogs.recovery.latest() }
                        catch { model.status = "没有可核实的执行记录" }
                    }
                    .foregroundStyle(.tint).accessibilityLabel("核对执行记录")
                    Spacer()
                    Button("删除记录", role: .destructive) { confirmRecoveryErase = true }
                        .foregroundStyle(.red).accessibilityLabel("删除执行记录")
                }
                .confirmationDialog("删除所有执行记录及其中的动作日志？", isPresented: $confirmRecoveryErase) {
                    Button("删除", role: .destructive) {
                        do { try ActionLogs.recovery.erase(); model.status = "执行记录已删除" }
                        catch { model.status = "无法删除执行记录" }
                    }
                }
            }
            Spacer(minLength: 0)
            if !status.isEmpty {
                Text(verbatim: status).font(.callout).textSelection(.enabled)
            }
            Label("开关立即生效。记录保存在本机，需手动删除。", systemImage: "lock")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18).padding(.vertical, 15)
        .buttonStyle(.plain)
        .disabled(model.busy)
    }

    private func recordToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title).font(.system(size: 14, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small)
    }

    @ViewBuilder
    private func description(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).lineSpacing(2)
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.top, 6).padding(.bottom, 10)
        Divider().padding(.bottom, 10)
    }
}
