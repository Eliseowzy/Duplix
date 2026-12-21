import Foundation
import CoreGraphics
import Testing
import DuplixCore

@Test func accessibilityPrivacyBlocksSensitiveAppsAndPasswordFields() {
    for app in Floor.blockedApps {
        #expect(AccessibilityPrivacy.isBlocked(bundleID: app), "Floor blocked app \(app) must be AX-blocked")
    }
    for pm in ["com.1password.1password", "com.bitwarden.desktop", "com.lastpass.LastPass", "com.apple.Passwords"] {
        #expect(AccessibilityPrivacy.isBlocked(bundleID: pm), "Password manager \(pm) must be AX-blocked")
    }
    #expect(!AccessibilityPrivacy.isBlocked(bundleID: "com.google.Chrome"))
    #expect(!AccessibilityPrivacy.isBlocked(bundleID: nil))

    #expect(AccessibilityPrivacy.isSecure(role: "AXSecureTextField", subrole: ""))
    #expect(AccessibilityPrivacy.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
    #expect(!AccessibilityPrivacy.isSecure(role: "AXTextField", subrole: "AXSearchField"))
}

@Test func manualAccessibilityLedgerTracksFlippedAndRestoresOnlyOwnChanges() {
    #expect(ManualAccessibilityLedger.wantsManualAccessibility(bundleID: "com.google.Chrome", isElectron: false))
    #expect(ManualAccessibilityLedger.wantsManualAccessibility(bundleID: "company.thebrowser.Browser", isElectron: false))
    #expect(ManualAccessibilityLedger.wantsManualAccessibility(bundleID: "com.example.electron", isElectron: true))
    #expect(!ManualAccessibilityLedger.wantsManualAccessibility(bundleID: "com.apple.Safari", isElectron: false))
    // Blocked Electron password manager must never be enabled.
    #expect(!ManualAccessibilityLedger.wantsManualAccessibility(bundleID: "me.proton.pass.electron", isElectron: true))

    // macOS AppKit quirk: AXEnhancedUserInterface set can return -25208 yet read back true.
    #expect(ManualAccessibilityLedger.evaluateFlip(wasOn: true, setSucceeded: false, isNowOn: true) == .alreadyOn)
    #expect(ManualAccessibilityLedger.evaluateFlip(wasOn: false, setSucceeded: false, isNowOn: true) == .flipped)
    #expect(ManualAccessibilityLedger.evaluateFlip(wasOn: false, setSucceeded: true, isNowOn: false) == .flipped)
    #expect(ManualAccessibilityLedger.evaluateFlip(wasOn: false, setSucceeded: false, isNowOn: false) == .failed)

    var ledger = ManualAccessibilityLedger()
    let chrome = ProcessIdentity(pid: 101, startSec: 1700, startUsec: 10)
    let arc = ProcessIdentity(pid: 202, startSec: 1700, startUsec: 20)
    let flaky = ProcessIdentity(pid: 303, startSec: 1700, startUsec: 30)

    #expect(ledger.due(chrome, now: 10.0))
    let r1 = ledger.record(chrome, attribute: .enhancedUserInterface, .flipped, now: 10.0)
    #expect(r1)
    #expect(!ledger.due(chrome, now: 20.0))

    // Already on by another assistive app: must not appear in flipped.
    let r2 = ledger.record(arc, attribute: .enhancedUserInterface, .alreadyOn, now: 10.0)
    #expect(!r2)
    #expect(!ledger.due(arc, now: 20.0))
    #expect(ledger.flipped == [FlippedAXAttribute(process: chrome, attribute: .enhancedUserInterface)])

    // Failed attempt retries only after retryAfter seconds.
    let r3 = ledger.record(flaky, attribute: .enhancedUserInterface, .failed, now: 10.0)
    #expect(!r3)
    #expect(!ledger.due(flaky, now: 11.0))
    #expect(ledger.due(flaky, now: 12.1))
    let r4 = ledger.record(flaky, attribute: .manualAccessibility, .flipped, now: 12.1)
    #expect(r4)

    let expected = [
        FlippedAXAttribute(process: chrome, attribute: .enhancedUserInterface),
        FlippedAXAttribute(process: flaky, attribute: .manualAccessibility),
    ]
    let encoded = ManualAccessibilityLedger.encodeFlipped(ledger.flipped)
    #expect(encoded != nil)
    let decoded = encoded.map(ManualAccessibilityLedger.decodeFlipped) ?? []
    #expect(decoded == expected)

    let toRestore = ledger.takeFlippedAndReset()
    #expect(toRestore == expected)
    #expect(ledger.flipped.isEmpty)
    #expect(ledger.due(chrome, now: 30.0))

    // PID reuse guard.
    let reused = ProcessIdentity(pid: 101, startSec: 1800, startUsec: 99)
    #expect(ProcessIdentity.stillBound(chrome, current: chrome))
    #expect(!ProcessIdentity.stillBound(chrome, current: reused))
    #expect(!ProcessIdentity.stillBound(chrome, current: nil))
}

