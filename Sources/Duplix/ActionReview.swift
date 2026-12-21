import Foundation
import CoreGraphics
import DuplixCore

/// Built locally from the proposed input and the live target, never from a model's
/// assertion that a user has already approved a task.
struct ActionReview: Equatable {
    let message: String
    let pid: Int32?
    let snapshot: ElementSnapshot?
    let hit: String?

    private static func kind(_ bundleID: String?) -> ComputerAction.ApplicationKind {
        guard let id = bundleID else { return .other }
        if ManualAccessibilityLedger.chromiumBrowsers.contains(id) { return .browser }
        switch id.lowercased() {
        case "com.apple.safari", "com.apple.safaritechnologypreview", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition":
            return .browser
        case "com.apple.ichat", "com.tencent.xinwechat", "com.tencent.qq", "com.tinyspeck.slackmacgap",
             "com.microsoft.teams", "com.microsoft.teams2", "com.hnc.discord", "ru.keepcoder.telegram",
             "com.whatsapp", "com.facebook.archon", "org.whispersystems.signal-desktop", "com.openai.chat":
            return .chat
        case "com.apple.mail", "com.microsoft.outlook", "org.mozilla.thunderbird": return .mail
        case "com.apple.finder": return .files
        default: return .other
        }
    }

    static func reason(for action: ComputerAction, label: String?, role: String = "",
                       bundleID: String? = nil, defaultButton: String? = nil) -> String? {
        func fold(_ value: String?) -> String? {
            AccessibilityText.clean(value)?.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                                                      locale: Locale(identifier: "en_US_POSIX"))
        }
        return action.reviewReason(foldedLabel: fold(label), role: role, app: kind(bundleID),
                                   defaultButton: fold(defaultButton))
    }

    static func describe(_ action: ComputerAction) -> String {
        switch action {
        case .click(let x, let y, let button, let count):
            return "\(button == .right ? "右键" : "左键")点击 (\(x), \(y)) × \(count)"
        case .clickElement(let id): return "点击控件 #\(id)"
        case .drag(let x, let y, let a, let b): return "拖动 (\(x), \(y)) → (\(a), \(b))"
        case .type(let text, _), .typeElement(_, let text, _):
            return "输入 \(text.count) 个字符：\(text)"
        case .key(let combo):
            let modifiers: [(CGEventFlags, String)] = [
                (.maskControl, "⌃"), (.maskAlternate, "⌥"), (.maskShift, "⇧"), (.maskCommand, "⌘")
            ]
            let prefix = modifiers.compactMap { combo.flags.contains($0.0) ? $0.1 : nil }.joined()
            switch combo.key {
            case .character(let c): return prefix + String(c).uppercased()
            case .code(let code):
                return prefix + ([36: "Return", 49: "Space", 51: "Delete", 117: "Forward Delete"][Int(code)] ?? "键码 \(code)")
            }
        default: return ""
        }
    }
}

extension ComputerAction {
    var sendsReturn: Bool {
        switch self {
        case .key(let combo): return combo.key == .code(36)
        case .type(let text, let enter), .typeElement(_, let text, let enter):
            return enter || text.rangeOfCharacter(from: .newlines) != nil
        default: return false
        }
    }
}
