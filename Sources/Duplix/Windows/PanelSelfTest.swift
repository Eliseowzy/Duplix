import SwiftUI
import DuplixCore

extension Host {
    func runPanelSelfTest() {
        // A background runner can exercise the panel responder directly.
        // Keep the default end-to-end application shortcut check separate.
        let windowOnly = CommandLine.arguments.contains("--window-events")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard self.panel.isVisible, self.panel.frame.height == 58, self.panel.contentView?.frame.width ?? 0 >= 360 else {
                let frame = self.panel.frame
                let message = "Panel setup failed (visible=\(self.panel.isVisible), width=\(frame.width), height=\(frame.height))\n"
                FileHandle.standardError.write(Data(message.utf8))
                exit(2)
            }
            guard self.panel.contentView?.acceptsFirstMouse(for: nil) == true else { exit(12) }
            var panelDragged = false
            self.panel.beginDrag = { _ in panelDragged = true }
            if let gripDown = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 18, y: 29), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: self.panel.windowNumber,
                                                 context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
               let gripUp = NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 18, y: 29), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime + 0.01, windowNumber: self.panel.windowNumber,
                                               context: nil, eventNumber: 2, clickCount: 1, pressure: 0),
               let rightClick = NSEvent.mouseEvent(with: .rightMouseDown, location: CGPoint(x: 18, y: 29), modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: self.panel.windowNumber,
                                                   context: nil, eventNumber: 3, clickCount: 1, pressure: 1) {
                self.panel.sendEvent(gripDown)
                self.panel.sendEvent(gripUp)
                guard panelDragged, self.panel.contentView?.menu(for: rightClick) != nil else { exit(13) }
            } else { exit(13) }
            panelDragged = false
            if let fieldDown = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 140, y: 29), modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime + 0.03, windowNumber: self.panel.windowNumber,
                                                  context: nil, eventNumber: 4, clickCount: 1, pressure: 1),
               let fieldUp = NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 140, y: 29), modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime + 0.04, windowNumber: self.panel.windowNumber,
                                                context: nil, eventNumber: 5, clickCount: 1, pressure: 0) {
                self.panel.sendEvent(fieldDown)
                self.panel.sendEvent(fieldUp)
                guard !panelDragged else { exit(14) }
            } else { exit(14) }
            self.panel.beginDrag = nil
            if !(self.panel.firstResponder is NSTextView) { self.panel.selectNextKeyView(nil) }
            guard let editor = self.panel.firstResponder as? NSTextView,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                               timestamp: 0, windowNumber: self.panel.windowNumber, context: nil,
                                               characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0) else { exit(3) }
            self.panel.makeKey()
            guard windowOnly || (self.panel.isKeyWindow && NSApp.keyWindow === self.panel) else {
                let diagnostic = "No key panel (appActive=\(NSApp.isActive), key=\(self.panel.isKeyWindow), allowKey=\(self.panel.allowKey))\n"
                FileHandle.standardError.write(Data(diagnostic.utf8))
                exit(21)
            }
            editor.insertText("打开 Duplix", replacementRange: editor.selectedRange())
            if windowOnly {
                guard self.panel.performKeyEquivalent(with: event) else { exit(23) }
                FileHandle.standardOutput.write(Data("Window responder only, application delivery untested\n".utf8))
            } else { NSApp.sendEvent(event) }
            let selection = editor.selectedRange()
            guard selection.location == 0, selection.length == editor.string.utf16.count,
                  selection.length > 0 else {
                let message = "Select all failed (active=\(NSApp.isActive), length=\(editor.string.utf16.count), selected=\(selection.length))\n"
                FileHandle.standardError.write(Data(message.utf8))
                exit(4)
            }
            editor.insertText("替换", replacementRange: selection)
            guard editor.string == "替换" else { exit(22) }
            self.model.busy = true
            self.yieldFocus()
            guard !self.panel.allowKey, !self.panel.isKeyWindow, self.panel.isVisible else { exit(16) }
            self.model.prompt = "确认继续？"
            guard self.panel.allowKey else { exit(17) }
            self.model.prompt = ""
            guard !self.panel.allowKey else { exit(18) }
            self.overlays.setOverlayPassThrough(true)
            guard self.panel.ignoresMouseEvents else { exit(19) }
            self.overlays.setOverlayPassThrough(false)
            guard !self.panel.ignoresMouseEvents else { exit(20) }
            self.overlays.pointer(CGPoint(x: 175, y: 175))
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(320))
                guard self.overlays.marker.isVisible, self.overlays.marker.ignoresMouseEvents, self.overlays.glows.count == NSScreen.screens.count,
                      !self.panel.isKeyWindow, self.panel.occlusionState.contains(.visible) else { exit(5) }
                try? await Task.sleep(for: .seconds(1))
                guard !self.overlays.marker.isVisible, self.overlays.motion == nil else { exit(6) }
                self.overlays.pointer(CGPoint(x: 335, y: 215))
                try? await Task.sleep(for: .milliseconds(80))
                guard self.overlays.marker.isVisible else { exit(7) }
                self.overlays.show(ResultCard(title: "测试", items: ["一", "二"]))
                guard let results = self.overlays.results, results.isVisible, results.isMovableByWindowBackground,
                      results.contentView?.acceptsFirstMouse(for: nil) == true else { exit(9) }
                var resultsDragged = false
                results.beginDrag = { _ in resultsDragged = true }
                if let cardDown = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 80, y: results.frame.height - 62),
                                                     modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: results.windowNumber, context: nil, eventNumber: 6, clickCount: 1, pressure: 1),
                   let cardUp = NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 80, y: results.frame.height - 62),
                                                   modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
                                                   windowNumber: results.windowNumber, context: nil, eventNumber: 7, clickCount: 1, pressure: 0) {
                    results.sendEvent(cardDown)
                    results.sendEvent(cardUp)
                }
                results.beginDrag = nil
                guard resultsDragged else { exit(15) }
                self.reset()
                try? await Task.sleep(for: .milliseconds(250))
                guard !self.overlays.marker.isVisible, self.overlays.motion == nil, self.overlays.glows.isEmpty, self.overlays.results == nil, self.panel.allowKey else { exit(8) }
                let store = self.model.historyStore
                let recorder = RunRecorder(store: store, goal: "面板测试", profile: Profile())
                recorder.add("点击")
                recorder.end("已停止", "用户接管")
                guard let saved = try? await store.load(), saved.first?.status == "已停止" else { exit(11) }
                self.model.showHistory?()
                try? await Task.sleep(for: .milliseconds(150))
                try? FileManager.default.removeItem(at: store.root)
                guard self.historyWindow?.isVisible == true else { exit(10) }
                self.historyWindow?.close()
                self.inputMonitor.stop()
                print("PASS history, select all, pointer, glow, result cards and reset")
                exit(0)
            }
        }
    }
}
