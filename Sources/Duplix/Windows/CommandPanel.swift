import SwiftUI

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class DraggablePanel: NSPanel {
    var beginDrag: ((NSEvent) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged,
             .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged,
             .scrollWheel:
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == duplixEventTag { return }
        default:
            break
        }
        super.sendEvent(event)
    }

    override func mouseDown(with event: NSEvent) {
        if let beginDrag { beginDrag(event) } else { performDrag(with: event) }
    }
}

final class CommandPanel: DraggablePanel {
    var allowKey = true
    override var canBecomeKey: Bool { allowKey }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let editor = firstResponder as? NSTextView {
            switch event.charactersIgnoringModifiers {
            case "a": editor.selectAll(nil); return true
            case "c": editor.copy(nil); return true
            case "x" where editor.isEditable: editor.cut(nil); return true
            case "v" where editor.isEditable: editor.paste(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
