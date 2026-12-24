import SwiftUI
import AVFoundation
import DuplixCore

@MainActor final class Assistant: ObservableObject {
    @Published var profile: Profile {
        didSet {
            guard oldValue != profile else { return }
            if oldValue.service != profile.service || oldValue.region != profile.region ||
                oldValue.model != profile.model || oldValue.workspace != profile.workspace ||
                oldValue.baseURL != profile.baseURL || oldValue.compatibleAPI != profile.compatibleAPI {
                secret = ""
            }
            if config { status = "" }
        }
    }
    var editingGeneration: Int?
    @Published var config = false {
        didSet {
            guard oldValue != config, desktop != nil else { return }
            editingGeneration = nil
            guard config else { return }
            do {
                let source = try Source.read(.standard, store: .local)
                profile = source.profile
                editingGeneration = source.generation
            } catch {
                if let view = try? ConfigurationStore.local.view(), view.generation == 0 {
                    editingGeneration = 0
                    status = "旧配置损坏，请手动重新填写并保存。不会沿用旧授权。"
                } else { status = "无法读取当前配置，已暂停保存" }
            }
        }
    }
    @Published var secret = "" { didSet { if config { status = "" } } }
    @Published var minutes = 10 {
        didSet { if desktop != nil { UserDefaults.standard.set(minutes, forKey: "duplix.minutes.v1") } }
    }
    @Published var draft = "" { didSet { lastInput = Date() } }
    @Published var question = ""
    @Published var answer = ""
    @Published var status = ""
    @Published var busy = false
    @Published private(set) var composing = false
    @Published private(set) var takenOver = false
    @Published var recording = false
    @Published var continuous = false
    @Published var speak = false
    /// A question from the model that waits for the user.
    @Published var prompt = ""
    @Published private(set) var consentNeeded = false
    @Published private(set) var awaitingLocalApproval = false
    private var approval: CheckedContinuation<Bool, Never>?
    private var pendingRecipient: String?
    private let consentStore: UserDefaults
    static let consentKey = "duplix.approvedRecipient.v3"

    // Only the last recipient is approved. The legacy Boolean never grants access.
    var recipient: String? { profile.recipient }

    var hasConsent: Bool {
        guard let recipient else { return false }
        return consentStore.string(forKey: Self.consentKey) == recipient
    }
    @Published var elapsed = 0
    private var startedAt: Date?
    var onRevokeConsent: (() -> Void)?
    private var priorLog: ActionLogs.Reference?
    private var retryGoal: (task: UUID, text: String)?
    private(set) var taskID = UUID()
    private(set) var executionID = UUID()
    @Published private(set) var closing: UUID?
    private(set) var questionID: UUID?
    struct ResultItem {
        let id = UUID()
        let text: String
    }
    private(set) var resultItems = [ResultItem]()
    private var voiceRun: UUID?
    private var pendingProfile: Profile?
    private var pendingMinutes: Int?

    var canRetry: Bool {
        !busy && !recording && !config && !status.isEmpty && retryGoal != nil
    }

    @Published var journalEnabled = UserDefaults.standard.bool(forKey: "duplix.journal.v1") {
        didSet { UserDefaults.standard.set(journalEnabled, forKey: "duplix.journal.v1") }
    }
    @Published var recoveryEnabled = UserDefaults.standard.bool(forKey: "duplix.recovery.v1") {
        didSet { UserDefaults.standard.set(recoveryEnabled, forKey: "duplix.recovery.v1") }
    }
    var showHistory: (() -> Void)?
    var hidePanel: (() -> Void)?
    var quitApp: (() -> Void)?
    var historyStore = RunStore.local
    var historyEnabled: () -> Bool = { UserDefaults.standard.bool(forKey: "duplix.history") }
    private var history: RunRecorder?

