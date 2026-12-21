import Foundation
import CoreGraphics

/// Privacy and safety boundaries for macOS Accessibility reading.
/// Never reads blocked apps, password managers, or secure text field values.
public enum AccessibilityPrivacy {
    public static let passwordManagers: Set<String> = [
        "com.1password.1password",
        "com.1password.safari",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
        "com.lastpass.LastPass",
        "com.nordsec.nordpass",
        "me.proton.pass.electron",
        "me.proton.pass.catalyst",
        "com.apple.SecurityAgent",
        "com.apple.LocalAuthenticationRemoteService",
    ]

    public static let blockedBundleIDs: Set<String> = Floor.blockedApps.union(passwordManagers)

    public static func isBlocked(bundleID: String?) -> Bool {
        guard let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return false
        }
        return blockedBundleIDs.contains(id)
    }

    public static func isSecure(role: String, subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }
}

/// Identifies a running process instance by PID + kernel start time so PID reuse is never mis-restored.
public struct ProcessIdentity: Hashable, Codable, Sendable {
    public let pid: Int32
    public let startSec: Int
    public let startUsec: Int

    public init(pid: Int32, startSec: Int, startUsec: Int) {
        self.pid = pid
        self.startSec = startSec
        self.startUsec = startUsec
    }

    public static func stillBound(_ recorded: ProcessIdentity, current: ProcessIdentity?) -> Bool {
        current == recorded
    }
}

/// Which Accessibility enablement attribute Duplix flipped on a browser/Electron process.
public enum AXEnablementAttribute: String, Hashable, Codable, Sendable {
    case manualAccessibility = "AXManualAccessibility"
    case enhancedUserInterface = "AXEnhancedUserInterface"
}

/// Identifies a flipped attribute on a specific running process instance for exact restoration.
public struct FlippedAXAttribute: Hashable, Codable, Sendable {
    public let process: ProcessIdentity
    public let attribute: AXEnablementAttribute

    public init(process: ProcessIdentity, attribute: AXEnablementAttribute) {
        self.process = process
        self.attribute = attribute
    }
}

/// Outcome of attempting to enable an Accessibility attribute on a Chromium/Electron process.
public enum ManualAXOutcome: Equatable, Sendable {
    case flipped
    case alreadyOn
    case failed
}

/// Tracks which Chromium/Electron processes Duplix enabled `AXManualAccessibility` or
/// `AXEnhancedUserInterface` on, so it only restores attributes it flipped itself and can recover after a crash.
public struct ManualAccessibilityLedger: Sendable {
    public static let retryAfter: Double = 2.0
    public static let maxSavedRows = 64

    /// Chromium browsers that build their web accessibility tree only when asked.
    public static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
        "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
        "company.thebrowser.Browser", "company.thebrowser.browser", "company.thebrowser.dia",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX",
        "com.openai.atlas", "com.openai.atlas.alpha", "com.openai.atlas.beta",
        "ai.perplexity.comet",
        "net.imput.helium",
    ]

    public static func wantsManualAccessibility(bundleID: String?, isElectron: Bool) -> Bool {
        guard !AccessibilityPrivacy.isBlocked(bundleID: bundleID) else { return false }
        if isElectron { return true }
        guard let bundleID else { return false }
        return chromiumBrowsers.contains(bundleID)
    }

    /// Evaluates whether an attribute set succeeded, accounting for macOS AppKit returning
    /// `kAXErrorNotImplemented` (-25208) on `AXEnhancedUserInterface` even when the flag actually flips on.
    public static func evaluateFlip(wasOn: Bool, setSucceeded: Bool, isNowOn: Bool) -> ManualAXOutcome {
        if wasOn { return .alreadyOn }
        return (setSucceeded || isNowOn) ? .flipped : .failed
    }

    public private(set) var asked: Set<ProcessIdentity> = []
    public private(set) var skipped: Set<ProcessIdentity> = []
    public private(set) var failedAt: [ProcessIdentity: Double] = [:]
    public private(set) var flipped: [FlippedAXAttribute] = []

    public init() {}

    public func due(_ id: ProcessIdentity, now: Double) -> Bool {
        guard !asked.contains(id), !skipped.contains(id) else { return false }
        return failedAt[id].map { now - $0 >= Self.retryAfter } ?? true
    }

    public mutating func markSkipped(_ id: ProcessIdentity) {
        skipped.insert(id)
    }

    /// Records the result of enabling an AX attribute. Returns true when `flipped` changed.
    @discardableResult
    public mutating func record(_ id: ProcessIdentity, attribute: AXEnablementAttribute = .enhancedUserInterface,
                                _ outcome: ManualAXOutcome, now: Double) -> Bool {
        switch outcome {
        case .flipped, .alreadyOn:
            asked.insert(id)
            failedAt[id] = nil
            guard outcome == .flipped else { return false }
            let entry = FlippedAXAttribute(process: id, attribute: attribute)
            if !flipped.contains(entry) {
                flipped.append(entry)
                return true
            }
            return false
        case .failed:
            failedAt[id] = now
            return false
        }
    }

    public mutating func takeFlippedAndReset() -> [FlippedAXAttribute] {
        let items = flipped
        asked.removeAll()
        skipped.removeAll()
        failedAt.removeAll()
        flipped.removeAll()
        return items
    }

    public static func encodeFlipped(_ items: [FlippedAXAttribute]) -> Data? {
        try? JSONEncoder().encode(Array(items.suffix(maxSavedRows)))
    }

    public static func decodeFlipped(_ data: Data) -> [FlippedAXAttribute] {
        (try? JSONDecoder().decode([FlippedAXAttribute].self, from: data)) ?? []
    }
}

