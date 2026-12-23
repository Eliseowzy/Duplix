import AppKit
import ApplicationServices
import Carbon
import Darwin
import DuplixCore

extension ProcessIdentity {
    /// Captures the live process instance (PID + kernel start time) via `sysctl`.
    static func of(_ pid: pid_t) -> ProcessIdentity? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0,
              size > 0, info.kp_proc.p_pid == pid else { return nil }
        let t = info.kp_proc.p_starttime
        return ProcessIdentity(pid: pid, startSec: Int(t.tv_sec), startUsec: Int(t.tv_usec))
    }
}

/// Manages browser/Electron Accessibility enablement (`AXEnhancedUserInterface` and `AXManualAccessibility`)
/// so Chromium and Electron expose their `AXWebArea` DOM tree on demand, and restores every attribute
/// Duplix flipped itself on stop, app quit, or next launch after a crash.
final class ManualAccessibilityController: @unchecked Sendable {
    static let shared = ManualAccessibilityController()

    private static let messagingTimeout: Float = 0.25

    private let lock = NSLock()
    private var pending: [FlippedAXAttribute] = []
    // A pre-write intent alone cannot prove who enabled an AX flag.
    private var confirmed = Set<FlippedAXAttribute>()
    private weak var lease: DesktopLease?
    private var storageAvailable = true

    func attach(_ lease: DesktopLease) throws {
        try lease.validate()
        lock.lock()
        defer { lock.unlock() }
        self.lease = lease
    }
    private var ledger = ManualAccessibilityLedger()
    var stateFile: URL? = URL.applicationSupportDirectory.appending(path: "Duplix/ax-enablement-v1.json")

    private static func readBool(_ axApp: AXUIElement, attribute: AXEnablementAttribute) -> Bool? {
        var current: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, attribute.rawValue as CFString, &current) == .success else {
            return nil
        }
        return current as? Bool
    }

    /// Hold the same lock from the preflight read through durable intent and read-back.
    private func flipOn(_ app: AXUIElement, _ id: ProcessIdentity, attribute: AXEnablementAttribute) -> ManualAXOutcome {
        guard let original = Self.readBool(app, attribute: attribute) else { return .failed }
        if original { return .alreadyOn }
        guard let lease, (try? lease.validate()) != nil else { return .failed }
        let item = FlippedAXAttribute(process: id, attribute: attribute, owner: lease.generation)
        guard storageAvailable, let file = stateFile,
              !pending.contains(where: { $0.process == id && $0.attribute == attribute }),
              Self.persist(pending + [item], to: file) else { return .failed }
        pending.append(item)
        guard (try? lease.validate()) != nil, ProcessIdentity.of(id.pid) == id, Self.readBool(app, attribute: attribute) == false else {
            pending.removeLast()
            storageAvailable = Self.persist(pending, to: file)
            return .failed
        }
        guard AXUIElementSetAttributeValue(app, attribute.rawValue as CFString, kCFBooleanTrue) == .success,
              Self.readBool(app, attribute: attribute) == true else { return .failed }
        confirmed.insert(item)
        return .flipped
    }

    /// Turns on web Accessibility for Chromium browsers / Electron apps if currently off.
    /// Chrome only supports `AXEnhancedUserInterface`; Electron supports both, with `AXEnhancedUserInterface`
    /// reliably exposing `AXWebArea` (even when AppKit returns `-25208`, verified via read-back).
    /// Returns true when any attribute was freshly flipped on.
    @discardableResult
    func enableIfNeeded(for app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        guard pid != getpid(), !AccessibilityPrivacy.isBlocked(bundleID: app.bundleIdentifier) else { return false }
        guard let id = ProcessIdentity.of(pid) else { return false }
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        let due = ledger.due(id, now: now)
        lock.unlock()
        guard due else { return false }

        let electronPath = app.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path
        let isElectron = electronPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        guard ManualAccessibilityLedger.wantsManualAccessibility(bundleID: app.bundleIdentifier, isElectron: isElectron) else {
            lock.lock()
            ledger.markSkipped(id)
            lock.unlock()
            return false
        }

        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, Self.messagingTimeout)

        lock.lock()
        defer { lock.unlock() }
        guard ledger.due(id, now: now) else { return false }
        let enhanced = flipOn(axApp, id, attribute: .enhancedUserInterface)
        ledger.record(id, attribute: .enhancedUserInterface, enhanced, now: now)
        if isElectron && enhanced == .failed {
            let manual = flipOn(axApp, id, attribute: .manualAccessibility)
            ledger.record(id, attribute: .manualAccessibility, manual, now: now)
            return manual == .flipped
        }
        return enhanced == .flipped
    }

    func restoreAll() {
        lock.lock()
        defer { lock.unlock() }
        _ = ledger.takeFlippedAndReset()
        restorePending()
    }

    func restoreAfterCrash() {
        lock.lock()
        defer { lock.unlock() }
        guard let lease, (try? lease.validate()) != nil, let file = stateFile, FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = try? Data(contentsOf: file),
              let records = try? JSONDecoder().decode([FlippedAXAttribute].self, from: data) else {
            storageAvailable = false
            return
        }
        guard records.count <= ManualAccessibilityLedger.maxSavedRows else { storageAvailable = false; return }
        pending = records
        confirmed.removeAll()
        restorePending()
    }

    /// True keeps an unresolved intent for a later check. Read-back is
    /// required after restoration, and the process incarnation must match.
    static func needsRecovery(_ item: FlippedAXAttribute, current: ProcessIdentity, owned: Bool,
                              read: () -> Bool?, restore: () -> Void) -> Bool {
        guard current == item.process else { return false }
        guard let enabled = read() else { return true }
        guard enabled else { return false }
        guard owned else { return true }
        restore()
        return read() != false
    }

    private func restorePending() {
        guard storageAvailable, let lease, (try? lease.validate()) != nil, let file = stateFile, !pending.isEmpty else { return }
        pending = pending.filter { item in
            let pid = item.process.pid
            guard let current = ProcessIdentity.of(pid) else { return kill(pid, 0) == 0 || errno != ESRCH }
            guard current == item.process else { return false }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
            return Self.needsRecovery(item, current: current, owned: confirmed.contains(item), read: {
                Self.readBool(app, attribute: item.attribute)
            }, restore: {
                guard (try? lease.validate()) != nil, ProcessIdentity.of(pid) == item.process else { return }
                AXUIElementSetAttributeValue(app, item.attribute.rawValue as CFString, kCFBooleanFalse)
            })
        }
        confirmed.formIntersection(pending)
        storageAvailable = Self.persist(pending, to: file)
    }

    static func persist(_ items: [FlippedAXAttribute], to file: URL) -> Bool {
        guard items.count <= ManualAccessibilityLedger.maxSavedRows,
              let data = ManualAccessibilityLedger.encodeFlipped(items) else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            return true
        } catch { return false }
    }
}

