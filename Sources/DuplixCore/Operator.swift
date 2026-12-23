import CDuplix
import Foundation
import CoreGraphics

/// One screenshot plus the display it came from. Model coordinates are 0-1000 on both axes.
public struct Shot: Sendable, Equatable {
    public let jpeg: Data
    /// Display bounds in global Quartz points (top-left origin), as used by CGEvent.
    public let frame: CGRect
    /// Active display captured in this frame, when known.
    public let displayID: CGDirectDisplayID?
    /// Monotonic timestamp binding proposed actions to the frame the model saw.
    public let capturedAt: ContinuousClock.Instant
    public let tableID: UUID?
    public func withTable(_ id: UUID?) -> Shot {
        Shot(jpeg: jpeg, frame: frame, displayID: displayID, capturedAt: capturedAt,
             fingerprint: fingerprint, uiState: uiState, tableID: id)
    }
    /// Compact grayscale sample below the menu bar, used to detect visual progress.
    public let fingerprint: [UInt8]
    /// Semantic Accessibility state signature (URL, window title, focus, top elements) when available.
    public let uiState: String?
    public init(jpeg: Data, frame: CGRect, displayID: CGDirectDisplayID? = nil,
                capturedAt: ContinuousClock.Instant = .now, fingerprint: [UInt8] = [],
                uiState: String? = nil, tableID: UUID? = nil) {
        self.jpeg = jpeg
        self.frame = frame
        self.displayID = displayID
        self.capturedAt = capturedAt
        self.tableID = tableID
        self.fingerprint = fingerprint
        self.uiState = uiState
    }
    public func point(_ x: Int, _ y: Int) -> CGPoint {
        CGPoint(x: frame.minX + frame.width * Double(x) / 1000, y: frame.minY + frame.height * Double(y) / 1000)
    }
    /// Default scroll target when the model omits coordinates: the content center of the frontmost
    /// window on this display, falling back to the display center below any top toolbar.
    public static func defaultScrollPoint(windowRect: CGRect?, displayFrame: CGRect) -> CGPoint {
        if let windowRect {
            let visible = windowRect.intersection(displayFrame)
            if !visible.isNull && visible.width >= 80 && visible.height >= 80 {
                return CGPoint(x: visible.midX, y: visible.minY + visible.height * 0.55)
            }
        }
        return CGPoint(x: displayFrame.minX + displayFrame.width * 0.5, y: displayFrame.minY + displayFrame.height * 0.55)
    }
    /// Compares two non-empty grayscale fingerprints with tolerance for compression jitter and cursor movement.
    public static func fingerprintsMatch(_ lhs: [UInt8], _ rhs: [UInt8],
                                         pixelTolerance: Int = 12, maxChangedFraction: Double = 0.003) -> Bool {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in
                duplix_matches(left.baseAddress, right.baseAddress, left.count, Int64(pixelTolerance), maxChangedFraction)
            }
        }
    }
    public func visuallyUnchanged(from previous: Shot) -> Bool {
        if let currentUI = uiState, let previousUI = previous.uiState, currentUI != previousUI {
            return false
        }
        return Self.fingerprintsMatch(fingerprint, previous.fingerprint)
    }
}

/// Resource domain touched by an action, used for conflict checking against physical input.
public enum InputScope: UInt8, Sendable, Equatable {
    case pointer
    case mouseButton
    case keyboard
    case drawing
    case passive
}

