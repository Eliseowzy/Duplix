import AppKit
import Carbon
import DuplixCore

/// Marks every synthetic event so takeover detection can tell Duplix's input from the user's ("DPLX").
let duplixEventTag: Int64 = 0x44504C58

struct Refusal: Error { let reason: String }
struct DeferredAction: Error { let reason: String }

struct ActionReceipt: Equatable {
    let message: String
    let point: [Int]?

    init(_ message: String, point: [Int]? = nil) {
        self.message = message
        self.point = point
    }
}

@MainActor protocol Hands: AnyObject {
    /// Inspect the actual target before dispatching a model action.
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview?
    /// Executes one action and returns a short factual receipt for the model.
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt
    /// Releases any held keys, modifiers, or mouse buttons and restores parked pointer state.
    func releaseAll()
}

protocol TextInputTarget {
    var isTextInput: Bool { get }
    var ownsKeyboardFocus: Bool { get }
    func requestFocus() -> Bool
}

extension TextInputTarget {
    func requireInputField() throws {
        guard isTextInput else { throw Refusal(reason: "The target is not a text input.") }
    }

    func requireFocus() throws {
        guard ownsKeyboardFocus else {
            throw DeferredAction(reason: "The target does not have keyboard focus. Check the new picture.")
        }
    }

    func acquireFocus() async throws {
        try Task.checkCancellation()
        try requireInputField()
        if ownsKeyboardFocus { return }
        guard requestFocus() else {
            throw DeferredAction(reason: "Could not focus the input. Check the new picture.")
        }
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(40))
            if ownsKeyboardFocus { return }
        }
        try requireFocus()
    }
}

/// A segment is one Unicode event pair or one Return. Posting to Quartz
/// cannot prove that the target accepted input, so it remains uncertain.
@MainActor final class TextPosting {
    enum Segment: Equatable { case text([UniChar]), enter }
    private(set) var known = 0
    private(set) var uncertain = 0
    let segments: [Segment]
    var impact: [String: Int] {
        ["known": known, "uncertain": uncertain, "remaining": segments.count - known - uncertain]
    }

    init(_ text: String, enter: Bool) {
        var result = [Segment]()
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if i > 0 { result.append(.enter) }
            var chunk = [UniChar]()
            for character in line {
                let units = Array(String(character).utf16)
                if !chunk.isEmpty && chunk.count + units.count > 20 {
                    result.append(.text(chunk))
                    chunk = []
                }
                chunk += units
            }
            if !chunk.isEmpty { result.append(.text(chunk)) }
        }
        if enter { result.append(.enter) }
        segments = result
    }

    func perform(validate: () throws -> Void, send: (Segment) async throws -> Bool) async throws {
        guard known == 0, uncertain == 0 else { throw Failure.interrupted }
        for segment in segments {
            try Task.checkCancellation()
            try validate()
            uncertain += 1
            if try await send(segment) { uncertain -= 1; known += 1 }
        }
    }
}

/// Real mouse and keyboard through CGEvent. Requires Accessibility permission.
@MainActor final class Desktop: Hands {
    private static let unacceleratedDeltaX = CGEventField(rawValue: 170)!
    private static let unacceleratedDeltaY = CGEventField(rawValue: 171)!

