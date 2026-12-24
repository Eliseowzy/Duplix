import SwiftUI
import DuplixCore

private struct DragGrip: View {
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 3) {
                    Circle().frame(width: 2.6, height: 2.6)
                    Circle().frame(width: 2.6, height: 2.6)
                }
            }
        }
        .foregroundStyle(.secondary.opacity(hovering ? 0.9 : 0.42))
        .padding(.vertical, 8).padding(.leading, 2).padding(.trailing, 4)
        .contentShape(Rectangle())
        .onHover { inside in
            guard inside != hovering else { return }
            hovering = inside
            if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
        }
        .onDisappear {
            guard hovering else { return }
            hovering = false
            NSCursor.pop()
        }
        .help("拖动位置")
    }
}

struct PanelView: View {
    @ObservedObject var model: Assistant
    @FocusState private var editingUpdate: Bool

    private var caption: String { model.status.isEmpty ? model.answer : model.status }
    private var height: CGFloat {
        if model.config { return SettingsView.panelHeight(for: model.profile.service) }
        if model.consentNeeded { return 300 }
        if model.awaitingLocalApproval { return 230 }
        if !model.prompt.isEmpty { return 190 }
        if model.busy || !caption.isEmpty { return 154 }
        return 58
    }

    private var elapsedLabel: String {
        let m = model.elapsed / 60
        let s = model.elapsed % 60
        return String(format: "%d:%02d", m, s)
    }

    private func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.config {
                SettingsView(model: model)
            } else {
                bar
                if model.consentNeeded {
                    consent.padding(.horizontal, 16).padding(.bottom, 12)
                } else if model.awaitingLocalApproval {
                    localApproval.padding(.horizontal, 16).padding(.bottom, 12)
                } else if !model.prompt.isEmpty {
                    question.padding(.horizontal, 16).padding(.bottom, 12)
                } else if model.busy || !caption.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        if model.busy && !model.composing && !model.takenOver {
                            ProgressView().controlSize(.small).padding(.top, 2)
                        }
                        ScrollView {
                            Text(verbatim: caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if model.busy {
                            Text(elapsedLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                        } else if !model.recording {
                            HStack(spacing: 8) {
                                if model.canRetry {
                                    Button { model.retry() } label: { Image(systemName: "arrow.clockwise") }
                                        .buttonStyle(.plain)
                                        .help("重试「\(model.question)」")
                                        .accessibilityLabel("重试")
                                }
                                Button { model.answer = ""; model.status = "" } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain)
                                    .help("关闭提示")
                            }
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 12)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: height == 58 ? 25 : 18))
        .padding(4)
        .onChange(of: height, initial: true) { _, h in model.resizePanel?(h) }
    }

    private var placeholder: String {
        if model.awaitingLocalApproval { return "等待本机确认" }
        if !model.prompt.isEmpty { return "回复 Duplix…" }
        if model.composing || model.takenOver { return "补充或修改要求，回车发送…" }
        if (model.busy || model.consentNeeded) && !model.question.isEmpty { return model.question }
        return "让 Duplix 替你操作电脑…"
    }

