import Foundation

/// Detects no-op stalls and repeated action-state cycles without encoding app or site rules.
public struct StallGuard: Sendable {
    public enum Assessment: Equatable, Sendable {
        case ok
        case warn(String)
        case stop(String)
    }

    private var state: String?
    public let unchangedWarnLimit: Int
    public let unchangedStopLimit: Int
    public let repeatWarnLimit: Int
    public let repeatStopLimit: Int
    public let windowSize: Int

    public init(unchangedWarnLimit: Int = 2, unchangedStopLimit: Int = 4,
                repeatWarnLimit: Int = 2, repeatStopLimit: Int = 3, windowSize: Int = 16) {
        self.unchangedWarnLimit = unchangedWarnLimit
        self.unchangedStopLimit = unchangedStopLimit
        self.repeatWarnLimit = repeatWarnLimit
        self.repeatStopLimit = repeatStopLimit
        self.windowSize = windowSize
    }

    private struct Observation: Encodable {
        let fingerprint: Data
        let ui: String?
        init(_ shot: Shot) {
            fingerprint = Data(shot.fingerprint)
            ui = shot.uiState
        }
    }

    private struct Request: Encodable {
        let op = "progress"
        let state: String?
        let actions: [ComputerAction]
        let before, after: Observation
        let limits: [String: Int]
    }

    public mutating func reset() { state = nil }

    public mutating func record(actions: [ComputerAction], before: Shot, after: Shot) -> Assessment {
        let input = Request(state: state, actions: actions, before: Observation(before), after: Observation(after),
                            limits: ["unchangedWarn": unchangedWarnLimit, "unchangedStop": unchangedStopLimit,
                                     "repeatWarn": repeatWarnLimit, "repeatStop": repeatStopLimit, "window": max(0, windowSize)])
        guard let reply: Rust.Transition = Rust.call(input) else { return .stop("无法检查任务进度，已停止。") }
        state = reply.state
        switch reply.decision.kind {
        case "ok": return .ok
        case "warn": return .warn(reply.decision.message ?? "")
        default: return .stop(reply.decision.message ?? "无法检查任务进度，已停止。")
        }
    }
}