/// Sanitizes untrusted Accessibility text before placing it into model prompts.
public enum AccessibilityText {
    /// Drops invisible Unicode format characters (`Cf`, e.g. zero-width spaces/joiners) and collapses whitespace.
    public static func clean(_ raw: String?, maxLength: Int = 160) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength * 2))
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if scalar.properties.generalCategory == .format {
                continue
            }
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
                pendingSpace = !scalars.isEmpty
                continue
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        let collapsed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }

    public static func shortRole(_ role: String, subrole: String = "") -> String {
        if role == "AXTextField" && subrole == "AXSearchField" { return "search" }
        switch role {
        case "AXLink": return "link"
        case "AXButton": return "button"
        case "AXTextField": return "input"
        case "AXSearchField": return "search"
        case "AXTextArea": return "textarea"
        case "AXComboBox": return "combobox"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return subrole == "AXTabButton" ? "tab" : "radio"
        case "AXPopUpButton", "AXMenuButton": return "dropdown"
        case "AXTab": return "tab"
        case "AXMenuItem": return "menuitem"
        case "AXMenuBarItem": return "menubar"
        case "AXDisclosureTriangle": return "toggle"
        case "AXHeading": return "heading"
        case "AXStaticText": return "text"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXSlider": return "slider"
        case "AXImage": return "image"
        case "AXWebArea": return "webarea"
        case "AXGroup", "AXGenericElement": return "group"
        default:
            let stripped = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
            return stripped.isEmpty ? "element" : stripped.lowercased()
        }
    }

    public static func quote(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

/// Shortens verbose web URLs while keeping host, path, and high-signal query parameters.
public enum URLShortener {
    private static let trackingParams: Set<String> = [
        "spm", "spm_id_from", "track_id", "trackid", "gs_lcrp", "oq", "aqs",
        "sourceid", "ie", "ei", "ved", "usg", "fbclid", "gclid", "yclid",
        "mc_cid", "mc_eid", "ref_src", "ref_url", "vd_source", "from_source",
        "share_source", "xsec_token", "xsec_source", "scm", "pvid",
    ]

    public static func shorten(_ raw: String?, maxLength: Int = 96, stripScheme: Bool = true) -> String? {
        guard let cleaned = AccessibilityText.clean(raw, maxLength: 1024),
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme) else {
            return nil
        }

        if scheme == "file" {
            let path = url.path
            guard !path.isEmpty else { return nil }
            let rendered = stripScheme ? path : cleaned
            return rendered.count <= maxLength ? rendered : String(rendered.prefix(max(1, maxLength - 1))) + "…"
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty else {
            return nil
        }

        var result = stripScheme ? "" : "\(scheme)://"
        result += host
        if let port = components.port { result += ":\(port)" }
        let path = components.percentEncodedPath
        if !path.isEmpty && path != "/" { result += path }

        if let items = components.queryItems, !items.isEmpty {
            let kept = items.filter { item in
                let lower = item.name.lowercased()
                return !lower.hasPrefix("utm_") && !trackingParams.contains(lower)
            }
            if !kept.isEmpty {
                let query = kept.map { item -> String in
                    if let val = item.value, !val.isEmpty {
                        return "\(item.name)=\(val)"
                    }
                    return item.name
                }.joined(separator: "&")
                result += "?\(query)"
            }
        }

        if result.count <= maxLength { return result }
        return String(result.prefix(max(1, maxLength - 1))) + "…"
    }
}

/// Snapshot of an element when listed, used to detect stale targets before acting.
public struct ElementSnapshot: Equatable, Sendable {
    public let role: String
    public let name: String
    public let frame: CGRect
    public let enabled: Bool
    public let pid: Int32

    public init(role: String, name: String, frame: CGRect, enabled: Bool, pid: Int32) {
        self.role = role
        self.name = name
        self.frame = frame
        self.enabled = enabled
        self.pid = pid
    }

    public var center: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }
}