/// Fail-soft, timeout-bounded wrapper over macOS `AXUIElement`.
/// All Accessibility IPC in Duplix goes through this type so timeouts and secure-field guards always apply.
final class AXNode: @unchecked Sendable {
    static let defaultTimeout: Float = 0.15

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
        "AXLink", "AXDisclosureTriangle", "AXTab",
    ]
    static let interactiveRoles: Set<String> = textRoles.union(pressRoles).union(["AXRow", "AXCell", "AXSlider"])
    static let containerRoles: Set<String> = [
        "AXApplication", "AXWindow", "AXGroup", "AXGenericElement", "AXScrollArea",
        "AXSplitGroup", "AXLayoutArea", "AXWebArea", "AXList", "AXOutline", "AXTable",
    ]

    let element: AXUIElement

    init(_ element: AXUIElement, timeout: Float = AXNode.defaultTimeout) {
        self.element = element
        AXUIElementSetMessagingTimeout(element, timeout)
    }

    static func application(pid: pid_t, timeout: Float = AXNode.defaultTimeout) -> AXNode {
        AXNode(AXUIElementCreateApplication(pid), timeout: timeout)
    }

    static func systemWide(timeout: Float = 0.25) -> AXNode {
        AXNode(AXUIElementCreateSystemWide(), timeout: timeout)
    }

    func attr(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return err == .success ? value : nil
    }

    func string(_ name: String) -> String? {
        guard let v = attr(name) else { return nil }
        if let s = v as? String { return s }
        if let url = v as? URL { return url.absoluteString }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    var role: String { string(kAXRoleAttribute) ?? "" }
    var subrole: String { string(kAXSubroleAttribute) ?? "" }
    var title: String { string(kAXTitleAttribute) ?? "" }
    var label: String { string(kAXDescriptionAttribute) ?? "" }
    var placeholder: String { string("AXPlaceholderValue") ?? "" }
    var help: String { string(kAXHelpAttribute) ?? "" }
    var identifier: String { string(kAXIdentifierAttribute) ?? "" }
    var urlString: String? { string("AXURL") ?? string("AXDocument") }
    var enabled: Bool { (attr(kAXEnabledAttribute) as? Bool) ?? true }
    var isFocused: Bool { (attr(kAXFocusedAttribute) as? Bool) ?? false }
    var isSelected: Bool { (attr(kAXSelectedAttribute) as? Bool) ?? false }
    var isSecure: Bool { AccessibilityPrivacy.isSecure(role: role, subrole: subrole) }

    /// Never reads `AXValue` on password/secure fields.
    var safeValue: String? {
        guard !isSecure else { return nil }
        return string(kAXValueAttribute)
    }

    /// Never reads `AXSelectedText` on password/secure fields.
    var safeSelectedText: String? {
        guard !isSecure else { return nil }
        return string(kAXSelectedTextAttribute)
    }

    var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(element, &p)
        return p
    }

    var frame: CGRect? {
        guard let p = attr(kAXPositionAttribute), let s = attr(kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size),
              point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let arr = names as? [String] else { return [] }
        return arr
    }

    @discardableResult
    func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }

    @discardableResult
    func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, name as CFString, value) == .success
    }

    func node(_ name: String) -> AXNode? {
        guard let v = attr(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement)
    }

    var parent: AXNode? { node(kAXParentAttribute) }
    var focused: AXNode? { node(kAXFocusedUIElementAttribute) }

    var children: [AXNode] {
        guard let arr = attr(kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        return arr.map { AXNode($0) }
    }

    var visibleChildren: [AXNode] {
        guard let arr = attr(kAXVisibleChildrenAttribute) as? [AXUIElement] else { return [] }
        return arr.map { AXNode($0) }
    }

    /// Prefers `AXVisibleChildren` on scrollable/web containers when non-empty to avoid scanning off-screen DOM nodes.
    func preferredChildren(forRole r: String) -> [AXNode] {
        if r == "AXWebArea" || r == "AXScrollArea" || r == "AXTable" || r == "AXOutline" || r == "AXList" {
            let visible = visibleChildren
            if !visible.isEmpty { return visible }
        }
        return children
    }

    var allWindows: [AXNode] {
        var out: [AXNode] = []
        let priority = [node(kAXFocusedWindowAttribute), node(kAXMainWindowAttribute), focused?.node(kAXWindowAttribute)]
        for case let w? in priority where !out.contains(where: { CFEqual($0.element, w.element) }) {
            out.append(w)
        }
        if let arr = attr(kAXWindowsAttribute) as? [AXUIElement] {
            for raw in arr {
                let w = AXNode(raw)
                if !out.contains(where: { CFEqual($0.element, w.element) }) { out.append(w) }
            }
        }
        return out
    }

    func element(at point: CGPoint) -> AXNode? {
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &out) == .success, let out else {
            return nil
        }
        return AXNode(out)
    }

    /// Deep hit-test: asks the app via `AXUIElementCopyElementAtPosition` and refines coarse container hits.
    func elementOrDeepest(at point: CGPoint, maxNodes: Int = 600) -> AXNode? {
        let hit = element(at: point).flatMap { h -> AXNode? in
            if h.role == "AXApplication" { return h }
            return (h.frame?.contains(point) ?? false) ? h : nil
        }
        if let hit, !Self.containerRoles.contains(hit.role) {
            return hit
        }
        var best: (node: AXNode, area: CGFloat)?
        let roots = hit.map { $0.role == "AXApplication" ? allWindows : [$0] } ?? allWindows
        var stack = roots.filter { $0.frame?.contains(point) ?? true }
        var seen = 0
        while !Task.isCancelled, let current = stack.popLast(), seen < maxNodes {
            seen += 1
            let r = current.role
            if AccessibilityPrivacy.isSecure(role: r, subrole: current.subrole) { continue }
            guard let f = current.frame, f.contains(point) else { continue }
            let area = f.width * f.height
            if area > 0, best == nil || area <= best!.area {
                best = (current, area)
            }
            stack.append(contentsOf: current.preferredChildren(forRole: r))
        }
        return best?.node ?? hit
    }

    /// Takes a live snapshot for stale-target validation right before clicking/typing an element by `#id`.
    func liveSnapshot(fallbackName: String = "") -> ElementSnapshot? {
        let r = role
        guard !r.isEmpty, let f = frame, f.width > 0, f.height > 0 else { return nil }
        let own = AccessibilityText.clean(title, maxLength: 100)
            ?? AccessibilityText.clean(label, maxLength: 100)
            ?? AccessibilityText.clean(placeholder, maxLength: 80)
            ?? AccessibilityText.clean(help, maxLength: 80)
            ?? ""
        let resolvedName = own.isEmpty ? fallbackName : own
        return ElementSnapshot(role: r, name: resolvedName, frame: f, enabled: enabled, pid: pid)
    }
}