    private func endHistory(_ state: String, _ message: String) {
        let id = epoch
        history?.end(state, message) { [weak self] in
            guard let self, self.epoch == id else { return }
            self.status = [self.status, "运行历史保存失败"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        history = nil
    }

    var resizePanel: ((CGFloat) -> Void)?
    var showPointer: ((CGPoint?) -> Void)?
    var showResults: ((ResultCard?) -> Void)?
    /// Give keyboard focus back to the user's app before Duplix types.
    var yieldFocus: (() -> Void)?
    /// Checks whether a global Quartz coordinate falls inside Duplix's own floating windows.
    var overlayContains: ((CGPoint) -> Bool)?
    /// Temporarily makes Duplix's floating windows click-through during synthetic pointer actions.
    var setOverlayPassThrough: ((Bool) -> Void)?

    let interruption = InputInterruption()
    let sharedPointer = SharedPointerState()
    private let mic: any AudioCapture
    private let recordingLimit: Duration
    private let speaker = AVSpeechSynthesizer()
    private let connect: @MainActor (Profile, String?) throws -> Conversation
    private let hands: Hands
    private let desktop: Desktop?
    private let eyes: Eyes
    private let permitted: () -> Bool
    private var task: Task<Void, Never>?
    private var connection: Conversation?
    @Published private var activeOperator: Operator?
    private var runProfile: Profile?
    private var micTimeout: Task<Void, Never>?
    private var reply: CheckedContinuation<String?, Never>?
    private var pending: Input?
    private var epoch = UUID()
    @Published private(set) var requesting = false
    private var voiceRequest = UUID()
    var requestMicrophone: () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }
    private var lastInput = Date()

    init(connect: @escaping @MainActor (Profile, String?) throws -> Conversation = { profile, draft in
             try Transport.connect(profile: profile, key: draft ?? Vault.secret(for: profile))
         },
         hands: Hands? = nil, eyes: Eyes? = nil, consentStore: UserDefaults = .standard,
         loadSettings: Bool = true,
         microphone: (any AudioCapture)? = nil, recordingLimit: Duration = .seconds(30),
         permitted: @escaping () -> Bool = { AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() }) {
        self.mic = microphone ?? Microphone()
        self.recordingLimit = recordingLimit
        self.connect = connect
        self.consentStore = consentStore
        let sharedAccessibility = AccessibilityContext()
        if let hands {
            self.hands = hands
            self.desktop = nil
        } else {
            let desktop = Desktop(sharedPointer: sharedPointer, accessibility: sharedAccessibility)
            self.hands = desktop
            self.desktop = desktop
        }
        self.eyes = eyes ?? Screen(accessibility: sharedAccessibility)
        self.permitted = permitted
        profile = loadSettings ? Self.savedProfile() : Profile()
        if loadSettings && desktop != nil {
            do {
                let source = try Source.read(.standard, store: .local)
                let selected = UserDefaults.standard.object(forKey: "duplix.minutes.v1") as? Int ??
                    source.importedMinutes ?? source.legacyMinutes ?? 10
                minutes = [5, 10, 20].contains(selected) ? selected : 10
                if source.legacyMinutes != nil {
                    status = "已读取 0.4.0 设置，请重新核对密钥并保存，旧授权不会自动沿用"
                }
            } catch { status = "无法核实原模型设置，请先修复配置" }
        }
        if let ownedDesktop = desktop {
            ownedDesktop.showPointer = { [weak self] in self?.showPointer?($0) }
            ownedDesktop.checkPointerValid = { [interruption] in interruption.isActiveActionValid() }
            ownedDesktop.yieldFocus = { [weak self] in self?.yieldFocus?() }
            ownedDesktop.overlayContains = { [weak self] in self?.overlayContains?($0) ?? false }
            ownedDesktop.setOverlayPassThrough = { [weak self] in self?.setOverlayPassThrough?($0) }
        }
    }

    func restoreCursor(to point: CGPoint) {
        desktop?.restoreCursor(to: point)
    }

    /// Sends one synthetic text turn. Never screen content.
    func testConnection() {
        guard !busy else { return }
        if let issue = configurationIssue { status = issue; return }
        busy = true
        status = "正在测试连接…"
        schedule { assistant, id in
            var message = "文字往返成功"
            do {
                let transport = try assistant.connect(assistant.profile, assistant.secret.isEmpty ? nil : assistant.draftKey)
                assistant.connection = transport
                defer { transport.close() }
                try await transport.testRoundTrip()
            } catch {
                message = Self.explain(error)
            }
            guard id == assistant.epoch else { return }
            assistant.connection = nil
            assistant.busy = false
            assistant.status = message
        }
    }

    // A cancelled task must unwind its action and AX cleanup before a new task reuses them.
    private func schedule(_ body: @escaping @MainActor (Assistant, UUID) async -> Void) {
        let previous = task
        let id = epoch
        task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.epoch == id else { return }
            await body(self, id)
        }
    }