@Test func urlShortenerStripsTrackingNoiseAndPreservesMeaningfulParams() {
    let raw = "https://jobs.example.com/openings/detail?lang=zh&id=42&track_id=sample-123&utm_source=newsletter&spm=demo"
    let short = URLShortener.shorten(raw, maxLength: 100, stripScheme: true)
    #expect(short == "jobs.example.com/openings/detail?lang=zh&id=42")

    let truncated = URLShortener.shorten("https://example.com/very/long/path/segment/alpha/beta/gamma/delta/epsilon", maxLength: 36, stripScheme: true)
    #expect(truncated?.count == 36)
    #expect(truncated?.hasSuffix("…") == true)

    #expect(URLShortener.shorten("javascript:alert(1)") == nil)
    #expect(URLShortener.shorten("   ") == nil)
}

@Test func accessibilityTextStripsFormatCharsAndCollapsesWhitespace() {
    let sneaky = "Se\u{200B}nd\t  now\n\rplease\u{FEFF}"
    #expect(AccessibilityText.clean(sneaky) == "Send now please")
    #expect(AccessibilityText.shortRole("AXTextField", subrole: "AXSearchField") == "search")
    #expect(AccessibilityText.shortRole("AXLink") == "link")
    #expect(AccessibilityText.shortRole("AXRadioButton", subrole: "AXTabButton") == "tab")
}

@Test func staleCheckDetectsMovedRoleLabelAndProcessChanges() {
    let base = ElementSnapshot(role: "AXLink", name: "API 研发工程师", frame: CGRect(x: 300, y: 500, width: 280, height: 32), enabled: true, pid: 42)
    let jitter = ElementSnapshot(role: "AXLink", name: "API 研发工程师", frame: CGRect(x: 302, y: 503, width: 280, height: 32), enabled: true, pid: 42)
    #expect(ElementStaleCheck.changed(base, jitter) == nil)

    let scrolled = ElementSnapshot(role: "AXLink", name: "API 研发工程师", frame: CGRect(x: 300, y: 380, width: 280, height: 32), enabled: true, pid: 42)
    #expect(ElementStaleCheck.changed(base, scrolled) != nil)

    let renamed = ElementSnapshot(role: "AXLink", name: "其他职位", frame: base.frame, enabled: true, pid: 42)
    #expect(ElementStaleCheck.changed(base, renamed) != nil)

    let differentRole = ElementSnapshot(role: "AXButton", name: base.name, frame: base.frame, enabled: true, pid: 42)
    #expect(ElementStaleCheck.changed(base, differentRole) != nil)

    let differentPID = ElementSnapshot(role: base.role, name: base.name, frame: base.frame, enabled: true, pid: 99)
    #expect(ElementStaleCheck.changed(base, differentPID) != nil)

    #expect(ElementStaleCheck.changed(base, nil) != nil)
}

