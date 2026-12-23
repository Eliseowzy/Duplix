// Real-input probe. The child hosts a test window; the parent drives it with Duplix's Desktop executor
// and watches a global event monitor to prove Duplix's own events are tagged and distinguishable.
import AppKit
import DuplixCore

@main @MainActor final class Probe: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    let field = NSTextField(frame: NSRect(x: 30, y: 230, width: 235, height: 28))
    let scroll = NSScrollView(frame: NSRect(x: 30, y: 20, width: 360, height: 190))
    var tagged = 0
    var untagged = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let probe = Probe()
        app.delegate = probe
        withExtendedLifetime(probe) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { exit(13) }
        if CommandLine.arguments.count == 2 { return child() }
        Task { exit(await parent()) }
    }

    // Child: a text field that reports its value on Return, and a long scrollable list.
    func child() {
        window.title = CommandLine.arguments[1]
        let menu = NSMenu(), app = NSMenuItem(), edit = NSMenuItem()
        menu.addItem(app); menu.addItem(edit)
        app.submenu = NSMenu()
        edit.submenu = NSMenu(title: "Edit")
        edit.submenu?.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = menu
        field.placeholderString = "搜索"
        // No action or target. Only test local review, never activate this button.
        let payment = NSButton(title: "确认付款", target: nil, action: nil)
        payment.frame = NSRect(x: 275, y: 230, width: 115, height: 28)
        window.contentView!.addSubview(payment)
        field.target = self
        field.action = #selector(submit)
        let list = NSTextView(frame: NSRect(x: 0, y: 0, width: 340, height: 4000))
        list.string = (1...200).map { "Row \($0)" }.joined(separator: "\n")
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        window.contentView!.addSubview(field)
        window.contentView!.addSubview(scroll)
        window.setFrameTopLeftPoint(NSPoint(x: 200, y: (NSScreen.screens[0].frame.height) - 120))
        // Desktop.review resolves the owner of a normal-layer window at the click point.
        window.level = .normal
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [self] _ in
            MainActor.assumeIsolated { print("scroll \(Int(scroll.contentView.bounds.origin.y))"); fflush(stdout) }
        }
    }
    @objc func submit() { print("value " + field.stringValue); fflush(stdout) }

    func parent() async -> Int32 {
        guard AXIsProcessTrusted() else { print("FAIL accessibility permission missing"); return 12 }
        let title = "Duplix probe " + UUID().uuidString.prefix(8)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = [String(title)]
        let pipe = Pipe()
        child.standardOutput = pipe
        var lines = [String]()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            DispatchQueue.main.async { lines += text.split(separator: "\n").map(String.init) }
        }
        do { try child.run() } catch { print("FAIL cannot launch child"); return 15 }
        defer {
            pipe.fileHandleForReading.readabilityHandler = nil
            if child.isRunning { child.terminate() }
        }
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .keyDown, .scrollWheel, .mouseMoved]) { [self] event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == duplixEventTag { tagged += 1 } else { untagged += 1 }
        }
        try? await Task.sleep(for: .seconds(1.5))
        // Map the child's window into a display Shot so actions use model coordinates, exactly as in production.
        guard let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]])?
                .first(where: { $0[kCGWindowName as String] as? String == title }),
              let bounds = CGRect(dictionaryRepresentation: info[kCGWindowBounds as String] as! NSDictionary) else {
            print("FAIL child window not found (screen recording permission?)"); return 14
        }
        let display = CGDisplayBounds(CGMainDisplayID())
        let shot = Shot(jpeg: Data(), frame: display)
        func model(_ p: CGPoint) -> (Int, Int) {
            (Int((p.x - display.minX) / display.width * 1000), Int((p.y - display.minY) / display.height * 1000))
        }
        guard let lease = try? DesktopLease() else { exit(2) }
        defer { withExtendedLifetime(lease) {} }
        let hands = Desktop()
        hands.validateDispatch = { try lease.validate() }
        defer {
            hands.releaseAll()
            hands.restoreParkedCursor()
        }
        // Only these fixed test inputs are authorized, and only in the disposable child.
        func probe(_ action: ComputerAction) async throws -> ActionReceipt {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier else {
                throw DeferredAction(reason: "Test window lost foreground focus")
            }
            switch action {
            case .click(let x, let y, _, _), .scroll(.some(let x), .some(let y), _, _):
                let point = shot.point(x, y)
                guard bounds.contains(point),
                      AccessibilityReader.windowOwnerPID(at: point, excluding: getpid()) == child.processIdentifier else {
                    throw DeferredAction(reason: "Test point is not inside the child window")
                }
            default: break
            }
            let review = try await hands.review(action, on: shot)
            guard review == nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier else {
                throw DeferredAction(reason: "Unexpected approval or changed test target")
            }
            return try await hands.perform(action, on: shot, approval: review)
        }
        do {
            let fieldPoint = model(CGPoint(x: bounds.minX + 140, y: bounds.minY + 28 + 42 + 14))
            let buttonPoint = model(CGPoint(x: bounds.minX + 330, y: bounds.minY + 28 + 42 + 14))
            let payment = ComputerAction.click(x: buttonPoint.0, y: buttonPoint.1, button: .left, count: 1)
            guard let warning = try await hands.review(payment, on: shot),
                  warning.pid == child.processIdentifier, warning.message.contains("确认付款") else {
                print("FAIL payment button did not require local approval"); return 16
            }
            guard try await hands.review(.key(KeyCombo("cmd+t")), on: shot) == nil else {
                print("FAIL opening a tab required local approval"); return 17
            }
            _ = try await probe(.click(x: fieldPoint.0, y: fieldPoint.1, button: .left, count: 1))
            _ = try await probe(.type("草稿 draft", enter: false))
            _ = try await probe(.key(try KeyCombo("cmd+a")))
            _ = try await probe(.type("今日新闻 news", enter: true))
            try await Task.sleep(for: .milliseconds(500))
            let listPoint = model(CGPoint(x: bounds.minX + 210, y: bounds.maxY - 110))
            _ = try await probe(.scroll(x: listPoint.0, y: listPoint.1, dx: 0, dy: -600))
            try await Task.sleep(for: .milliseconds(700))
            do {
                _ = try await probe(.key(try KeyCombo("cmd+q")))
                print("FAIL cmd+q was not refused"); return 4
            } catch is Refusal {}
        } catch {
            print("FAIL \(error)"); return 3
        }
        guard lines.contains("value 今日新闻 news") else { print("FAIL typed value: \(lines.filter { !$0.hasPrefix("scroll") })"); return 5 }
        guard let last = lines.last(where: { $0.hasPrefix("scroll") }), let y = Int(last.dropFirst(7)), y > 100 else {
            print("FAIL scroll did not move"); return 6
        }
        guard tagged > 0 else { print("FAIL global monitor saw no tagged events"); return 7 }
        guard untagged == 0 else { print("FAIL \(untagged) synthetic events arrived untagged"); return 8 }
        print("PASS payment reviewed, cmd+t and search unprompted, click, CJK typing, cmd+a, Return, scroll, cmd+q refused; \(tagged) tagged events, 0 untagged")
        return 0
    }
}