    // MARK: Lifecycle

    func clear() {
        interrupt("")
        draft = ""
        question = ""
        priorLog = nil
        retryGoal = nil
        answer = ""
        secret = ""
        status = ""
        showResults?(nil)
        lastInput = Date()
    }

    private func releaseSession() {
        if voiceRun != nil {
            voiceRequest = UUID()
            voiceRun = nil
            micTimeout?.cancel()
            requesting = false
            mic.stop()
            recording = false
        }
        connection?.close()
        connection = nil
        if activeOperator?.unsafeToRepeat == true { retryGoal = nil }
        activeOperator = nil
        runProfile = nil
        composing = false
        takenOver = false
        hands.releaseAll()
        desktop?.restoreParkedCursor()
        interruption.reset()
        busy = false
        startedAt = nil
        elapsed = 0
        showPointer?(nil)
        setOverlayPassThrough?(false)
    }

    func interrupt(_ reason: String = "已停止", failed: Bool = false) {
        epoch = UUID()
        if busy, let task {
            let id = executionID
            closing = id
            Task { [weak self] in
                await task.value
                if self?.closing == id { self?.closing = nil }
            }
        }
        task?.cancel()
        releaseSession()
        micTimeout?.cancel()
        requesting = false
        mic.stop()
        recording = false
        continuous = false
        speaker.stopSpeaking(at: .immediate)
        let waiting = reply
        questionID = nil
        reply = nil
        let decision = approval
        approval = nil
        awaitingLocalApproval = false
        decision?.resume(returning: false)
        prompt = ""
        waiting?.resume(returning: nil)
        pending = nil
        pendingRecipient = nil
        consentNeeded = false
        status = reason
        lastInput = Date()
        endHistory(failed ? "失败" : "已停止", reason)
    }

    func poll() {
        if busy, let startedAt {
            let secs = max(0, Int(Date().timeIntervalSince(startedAt)))
            if secs != elapsed { elapsed = secs }
        }
        if continuous && recording && mic.ended { endVoice() }
        if !config && !busy && Date().timeIntervalSince(lastInput) > 300 { clear() }
    }

    func retry() {
        guard canRetry, let retryGoal else { return }
        do { try priorLog?.verify(task: retryGoal.task) }
        catch { status = "无法核实上次执行，已停止重试"; return }
        start(.text(retryGoal.text), task: retryGoal.task)
    }

    // MARK: Tasks

    var canInterject: Bool {
        busy && activeOperator != nil && !config && prompt.isEmpty && !awaitingLocalApproval &&
            !recording && !requesting && !composing
    }

    private func holdForUser(_ op: Operator) {
        op.holdForUser()
        hands.releaseAll()
        desktop?.restoreParkedCursor()
        showPointer?(nil)
        setOverlayPassThrough?(false)
        retryGoal = nil
    }

    func beginInterjection() {
        guard canInterject, let activeOperator else { return }
        if !takenOver { holdForUser(activeOperator) }
        composing = true
        status = "已暂停 · 输入补充后回车发送，Esc 取消"
    }

    func takeOver() {
        guard busy, !takenOver, prompt.isEmpty, !awaitingLocalApproval else { return }
        guard runProfile != nil else { interrupt("已停止"); return }
        if voiceRun != nil { abandonSupplement() }
        if !composing, let activeOperator { holdForUser(activeOperator) }
        takenOver = true
        composing = false
        retryGoal = nil
        status = "你已接管 · 点 ▶ 继续，或输入补充后回车"
        history?.add("用户接管")
    }

    func cancelInterjection() {
        guard composing else { return }
        draft = ""
        if takenOver { composing = false; return }
        continueTask()
    }

