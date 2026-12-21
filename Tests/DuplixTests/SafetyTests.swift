import Foundation
import CoreGraphics
import Testing
import DuplixCore
@testable import Duplix

private final class FocusTarget: TextInputTarget {
    var isTextInput = true
    var ownsKeyboardFocus = false
    var acceptsFocus = false
    var redirects = false
    var requests = 0
    func requestFocus() -> Bool {
        requests += 1
        ownsKeyboardFocus = acceptsFocus && !redirects
        return acceptsFocus
    }
}

@Test func typingRequiresRealFocusEvenAfterSuccessfulRequest() async throws {
    let target = FocusTarget()
    target.isTextInput = false
    await #expect(throws: Refusal.self) { try await target.acquireFocus() }
    #expect(target.requests == 0)
    target.isTextInput = true
    await #expect(throws: DeferredAction.self) { try await target.acquireFocus() }
    target.acceptsFocus = true
    target.redirects = true
    await #expect(throws: DeferredAction.self) { try await target.acquireFocus() }
    target.redirects = false
    try await target.acquireFocus()
    try target.requireFocus()
    target.ownsKeyboardFocus = false
    #expect(throws: DeferredAction.self) { try target.requireFocus() }
}

@Test @MainActor func blockedAppsCannotLeakViaFallbackContext() {
    let context = AccessibilityContext()
    var titleReads = 0
    func privateTitle() -> String {
        titleReads += 1
        return "private-window"
    }
    for bundle in AccessibilityPrivacy.blockedBundleIDs {
        let text = context.compactContext(bundleID: bundle, pid: 1, fallbackApp: "private-app",
                                          fallbackWindow: privateTitle(), localTime: "time")
        #expect(!text.contains("private-"))
    }
    #expect(titleReads == 0)
    let regular = context.compactContext(bundleID: "com.example.test", pid: 2, fallbackApp: "App",
                                        fallbackWindow: "Title", localTime: "time")
    #expect(regular.contains("App") && regular.contains("Title"))
}

@Test func eventValidationIsScopedToOneSession() throws {
    let events: [Event] = [.tools([Call(id: "same", name: "wait", arguments: [:])])]
    var first = EventValidator()
    var second = EventValidator()
    #expect(try first.validate(events).count == 1)
    #expect(throws: Failure.self) { try first.validate(events) }
    #expect(try second.validate(events).count == 1)
    #expect(throws: Failure.self) { try second.validate([.failed()]) }
    #expect(throws: Failure.self) { try second.validate([.interrupted]) }
}

@Test @MainActor func physicalKeyHoldsAndSyntheticEscapeAreSeparated() throws {
    let interruption = InputInterruption()
    let monitor = InputMonitor(interruption: interruption, sharedPointer: SharedPointerState())
    monitor.isBusy = { true }
    var escapes = 0
    monitor.onDoubleEscape = { escapes += 1 }
    // Feed event objects directly. Never install a tap or post system input.
    func feed(_ code: CGKeyCode, down: Bool, tagged: Bool = false) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.eventSourceUserData, value: tagged ? duplixEventTag : 0)
        monitor.process(event: event, type: down ? .keyDown : .keyUp, allowRewrite: false)
    }
    try feed(53, down: true, tagged: true)
    try feed(53, down: true, tagged: true)
    #expect(escapes == 0)
    try feed(11, down: true)
    try feed(12, down: true)
    try feed(11, down: false)
    if case .deferFreshFrame = interruption.beginAction(.keyboard, capturedAt: .now) {} else {
        Issue.record("The second physical key is still held")
    }
    try feed(12, down: false)
    #expect(interruption.beginAction(.keyboard, capturedAt: .now) == .allow)
    interruption.endAction()
    try feed(53, down: true)
    try feed(53, down: false)
    try feed(53, down: true)
    #expect(escapes == 1)
}

@Test func sensitiveInputPolicyCoversElementAndCoordinateActions() throws {
    let click = ComputerAction.click(x: 2, y: 1, button: .left, count: 1)
    for label in ["确认付款", "移到废纸篓", "发送", "提交订单", "Buy now", "Sign In", "DELEte", "S\u{200B}end", "上传", "下载", ""] {
        #expect(ActionReview.reason(for: click, label: label) != nil)
        #expect(ActionReview.reason(for: .clickElement(id: 1), label: label) != nil)
    }
    #expect(ActionReview.reason(for: click, label: nil) != nil)
    #expect(ActionReview.reason(for: click, label: "下一页") == nil)
    #expect(ActionReview.reason(for: .clickElement(id: 2), label: "Search") == nil)
    for key in ["return", "cmd+return", "cmd+delete", "cmd+shift+d", "space", "forwarddelete"] {
        let action = ComputerAction.key(try KeyCombo(key))
        #expect(ActionReview.reason(for: action, label: nil) != nil)
    }
    #expect(ActionReview.reason(for: .type("a\nb", enter: false), label: nil) != nil)
    #expect(ActionReview.reason(for: .typeElement(id: 2, text: "a", enter: true), label: nil) != nil)
    #expect(ActionReview.reason(for: .type("a", enter: false), label: "搜索") == nil)
    #expect(ActionReview.reason(for: .drag(fromX: 0, fromY: 1, toX: 2, toY: 3), label: nil) != nil)
}

@Test func serviceErrorsUseOnlyTrustedMessages() {
    #expect(ServiceIssue(code: "data_inspection_failed") == .blocked)
    #expect(ServiceIssue(code: nil, status: 403) == .unauthorized)
    #expect(ServiceIssue(code: nil, status: 429) == .rateLimit)
    #expect(ServiceIssue(code: nil, status: 503) == .unavailable)
    #expect(ServiceIssue(code: "private-response-example").message == ServiceIssue.unknown.message)
}