    var showPointer: ((CGPoint?) -> Void)?
    /// Optional conflict check invoked right before dispatching a click/drag after animation.
    var checkPointerValid: (() -> Bool)?
    /// Releases Duplix panel focus before sending keyboard input or switching apps.
    var yieldFocus: (() -> Void)?
    /// Checks whether a global Quartz coordinate falls inside Duplix's own floating windows.
    var overlayContains: ((CGPoint) -> Bool)?
    /// Temporarily makes Duplix's own floating windows click-through while dispatching a synthetic mouse action underneath them.
    var setOverlayPassThrough: ((Bool) -> Void)?
    let sharedPointer: SharedPointerState
    let accessibility: AccessibilityContext?
    private let source: CGEventSource?
    private(set) var postedInput = false
    var validateDispatch: (() throws -> Void)?
    private var textPosting: TextPosting?
    var partialImpact: [String: Int] {
        if let posting = textPosting, posting.known + posting.uncertain > 0 { return posting.impact }
        return ["known": 0, "uncertain": 1, "remaining": 0]
    }
    private func checkDispatch() throws {
        try Task.checkCancellation()
        try validateDispatch?()
    }
    private var heldButtons: [(CGMouseButton, CGPoint)] = []
    private var heldKeys: [CGKeyCode] = []
    private var heldModifiers: [(CGEventFlags, CGKeyCode)] = []
    private var systemCursorHidden = false

    init(sharedPointer: SharedPointerState = SharedPointerState(),
         accessibility: AccessibilityContext? = nil) {
        self.sharedPointer = sharedPointer
        self.accessibility = accessibility
        let src = CGEventSource(stateID: .privateState)
        src?.userData = duplixEventTag
        self.source = src
    }

    static func currentSystemLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// Warps the system pointer without triggering macOS's default 250 ms post-warp suppression freeze.
    static func warpWithoutSuppression(to point: CGPoint, source: CGEventSource?) {
        let previous = source?.localEventsSuppressionInterval
        source?.localEventsSuppressionInterval = 0
        CGWarpMouseCursorPosition(point)
        if let previous { source?.localEventsSuppressionInterval = previous }
    }

    func hideSystemCursorIfNeeded() {
        guard !systemCursorHidden else { return }
        if CGDisplayHideCursor(CGMainDisplayID()) == .success {
            systemCursorHidden = true
        }
    }

    func showSystemCursorIfNeeded() {
        guard systemCursorHidden else { return }
        CGDisplayShowCursor(CGMainDisplayID())
        systemCursorHidden = false
    }

    /// Restores the visible system cursor to the user's parked location without post-warp freeze.
    func restoreCursor(to point: CGPoint) {
        showSystemCursorIfNeeded()
        Self.warpWithoutSuppression(to: point, source: source)
    }

    /// Restores the parked user cursor if Duplix owns it and no mouse button is currently held.
    func restoreParkedCursor() {
        showSystemCursorIfNeeded()
        if let parked = sharedPointer.releaseOwnership() {
            Self.warpWithoutSuppression(to: parked, source: source)
        }
    }

