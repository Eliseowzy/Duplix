// Host-side admission and cancellation while a worker encodes synthetic media.
import Foundation
import DuplixCore

@main struct Stop {
    enum Failure: Error { case protocolError, limit }

    @MainActor static func main() async {
        var failed = false
        for load in ["idle", "media", "journal", "full", "saturated"] {
            do { try await measure(load) }
            catch {
                FileHandle.standardError.write(Data("Failed \(load) check, \(error)\n".utf8))
                failed = true
            }
        }
        if failed { exit(1) }
    }

    @MainActor static func measure(_ load: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let others = try (0..<(load == "saturated" ? 127 : 0)).map { _ in
            try EmbeddedRun(task: UUID(), run: UUID(), goal: "busy", binding: "load", seconds: 30)
        }
        defer { withExtendedLifetime(others) {} }
        let worker = Task.detached(priority: .userInitiated) {
            guard load != "idle" else { return }
            let jpeg = Data(repeating: 137, count: 360_000)
            let audio = Data(repeating: 1, count: 6401)
            let wire = Wire(Profile(service: .qwen))
            for _ in 0..<120 {
                autoreleasepool {
                    precondition(!wire.turn(audio: audio, frame: jpeg).isEmpty)
                }
            }
        }
        func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
        var open = [Double](), recording = [Double](), blocked = [Double](), cleanup = [Double](), gaps = [Double]()
        for _ in 0..<30 {
            let journal = ["journal", "full"].contains(load) ? root.appending(path: UUID().uuidString) : nil
            let start = now()
            let engine = try await EmbeddedRun.open(task: UUID(), run: UUID(), goal: "synthetic", binding: "load",
                                         seconds: 30, journal: journal, recoverable: load == "full")
            guard try await engine.record(["kind":"start"]).first?.kind == "model" else { throw Failure.protocolError }
            open.append(now() - start)
            let tick = now()
            try await Task.sleep(for: .milliseconds(5))
            gaps.append(now() - tick - 5)
            let block = now()
            try engine.block(UUID())
            recording.append(now() - block)
            let stop = now()
            guard try await engine.record(["kind":"cancel"]).first?.kind == "cleanup" else { throw Failure.protocolError }
            blocked.append(now() - stop)
            let clean = now()
            guard try await engine.record(["kind":"cleaned"]).last?.outcome?.kind == "cancelled" else { throw Failure.protocolError }
            cleanup.append(now() - clean)
        }
        await worker.value
        var exceeded = false
        for (name, data) in [("start", open), ("voiceBlock", recording), ("stop", blocked), ("cleanup", cleanup), ("mainTickDelay", gaps)] {
            let samples = data.sorted()
            let output = load + " " + "\(name) ms (n=30) P50/P95/max " + [14, 28, 29].map { String(format: "%.3f", samples[$0]) }.joined(separator: "/")
            FileHandle.standardOutput.write(Data((output + "\n").utf8))
            if samples[29] >= 50 || (name != "mainTickDelay" && samples[28] >= 10) { exceeded = true }
        }
        if exceeded { throw Failure.limit }
    }
}