extension AXNode: TextInputTarget {
    var isTextInput: Bool { Self.textRoles.contains(role) }
    func requestFocus() -> Bool { set(kAXFocusedAttribute, kCFBooleanTrue) }
    var ownsKeyboardFocus: Bool {
        guard let current = Self.systemWide().focused else { return false }
        return CFEqual(current.element, element)
    }
}

/// Checks whether keyboard input is currently targeting a password field or macOS Secure Event Input.
enum SecureInputGuard {
    static func isSecureFocused() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        let system = AXNode.systemWide(timeout: 0.25)
        guard let focused = system.focused else { return false }
        return focused.isSecure
    }
}

/// Bound pair of numbered element info and its live `AXNode` handle.
struct LiveUIElement: Sendable {
    let info: UIElementInfo
    let node: AXNode
}

/// Performs bounded, privacy-safe Accessibility tree walks off the main thread.
enum AccessibilityReader {
    struct CaptureResult: Sendable {
        let snapshot: PageSnapshot
        let liveElements: [Int: LiveUIElement]
    }

    private static func layerKind(role: String, subrole: String) -> String? {
        if role == "AXMenu" { return "menu" }
        if role == "AXPopover" { return "popover" }
        if role == "AXSheet" { return "sheet" }
        if role == "AXWindow" && (subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXSheet") {
            return "dialog"
        }
        return nil
    }

