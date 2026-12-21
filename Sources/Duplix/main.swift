import AppKit

MainActor.assumeIsolated {
    let host = Host()
    NSApplication.shared.delegate = host
    withExtendedLifetime(host) { NSApplication.shared.run() }
}