    private var bar: some View {
        HStack(spacing: 10) {
            DragGrip()
            TextField(placeholder, text: $model.draft)
                .font(.system(size: 16, weight: .medium)).textFieldStyle(.plain)
                .disabled(model.awaitingLocalApproval || model.consentNeeded || (model.busy && model.prompt.isEmpty && !model.composing))
                .focused($editingUpdate)
                .onChange(of: model.composing) { _, c in if c { editingUpdate = true } }
                .onSubmit { model.submit() }
                .onExitCommand { if model.composing { model.cancelInterjection() } }
                .overlay {
                    if model.busy && model.prompt.isEmpty && !model.composing && !model.awaitingLocalApproval {
                        Color.clear.contentShape(Rectangle()).onTapGesture { model.beginInterjection() }
                    }
                }
            if model.busy && (model.recording || model.requesting) {
                Button { model.abandonSupplement() } label: { Image(systemName: "mic.slash") }.help("放弃本次补充，继续原任务")
            }
            if model.recording {
                Button { model.endVoice() } label: { Image(systemName: "mic.fill").foregroundStyle(.red) }.help("说完了")
            } else if model.busy && !model.requesting && !model.takenOver && !model.composing && model.profile.service.isRealtime && !model.awaitingLocalApproval {
                Button { model.beginVoice() } label: { Image(systemName: "mic") }.help("边做边说 · 补充或修改要求")
            }
            if model.busy {
                if model.prompt.isEmpty && !model.awaitingLocalApproval {
                    if (model.composing || model.takenOver) && !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button { model.sendInterjection() } label: { Image(systemName: "arrow.up.circle.fill") }
                            .help("发送并继续 · 回车")
                    } else if model.takenOver {
                        Button { model.resumeTask() } label: { Image(systemName: "play.circle.fill") }
                            .help("查看当前屏幕后继续")
                    } else {
                        Button { model.takeOver() } label: { Image(systemName: "pause.circle.fill") }
                            .help("接管 · 暂停任务，自己操作电脑")
                    }
                }
                Button { model.interrupt("已停止") } label: { Image(systemName: "stop.circle.fill") }.help("停止 · 也可双按 Esc")
            } else if !model.consentNeeded {
                if model.profile.service.isRealtime && !model.recording && model.draft.isEmpty {
                    Button { model.beginVoice(automatic: true) } label: { Image(systemName: "mic") }.help("连续语音 · 说完自动发送")
                } else {
                    Button { model.submit() } label: { Image(systemName: "arrow.up.circle.fill") }
                }
            }
            if !model.busy && !model.recording && !model.consentNeeded {
                Button { model.showHistory?() } label: { Image(systemName: "clock.arrow.circlepath") }
                    .help("运行历史").accessibilityLabel("运行历史")
            }
            Button { model.hidePanel?() } label: { Image(systemName: "xmark").font(.caption) }.help("隐藏面板")
        }
        .font(.title3).buttonStyle(.plain).padding(.leading, 12).padding(.trailing, 18).frame(height: 50)
        .contentShape(Capsule())
        .contextMenu {
            if !AXIsProcessTrusted() {
                Button("打开系统设置 · 辅助功能") {
                    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                    _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                    openPrivacyPane("Privacy_Accessibility")
                    model.status = "授权辅助功能后请重新打开 Duplix"
                }
            }
            if !CGPreflightScreenCaptureAccess() {
                Button("打开系统设置 · 屏幕录制") {
                    CGRequestScreenCaptureAccess()
                    openPrivacyPane("Privacy_ScreenCapture")
                    model.status = "授权屏幕录制后请重新打开 Duplix"
                }
            }
            Toggle("朗读答复", isOn: $model.speak).disabled(model.continuous)
            Picker("单次任务时长", selection: $model.minutes) {
                ForEach([5, 10, 20], id: \.self) { Text("\($0) 分钟").tag($0) }
            }.disabled(model.busy)
            Button("运行历史") { model.showHistory?() }.disabled(model.busy || model.recording || model.consentNeeded)
            Button("模型设置") { model.clear(); model.config = true }
            Button("清空对话") { model.clear() }
            Button("撤销电脑操作授权") { model.revokeConsent(); model.status = "下次运行前会再次询问" }
            Divider()
            Button("退出 Duplix") { model.quitApp?() }
        }
    }

    private var consent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("允许 Duplix 共享屏幕并操作键鼠？").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    Text(verbatim: model.recipient ?? "接收方不可用").bold()
                    Text(verbatim: "模型 ID · \(model.profile.model)")
                    Text("任务指令、屏幕截图、网址、选中文本、控件内容和操作结果可能发给上述服务。")
                    if model.profile.service.isRealtime {
                        Text("使用语音时还会发送录音。连续语音模式下，答复后会恢复聆听。")
                    }
                    Text("请关闭敏感窗口。双按 Esc 可停止任务。授权会保留到接收方变更或你右键撤销授权为止。")
                }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("取消") { model.interrupt("") }
                Button("同意并开始") { model.acceptConsent() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var localApproval: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本机安全确认 · 仅允许本次操作").font(.headline)
            ScrollView {
                Text(verbatim: model.prompt).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("请核对目标和屏幕内容。拒绝将停止整个任务。").font(.callout)
            HStack {
                Button("拒绝并停止") { model.resolveLocalApproval(false) }
                Spacer()
                Button("仅允许这一次") { model.resolveLocalApproval(true) }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var question: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView { Text(verbatim: model.prompt).font(.headline).frame(maxWidth: .infinity, alignment: .leading) }
            Text("可在上方输入回复，或直接选择：").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("停止任务") { model.interrupt("已停止") }
                Spacer()
                Button("不允许") { model.answerPrompt("No. The user did not approve this.") }
                Button("允许") { model.answerPrompt("Yes, approved.") }.buttonStyle(.borderedProminent)
            }
        }
    }
}