@Test func tableBuilderPrioritizesPopupsAndWebAreaOverBookmarksDedupsAndFilters() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let raw: [RawUIElement] = [
        // Off-screen DOM element (must be dropped).
        RawUIElement(role: "AXLink", title: "Offscreen Job", inWebArea: true, rect: CGRect(x: 300, y: 920, width: 200, height: 30), pid: 10),
        // Secure password field (must be dropped).
        RawUIElement(role: "AXTextField", subrole: "AXSecureTextField", title: "Password", value: "dummy-password", inWebArea: true, rect: CGRect(x: 300, y: 200, width: 200, height: 30), pid: 10),
        // Browser bookmark in chrome (tier 3).
        RawUIElement(role: "AXButton", title: "Example Bookmark", inWebArea: false, rect: CGRect(x: 80, y: 90, width: 80, height: 24), pid: 10),
        // Redundant clickable group wrapper with extra timestamp suffix at the same center as a semantic link (must be folded into the link!).
        RawUIElement(role: "AXGroup", title: "平台组-API 研发工程师-远程 · 10d", inWebArea: true, rect: CGRect(x: 300, y: 550, width: 300, height: 32), pid: 10),
        // WebArea clickable job link (tier 2 — must rank ahead of bookmark and replace the generic group!).
        RawUIElement(role: "AXLink", title: "平台组-API 研发工程师-远程", url: "https://jobs.example.com/openings/detail?id=42&utm_source=x", inWebArea: true, rect: CGRect(x: 300, y: 550, width: 300, height: 32), pid: 10),
        // Near-duplicate link at same center (must be deduped).
        RawUIElement(role: "AXLink", title: "平台组-API 研发工程师-远程", inWebArea: true, rect: CGRect(x: 301, y: 551, width: 300, height: 32), pid: 10),
        // Checkbox state renders cleanly as (checked) instead of ="1" / ="0".
        RawUIElement(role: "AXCheckBox", title: "仅看远程", value: "1", inWebArea: true, rect: CGRect(x: 100, y: 400, width: 80, height: 24), pid: 10),
        // Open menu item (tier 0 — must be #1!).
        RawUIElement(role: "AXMenuItem", title: "在新标签页中打开", layer: "menu", inWebArea: false, rect: CGRect(x: 400, y: 300, width: 160, height: 24), pid: 10),
    ]

    let built = AccessibilityTableBuilder.build(from: raw, displayFrame: display, limit: 20, includeText: false)
    #expect(built.elements.count == 4)
    #expect(built.elements[0].id == 1)
    #expect(built.elements[0].name == "在新标签页中打开")
    #expect(built.elements[0].layer == "menu")
    #expect(built.elements[1].id == 2)
    #expect(built.elements[1].name == "仅看远程")
    #expect(built.elements[1].promptLine().contains("(checked)"))
    #expect(!built.elements[1].promptLine().contains("=\"1\""))
    #expect(built.elements[2].id == 3)
    #expect(built.elements[2].shortRole == "link")
    #expect(built.elements[2].name == "平台组-API 研发工程师-远程")
    #expect(built.elements[2].centerX == 450)
    #expect(built.elements[2].centerY == 708)
    #expect(built.elements[2].url == "jobs.example.com/openings/detail?id=42")
    #expect(built.elements[3].id == 4)
    #expect(built.elements[3].name == "Example Bookmark")

    // Keyword query narrows to matching elements and points to the semantic link index.
    let filtered = AccessibilityTableBuilder.build(from: raw, displayFrame: display, limit: 20, includeText: false, query: "api 研发")
    #expect(filtered.elements.count == 1)
    #expect(filtered.elements[0].shortRole == "link")
    #expect(filtered.elements[0].name == "平台组-API 研发工程师-远程")
    #expect(filtered.sourceIndices == [4])
}