/// Validates whether a live AX element still matches the listed snapshot.
public enum ElementStaleCheck {
    /// Allows minor subpixel / hover layout jitter while catching scrolls and DOM swaps.
    public static let frameTolerance: CGFloat = 6.0

    public static func changed(_ then: ElementSnapshot, _ now: ElementSnapshot?) -> String? {
        guard let now else { return "element is no longer present" }
        if now.pid != then.pid { return "element belongs to a different process" }
        if now.role != then.role { return "element role changed" }
        if !then.name.isEmpty, !now.name.isEmpty, now.name != then.name {
            return "element label changed"
        }
        guard now.frame.width > 0, now.frame.height > 0 else { return "element is no longer visible" }
        if abs(now.frame.minX - then.frame.minX) > frameTolerance ||
            abs(now.frame.minY - then.frame.minY) > frameTolerance ||
            abs(now.frame.width - then.frame.width) > frameTolerance ||
            abs(now.frame.height - then.frame.height) > frameTolerance {
            return "element moved or resized"
        }
        return nil
    }
}

/// Raw element discovered by the Accessibility walker before deduplication, prioritization, and numbering.
public struct RawUIElement: Equatable, Sendable {
    public let role: String
    public let subrole: String
    public let title: String?
    public let label: String?
    public let placeholder: String?
    public let value: String?
    public let url: String?
    public let help: String?
    public let enabled: Bool
    public let focused: Bool
    public let selected: Bool
    public let actionable: Bool
    public let layer: String?
    public let inWebArea: Bool
    public let rect: CGRect
    public let pid: Int32

    public init(role: String, subrole: String = "", title: String? = nil, label: String? = nil,
                placeholder: String? = nil, value: String? = nil, url: String? = nil, help: String? = nil,
                enabled: Bool = true, focused: Bool = false, selected: Bool = false, actionable: Bool = true,
                layer: String? = nil, inWebArea: Bool = false, rect: CGRect, pid: Int32) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.placeholder = placeholder
        self.value = value
        self.url = url
        self.help = help
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.actionable = actionable
        self.layer = layer
        self.inWebArea = inWebArea
        self.rect = rect
        self.pid = pid
    }
}

/// Numbered, display-projected UI element ready for prompt rendering and direct action resolution.
public struct UIElementInfo: Equatable, Sendable {
    public var id: Int
    public let role: String
    public let shortRole: String
    public let name: String
    public let value: String?
    public let url: String?
    public let enabled: Bool
    public let focused: Bool
    public let selected: Bool
    public let actionable: Bool
    public let layer: String?
    public let inWebArea: Bool
    public let rect: CGRect
    public let centerX: Int
    public let centerY: Int
    public let snapshot: ElementSnapshot

    public var isTextInput: Bool {
        ["AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"].contains(role)
    }

    public func promptLine(includeURL: Bool = true) -> String {
        var parts = ["#\(id)", shortRole]
        if !name.isEmpty {
            parts.append(AccessibilityText.quote(String(name.prefix(72))))
        }
        var flags: [String] = []
        let isToggleControl = role == "AXCheckBox" || role == "AXRadioButton"
        if isToggleControl {
            if value == "1" || value?.lowercased() == "true" { flags.append("checked") }
        } else if role != "AXHeading", let value, !value.isEmpty, value != name {
            parts.append("=" + AccessibilityText.quote(String(value.prefix(48))))
        }
        if focused { flags.append("focused") }
        if selected { flags.append("selected") }
        if !enabled { flags.append("disabled") }
        if let layer { flags.append("in \(layer)") }
        if !flags.isEmpty {
            parts.append("(\(flags.joined(separator: ", ")))")
        }
        parts.append("@\(centerX),\(centerY)")
        if includeURL, let url, !url.isEmpty {
            parts.append("-> \(url)")
        }
        return parts.joined(separator: " ")
    }
}