/// The model's vocabulary. Parsing is strict about shape and range, never about intent.
public enum ComputerAction: Codable, Equatable {
    public enum Button: String, Codable, Equatable, Sendable { case left, right }
    case click(x: Int, y: Int, button: Button, count: Int)
    case clickElement(id: Int)
    case move(x: Int, y: Int)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int)
    case type(String, enter: Bool)
    case typeElement(id: Int, text: String, enter: Bool)
    case key(KeyCombo)
    case scroll(x: Int?, y: Int?, dx: Int, dy: Int)
    case inspectUI(query: String?)
    case openApp(String)
    case wait(Int)
    case ask(String)
    case finish(message: String, title: String?, items: [String])

    public struct Invalid: Error, Equatable { public let reason: String }

    public init(_ call: Call) throws {
        self = try Rust.parse(["op": "parse", "name": call.name, "arguments": call.arguments])
    }

    public var scope: InputScope {
        switch self {
        case .move: .pointer
        case .click, .clickElement, .drag, .scroll: .mouseButton
        case .type, .typeElement, .key: .keyboard
        case .finish: .drawing
        case .inspectUI, .openApp, .wait, .ask: .passive
        }
    }

    public var changesScreen: Bool {
        switch self {
        case .wait, .ask, .finish, .inspectUI: false
        default: true
        }
    }
}

public struct KeyCombo: Codable, Equatable, Sendable {
    public enum Key: Equatable, Sendable {
        case code(UInt16)
        case character(Character)
    }
    public let flags: CGEventFlags
    public let key: Key

    static let named: [String: UInt16] = [
        "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]
    public init(flags: CGEventFlags, key: Key) {
        self.flags = flags
        self.key = key
    }

    public init(_ spec: String) throws {
        try self.init(tokens: [spec])
    }

    public init(tokens: [String]) throws {
        self = try Rust.parse(["op": "combo", "tokens": tokens])
    }

    // Logical Rust keys are mapped to Quartz only on this side of the bridge.
    private struct Logical: Codable {
        let key: String
        let command, shift, control, alt: Bool
    }

    public init(from decoder: Decoder) throws {
        let logical = try Logical(from: decoder)
        var flags = CGEventFlags()
        if logical.command { flags.insert(.maskCommand) }
        if logical.shift { flags.insert(.maskShift) }
        if logical.control { flags.insert(.maskControl) }
        if logical.alt { flags.insert(.maskAlternate) }
        self.flags = flags
        if let code = Self.named[logical.key] { key = .code(code) }
        else if logical.key.count == 1, let c = logical.key.first { key = .character(c) }
        else { throw ComputerAction.Invalid(reason: "unsupported logical key") }
    }

    public func encode(to encoder: Encoder) throws {
        let name: String
        switch key {
        case .character(let c): name = String(c)
        case .code(let code): name = Self.named.first { $0.value == code }?.key ?? "code-\(code)"
        }
        try Logical(key: name, command: flags.contains(.maskCommand), shift: flags.contains(.maskShift),
                    control: flags.contains(.maskControl), alt: flags.contains(.maskAlternate)).encode(to: encoder)
    }

    /// Shortcuts that quit apps, force quit or log out. They take control away from the user.
    public var forbidden: Bool {
        let cmd = flags.contains(.maskCommand)
        switch key {
        case .character("q"): return cmd
        case .code(53): return cmd && flags.contains(.maskAlternate)
        default: return false
        }
    }

    static let ansi: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]
    public static func ansiCode(_ c: Character) -> UInt16? { ansi[c] }
}

/// Hard floor: things Duplix never does, however capable the model becomes.
public enum Floor {
    public static let blockedApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.apple.systempreferences",
        "com.apple.keychainaccess", "com.apple.Passwords",
    ]
}

extension ComputerAction {
    public static var tools: [Object] { Rust.json(["op": "tools"]) ?? [] }

    public enum ApplicationKind: String, Encodable { case browser, chat, mail, files, other }

    public func reviewReason(foldedLabel: String?, role: String = "", app: ApplicationKind = .other,
                             defaultButton: String? = nil) -> String? {
        struct Target: Encodable {
            let app: ApplicationKind
            let role: String
            let label: String?
            let default_button: String?
        }
        struct Review: Encodable {
            let op = "review"
            let action: ComputerAction
            let target: Target
        }
        struct Response: Decodable {
            let required: Bool
            let reason: String?
        }
        let target = Target(app: app, role: role, label: foldedLabel, default_button: defaultButton)
        let request = Review(action: self, target: target)
        guard let response: Response = Rust.call(request) else { return "无法识别操作风险" }
        return response.required ? (response.reason ?? "无法识别操作风险") : nil
    }
}