@Test func pageSnapshotFormatsCompactContextAndDetailedInspectionAndStallGuardUsesUIState() {
    let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let raw = [
        RawUIElement(role: "AXTextField", subrole: "AXSearchField", placeholder: "输入关键词", value: "api", focused: true, inWebArea: true, rect: CGRect(x: 100, y: 380, width: 700, height: 40), pid: 10),
        RawUIElement(role: "AXLink", title: "平台组-API 研发工程师-远程", url: "https://jobs.example.com/openings/detail?id=42", inWebArea: true, rect: CGRect(x: 300, y: 550, width: 300, height: 32), pid: 10),
        RawUIElement(role: "AXButton", title: "下一页", inWebArea: true, rect: CGRect(x: 660, y: 400, width: 30, height: 30), pid: 10),
    ]
    let built = AccessibilityTableBuilder.build(from: raw, displayFrame: display)
    let snapshot = PageSnapshot(
        appName: "Google Chrome",
        bundleID: "com.google.Chrome",
        pid: 10,
        windowTitle: "示例公司招聘",
        pageURL: "jobs.example.com/openings?lang=zh",
        focusedSummary: "search \"输入关键词\" =\"api\"",
        selectedText: nil,
        elements: built.elements,
        textExcerpts: ["## 在招职位", "共22个岗位"],
        truncated: false,
        isWebPage: true
    )

    let compact = snapshot.compactContext(localTime: "13:20")
    #expect(compact.contains("URL: jobs.example.com/openings?lang=zh"))
    #expect(compact.contains("Focused: search"))
    #expect(compact.contains("#1 search"))
    #expect(compact.contains("平台组-API 研发工程师-远程"))

    let detailed = snapshot.detailedInspection(query: nil)
    #expect(detailed.contains("Visible text:"))
    #expect(detailed.contains("## 在招职位"))

    // AXHeading stores its level in AXValue ("2"); promptLine must not emit noisy ="2".
    let heading = AccessibilityTableBuilder.build(
        from: [RawUIElement(role: "AXHeading", title: "在招职位", value: "2", actionable: false, inWebArea: true, rect: CGRect(x: 200, y: 120, width: 120, height: 28), pid: 10)],
        displayFrame: display,
        includeText: true
    ).elements
    #expect(heading.count == 1)
    #expect(!heading[0].promptLine().contains("=\"2\""))

    // Carousel scenario: different pixel fingerprints, identical semantic uiState -> StallGuard still catches repeated click!
    let uiSig = snapshot.stateSignature
    #expect(uiSig != nil)
    let bannerA = Shot(jpeg: Data([1]), frame: display, fingerprint: [UInt8](repeating: 40, count: 1440), uiState: uiSig)
    let bannerB = Shot(jpeg: Data([2]), frame: display, fingerprint: [UInt8](repeating: 200, count: 1440), uiState: uiSig)
    var carouselGuard = StallGuard()
    let missedClick = ComputerAction.click(x: 468, y: 566, button: .left, count: 1)
    #expect(carouselGuard.record(actions: [missedClick], before: bannerA, after: bannerB) == .ok)
    if case .warn = carouselGuard.record(actions: [missedClick], before: bannerB, after: bannerA) {} else {
        Issue.record("Expected StallGuard to warn on repeated click across rotating carousel when uiState is unchanged")
    }
    if case .stop = carouselGuard.record(actions: [missedClick], before: bannerA, after: bannerB) {} else {
        Issue.record("Expected StallGuard to stop on 3rd repeated click across rotating carousel")
    }

    // Tiny visual change (e.g., typing in Chrome Cmd+F) that changes uiState is NOT treated as unchanged!
    let findBefore = Shot(jpeg: Data([1]), frame: display, fingerprint: [UInt8](repeating: 30, count: 1440), uiState: "find:audio")
    let findAfter = Shot(jpeg: Data([2]), frame: display, fingerprint: [UInt8](repeating: 30, count: 1440), uiState: "find:研发工程师")
    #expect(!findAfter.visuallyUnchanged(from: findBefore))

    // Passive inspect_ui does not increment unchangedStreak, but identical repeated inspect_ui still stops loops.
    var inspectGuard = StallGuard()
    #expect(inspectGuard.record(actions: [.inspectUI(query: "api")], before: bannerA, after: bannerA) == .ok)
    #expect(inspectGuard.record(actions: [.inspectUI(query: "远程")], before: bannerA, after: bannerA) == .ok)
    if case .warn = inspectGuard.record(actions: [.inspectUI(query: "api")], before: bannerA, after: bannerA) {} else {
        Issue.record("Expected StallGuard to warn when repeating identical inspect_ui on same state")
    }
}

@Test func newElementAndInspectActionsParseAndHaveExpectedScopes() throws {
    let clickEl = try ComputerAction(Call(id: "1", name: "click_element", arguments: ["id": 12]))
    #expect(clickEl == .clickElement(id: 12))
    #expect(clickEl.scope == .mouseButton)
    #expect(clickEl.changesScreen)

    let typeEl = try ComputerAction(Call(id: "2", name: "type_element", arguments: ["id": 3, "text": "api", "press_enter": true]))
    #expect(typeEl == .typeElement(id: 3, text: "api", enter: true))
    #expect(typeEl.scope == .keyboard)
    #expect(typeEl.changesScreen)

    let inspectAll = try ComputerAction(Call(id: "3", name: "inspect_ui", arguments: [:]))
    #expect(inspectAll == .inspectUI(query: nil))
    #expect(inspectAll.scope == .passive)
    #expect(!inspectAll.changesScreen)

    let inspectQuery = try ComputerAction(Call(id: "4", name: "inspect_ui", arguments: ["query": "  研发工程师  "]))
    #expect(inspectQuery == .inspectUI(query: "研发工程师"))

    #expect(throws: ComputerAction.Invalid.self) {
        try ComputerAction(Call(id: "5", name: "click_element", arguments: ["id": 0]))
    }
    #expect(throws: ComputerAction.Invalid.self) {
        try ComputerAction(Call(id: "6", name: "type_element", arguments: ["id": 1, "text": ""]))
    }
}