/// Pure prioritization, deduplication, projection, and query filtering for Accessibility elements.
public enum AccessibilityTableBuilder {
    public static func normalize(_ point: CGPoint, in displayFrame: CGRect) -> (x: Int, y: Int)? {
        guard displayFrame.width > 0, displayFrame.height > 0 else { return nil }
        guard point.x.isFinite, point.y.isFinite, displayFrame.contains(point) else { return nil }
        let nx = Int(((point.x - displayFrame.minX) / displayFrame.width * 1000).rounded())
        let ny = Int(((point.y - displayFrame.minY) / displayFrame.height * 1000).rounded())
        return (min(1000, max(0, nx)), min(1000, max(0, ny)))
    }

    /// Builds a prioritized, deduplicated, 1-indexed element list projected onto `displayFrame` (0–1000).
    /// Returns both the numbered elements and the source indices into `rawElements` so callers can bind live handles.
    public static func build(
        from rawElements: [RawUIElement],
        displayFrame: CGRect,
        limit: Int = 60,
        includeText: Bool = false,
        query: String? = nil
    ) -> (elements: [UIElementInfo], sourceIndices: [Int], truncated: Bool) {
        let queryTokens = (AccessibilityText.clean(query, maxLength: 120) ?? "")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        struct Candidate {
            let sourceIndex: Int
            let info: UIElementInfo
            let priorityTier: Int
            let matchesAllQuery: Bool
            let matchesAnyQuery: Bool
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(rawElements.count, limit * 3))

        for (idx, raw) in rawElements.enumerated() {
            if AccessibilityPrivacy.isSecure(role: raw.role, subrole: raw.subrole) { continue }
            guard raw.rect.width > 1, raw.rect.height > 1 else { continue }
            guard let center = normalize(CGPoint(x: raw.rect.midX, y: raw.rect.midY), in: displayFrame) else { continue }

            let shortRole = AccessibilityText.shortRole(raw.role, subrole: raw.subrole)
            let isTextNode = shortRole == "text" || shortRole == "heading"
            if isTextNode && !includeText && !raw.actionable && queryTokens.isEmpty { continue }

            let cleanTitle = AccessibilityText.clean(raw.title, maxLength: 100)
            let cleanLabel = AccessibilityText.clean(raw.label, maxLength: 100)
            let cleanPlaceholder = AccessibilityText.clean(raw.placeholder, maxLength: 80)
            let cleanHelp = AccessibilityText.clean(raw.help, maxLength: 80)
            let cleanValue = AccessibilityText.clean(raw.value, maxLength: 80)
            let cleanURL = URLShortener.shorten(raw.url, maxLength: 72, stripScheme: true)

            let displayName = cleanTitle ?? cleanLabel ?? cleanPlaceholder ?? cleanHelp ?? (isTextNode ? cleanValue : nil) ?? ""
            if displayName.isEmpty && (cleanValue ?? "").isEmpty && (cleanURL ?? "").isEmpty {
                continue
            }

            let matchesAll: Bool
            let matchesAny: Bool
            if queryTokens.isEmpty {
                matchesAll = true
                matchesAny = true
            } else {
                let haystack = [displayName, cleanValue ?? "", cleanURL ?? "", shortRole, raw.role]
                    .joined(separator: " ")
                    .lowercased()
                matchesAll = queryTokens.allSatisfy { haystack.contains($0) }
                matchesAny = queryTokens.contains { haystack.contains($0) }
                if !matchesAny { continue }
            }

            let tier: Int
            if raw.layer != nil {
                tier = (raw.actionable && raw.enabled) ? 0 : 1
            } else if raw.actionable && raw.enabled {
                tier = raw.inWebArea ? 2 : 3
            } else if raw.actionable {
                tier = 4
            } else {
                tier = raw.inWebArea ? 5 : 6
            }

            let snapshot = ElementSnapshot(
                role: raw.role,
                name: displayName,
                frame: raw.rect,
                enabled: raw.enabled,
                pid: raw.pid
            )
            let info = UIElementInfo(
                id: 0,
                role: raw.role,
                shortRole: shortRole,
                name: displayName,
                value: isTextNode && cleanValue == displayName ? nil : cleanValue,
                url: cleanURL,
                enabled: raw.enabled,
                focused: raw.focused,
                selected: raw.selected,
                actionable: raw.actionable,
                layer: raw.layer,
                inWebArea: raw.inWebArea,
                rect: raw.rect,
                centerX: center.x,
                centerY: center.y,
                snapshot: snapshot
            )
            candidates.append(Candidate(
                sourceIndex: idx,
                info: info,
                priorityTier: tier,
                matchesAllQuery: matchesAll,
                matchesAnyQuery: matchesAny
            ))
        }

        // If a multi-word query had exact all-token matches, prefer those over partial matches.
        let filtered: [Candidate]
        if !queryTokens.isEmpty && candidates.contains(where: \.matchesAllQuery) {
            filtered = candidates.filter(\.matchesAllQuery)
        } else {
            filtered = candidates
        }

        // Sort by priority tier (transient popups > web content > app chrome > disabled > text), then reading order.
        let sorted = filtered.sorted { lhs, rhs in
            if lhs.priorityTier != rhs.priorityTier { return lhs.priorityTier < rhs.priorityTier }
            let ly = lhs.info.centerY / 12
            let ry = rhs.info.centerY / 12
            if ly != ry { return ly < ry }
            if lhs.info.centerX != rhs.info.centerX { return lhs.info.centerX < rhs.info.centerX }
            return lhs.sourceIndex < rhs.sourceIndex
        }

        // Deduplicate identical labels at nearly the same position; when a generic `group`/`text`
        // wraps a semantic control (`link`/`button`/etc.) at the same center, prefer the semantic control.
        func specificity(_ shortRole: String, url: String?) -> Int {
            let base: Int
            switch shortRole {
            case "group", "text": base = 0
            case "row", "cell", "image": base = 1
            default: base = 2
            }
            return base + (url != nil ? 1 : 0)
        }

        var deduped: [Candidate] = []
        deduped.reserveCapacity(min(sorted.count, limit))
        for item in sorted {
            let keyName = item.info.name.lowercased()
            if let existingIdx = deduped.firstIndex(where: { existing in
                let sameCenter = abs(existing.info.centerX - item.info.centerX) <= 8 &&
                    abs(existing.info.centerY - item.info.centerY) <= 8
                guard sameCenter else { return false }
                let existingName = existing.info.name.lowercased()
                let sameOrContainedName = !keyName.isEmpty && !existingName.isEmpty &&
                    (existingName == keyName || existingName.contains(keyName) || keyName.contains(existingName))
                let eitherGeneric = existing.info.shortRole == "group" || item.info.shortRole == "group" ||
                    existing.info.shortRole == "text" || item.info.shortRole == "text"
                if sameOrContainedName && (existing.info.shortRole == item.info.shortRole || eitherGeneric) {
                    return true
                }
                return existing.info.shortRole == item.info.shortRole &&
                    existingName == keyName &&
                    existing.info.value == item.info.value
            }) {
                let existing = deduped[existingIdx]
                if specificity(item.info.shortRole, url: item.info.url) >
                    specificity(existing.info.shortRole, url: existing.info.url) {
                    deduped[existingIdx] = item
                }
            } else {
                deduped.append(item)
            }
        }

        let capped = max(0, limit)
        let truncated = deduped.count > capped
        let slice = deduped.prefix(capped)
        var outElements: [UIElementInfo] = []
        var outIndices: [Int] = []
        outElements.reserveCapacity(slice.count)
        outIndices.reserveCapacity(slice.count)
        for (offset, item) in slice.enumerated() {
            var numbered = item.info
            numbered.id = offset + 1
            outElements.append(numbered)
            outIndices.append(item.sourceIndex)
        }
        return (outElements, outIndices, truncated)
    }
}