    func sendInterjection() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard composing || takenOver, !text.isEmpty else { return }
        continueTask(update: text)
    }

    func resumeTask() {
        guard takenOver, !composing else { return }
        continueTask()
    }

    private func continueTask(update: String? = nil) {
        guard busy, prompt.isEmpty, !awaitingLocalApproval else { return }
        guard profile == runProfile, hasConsent, permitted() else {
            interrupt("模型、授权或系统权限已变更，任务已停止")
            return
        }
        var message = takenOver ? "I have handed control back to you." : "Continue the current task."
        message += " Check the latest screen and previous results. Only do unfinished work. Do not repeat completed actions."
        if let update {
            message += "\nUpdated instructions:\n" + update
            history?.add("补充指令")
        }
        if takenOver { history?.add("继续任务") }
        draft = ""
        composing = false
        takenOver = false
        interruption.reset()
        yieldFocus?()
        status = update == nil ? "正在重新查看屏幕…" : "已收到补充，正在调整…"
        activeOperator?.continueAfterInput(message)
    }

    /// The text bar: answers a pending question, otherwise starts a new goal.
    func submit() {
        guard !awaitingLocalApproval else { return }
        if busy && prompt.isEmpty { sendInterjection(); return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        if !prompt.isEmpty { answerPrompt(text); return }
        start(.text(text))
    }

    func answerPrompt(_ text: String) {
        guard !awaitingLocalApproval else { return }
        let waiting = reply
        questionID = nil
        reply = nil
        prompt = ""
        yieldFocus?()
        waiting?.resume(returning: text)
    }

    func resolveLocalApproval(_ allow: Bool) {
        guard let decision = approval else { return }
        guard allow else { interrupt("已拒绝操作，任务已停止"); return }
        approval = nil
        awaitingLocalApproval = false
        prompt = ""
        yieldFocus?()
        decision.resume(returning: true)
    }

    private func confirmLocally(_ message: String) async -> Bool {
        guard busy, !Task.isCancelled, approval == nil, reply == nil else { return false }
        showPointer?(nil)
        desktop?.restoreParkedCursor()
        return await withCheckedContinuation { decision in
            approval = decision
            awaitingLocalApproval = true
            prompt = message
        }
    }

    func acceptConsent() {
        guard consentNeeded, let pending else { return }
        guard let recipient, recipient == pendingRecipient, pendingProfile == profile, pendingMinutes == minutes else {
            interrupt("接收方已变更，请重新提交任务")
            return
        }
        consentStore.set(recipient, forKey: Self.consentKey)
        consentNeeded = false
        self.pending = nil
        start(pending, task: taskID)
    }

    func revokeConsent() {
        onRevokeConsent?()
        consentStore.removeObject(forKey: Self.consentKey)
        consentStore.removeObject(forKey: "duplix.approvedRecipient.v2")
        consentStore.removeObject(forKey: "duplix.consent")
        if consentNeeded || busy || recording { interrupt() }
    }

    func resumeQuestion() {
        guard recoveryEnabled, !busy, !recording, hasConsent, permitted(), secret.isEmpty else {
            status = "请先确认当前模型、共享授权和系统权限"
            return
        }
        do {
            let settings = try ConfigurationStore.local.view()
            guard !settings.disabled, try settings.current?.profile == profile else { throw Failure.key }
            _ = try Vault.secret(for: profile)
            let lease = try DesktopLease()
            guard let selected = settings.selection else { throw Failure.key }
            let compatible = Set(settings.authorized.compactMap { key, value in
                (try? value.profile) == profile ? key : nil
            })
            let (task, id, run) = try ActionLogs.recovery.resume(binding: selected, configuration: .local, compatible: compatible)
            withExtendedLifetime(lease) {}
            guard let goal = run.restored?.goal else { throw Failure.protocolError }
            config = false
            start(.text(goal), task: task, recovery: (id, run))
        } catch { status = "无法核实待答任务或配置，未续跑" }
    }

    func start(_ input: Input, task: UUID = UUID(), recovery: (UUID, EmbeddedRun)? = nil) {
        if let issue = configurationIssue { status = "右键打开模型设置 · " + issue; return }
        if desktop != nil && profile.credentialID == nil {
            status = "请先在模型设置中核对接收方和密钥并保存"
            return
        }
        let auto = continuous
        interrupt("")
        if taskID != task { priorLog = nil }
        taskID = task
        executionID = recovery?.0 ?? UUID()
        resultItems = []
        if case .text(let goal) = input {
            question = goal
            retryGoal = recovery == nil ? (taskID, goal) : nil
        } else {
            question = "语音指令"
            retryGoal = nil
        }
        answer = ""
        showResults?(nil)
        guard hasConsent else {
            pending = input
            pendingRecipient = recipient
            pendingProfile = profile
            pendingMinutes = minutes
            consentNeeded = true
            return
        }
        guard permitted() else {
            let ax = AXIsProcessTrusted()
            let screen = CGPreflightScreenCaptureAccess()
            if !ax {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            if !screen { CGRequestScreenCaptureAccess() }
            let missing = [ax ? nil : "辅助功能", screen ? nil : "屏幕录制"].compactMap { $0 }
            let label = missing.isEmpty ? "辅助功能与屏幕录制" : missing.joined(separator: "与")
            status = "需要\(label)权限。若系统设置中已开启，请先点「-」移除旧条目再重新添加。"
            return
        }
        if case .audio = input, !profile.service.isRealtime {
            status = "当前模型暂不支持语音输入，请直接输入文字"
            return
        }
        let approvedProfile = profile
        let approvedSeconds = minutes * 60
        let logActions = desktop != nil && journalEnabled
        let retain = desktop != nil && recoveryEnabled && approvedProfile.credentialID != nil && {
            if case .text = input { return true }
            return false
        }()
        (eyes as? Screen)?.maxBytes = approvedProfile.service == .qwen ? 180_000 : 360_000
        if historyEnabled() {
            history = RunRecorder(store: historyStore, goal: question, profile: profile)
        }
        runProfile = approvedProfile
        busy = true
        startedAt = Date()
        elapsed = 0
        status = "正在连接…"
        yieldFocus?()
        schedule { assistant, id in
            do {
                guard assistant.profile == approvedProfile, assistant.hasConsent else {
                    assistant.interrupt("接收方或授权已变更，请重新提交任务")
                    return
                }
                var stamp: String?
                if assistant.desktop != nil {
                    let settings = try ConfigurationStore.local.view()
                    stamp = recovery?.1.binding ?? settings.selection
                    guard let stamp, let selected = settings.authorized[stamp],
                          try selected.profile == approvedProfile,
                          try selected.credential_ref == Vault.account(approvedProfile) else {
                        throw Failure.stalled("模型配置或凭据已变更，请重新核对设置")
                    }
                }
                let conversation = try assistant.connect(approvedProfile, nil)
                assistant.connection = conversation
                let op = Operator(conversation: conversation, hands: assistant.hands, eyes: assistant.eyes, seconds: approvedSeconds,
                                  interruption: assistant.interruption)
                op.taskID = task
                op.runID = assistant.executionID
                op.reconnect = { [weak assistant] in
                    guard let assistant, assistant.epoch == id, assistant.hasConsent,
                          assistant.profile == approvedProfile else { throw Failure.interrupted }
                    let fresh = try assistant.connect(approvedProfile, nil)
                    assistant.connection = fresh
                    return fresh
                }
                if let stamp {
                    op.selection = (.local, stamp)
                    op.authorize = { [weak assistant] in
                        guard let assistant, assistant.epoch == id, assistant.hasConsent else { throw Failure.interrupted }
                        let view = try ConfigurationStore.local.view()
                        guard let binding = view.authorized[stamp], try binding.profile == approvedProfile,
                              try binding.credential_ref == Vault.account(approvedProfile) else { throw Failure.key }
                    }
                }
                if let recovery { op.recovery = recovery }
                else if retain {
                    op.recoverable = true
                    op.journal = try ActionLogs.recovery.prepare(task: task, run: op.runID)
                } else if logActions {
                    op.journal = try ActionLogs.local.prepare(task: task, run: op.runID)
                }
                op.previous = assistant.priorLog
                op.didCreate = { [weak assistant, weak op] in
                    guard let assistant, assistant.epoch == id, let op else { return }
                    assistant.priorLog = op.journal.map { ActionLogs.Reference(file: $0, run: op.runID) }
                }
                op.history = assistant.history
                assistant.activeOperator = op
                if assistant.takenOver { assistant.holdForUser(op) }
                op.ask = { [weak assistant] question in await assistant?.ask(question) }
                op.confirm = { [weak assistant] message in
                    guard let assistant, assistant.epoch == id else { return false }
                    return await assistant.confirmLocally(message)
                }
                op.progress = { [weak assistant] step, text in
                    guard let assistant, assistant.epoch == id, !assistant.composing, !assistant.takenOver else { return }
                    assistant.status = step == 0 ? text : "第 \(step) 步 · \(text)"
                }
                let outcome = try await op.run(input)
                guard id == assistant.epoch else { return }
                assistant.finish(outcome, resumeVoice: auto)
            } catch {
                guard id == assistant.epoch else { return }
                assistant.interrupt(Self.explain(error), failed: true)
            }
        }
    }

    private func ask(_ question: String) async -> String? {
        showPointer?(nil)
        desktop?.restoreParkedCursor()
        questionID = UUID()
        prompt = question
        return await withCheckedContinuation { reply = $0 }
    }

    private func finish(_ outcome: Outcome, resumeVoice: Bool) {
        releaseSession()
        status = ""
        lastInput = Date()
        switch outcome {
        case .answer(let text): answer = text
        case .finished(let message, let card):
            answer = message
            resultItems = (card?.items ?? []).map { ResultItem(text: $0) }
            showResults?(card)
        }
        endHistory("已完成", answer)
        if speak && !answer.isEmpty { speaker.speak(AVSpeechUtterance(string: answer)) }
        if resumeVoice { beginVoice(automatic: true) }
    }

    // MARK: Voice

    /// Starts listening. While a task runs, speech steers it instead of replacing it.
    func beginVoice(automatic: Bool = false) {
        guard !takenOver, !composing else { return }
        guard profile.service.isRealtime else {
            status = "当前模型暂不支持语音输入，请直接输入文字"
            return
        }
        guard !requesting, !recording, !busy || activeOperator != nil else { return }
        let steering = busy && activeOperator != nil
        voiceRun = steering ? activeOperator?.runID : nil
        if steering { activeOperator?.beginSupplement() }
        if !steering && (recording || !automatic) { interrupt("") }
        lastInput = Date()
        continuous = automatic
        requesting = true
        let id = epoch
        let request = UUID()
        voiceRequest = request
        Task {
            let granted = await requestMicrophone()
            guard id == epoch, request == voiceRequest, requesting,
                  !steering || (busy && activeOperator != nil && voiceRun == activeOperator?.runID) else { return }
            requesting = false
            guard granted else {
                if steering { interrupt("无法取得补充语音，任务已停止") }
                else { status = "麦克风不可用，仍可输入文字" }
                return
            }
            do {
                try mic.start(rate: Wire(profile).rate, automatic: automatic)
                recording = true
                if !steering { status = automatic ? "正在听 · 说完自动发送" : "正在录音" }
                micTimeout = Task {
                    try? await Task.sleep(for: recordingLimit)
                    if !Task.isCancelled && recording {
                        if steering { interrupt("补充录音超时，任务已停止") }
                        else { mic.stop(); recording = false }
                    }
                }
            } catch {
                if steering { interrupt("无法取得补充语音，任务已停止") }
                else { status = "无法启动麦克风" }
            }
        }
    }

    func abandonSupplement() {
        guard let voiceRun, let op = activeOperator, op.runID == voiceRun else { return }
        voiceRequest = UUID()
        requesting = false
        micTimeout?.cancel()
        mic.stop()
        recording = false
        continuous = false
        self.voiceRun = nil
        op.abandonSupplement()
        status = "已放弃本次补充"
    }

    func endVoice() {
        if requesting && voiceRun != nil { interrupt("已取消补充录音，任务已停止"); return }
        requesting = false
        guard recording else { return }
        recording = false
        micTimeout?.cancel()
        let recordingRun = voiceRun
        voiceRun = nil
        guard let bytes = mic.stop() else { interrupt("录音过短或不可用，请重试"); return }
        if let recordingRun {
            guard recordingRun == activeOperator?.runID, steer(bytes) else {
                interrupt("原任务已结束，补充语音已丢弃")
                return
            }
            if continuous { beginVoice(automatic: true) }
            return
        }
        start(.audio(bytes))
    }

    /// Speech during a task updates it instead of replacing it.
    @discardableResult func steer(_ audio: Data) -> Bool {
        guard profile.service.isRealtime, busy, !composing, !takenOver, let activeOperator else { return false }
        activeOperator.say(audio)
        status = "已收到补充，会在下一步生效"
        return true
    }
}