    /// Collects concise child static text for composite clickable elements (e.g. React `<a><div><span>...</span></div></a>`).
    private static func liftedText(from node: AXNode, maxNodes: Int = 14, maxDepth: Int = 4) -> String? {
        var stack: [(AXNode, Int)] = node.children.reversed().map { ($0, 1) }
        var parts: [String] = []
        var seen = 0
        while let (cur, depth) = stack.popLast(), seen < maxNodes, parts.count < 4 {
            seen += 1
            let r = cur.role
            if AccessibilityPrivacy.isSecure(role: r, subrole: cur.subrole) { continue }
            if r == "AXStaticText" || r == "AXHeading" {
                let text = AccessibilityText.clean(cur.title, maxLength: 80)
                    ?? AccessibilityText.clean(cur.safeValue, maxLength: 80)
                    ?? AccessibilityText.clean(cur.label, maxLength: 80)
                if let text, !parts.contains(text) {
                    parts.append(text)
                }
            } else if depth < maxDepth {
                stack.append(contentsOf: cur.children.reversed().map { ($0, depth + 1) })
            }
        }
        guard !parts.isEmpty else { return nil }
        return AccessibilityText.clean(parts.joined(separator: " · "), maxLength: 100)
    }

    private static func transientRoots(of root: AXNode, windows: [AXNode]) -> [(node: AXNode, layer: String)] {
        var out: [(AXNode, String)] = []
        func add(_ n: AXNode) {
            guard let layer = layerKind(role: n.role, subrole: n.subrole),
                  let f = n.frame, f.width > 1, f.height > 1 else { return }
            if out.contains(where: { CFEqual($0.0.element, n.element) }) { return }
            out.append((n, layer))
        }
        root.children.forEach(add)
        for w in windows.prefix(3) {
            add(w)
            w.children.forEach(add)
        }
        var p = root.focused
        for _ in 0..<10 {
            guard let cur = p else { break }
            let r = cur.role
            if layerKind(role: r, subrole: cur.subrole) != nil {
                add(cur)
                break
            }
            if r == "AXApplication" || r == "AXWindow" { break }
            p = cur.parent
        }
        return out
    }

    private static func summarizeFocused(_ root: AXNode) -> (summary: String?, selectedText: String?) {
        guard let focused = root.focused else { return (nil, nil) }
        if focused.isSecure {
            return ("secure input (redacted)", nil)
        }
        let r = focused.role
        let sr = focused.subrole
        let short = AccessibilityText.shortRole(r, subrole: sr)
        let name = AccessibilityText.clean(focused.title, maxLength: 80)
            ?? AccessibilityText.clean(focused.label, maxLength: 80)
            ?? AccessibilityText.clean(focused.placeholder, maxLength: 60)
        let val = AXNode.textRoles.contains(r) ? AccessibilityText.clean(focused.safeValue, maxLength: 60) : nil
        var parts = [short]
        if let name { parts.append(AccessibilityText.quote(name)) }
        if let val, val != name { parts.append("=" + AccessibilityText.quote(val)) }
        let selected = AccessibilityText.clean(focused.safeSelectedText, maxLength: 240)
        return (parts.joined(separator: " "), selected)
    }

    private static func looksLikeWebURL(_ text: String?) -> String? {
        guard let cleaned = AccessibilityText.clean(text, maxLength: 512) else { return nil }
        if cleaned.hasPrefix("http://") || cleaned.hasPrefix("https://") {
            return URLShortener.shorten(cleaned, maxLength: 120, stripScheme: true)
        }
        if !cleaned.contains(" "), cleaned.contains("."), cleaned.count >= 4, cleaned.count <= 240 {
            return URLShortener.shorten("https://" + cleaned, maxLength: 120, stripScheme: true)
        }
        return nil
    }