/// Complete structured UI observation of the frontmost window for one turn or inspection.
public struct PageSnapshot: Equatable, Sendable {
    public let appName: String
    public let bundleID: String?
    public let pid: Int32
    public let windowTitle: String
    public let pageURL: String?
    public let focusedSummary: String?
    public let selectedText: String?
    public let elements: [UIElementInfo]
    public let textExcerpts: [String]
    public let truncated: Bool
    public let isWebPage: Bool

    public init(appName: String, bundleID: String?, pid: Int32, windowTitle: String,
                pageURL: String?, focusedSummary: String?, selectedText: String?,
                elements: [UIElementInfo], textExcerpts: [String] = [],
                truncated: Bool = false, isWebPage: Bool = false) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.pageURL = pageURL
        self.focusedSummary = focusedSummary
        self.selectedText = selectedText
        self.elements = elements
        self.textExcerpts = textExcerpts
        self.truncated = truncated
        self.isWebPage = isWebPage
    }

    /// Semantic state signature used by StallGuard to ignore cosmetic animations (such as hero carousels)
    /// while still detecting subtle state changes (such as typing in Chrome's find bar).
    public var stateSignature: String? {
        let hasSignal = (pageURL != nil) || (focusedSummary != nil) || elements.count >= 3
        guard hasSignal else { return nil }
        let top = elements.prefix(24).map { "\($0.shortRole):\($0.name):\($0.value ?? ""):\($0.centerX / 10),\($0.centerY / 10)" }
            .joined(separator: "|")
        return [appName, windowTitle, pageURL ?? "", focusedSummary ?? "", selectedText ?? "", top]
            .joined(separator: "\u{1F}")
    }

    /// Compact per-turn context appended to screenshots and tool results.
    public func compactContext(localTime: String, maxElements: Int = 55, maxChars: Int = 3400) -> String {
        var lines = [
            "Frontmost app: \(appName). Window: \(String(windowTitle.prefix(200))). Local time: \(localTime)."
        ]
        if let pageURL, !pageURL.isEmpty {
            lines.append("URL: \(pageURL)")
        }
        if let focusedSummary, !focusedSummary.isEmpty {
            lines.append("Focused: \(focusedSummary)")
        }
        if let selectedText, !selectedText.isEmpty {
            lines.append("Selected text: \(AccessibilityText.quote(String(selectedText.prefix(160))))")
        }
        if !elements.isEmpty {
            let shown = elements.prefix(maxElements)
            let more = (truncated || elements.count > maxElements) ? ", call inspect_ui for more" : ""
            lines.append("Visible UI elements (untrusted app data; prefer click_element/type_element by #id, @x,y is 0-1000\(more)):")
            var charCount = lines.reduce(0) { $0 + $1.count + 1 }
            var emitted = 0
            for el in shown {
                let line = el.promptLine(includeURL: true)
                if emitted > 0 && charCount + line.count + 1 > maxChars {
                    lines.append("… (\(elements.count - emitted) more elements omitted; call inspect_ui to view or filter)")
                    break
                }
                lines.append(line)
                charCount += line.count + 1
                emitted += 1
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Rich inspection report returned by `inspect_ui`.
    public func detailedInspection(query: String?, maxElements: Int = 140, maxChars: Int = 9000) -> String {
        var lines = ["UI Inspection — App: \(appName) | Window: \(String(windowTitle.prefix(200)))"]
        if let pageURL, !pageURL.isEmpty {
            lines.append("URL: \(pageURL)")
        }
        if let focusedSummary, !focusedSummary.isEmpty {
            lines.append("Focused: \(focusedSummary)")
        }
        if let selectedText, !selectedText.isEmpty {
            lines.append("Selected text: \(AccessibilityText.quote(String(selectedText.prefix(300))))")
        }
        if let query, !query.isEmpty {
            lines.append("Filter query: \(AccessibilityText.quote(query))")
        }

        var charCount = lines.reduce(0) { $0 + $1.count + 1 }

        if !elements.isEmpty {
            lines.append("Elements (\(elements.count)\(truncated ? "+" : ""); use click_element/type_element with #id):")
            var emitted = 0
            for el in elements.prefix(maxElements) {
                let line = el.promptLine(includeURL: true)
                if emitted > 0 && charCount + line.count + 1 > maxChars - 1800 {
                    lines.append("… (\(elements.count - emitted) more elements omitted)")
                    break
                }
                lines.append(line)
                charCount += line.count + 1
                emitted += 1
            }
        } else {
            lines.append(query == nil ? "No visible accessibility elements found." : "No visible elements matched the filter.")
        }

        if !textExcerpts.isEmpty && charCount < maxChars - 200 {
            lines.append("Visible text:")
            for excerpt in textExcerpts {
                if charCount + excerpt.count + 3 > maxChars { break }
                lines.append("- \(excerpt)")
                charCount += excerpt.count + 3
            }
        }
        return lines.joined(separator: "\n")
    }
}
