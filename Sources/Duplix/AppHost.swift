import SwiftUI
import AppKit
import Carbon
import Combine
import DuplixCore

@MainActor final class Host: NSObject, NSApplicationDelegate {
    let model = Assistant(loadSettings: !CommandLine.arguments.contains("--panel-test"))
    let reviews = ReviewBoard(policy: .local)
    private var companion: CompanionPipe?
    private var companionMenu: NSMenuItem?

    @objc private func disconnectCompanion() {
        companion?.revoke()
        companion = nil
        companionMenu?.isHidden = true
    }

    private func offerCompanion() {
        guard CommandLine.arguments.dropFirst().first == "--companion-stdio" else { return }
        let alert = NSAlert()
        alert.messageText = "允许本次 G2 本机连接？"
        alert.informativeText = "启动此应用的本机程序可以代表你提交任务、回答问题、查看文字结果及停止它发起的任务。只在你主动启动了可信的 G2 桥接时允许。敏感操作仍须在 Mac 确认。隐藏面板或锁屏将断开。"
        alert.addButton(withTitle: "拒绝")
        alert.addButton(withTitle: "允许本次连接")
        guard alert.runModal() == .alertSecondButtonReturn else {
            FileHandle.standardOutput.write(Data("{\"revoked\":true}\n".utf8))
            return
        }
        let pipe = CompanionPipe(Companion(model: model), model: model) { [weak self] action in
            guard let self else { return false }
            return action == "stop" || (self.panel.isVisible && self.panel.occlusionState.contains(.visible))
        }
        model.onRevokeConsent = { [weak self] in self?.disconnectCompanion() }
        companion = pipe
        companionMenu?.isHidden = false
        Task {
            await pipe.serve()
            if self.companion === pipe { self.disconnectCompanion() }
        }
    }
    private var reviewWindow: NSWindow?
    private var reviewClose: AnyCancellable?