    /// Probes the viewport via `AXUIElementCopyElementAtPosition` to wake Chromium's lazy renderer
    /// accessibility bridge and jump directly to the outermost `AXWebArea` (bypassing toolbar/bookmarks chrome).
    private static func locateWebArea(in root: AXNode, clip: CGRect, probeSecondPoint: Bool) -> AXNode? {
        guard clip.width >= 120, clip.height >= 120 else { return nil }
        var points = [CGPoint(x: clip.midX, y: clip.minY + clip.height * 0.55)]
        if probeSecondPoint {
            points.append(CGPoint(x: clip.midX, y: clip.minY + clip.height * 0.35))
        }
        for pt in points {
            guard let hit = root.element(at: pt) else { continue }
            var outermostWebArea: AXNode?
            let hitRole = hit.role
            if hitRole == "AXWebArea" {
                outermostWebArea = hit
            } else if hitRole == "AXScrollArea" {
                // On cold Chromium tabs, the first hit-test can land on AXScrollArea while waking AXWebArea.
                for child in hit.children where child.role == "AXWebArea" {
                    outermostWebArea = child
                    break
                }
            }
            var cur = hit.parent
            for _ in 0..<24 {
                guard let node = cur else { break }
                let r = node.role
                if r == "AXWebArea" {
                    outermostWebArea = node
                } else if r == "AXWindow" || r == "AXApplication" {
                    break
                }
                cur = node.parent
            }
            if let outermostWebArea {
                return outermostWebArea
            }
        }
        return nil
    }

