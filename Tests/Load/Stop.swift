// Host-side admission and cancellation while a worker encodes synthetic media.
import Foundation
import DuplixCore

@main struct Stop {
    @MainActor static func main() async throws {
        let worker = Task.detached(priority: .userInitiated) {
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
        var open = [Double](), blocked = [Double](), cleanup = [Double](), gaps = [Double]()
        for _ in 0..<30 {
            let start = now()
            let engine = try EmbeddedRun(task: UUID(), run: UUID(), goal: "synthetic", binding: "load", seconds: 30)
            guard try engine.fact(["kind":"start"]).first?.kind == "model" else { throw Failure.protocolError }
            open.append(now() - start)
            let tick = now()
            try await Task.sleep(for: .milliseconds(5))
            gaps.append(now() - tick - 5)
            let stop = now()
            try engine.block(UUID())
            guard try engine.fact(["kind":"cancel"]).first?.kind == "cleanup" else { throw Failure.protocolError }
            blocked.append(now() - stop)
            let clean = now()
            guard try engine.fact(["kind":"cleaned"]).last?.outcome?.kind == "cancelled" else { throw Failure.protocolError }
            cleanup.append(now() - clean)
        }
        await worker.value
        for (name, data) in [("start", open), ("block", blocked), ("cleanup", cleanup), ("mainTickDelay", gaps)] {
            let samples = data.sorted()
            let output = "\(name) ms (n=30) P50/P95/max " + [14, 28, 29].map { String(format: "%.3f", samples[$0]) }.joined(separator: "/")
            FileHandle.standardOutput.write(Data((output + "\n").utf8))
            guard samples[29] < 50, name == "mainTickDelay" || samples[28] < 10 else { throw Failure.limit }
        }
    }
}