    /// Synchronously releases any Duplix-held mouse buttons, keys, and modifiers, then restores the cursor.
    func releaseAll() {
        if !heldButtons.isEmpty {
            let buttons = heldButtons.reversed()
            heldButtons.removeAll()
            sharedPointer.setHeldButtonCount(0)
            for (button, point) in buttons {
                let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
                let event = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button)
                postMouse(event, to: point)
            }
        }
        if !heldKeys.isEmpty {
            let keys = heldKeys.reversed()
            heldKeys.removeAll()
            for key in keys {
                let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
                event?.flags = currentModifierFlags()
                post(event)
            }
        }
        if !heldModifiers.isEmpty {
            let mods = heldModifiers.reversed()
            heldModifiers.removeAll()
            var flags = mods.reduce(into: CGEventFlags()) { $0.insert($1.0) }
            for (flag, key) in mods {
                flags.remove(flag)
                let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
                event?.flags = flags
                post(event)
            }
        }
        if let parked = sharedPointer.consumePendingRestore() {
            showSystemCursorIfNeeded()
            Self.warpWithoutSuppression(to: parked, source: source)
        } else if !sharedPointer.isOwnedByModel {
            showSystemCursorIfNeeded()
        }
    }

    private func currentModifierFlags() -> CGEventFlags {
        heldModifiers.reduce(into: CGEventFlags()) { $0.insert($1.0) }
    }

    private func withPassThrough<T>(at points: [CGPoint], _ body: () async throws -> T) async throws -> T {
        let needed = points.contains { overlayContains?($0) == true }
        if needed {
            setOverlayPassThrough?(true)
            try await Task.sleep(for: .milliseconds(25))
            try checkDispatch()
        }
        defer {
            if needed { setOverlayPassThrough?(false) }
        }
        let value = try await body()
        if needed { try? await Task.sleep(for: .milliseconds(30)) }
        return value
    }

    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? {
        var pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var snapshot: ElementSnapshot?
        var hit: AccessibilityReader.Hit?
        var elementID: Int?
        var role = ""
        var label: String?
        switch action {
        case .click(let x, let y, _, _), .drag(_, _, let x, let y):
            let point = shot.point(x, y)
            pid = AccessibilityReader.windowOwnerPID(at: point, excluding: getpid())
            hit = AccessibilityReader.hitTest(at: point)
            label = hit?.name
            role = hit?.role ?? ""
        case .clickElement(let id), .typeElement(let id, _, _):
            guard case .ready(let entry, let fresh) = try resolveLiveElement(id: id, on: shot) else {
                throw DeferredAction(reason: "Target #\(id) changed. Inspect the current interface.")
            }
            pid = fresh.pid
            snapshot = fresh
            elementID = id
            label = fresh.name
            role = AccessibilityText.shortRole(fresh.role, subrole: entry.node.subrole)
            if shot.frame.contains(fresh.center) {
                hit = AccessibilityReader.hitTest(at: fresh.center)
            }
        case .type, .key:
            try guardSecureInput()
            if let pid, let focused = AXNode.application(pid: pid).focused, !focused.isSecure {
                snapshot = focused.liveSnapshot()
                label = snapshot?.name ?? AccessibilityText.clean(focused.label)
                role = AccessibilityText.shortRole(focused.role, subrole: focused.subrole)
            }
        default: return nil
        }
        let application = pid.flatMap { NSRunningApplication(processIdentifier: $0) }
        let bundle = application?.bundleIdentifier
        var defaultButton: String?
        if action.sendsReturn, let pid, !AccessibilityPrivacy.isBlocked(bundleID: bundle),
           let button = AXNode.application(pid: pid).node(kAXFocusedWindowAttribute)?.node(kAXDefaultButtonAttribute),
           !button.isSecure {
            defaultButton = AccessibilityText.clean(button.title) ?? AccessibilityText.clean(button.label)
        }

        var reason = ActionReview.reason(for: action, label: label, role: role, bundleID: bundle, defaultButton: defaultButton)
        // Both numbered actions may start with a physical click. An overlapping
        // button must be checked independently of the listed element.
        if reason == nil, let elementID, let hit {
            reason = ActionReview.reason(for: .clickElement(id: elementID),
                                         label: hit.name, role: hit.role, bundleID: bundle)
            if reason != nil { label = hit.name }
        }
        guard let reason else { return nil }
        let app = application?.localizedName ?? "未知应用"
        let names = [label, defaultButton].compactMap { AccessibilityText.clean($0, maxLength: 80) }
        let target = names.isEmpty ? "请核对屏幕上的目标" : names.joined(separator: " · ")
        let message = "\(reason)\n\(app) · \(target)\n\(ActionReview.describe(action))"
        return ActionReview(message: message, pid: pid, snapshot: snapshot, hit: hit?.description)
    }

    // The pointer animation and pass-through delay can outlive a control. Re-read the
    // live target before dispatch, including when an initially safe click needs review now.
    private func verifyTarget(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws {
        try checkDispatch()
        guard try await review(action, on: shot) == approval else {
            throw DeferredAction(reason: "The target changed before dispatch. Check the current screen.")
        }
        try checkDispatch()
    }

    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        postedInput = false
        textPosting = nil
        guard AXIsProcessTrusted() else { throw Failure.permissions }
        try checkDispatch()
        if let displayID = shot.displayID, action.scope == .mouseButton || action.scope == .pointer {
            guard Self.displayIsActive(displayID) else {
                throw DeferredAction(reason: "The display changed after this frame. Check the next picture.")
            }
        }
        switch action {
        case .click(let x, let y, let button, let count):
            let p = shot.point(x, y)
            try await mark(p, checkConflict: true)
            return try await withPassThrough(at: [p]) {
                let hit = await AccessibilityReader.describeElement(at: p)
                try await verifyTarget(action, on: shot, approval: approval)
                beginMouseOwnership()
                try await click(p, right: button == .right, count: count)
                let verb = count > 1 ? "Clicked \(count) times" : "Clicked"
                if let hit {
                    return ActionReceipt("\(verb) on \(hit).", point: [x, y])
                }
                return ActionReceipt("\(verb).", point: [x, y])
            }
        case .clickElement(let id):
            return try await performClickElement(id: id, on: shot, approval: approval)
        case .move(let x, let y):
            let p = shot.point(x, y)
            let hit = await AccessibilityReader.describeElement(at: p)
            try checkDispatch()
            try await mark(p, checkConflict: false)
            return try await withPassThrough(at: [p]) {
                beginMouseOwnership()
                postMouseMove(to: p)
                if let hit {
                    return ActionReceipt("Moved the pointer onto \(hit).", point: [x, y])
                }
                return ActionReceipt("Moved the pointer.", point: [x, y])
            }
        case .drag(let fx, let fy, let tx, let ty):
            let (a, b) = (shot.point(fx, fy), shot.point(tx, ty))
            try await mark(a, checkConflict: true)
            return try await withPassThrough(at: [a, b]) {
                try await verifyTarget(action, on: shot, approval: approval)
                beginMouseOwnership()
                try await drag(a, b)
                return ActionReceipt("Dragged.", point: [tx, ty])
            }
        case .type(let text, let enter):
            yieldFocus?()
            try await verifyTarget(action, on: shot, approval: approval)
            try await type(text, enter: enter, recheckReturn: approval == nil ? shot : nil)
            return ActionReceipt(enter ? "Typed the text and pressed Return." : "Typed the text.")
        case .typeElement(let id, let text, let enter):
            return try await performTypeElement(id: id, text: text, enter: enter, on: shot, approval: approval)
        case .key(let combo):
            guard !combo.forbidden else { throw Refusal(reason: "This shortcut quits apps or logs out, which Duplix never does.") }
            yieldFocus?()
            try await verifyTarget(action, on: shot, approval: approval)
            try guardSecureInput()
            try await press(combo)
            return ActionReceipt("Pressed the key.")
        case .scroll(let x, let y, let dx, let dy):
            let target = if let x, let y {
                shot.point(x, y)
            } else {
                Shot.defaultScrollPoint(windowRect: FrontWindow.bounds(), displayFrame: shot.frame)
            }
            showPointer?(target)
            return try await withPassThrough(at: [target]) {
                beginMouseOwnership()
                postMouseMove(to: target)
                try await Task.sleep(for: .milliseconds(40))
                try checkDispatch()
                if checkPointerValid?() == false {
                    throw DeferredAction(reason: "The user moved the pointer before scrolling. Check the next picture.")
                }
                post(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0))
                return ActionReceipt("Scrolled.", point: AccessibilityTableBuilder.normalize(target, in: shot.frame).map { [$0.x, $0.y] })
            }
        case .openApp(let name):
            yieldFocus?()
            return ActionReceipt(try await open(name))
        case .wait(let seconds):
            try await Task.sleep(for: .seconds(seconds))
            return ActionReceipt("Waited \(seconds) s.")
        case .inspectUI, .ask, .finish:
            throw Failure.protocolError
        }
    }

    private static func displayIsActive(_ id: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return true }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return true }
        return ids.prefix(Int(count)).contains(id)
    }

    private func beginMouseOwnership() {
        let userLocation = Self.currentSystemLocation()
        sharedPointer.beginModelAction(currentSystemLocation: userLocation)
        hideSystemCursorIfNeeded()
    }

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: duplixEventTag)
        // Moving to a target alone has not clicked or scrolled it yet.
        if event.type != .mouseMoved { postedInput = true }
        event.post(tap: .cghidEventTap)
    }

    /// Sets both standard and unaccelerated delta fields so macOS pointer acceleration
    /// does not distort synthetic movement.
    private func postMouse(_ event: CGEvent?, to point: CGPoint) {
        guard let event else { return }
        let prev = sharedPointer.lastModelPosition() ?? point
        let dx = Int64((point.x - prev.x).rounded())
        let dy = Int64((point.y - prev.y).rounded())
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        event.setIntegerValueField(Self.unacceleratedDeltaX, value: dx)
        event.setIntegerValueField(Self.unacceleratedDeltaY, value: dy)
        sharedPointer.modelMoved(to: point)
        post(event)
    }

    private func postMouseMove(to point: CGPoint) {
        let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        postMouse(event, to: point)
    }

    private func mark(_ p: CGPoint, checkConflict: Bool) async throws {
        showPointer?(p)
        try await Task.sleep(for: .milliseconds(250))
        try checkDispatch()
        if checkConflict, checkPointerValid?() == false {
            throw DeferredAction(reason: "The user moved the pointer after this frame. Check the next picture before acting.")
        }
    }

    private func click(_ p: CGPoint, right: Bool, count: Int) async throws {
        defer { releaseAll() }
        postMouseMove(to: p)
        try await Task.sleep(for: .milliseconds(40))
        if checkPointerValid?() == false {
            throw DeferredAction(reason: "The user moved the pointer after this frame. Check the next picture before clicking.")
        }
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
            right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for n in 1...count {
            try checkDispatch()
            let downEvent = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            downEvent?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            heldButtons.append((button, p))
            sharedPointer.setHeldButtonCount(heldButtons.count)
            postMouse(downEvent, to: p)
            try await Task.sleep(for: .milliseconds(60))

            guard heldButtons.contains(where: { $0.0 == button }) else { throw Failure.interrupted }
            let upEvent = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            upEvent?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            if let idx = heldButtons.lastIndex(where: { $0.0 == button }) { heldButtons.remove(at: idx) }
            sharedPointer.setHeldButtonCount(heldButtons.count)
            postMouse(upEvent, to: p)
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func drag(_ a: CGPoint, _ b: CGPoint) async throws {
        defer { releaseAll() }
        postMouseMove(to: a)
        heldButtons.append((.left, a))
        sharedPointer.setHeldButtonCount(heldButtons.count)
        postMouse(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left), to: a)
        for step in 1...12 {
            try await Task.sleep(for: .milliseconds(16))
            try checkDispatch()
            let t = Double(step) / 12
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            if let idx = heldButtons.lastIndex(where: { $0.0 == .left }) { heldButtons[idx] = (.left, p) }
            postMouse(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left), to: p)
        }
        if let idx = heldButtons.lastIndex(where: { $0.0 == .left }) { heldButtons.remove(at: idx) }
        sharedPointer.setHeldButtonCount(heldButtons.count)
        postMouse(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left), to: b)
    }

    // A search can open a dialog or move focus while text is being typed.
    // Do not let a previously unreviewed Return activate a newly risky target.
    private func pressReturn(recheck shot: Shot?) async throws {
        let key = KeyCombo(flags: [], key: .code(36))
        if let shot { try await verifyTarget(.key(key), on: shot, approval: nil) }
        try await press(key)
    }

    private func type(_ text: String, enter: Bool = false, target: TextInputTarget? = nil, recheckReturn: Shot? = nil) async throws {
        let posting = TextPosting(text, enter: enter)
        textPosting = posting
        try await posting.perform(validate: {
            try checkDispatch()
            try target?.requireFocus()
            try guardSecureInput()
        }, send: { segment in
            switch segment {
            case .text(let units): try await unicode(units)
            case .enter:
                try await Task.sleep(for: .milliseconds(40))
                try checkDispatch()
                try target?.requireFocus()
                try guardSecureInput()
                try await pressReturn(recheck: recheckReturn)
            }
            return false
        })
    }

    private func unicode(_ units: [UniChar]) async throws {
        try checkDispatch()
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
            event?.flags = []
            units.withUnsafeBufferPointer { event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            post(event)
        }
        try await Task.sleep(for: .milliseconds(8))
    }

    private func press(_ combo: KeyCombo) async throws {
        let code: CGKeyCode
        switch combo.key {
        case .code(let value): code = value
        case .character(let c):
            guard let value = Self.layout()[c] ?? KeyCombo.ansiCode(c) else {
                guard combo.flags.isEmpty else { throw Refusal(reason: "No key on this keyboard produces \(c).") }
                return try await type(String(c))
            }
            code = value
        }
        defer { releaseAll() }
        let modifiers: [(CGEventFlags, CGKeyCode)] = [(.maskCommand, 55), (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59)]
            .filter { combo.flags.contains($0.0) }
        var flags = CGEventFlags()
        for (flag, key) in modifiers {
            try checkDispatch()
            flags.insert(flag)
            heldModifiers.append((flag, key))
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)
            event?.flags = flags
            post(event)
        }
        try checkDispatch()
        heldKeys.append(code)
        let downEvent = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        downEvent?.flags = flags
        post(downEvent)
        try await Task.sleep(for: .milliseconds(30))

        guard heldKeys.contains(code) else { throw Failure.interrupted }
        heldKeys.removeAll { $0 == code }
        let upEvent = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        upEvent?.flags = flags
        post(upEvent)
        try await Task.sleep(for: .milliseconds(30))

        for (flag, key) in modifiers.reversed() {
            guard heldModifiers.contains(where: { $0.1 == key }) else { throw Failure.interrupted }
            flags.remove(flag)
            heldModifiers.removeAll { $0.1 == key }
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
            event?.flags = flags
            post(event)
        }
        if !modifiers.isEmpty {
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    /// Reverse map of the current keyboard layout, so shortcuts work on non-ANSI layouts.
    private static func layout() -> [Character: CGKeyCode] {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var map = [Character: CGKeyCode]()
        data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            for code in 0..<128 {
                var dead: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
                guard status == noErr, length == 1, let c = String(utf16CodeUnits: chars, count: 1).lowercased().first,
                      map[c] == nil else { continue }
                map[c] = CGKeyCode(code)
            }
        }
        return map
    }

    private enum ElementResolution {
        case ready(LiveUIElement, ElementSnapshot)
        case unavailable(String)
    }

    private func resolveLiveElement(id: Int, on shot: Shot) throws -> ElementResolution {
        guard accessibility?.matches(shot) == true else {
            throw DeferredAction(reason: "The observation changed. Inspect the new frame.")
        }
        guard let entry = accessibility?.lookup(id: id) else {
            return .unavailable("Element #\(id) is not in the current UI elements list. Check the latest list or call inspect_ui.")
        }
        let pid = entry.node.pid
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           AccessibilityPrivacy.isBlocked(bundleID: bundle) {
            throw Refusal(reason: "Duplix does not interact with this application.")
        }
        if entry.node.isSecure {
            throw Refusal(reason: "This element is a password or secure field. Ask the user to enter it themselves.")
        }
        let fresh = entry.node.liveSnapshot(fallbackName: entry.info.name)
        if let reason = ElementStaleCheck.changed(entry.info.snapshot, fresh) {
            return .unavailable("Element #\(id) is stale (\(reason)). Check the latest screen and UI list before retrying.")
        }
        guard let fresh else {
            return .unavailable("Element #\(id) is no longer available. Check the latest UI list.")
        }
        if !fresh.enabled {
            return .unavailable("Element #\(id) (\(entry.info.shortRole) \(AccessibilityText.quote(entry.info.name))) is disabled.")
        }
        return .ready(entry, fresh)
    }

    private func performClickElement(id: Int, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        let entry: LiveUIElement
        let fresh: ElementSnapshot
        switch try resolveLiveElement(id: id, on: shot) {
        case .ready(let live, let snap): (entry, fresh) = (live, snap)
        case .unavailable(let message): return ActionReceipt(message)
        }
        let p = fresh.center
        let label = entry.info.name.isEmpty ? entry.info.shortRole : "\(entry.info.shortRole) \(AccessibilityText.quote(entry.info.name))"
        let suffix = entry.info.url.map { " (-> \($0))" } ?? ""

        if shot.frame.contains(p) {
            let norm = AccessibilityTableBuilder.normalize(p, in: shot.frame)
            let coordTag = norm.map { " @\($0.x),\($0.y)" } ?? ""
            try await mark(p, checkConflict: true)
            return try await withPassThrough(at: [p]) {
                try await verifyTarget(.clickElement(id: id), on: shot, approval: approval)
                beginMouseOwnership()
                try await click(p, right: false, count: 1)
                if entry.info.isTextInput {
                    try checkDispatch()
                    entry.node.set(kAXFocusedAttribute, kCFBooleanTrue)
                }
                return ActionReceipt("Clicked #\(id) \(label)\(coordTag)\(suffix).", point: norm.map { [$0.x, $0.y] })
            }
        }
        try await verifyTarget(.clickElement(id: id), on: shot, approval: approval)
        if entry.node.actions.contains(kAXPressAction), entry.node.perform(kAXPressAction) {
            return ActionReceipt("Pressed #\(id) \(label) via Accessibility\(suffix).")
        }
        return ActionReceipt("Element #\(id) (\(label)) is outside the active display. Scroll it into view first.")
    }

    private func performTypeElement(id: Int, text: String, enter: Bool, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        let entry: LiveUIElement
        let fresh: ElementSnapshot
        switch try resolveLiveElement(id: id, on: shot) {
        case .ready(let live, let snap): (entry, fresh) = (live, snap)
        case .unavailable(let message): return ActionReceipt(message)
        }
        let p = fresh.center
        let label = entry.info.name.isEmpty ? entry.info.shortRole : "\(entry.info.shortRole) \(AccessibilityText.quote(entry.info.name))"

        try entry.node.requireInputField()
        yieldFocus?()
        let norm = AccessibilityTableBuilder.normalize(p, in: shot.frame)
        let coordTag = norm.map { " @\($0.x),\($0.y)" } ?? ""
        let action = ComputerAction.typeElement(id: id, text: text, enter: enter)
        if shot.frame.contains(p) {
            try await mark(p, checkConflict: true)
            try await withPassThrough(at: [p]) {
                try await verifyTarget(action, on: shot, approval: approval)
                beginMouseOwnership()
                try await click(p, right: false, count: 1)
            }
        } else {
            try await verifyTarget(action, on: shot, approval: approval)
        }
        try checkDispatch()
        try await entry.node.acquireFocus()
        try await type(text, enter: enter, target: entry.node, recheckReturn: approval == nil ? shot : nil)
        return ActionReceipt("Typed into #\(id) \(label)\(enter ? " and pressed Return" : "")\(coordTag).", point: norm.map { [$0.x, $0.y] })
    }

    /// Hard floor: never type into password fields or secure input.
    private func guardSecureInput() throws {
        if SecureInputGuard.isSecureFocused() {
            throw Refusal(reason: "The focused field is a password or secure input. Ask the user to enter it themselves.")
        }
    }

    nonisolated static let aliases: [String: String] = [
        "chrome": "Google Chrome", "谷歌浏览器": "Google Chrome", "微信": "WeChat", "访达": "Finder",
        "备忘录": "Notes", "邮件": "Mail", "日历": "Calendar", "音乐": "Music", "照片": "Photos", "地图": "Maps",
    ]

    private enum ApplicationMatch {
        case found(URL)
        case missing(String)
    }

    private nonisolated static func findApplication(_ name: String, query: String) async throws -> ApplicationMatch {
        let wanted = (Self.aliases[query] ?? name).lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let apps = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    home + "/Applications", "/System/Library/CoreServices"]
            .flatMap { dir in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
                .filter { $0.hasSuffix(".app") }.map { URL(fileURLWithPath: dir).appendingPathComponent($0) } }
        func names(_ url: URL) -> [String] {
            let info = Bundle(url: url)?.localizedInfoDictionary ?? [:]
            return [url.deletingPathExtension().lastPathComponent, info["CFBundleDisplayName"] as? String, info["CFBundleName"] as? String]
                .compactMap { $0?.lowercased() }
        }
        var partial: URL?
        for app in apps {
            try Task.checkCancellation()
            let labels = names(app)
            if labels.contains(wanted) { return .found(app) }
            if partial == nil, labels.contains(where: { $0.contains(wanted) }) { partial = app }
        }
        if let partial { return .found(partial) }
        let close = apps.map { $0.deletingPathExtension().lastPathComponent }
            .filter { $0.lowercased().contains(query.prefix(3)) }.prefix(8)
        return .missing("No app named \(name). Similar installed apps: \(close.joined(separator: ", ")).")
    }

    private func open(_ name: String) async throws -> String {
        let query = name.trimmingCharacters(in: .whitespaces).lowercased()
        var target: URL?
        if ["browser", "default browser", "浏览器", "默认浏览器"].contains(query) {
            target = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
        }
        let url: URL
        if let target {
            url = target
        } else {
            switch try await Self.findApplication(name, query: query) {
            case .found(let match): url = match
            case .missing(let message): return message
            }
        }
        try Task.checkCancellation()
        if let id = Bundle(url: url)?.bundleIdentifier, Floor.blockedApps.contains(id) {
            throw Refusal(reason: "Duplix does not open \(url.deletingPathExtension().lastPathComponent).")
        }
        let appName = url.deletingPathExtension().lastPathComponent
        if let front = NSWorkspace.shared.frontmostApplication,
           let id = Bundle(url: url)?.bundleIdentifier, front.bundleIdentifier == id, front.isActive {
            return "\(appName) is already open and frontmost."
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        try checkDispatch()
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        for _ in 0..<30 where !app.isActive {
            try checkDispatch()
            app.activate()
            try await Task.sleep(for: .milliseconds(100))
        }
        return "Opened \(appName)" + (app.isActive ? "; it is frontmost." : ".")
    }
}