    /// Captures a structured `PageSnapshot` and live element registry for the frontmost application.
    static func captureSnapshot(
        appName: String,
        bundleID: String?,
        pid: pid_t,
        windowTitle: String,
        displayFrame: CGRect,
        detailed: Bool,
        query: String?,
        enabler: ManualAccessibilityController = .shared
    ) -> CaptureResult? {
        guard !Task.isCancelled, AXIsProcessTrusted(), pid != getpid(), !AccessibilityPrivacy.isBlocked(bundleID: bundleID) else {
            return nil
        }

        let justEnabled = NSRunningApplication(processIdentifier: pid).map { enabler.enableIfNeeded(for: $0) } ?? false

        let root = AXNode.application(pid: pid)
        let windows = root.allWindows
        let primaryWindow = windows.first
        let windowClip: CGRect = {
            if let wf = primaryWindow?.frame {
                let clipped = wf.intersection(displayFrame)
                if !clipped.isNull && clipped.width > 40 && clipped.height > 40 { return clipped }
            }
            return displayFrame
        }()

        // Probe the viewport center to wake lazy Chromium web contents and seed AXWebArea ahead of chrome.
        var seedWebArea = locateWebArea(in: root, clip: windowClip, probeSecondPoint: justEnabled)
        if justEnabled && (seedWebArea == nil || seedWebArea?.children.isEmpty == true) {
            // Freshly enabled Chromium/Electron AX tree builds asynchronously (~150-200ms);
            // settling once on the first turn lets turn 1 immediately see the full AXWebArea DOM.
            Thread.sleep(forTimeInterval: 0.2)
            if let refreshed = locateWebArea(in: root, clip: windowClip, probeSecondPoint: true) {
                seedWebArea = refreshed
            }
        }

        let (focusedSummary, selectedText) = summarizeFocused(root)
        let transient = transientRoots(of: root, windows: windows)

        var pageURL: String? = primaryWindow?.urlString
            .flatMap { $0.isEmpty ? nil : URLShortener.shorten($0, maxLength: 120, stripScheme: true) }
        var isWebPage = false

        let maxNodes = detailed ? 3200 : 1600
        let deadline = ProcessInfo.processInfo.systemUptime + (detailed ? 0.45 : 0.25)
        let rawLimit = detailed ? 420 : 220

        struct WorkItem {
            let node: AXNode
            let layer: String?
            let inWebArea: Bool
            let isTransientRoot: Bool
            let isSeedWebArea: Bool
        }

        var stack: [WorkItem] = []
        if let primaryWindow {
            stack.append(WorkItem(node: primaryWindow, layer: nil, inWebArea: false, isTransientRoot: false, isSeedWebArea: false))
        }
        if let seedWebArea {
            stack.append(WorkItem(node: seedWebArea, layer: nil, inWebArea: false, isTransientRoot: false, isSeedWebArea: true))
        }
        for item in transient.reversed() {
            stack.append(WorkItem(node: item.node, layer: item.layer, inWebArea: false, isTransientRoot: true, isSeedWebArea: false))
        }

        var rawItems: [(node: AXNode, raw: RawUIElement)] = []
        rawItems.reserveCapacity(min(rawLimit, 160))
        var textExcerpts: [String] = []
        var excerptSet: Set<String> = []
        var seen = 0

        while !Task.isCancelled, let item = stack.popLast(), seen < maxNodes, rawItems.count < rawLimit,
              ProcessInfo.processInfo.systemUptime < deadline {
            seen += 1
            let node = item.node
            if !item.isTransientRoot, transient.contains(where: { CFEqual($0.node.element, node.element) }) {
                continue
            }
            if !item.isSeedWebArea, let seedWebArea, CFEqual(seedWebArea.element, node.element) {
                continue
            }

            let r = node.role
            let sr = node.subrole
            if AccessibilityPrivacy.isSecure(role: r, subrole: sr) { continue }

            let nowWebArea = item.inWebArea || r == "AXWebArea"
            if r == "AXWebArea" {
                isWebPage = true
                if pageURL == nil, let u = node.urlString {
                    pageURL = URLShortener.shorten(u, maxLength: 120, stripScheme: true)
                }
            }

            // Prune off-screen containers inside WebArea early to avoid wasting IPC on scrolled-out DOM.
            let nodeFrame = node.frame
            if item.inWebArea, AXNode.containerRoles.contains(r), let f = nodeFrame, f.width > 0, f.height > 0 {
                if !f.intersects(windowClip) { continue }
            }

            let layer = layerKind(role: r, subrole: sr) ?? item.layer
            let isStandardInteractive = AXNode.interactiveRoles.contains(r)
            let isAddressBar = (r == "AXTextField" || r == "AXComboBox") &&
                (node.identifier.lowercased().contains("address") || node.label.lowercased().contains("address") || node.label.contains("地址"))
            if isAddressBar && pageURL == nil {
                pageURL = looksLikeWebURL(node.safeValue)
            }

            var isClickableWebCard = false
            var elementURL: String? = nil
            if nowWebArea && !isStandardInteractive && (r == "AXGroup" || r == "AXGenericElement" || r == "AXStaticText") {
                if let u = node.urlString, !u.isEmpty {
                    elementURL = u
                    isClickableWebCard = true
                } else if let f = nodeFrame,
                          f.width >= 16, f.height >= 12,
                          f.height <= displayFrame.height * 0.45,
                          f.width <= displayFrame.width * 0.92,
                          node.actions.contains(kAXPressAction) {
                    isClickableWebCard = true
                }
            }

            let isHeadingOrText = r == "AXHeading" || r == "AXStaticText"
            let shouldRecord = isStandardInteractive || isClickableWebCard || (isHeadingOrText && (detailed || query != nil))
            var skipTextChildren = false

            if shouldRecord, let f = nodeFrame, f.width > 1, f.height > 1, windowClip.contains(CGPoint(x: f.midX, y: f.midY)) {
                var title = node.title
                let label = node.label
                let placeholder = node.placeholder
                let help = node.help
                let value = node.safeValue
                if elementURL == nil && (r == "AXLink" || nowWebArea) {
                    elementURL = node.urlString
                }

                // Lift text from composite clickable children (e.g. `<a><div><span>Job Title</span></div></a>`).
                let actionable = isStandardInteractive || isClickableWebCard
                if actionable && title.isEmpty && label.isEmpty && placeholder.isEmpty && (value ?? "").isEmpty {
                    if let lifted = liftedText(from: node) {
                        title = lifted
                        if r == "AXLink" || r == "AXButton" || r == "AXTab" || r == "AXMenuItem" {
                            skipTextChildren = true
                        }
                    }
                }

                let raw = RawUIElement(
                    role: r,
                    subrole: sr,
                    title: title.isEmpty ? nil : title,
                    label: label.isEmpty ? nil : label,
                    placeholder: placeholder.isEmpty ? nil : placeholder,
                    value: value,
                    url: elementURL,
                    help: help.isEmpty ? nil : help,
                    enabled: node.enabled,
                    focused: node.isFocused,
                    selected: node.isSelected,
                    actionable: actionable,
                    layer: layer,
                    inWebArea: nowWebArea,
                    rect: f,
                    pid: pid
                )
                rawItems.append((node: node, raw: raw))

                if detailed && isHeadingOrText && textExcerpts.count < 40 {
                    if let snippet = AccessibilityText.clean(title.isEmpty ? (value ?? label) : title, maxLength: 180),
                       snippet.count >= 2, excerptSet.insert(snippet).inserted {
                        textExcerpts.append(r == "AXHeading" ? "## \(snippet)" : snippet)
                    }
                }
            } else if detailed && isHeadingOrText && textExcerpts.count < 40,
                      let f = nodeFrame, f.width > 1, f.height > 1, windowClip.contains(CGPoint(x: f.midX, y: f.midY)) {
                if let snippet = AccessibilityText.clean(node.title.isEmpty ? (node.safeValue ?? node.label) : node.title, maxLength: 180),
                   snippet.count >= 2, excerptSet.insert(snippet).inserted {
                    textExcerpts.append(r == "AXHeading" ? "## \(snippet)" : snippet)
                }
            }

            // Do not descend into text inputs or already-flattened leaf links/buttons.
            if AXNode.textRoles.contains(r) || skipTextChildren {
                continue
            }

            let kids = node.preferredChildren(forRole: r)
            guard !kids.isEmpty else { continue }

            // Push non-WebArea children first and WebArea children LAST so WebArea is popped & crawled FIRST
            // (before Chrome's tab bar and bookmarks bar consume the node budget).
            var nonWeb: [AXNode] = []
            var web: [AXNode] = []
            for kid in kids.reversed() {
                if !nowWebArea && kid.role == "AXWebArea" {
                    web.append(kid)
                } else {
                    nonWeb.append(kid)
                }
            }
            for kid in nonWeb {
                stack.append(WorkItem(node: kid, layer: layer, inWebArea: nowWebArea, isTransientRoot: false, isSeedWebArea: false))
            }
            for kid in web {
                stack.append(WorkItem(node: kid, layer: layer, inWebArea: true, isTransientRoot: false, isSeedWebArea: false))
            }
        }

        let built = AccessibilityTableBuilder.build(
            from: rawItems.map(\.raw),
            displayFrame: displayFrame,
            limit: detailed ? 140 : 60,
            includeText: detailed,
            query: query
        )

        var liveMap: [Int: LiveUIElement] = [:]
        liveMap.reserveCapacity(built.elements.count)
        for (element, sourceIdx) in zip(built.elements, built.sourceIndices) {
            liveMap[element.id] = LiveUIElement(info: element, node: rawItems[sourceIdx].node)
        }

        let snapshot = PageSnapshot(
            appName: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            pageURL: pageURL,
            focusedSummary: focusedSummary,
            selectedText: selectedText,
            elements: built.elements,
            textExcerpts: textExcerpts,
            truncated: built.truncated || seen >= maxNodes || rawItems.count >= rawLimit,
            isWebPage: isWebPage
        )
        return CaptureResult(snapshot: snapshot, liveElements: liveMap)
    }

