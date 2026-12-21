import SwiftUI
import DuplixCore

@MainActor final class OverlayController {
    private let panel: CommandPanel
    private let model: Assistant
    let marker = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 32, height: 36), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private(set) var results: DraggablePanel?
    private(set) var glows: [NSPanel] = []
    private(set) var motion: Task<Void, Never>?
    private var lastPoint: CGPoint?

    init(panel: CommandPanel, model: Assistant) {
        self.panel = panel
        self.model = model
        marker.isOpaque = false
        marker.backgroundColor = .clear
        marker.level = .floating
        marker.hasShadow = false
        marker.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        marker.hidesOnDeactivate = false
        marker.ignoresMouseEvents = true
        marker.contentView = NSHostingView(rootView: Image(systemName: "location.north.fill")
            .resizable().foregroundStyle(.indigo).rotationEffect(.degrees(-35)).padding(5)
            .shadow(color: .white, radius: 1).shadow(color: .black.opacity(0.35), radius: 2, y: 1))
    }

    private static func overlay(_ rect: NSRect) -> DraggablePanel {
        let window = DraggablePanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return window
    }

    func ownOverlayQuartzFrames() -> [CGRect] {
        var frames = [CGRect]()
        if panel.isVisible, let rect = Self.quartzRect(for: panel.frame) { frames.append(rect) }
        if let results, results.isVisible, let rect = Self.quartzRect(for: results.frame) { frames.append(rect) }
        return frames
    }

    func setOverlayPassThrough(_ enabled: Bool) {
        panel.ignoresMouseEvents = enabled
        results?.ignoresMouseEvents = enabled
    }

    /// Animates the pointer marker to a global Quartz point. nil hides it.
    func pointer(_ target: CGPoint?) {
        motion?.cancel()
        motion = nil
        guard let target, panel.isVisible, model.busy, let height = NSScreen.screens.first?.frame.height else {
            marker.orderOut(nil)
            if !model.busy || !panel.isVisible { lastPoint = nil }
            return
        }
        let end = CGPoint(x: target.x - 6, y: height - target.y + 6)
        let start = lastPoint ?? CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22
        motion = Task { [weak self] in
            guard let self else { return }
            let began = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled && panel.isVisible && model.busy {
                let elapsed = ProcessInfo.processInfo.systemUptime - began
                let t = duration == 0 ? 1 : min(1, elapsed / duration)
                let progress = t * t * (3 - 2 * t)
                let point = CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
                marker.setFrameTopLeftPoint(point)
                lastPoint = point
                if !marker.isVisible { marker.orderFrontRegardless() }
                if t == 1 { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            if !Task.isCancelled { try? await Task.sleep(for: .milliseconds(900)) }
            if !Task.isCancelled {
                marker.orderOut(nil)
                motion = nil
            }
        }
    }

    func show(_ card: ResultCard?) {
        results?.orderOut(nil)
        results = nil
        guard let card, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        let maxHeight = area.height - 40
        let close: () -> Void = { [weak self] in self?.show(nil) }
        let measured = FirstMouseHostingView(rootView: ResultsView(card: card, scrollable: false, close: close))
        let size = measured.fittingSize
        let needsScroll = size.height > maxHeight
        let host = needsScroll ? FirstMouseHostingView(rootView: ResultsView(card: card, scrollable: true, close: close)) : measured
        let height = min(size.height, maxHeight)
        let window = Self.overlay(NSRect(x: area.maxX - size.width - 24, y: area.maxY - height - 20, width: size.width, height: height))
        window.isMovableByWindowBackground = true
        window.contentView = host
        window.orderFrontRegardless()
        results = window
    }

    func glow(_ on: Bool) {
        glows.forEach { $0.orderOut(nil) }
        glows = []
        guard on else { return }
        for screen in NSScreen.screens {
            let window = Self.overlay(screen.frame)
            window.ignoresMouseEvents = true
            window.contentView = NSHostingView(rootView: GlowView())
            window.orderFrontRegardless()
            glows.append(window)
        }
    }

    private static func quartzRect(for frame: NSRect) -> CGRect? {
        guard let height = NSScreen.screens.first?.frame.height else { return nil }
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }
}
