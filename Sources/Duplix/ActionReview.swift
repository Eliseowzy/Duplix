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

    private static let sensitive = [
        "发送", "發送", "寄出", "发布", "發佈", "分享", "提交", "确认", "确定", "同意", "允许",
        "付款", "支付", "转账", "汇款", "购买", "下单", "结算", "订阅", "充值", "授权", "结账",
        "刪除", "購買", "下單", "轉帳", "轉賬", "確認", "傳送", "安裝", "下載",
        "删除", "移除", "清空", "清除", "废纸篓", "抹掉", "覆盖", "替换", "卸载", "丢弃",
        "登录", "登入", "注册", "安装", "下载", "上传", "保存", "邀请",
        "send", "publish", "post", "share", "submit", "confirm", "allow", "accept", "agree",
        "pay", "transfer", "purchase", "buy", "checkout", "placeorder", "subscribe", "authorize",
        "delete", "remove", "trash", "erase", "clear", "discard", "replace", "overwrite",
        "signin", "login", "signup", "install", "download", "upload", "save", "invite",
        "booknow", "ordernow", "proceed", "continue", "继续", "预订", "立即订购"
    ]

    private static func sensitiveLabel(_ label: String) -> Bool {
        let words = label.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
        let compact = words.joined()
        return compact.isEmpty || words.contains("ok") || sensitive.contains { compact.contains($0) }
    }

    static func reason(for action: ComputerAction, label: String?) -> String? {
        switch action {
        case .click, .clickElement:
            guard let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "无法辨认点击目标"
            }
            if sensitiveLabel(label) { return "点击可能提交或更改数据的控件" }
            if case .click(_, _, _, let count) = action, count > 1 { return "连续点击 \(count) 次" }
        case .drag:
            return "拖动对象，可能移动或删除内容"
        case .type(let text, let enter), .typeElement(_, let text, let enter):
            if enter || text.rangeOfCharacter(from: .newlines) != nil {
                return "输入文字并发送回车，可能直接提交"
            }
            if let label, sensitiveLabel(label) { return "向敏感控件输入文字" }
        case .key(let combo):
            if combo.forbidden { return nil } // Always refused by Desktop, even with consent.
            switch combo.key {
            case .code(36): return "按回车，可能发送或提交"
            case .code(51), .code(117): return "按删除键，可能移除文件或内容"
            case .code(49): return "按空格，可能触发当前控件"
            case .character(let key):
                if let label, sensitiveLabel(label) { return "向敏感控件发送按键" }
                if combo.flags == .maskCommand && "acfl".contains(key) { return nil }
                if !combo.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty {
                    return "执行快捷键，可能提交或更改数据"
                }
            default:
                if !combo.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty {
                    return "执行组合键，可能更改数据"
                }
            }
        default: break
        }
        return nil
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