    // Keep URLs and formatting in the receipt, separate from the real control name.
    struct Hit: Sendable {
        let role: String
        let name: String?
        let description: String
    }

    static func describeElement(at point: CGPoint, ownPID: pid_t = getpid()) async -> String? {
        hitTest(at: point, ownPID: ownPID)?.description
    }

    static func hitTest(at point: CGPoint, ownPID: pid_t = getpid()) -> Hit? {
        guard AXIsProcessTrusted() else { return nil }
        guard let targetPID = windowOwnerPID(at: point, excluding: ownPID) else { return nil }
        let running = NSRunningApplication(processIdentifier: targetPID)
        guard !AccessibilityPrivacy.isBlocked(bundleID: running?.bundleIdentifier) else { return nil }

        let appNode = AXNode.application(pid: targetPID)
        guard var hit = appNode.elementOrDeepest(at: point) else { return nil }
        if hit.isSecure {
            return Hit(role: "secure", name: nil, description: "secure input field")
        }

        // Climb from static text / image inside a link, button, tab, or menu item to report the interactive control.
        let leafRoles: Set<String> = ["AXStaticText", "AXImage", "AXGenericElement", "AXGroup"]
        if leafRoles.contains(hit.role) && !hit.actions.contains(kAXPressAction) {
            var ancestor = hit.parent
            for _ in 0..<3 {
                guard let cur = ancestor else { break }
                let r = cur.role
                if AXNode.interactiveRoles.contains(r) || cur.actions.contains(kAXPressAction) {
                    hit = cur
                    break
                }
                if r == "AXWebArea" || r == "AXWindow" || r == "AXApplication" { break }
                ancestor = cur.parent
            }
        }

        let r = hit.role
        let sr = hit.subrole
        if AccessibilityPrivacy.isSecure(role: r, subrole: sr) {
            return Hit(role: "secure", name: nil, description: "secure input field")
        }

        let short = AccessibilityText.shortRole(r, subrole: sr)
        let ownName = AccessibilityText.clean(hit.title, maxLength: 72)
            ?? AccessibilityText.clean(hit.label, maxLength: 72)
            ?? AccessibilityText.clean(hit.placeholder, maxLength: 60)
        let name = ownName ?? (r == "AXStaticText" ? AccessibilityText.clean(hit.safeValue, maxLength: 72) : nil)
            ?? (AXNode.interactiveRoles.contains(r) ? liftedText(from: hit) : nil)
            ?? (AXNode.pressRoles.contains(r) ? AccessibilityText.clean(hit.help, maxLength: 72) : nil)
        let url = (r == "AXLink" || hit.urlString != nil) ? URLShortener.shorten(hit.urlString, maxLength: 64, stripScheme: true) : nil
        let hasPress = hit.actions.contains(kAXPressAction)
        let interactive = AXNode.interactiveRoles.contains(r) || hasPress || url != nil

        if !interactive && AXNode.containerRoles.contains(r) && name == nil {
            return Hit(role: short, name: nil, description: "non-interactive \(short) (empty area)")
        }

        var parts = [interactive ? short : "non-interactive \(short)"]
        if let name { parts.append(AccessibilityText.quote(name)) }
        if let url { parts.append("(-> \(url))") }
        return Hit(role: short, name: name, description: parts.joined(separator: " "))
    }