    @objc private func openReviews() {
        if reviewWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ReviewWindow(model: reviews)))
            window.title = "Duplix · 待评审"
            window.isReleasedWhenClosed = false
            window.center()
            reviewWindow = window
            reviewClose = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
                .sink { [weak self] _ in
                    self?.reviews.close()
                    self?.reviewWindow = nil
                }
        }
        NSApp.activate(ignoringOtherApps: true)
        reviewWindow?.makeKeyAndOrderFront(nil)
    }
    let panel = CommandPanel(contentRect: NSRect(x: 0, y: 0, width: 396, height: 58),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    lazy var overlays = OverlayController(panel: panel, model: model)
    private var statusItem: NSStatusItem?
    private var yieldFocusGraceUntil: ContinuousClock.Instant?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private(set) lazy var inputMonitor = InputMonitor(interruption: model.interruption, sharedPointer: model.sharedPointer)
    private var watchers: Set<AnyCancellable> = []

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.menuBarIcon(busy: false)
        item.button?.toolTip = "Duplix"
        let menu = NSMenu()
        let toggle = NSMenuItem(title: "显示 / 隐藏 Duplix", action: #selector(togglePanel), keyEquivalent: "d")
        toggle.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(toggle)
        menu.addItem(withTitle: "模型设置…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "本地评审查询…", action: #selector(openReviews), keyEquivalent: "")
        menu.addItem(withTitle: "运行历史…", action: #selector(openHistoryAction), keyEquivalent: "")
        companionMenu = menu.addItem(withTitle: "断开 G2 本机连接", action: #selector(disconnectCompanion), keyEquivalent: "")
        companionMenu?.isHidden = true
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Duplix", action: #selector(quitAction), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
        item.menu = menu
        statusItem = item
    }

    /// Registers global Control+Option+D to summon/focus or hide the floating bar from any app.
    private func setupGlobalHotKey() {
        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let host = Unmanaged<Host>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { host.handleGlobalHotKey() }
                return noErr
            },
            1, &eventSpec, userData, &hotKeyHandler
        )
        guard status == noErr else { return }
        let hotKeyID = EventHotKeyID(signature: 0x44504C58, id: 1) // "DPLX"
        RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(controlKey | optionKey), hotKeyID,
                            GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func teardownGlobalHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let hotKeyHandler {
            RemoveEventHandler(hotKeyHandler)
            self.hotKeyHandler = nil
        }
    }

    private func handleGlobalHotKey() {
        if model.busy {
            panel.orderFrontRegardless()
            return
        }
        if !panel.isVisible || !panel.isKeyWindow {
            present(false)
        } else {
            hidePanel()
        }
    }

    private func panelCanFocus(busy: Bool, prompt: String, config: Bool, composing: Bool? = nil) -> Bool {
        !busy || !prompt.isEmpty || config || (composing ?? model.composing)
    }

    private func syncPanelFocusPolicy(busy: Bool? = nil, prompt: String? = nil, config: Bool? = nil, composing: Bool? = nil) {
        let canFocus = panelCanFocus(
            busy: busy ?? model.busy,
            prompt: prompt ?? model.prompt,
            config: config ?? model.config,
            composing: composing
        )
        panel.allowKey = canFocus
        if !canFocus {
            yieldFocus(allowKey: false)
        }
    }

    func yieldFocus(allowKey: Bool? = nil) {
        panel.allowKey = allowKey ?? panelCanFocus(busy: model.busy, prompt: model.prompt, config: model.config)
        guard panel.isKeyWindow || NSWorkspace.shared.frontmostApplication == NSRunningApplication.current else { return }
        yieldFocusGraceUntil = ContinuousClock.now + .milliseconds(500)
        let wasVisible = panel.isVisible
        panel.makeFirstResponder(nil)
        if wasVisible { panel.orderOut(nil) }
        if let front = NSWorkspace.shared.frontmostApplication, front != NSRunningApplication.current {
            front.activate()
        } else {
            NSApp.hide(nil)
        }
        if wasVisible { panel.orderFrontRegardless() }
        overlays.glows.forEach { $0.orderFrontRegardless() }
    }

    private(set) var historyWindow: NSWindow?

    private func openHistory() {
        guard !model.busy, !model.recording else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 690),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Duplix"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: HistoryView(store: model.historyStore))
        window.center()
        historyWindow?.close()
        historyWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func setupPanel() {
        model.showHistory = { [weak self] in self?.openHistory() }
        model.hidePanel = { [weak self] in self?.hidePanel() }
        model.quitApp = { [weak self] in self?.quit() }
        panel.title = "Duplix"
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isMovableByWindowBackground = true
        panel.hasShadow = false
        model.resizePanel = { [weak self] height in
            guard let self, let screen = panel.screen ?? NSScreen.main else { return }
            let top = panel.frame.maxY
            var frame = panel.frame
            frame.size.height = height
            frame.origin.y = max(screen.visibleFrame.minY, top - height)
            panel.setFrame(frame, display: true)
        }
        let host = FirstMouseHostingView(rootView: PanelView(model: model))
        host.sizingOptions = []
        panel.contentView = host
        if let screen = NSScreen.main {
            panel.setFrameTopLeftPoint(CGPoint(x: screen.visibleFrame.midX - 198, y: screen.visibleFrame.maxY - 10))
        }
        model.resizePanel?(model.config ? SettingsView.panelHeight(for: model.profile.service) : 58)
    }

    private func bindModel(monitorInput: Bool) {
        model.showPointer = { [weak self] in self?.overlays.pointer($0) }
        model.showResults = { [weak self] in self?.overlays.show($0) }
        model.yieldFocus = { [weak self] in self?.yieldFocus() }
        model.overlayContains = { [weak self] point in
            self?.overlays.ownOverlayQuartzFrames().contains { $0.contains(point) } ?? false
        }
        model.setOverlayPassThrough = { [weak self] enabled in
            self?.overlays.setOverlayPassThrough(enabled)
        }
        model.$busy.removeDuplicates().sink { [weak self] busy in
            if busy {
                self?.historyWindow?.close()
                self?.historyWindow = nil
                if monitorInput { self?.inputMonitor.start() }
            }
            self?.statusItem?.button?.image = Self.menuBarIcon(busy: busy)
            self?.inputMonitor.resetBaseline()
            self?.syncPanelFocusPolicy(busy: busy)
        }.store(in: &watchers)
        model.$busy.combineLatest(model.$takenOver, model.$composing)
            .map { $0 && !$1 && !$2 }
            .removeDuplicates()
            .sink { [weak self] in self?.overlays.glow($0) }
            .store(in: &watchers)
        model.$composing.removeDuplicates().sink { [weak self] composing in
            self?.syncPanelFocusPolicy(composing: composing)
            if composing { self?.panel.makeKey() }
        }.store(in: &watchers)
        model.$prompt.removeDuplicates().sink { [weak self] prompt in
            self?.syncPanelFocusPolicy(prompt: prompt)
        }.store(in: &watchers)
        model.$config.removeDuplicates().sink { [weak self] config in
            self?.syncPanelFocusPolicy(config: config)
        }.store(in: &watchers)
        inputMonitor.isBusy = { [weak self] in
            guard let self else { return false }
            return self.model.busy && !self.model.takenOver
        }
        inputMonitor.isPromptOpen = { [weak self] in !(self?.model.prompt.isEmpty ?? true) }
        inputMonitor.isPanelKey = { [weak self] in self?.panel.isKeyWindow ?? false }
        inputMonitor.ownWindowQuartzFrames = { [weak self] in
            self?.overlays.ownOverlayQuartzFrames() ?? []
        }
        inputMonitor.onDoubleEscape = { [weak self] in
            self?.model.clear()
            self?.overlays.show(nil)
        }
        inputMonitor.onTakeover = { [weak self] in self?.model.takeOver() }
        inputMonitor.onRestoreCursor = { [weak self] parked in
            self?.model.restoreCursor(to: parked)
        }
        if monitorInput { inputMonitor.start() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isPanelTest = CommandLine.arguments.contains("--panel-test")
        if !isPanelTest, let lease = try? DesktopLease() {
            try? ManualAccessibilityController.shared.attach(lease)
            withExtendedLifetime(lease) { ManualAccessibilityController.shared.restoreAfterCrash() }
        }
        if isPanelTest {
            model.historyStore = RunStore(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        }
        Task { [store = model.historyStore] in
            repeat {
                try? await store.prune()
                try? await Task.sleep(for: .seconds(86400))
            } while !Task.isCancelled
        }
        setupPanel()
        bindModel(monitorInput: !isPanelTest)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reset), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reset), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reset), name: .init("com.apple.screenIsLocked"), object: nil)
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let inYieldGrace = self.yieldFocusGraceUntil.map { ContinuousClock.now < $0 } ?? false
                if !inYieldGrace && !self.panel.occlusionState.contains(.visible) && (self.model.recording || self.model.busy || self.model.continuous) {
                    self.model.interrupt("面板不可见，已停止")
                }
                if !self.model.busy && self.overlays.marker.isVisible { self.overlays.pointer(nil) }
                self.model.poll()
            }
        }
        if isPanelTest {
            model.config = false
            present(false)
            runPanelSelfTest()
            return
        }
        setupStatusItem()
        setupGlobalHotKey()
        present(CommandLine.arguments.contains("--settings"))
        offerCompanion()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        present(false)
        return true
    }

    @objc private func togglePanel() {
        if panel.isVisible { hidePanel() } else { present(false) }
    }

    @objc private func openSettings() {
        present(true)
    }

    @objc private func openHistoryAction() {
        openHistory()
    }

    @objc private func quitAction() {
        quit()
    }

    private func present(_ settings: Bool) {
        if settings {
            model.clear()
            model.config = true
        } else if model.config {
            model.leaveSettings()
        }
        panel.allowKey = panelCanFocus(busy: model.busy, prompt: model.prompt, config: model.config)
        panel.orderFrontRegardless()
        if panel.allowKey { panel.makeKey() }
    }

    private func hidePanel() {
        disconnectCompanion()
        model.clear()
        overlays.show(nil)
        panel.orderOut(nil)
    }

    @objc func reset() {
        disconnectCompanion()
        reviewWindow?.close()
        model.clear()
        overlays.show(nil)
        historyWindow?.close()
        historyWindow = nil
        panel.orderOut(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        disconnectCompanion()
        reviews.close()
        teardownGlobalHotKey()
        inputMonitor.stop()
        model.interrupt()
        RunStore.flush()
        if !CommandLine.arguments.contains("--panel-test"), let lease = try? DesktopLease() {
            try? ManualAccessibilityController.shared.attach(lease)
            withExtendedLifetime(lease) { ManualAccessibilityController.shared.restoreAll() }
        }
        overlays.pointer(nil)
    }

    private func quit() {
        model.clear()
        NSApp.terminate(nil)
    }
}