/// Serializes real desktop ownership across app copies and native probes.
/// An older build need not understand the lock, so also check running bundle IDs.
final class DesktopLease {
    let generation = UUID()
    private var descriptor: Int32
    private let file: URL
    private let peers: () throws -> Void

    static func checkPeers() throws {
        let peers = NSRunningApplication.runningApplications(withBundleIdentifier: "app.duplix.mac")
        guard !peers.contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) else {
            throw Failure.stalled("检测到另一个 Duplix 实例，请先退出旧版本")
        }
    }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Duplix"),
         peers: @escaping () throws -> Void = DesktopLease.checkPeers) throws {
        self.peers = peers
        file = directory.appending(path: "desktop.lock")
        try peers()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appending(path: "desktop.lock").path,
                      O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.permissions }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw Failure.stalled("桌面已由另一个任务占用")
        }
        descriptor = fd
    }

    func validate() throws {
        guard descriptor >= 0 else { throw Failure.interrupted }
        var lease = stat(), path = stat()
        guard fstat(descriptor, &lease) == 0, lstat(file.path, &path) == 0,
              lease.st_dev == path.st_dev, lease.st_ino == path.st_ino else { throw Failure.interrupted }
        try peers()
    }
    func release() {
        if descriptor >= 0 { close(descriptor); descriptor = -1 }
    }
    deinit { release() }
}