    static func windowOwnerPID(at point: CGPoint, excluding ownPID: pid_t) -> pid_t? {
        guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [Object] else {
            return nil
        }
        for info in infos {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.contains(point) else { continue }
            return pid
        }
        return nil
    }
}

/// Window geometry may select a display even when the title must be withheld.
enum FrontWindow {
    private static func info(pid: pid_t) -> Object? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [Object]
        return windows?.first {
            $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0
        }
    }

    static func title(pid: pid_t, bundleID: String?) -> String {
        guard !AccessibilityPrivacy.isBlocked(bundleID: bundleID) else { return "" }
        return info(pid: pid)?[kCGWindowName as String] as? String ?? ""
    }

    @MainActor static func bounds() -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let dict = info(pid: pid)?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dict)
    }
}

/// Shared `@MainActor` bridge between `Screen` (observation) and `Desktop` (element actions & hit-test).
@MainActor final class AccessibilityContext {
    let enabler: ManualAccessibilityController
    private(set) var observation: ContinuousClock.Instant?
    private(set) var tableID: UUID?
    private var process: ProcessIdentity?
    private var refreshID = UUID()
    struct ControlTable {
        let generation: UUID
        let observed: ContinuousClock.Instant
        let owner: ProcessIdentity
        func matches(_ shot: Shot, foreground: ProcessIdentity?) -> Bool {
            generation == shot.tableID && observed == shot.capturedAt && owner == foreground
        }
    }

    func matches(_ shot: Shot) -> Bool {
        guard let process, let observation, let tableID,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return false }
        return ControlTable(generation: tableID, observed: observation, owner: process)
            .matches(shot, foreground: ProcessIdentity.of(pid))
    }
    private(set) var latestSnapshot: PageSnapshot?
    private(set) var liveElements: [Int: LiveUIElement] = [:]

    init(enabler: ManualAccessibilityController = .shared) {
        self.enabler = enabler
    }

    /// Captures a bounded AX snapshot for the active display off the main thread.
    func refresh(displayFrame: CGRect, capturedAt: ContinuousClock.Instant = .now, detailed: Bool = false, query: String? = nil) async -> PageSnapshot? {
        let generation = UUID()
        refreshID = generation
        tableID = nil
        process = nil
        guard let app = NSWorkspace.shared.frontmostApplication else {
            latestSnapshot = nil
            liveElements.removeAll()
            return nil
        }
        let enabler = self.enabler
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier
        let name = app.localizedName ?? "unknown"
        let identity = ProcessIdentity.of(pid)
        let read = Task.detached(priority: .userInitiated) {
            AccessibilityReader.captureSnapshot(
                appName: name,
                bundleID: bundleID,
                pid: pid,
                windowTitle: FrontWindow.title(pid: pid, bundleID: bundleID),
                displayFrame: displayFrame,
                detailed: detailed,
                query: query,
                enabler: enabler
            )
        }
        let result = await withTaskCancellationHandler {
            await read.value
        } onCancel: {
            read.cancel()
        }
        guard !Task.isCancelled, refreshID == generation else { return nil }
        let current = identity != nil && ProcessIdentity.of(pid) == identity &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? result : nil
        process = identity
        tableID = current == nil ? nil : generation
        observation = capturedAt
        latestSnapshot = current?.snapshot
        liveElements = current?.liveElements ?? [:]
        return latestSnapshot
    }

    func lookup(id: Int) -> LiveUIElement? {
        liveElements[id]
    }

    func compactContext(bundleID: String?, pid: pid_t?, fallbackApp: String, fallbackWindow: @autoclosure () -> String, localTime: String) -> String {
        guard !AccessibilityPrivacy.isBlocked(bundleID: bundleID) else {
            return "Frontmost window withheld for privacy. Local time: \(localTime)."
        }
        if let snapshot = latestSnapshot, snapshot.pid == pid {
            return snapshot.compactContext(localTime: localTime)
        }
        return "Frontmost app: \(fallbackApp). Window: \(fallbackWindow().prefix(200)). Local time: \(localTime)."
    }

    func cleanup() {
        refreshID = UUID()
        process = nil
        tableID = nil
        observation = nil
        latestSnapshot = nil
        liveElements.removeAll()
        enabler.restoreAll()
    }
}
