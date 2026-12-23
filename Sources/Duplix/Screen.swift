import AppKit
import ScreenCaptureKit
import DuplixCore

/// What the model sees: one display as pixels plus structured Accessibility context of the frontmost app.
@MainActor protocol Eyes: AnyObject {
    func capture() async throws -> Shot
    /// Captures a frame with optional Accessibility tree refresh (supplemental watch frames skip AX to avoid renumbering).
    func capture(includeAccessibility: Bool) async throws -> Shot
    /// Wait until the screen stops changing, or 2 seconds.
    func settle() async throws
    /// Structured facts and visible UI elements that pixels alone do not carry reliably.
    func context() -> String
    /// Deep on-demand Accessibility inspection (optionally filtered by keyword).
    func inspect(query: String?, on shot: Shot) async -> String
    var tableID: UUID? { get }
    /// Releases any temporary Accessibility state (such as `AXManualAccessibility`) when a task stops.
    func cleanup()
}

extension Eyes {
    var tableID: UUID? { nil }
    func capture(includeAccessibility: Bool) async throws -> Shot {
        try await capture()
    }
    func inspect(query: String?, on shot: Shot) async -> String {
        "UI inspection is unavailable.\n" + context()
    }
    func cleanup() {}
}

@MainActor final class Screen: Eyes {
    static let hidden: Set<String> = Set([
        "com.apple.Passwords", "com.apple.keychainaccess", "com.apple.systempreferences",
    ]).union(AccessibilityPrivacy.passwordManagers)
    /// Qwen Omni Realtime caps images at 256 KB base64 (~180 KB raw JPEG). Other services accept larger, sharper frames.
    var maxBytes = 180_000
    let accessibility: AccessibilityContext
    var tableID: UUID? { accessibility.tableID }

    init(accessibility: AccessibilityContext? = nil) {
        self.accessibility = accessibility ?? AccessibilityContext()
    }

    /// The display holding the frontmost app's front window, else the main display.
    private func activeDisplay() -> CGDirectDisplayID {
        guard let rect = FrontWindow.bounds() else { return CGMainDisplayID() }
        var id = CGDirectDisplayID()
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: rect.midX, y: rect.midY), 1, &id, &count) == .success, count == 1 else { return CGMainDisplayID() }
        return id
    }

    private func filter() async throws -> (SCContentFilter, SCDisplay) {
        guard CGPreflightScreenCaptureAccess() else { throw Failure.permissions }
        let id = activeDisplay()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { throw Failure.permissions }
        let excluded = content.applications.filter { $0.processID == getpid() || Self.hidden.contains($0.bundleIdentifier) }
        return (SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: []), display)
    }

    private func image(_ filter: SCContentFilter, width: Int, height: Int) async throws -> CGImage {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = true
        config.capturesAudio = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    nonisolated static func fingerprint(of image: CGImage, width: Int = 48, height: Int = 30, topCrop: Double = 0.06) -> [UInt8] {
        guard image.width > 0, image.height > 0, width > 0, height > 0 else { return [] }
        let cropY = min(max(0, Int(Double(image.height) * topCrop)), max(0, image.height - 1))
        let cropRect = CGRect(x: 0, y: cropY, width: image.width, height: image.height - cropY)
        guard let cropped = image.cropping(to: cropRect) else { return [] }
        var bytes = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return [] }
        context.interpolationQuality = .low
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    func capture() async throws -> Shot {
        try await capture(includeAccessibility: true)
    }

    func capture(includeAccessibility: Bool) async throws -> Shot {
        let (filter, display) = try await filter()
        let displayFrame = CGDisplayBounds(display.displayID)
        let longest = Double(max(display.width, display.height))
        let maxSides: [Double] = maxBytes > 240_000 ? [1600.0, 1280.0, 960.0, 768.0, 640.0] : [1280.0, 960.0, 768.0, 640.0]
        var lastSize: CGSize?
        for maxSide in maxSides {
            try Task.checkCancellation()
            let scale = min(1, maxSide / longest)
            let width = max(1, Int(Double(display.width) * scale))
            let height = max(1, Int(Double(display.height) * scale))
            let size = CGSize(width: width, height: height)
            guard size != lastSize else { continue }
            lastSize = size
            let capturedAt = ContinuousClock.now
            let cg = try await image(filter, width: width, height: height)
            guard let encoded = try await Self.encode(cg, maxBytes: maxBytes) else { continue }
            try Task.checkCancellation()
            let snapshot = includeAccessibility ? await accessibility.refresh(displayFrame: displayFrame, capturedAt: capturedAt) : nil
            try Task.checkCancellation()
            return Shot(jpeg: encoded.jpeg, frame: displayFrame, displayID: display.displayID,
                        capturedAt: capturedAt, fingerprint: encoded.fingerprint, uiState: snapshot?.stateSignature,
                        tableID: accessibility.tableID)
        }
        throw Failure.connection
    }

    /// The fingerprint must describe the same capture as the accepted JPEG, even on a size retry.
    nonisolated static func encode(_ image: CGImage, maxBytes: Int) async throws -> (jpeg: Data, fingerprint: [UInt8])? {
        try Task.checkCancellation()
        let bitmap = NSBitmapImageRep(cgImage: image)
        for quality in [0.75, 0.55, 0.4, 0.3, 0.22] {
            try Task.checkCancellation()
            if let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               data.count <= maxBytes {
                return (data, fingerprint(of: image))
            }
        }
        return nil
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(200))
        let (filter, _) = try await filter()
        let deadline = ContinuousClock.now + .seconds(2)
        var last: CFData?
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let thumb = try await image(filter, width: 96, height: 60).dataProvider?.data
            if let thumb, let last, CFEqual(thumb, last) { return }
            last = thumb
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    func context() -> String {
        let app = NSWorkspace.shared.frontmostApplication
        let time = Date().formatted(.dateTime.year().month().day().weekday().hour().minute())
        return accessibility.compactContext(bundleID: app?.bundleIdentifier, pid: app?.processIdentifier,
                                            fallbackApp: app?.localizedName ?? "unknown",
                                            fallbackWindow: app.map { FrontWindow.title(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier) } ?? "",
                                            localTime: time)
    }

    func inspect(query: String?, on shot: Shot) async -> String {
        if let snapshot = await accessibility.refresh(displayFrame: shot.frame, capturedAt: shot.capturedAt, detailed: true, query: query) {
            return snapshot.detailedInspection(query: query)
        }
        return "UI inspection unavailable for the current application.\n" + context()
    }

    func cleanup() {
        accessibility.cleanup()
    }
}
