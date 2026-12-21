import CoreGraphics
import Foundation
import Testing
import DuplixCore
@testable import Duplix

@Test @MainActor func queuedHistoryCommitsAllStepsBeforeReadAndDelete() async throws {
    let store = RunStore(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    defer { try? FileManager.default.removeItem(at: store.root) }
    let recorder = RunRecorder(store: store, goal: "test", profile: Profile())
    for index in 1...100 {
        recorder.capture(Data([UInt8(index)]))
        recorder.add("click", call: Call(id: "\(index)", name: "click_element", arguments: ["id": index]))
        recorder.result("label @111,222", point: [index, 300])
        recorder.result("updated @999,999")
    }
    recorder.end("已完成", "ok")
    recorder.end("失败", "late")
    recorder.add("late")
    let saved = try #require(await store.load().first)
    #expect(saved.steps.count == 102)
    #expect(saved.status == "已完成")
    for index in 1...100 {
        let step = saved.steps[index]
        #expect(step.point == [index, 300])
        #expect(step.result == "updated @999,999")
        let frame = try #require(step.frame)
        #expect(try Data(contentsOf: store.folder(saved).appending(path: frame)) == Data([UInt8(index)]))
    }
    try await store.delete([saved])
    #expect(try await store.load().isEmpty)
}

@Test @MainActor func diskErrorReachesRecorderCompletion() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data([1]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let recorder = RunRecorder(store: RunStore(root: file), goal: "test", profile: Profile())
    var failed = false
    recorder.capture(Data([2]))
    recorder.end("已完成", "ok") { failed = true }
    for _ in 0..<100 where !failed { try await Task.sleep(for: .milliseconds(10)) }
    #expect(failed)
    #expect(try Data(contentsOf: file) == Data([1]))
}

@Test func historicalJSONRemainsReadableAndPruningRespectsCutoff() async throws {
    let files = FileManager.default
    let store = RunStore(root: files.temporaryDirectory.appending(path: UUID().uuidString))
    defer { try? files.removeItem(at: store.root) }
    let id = UUID()
    let folder = store.root.appending(path: id.uuidString)
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    let oldJSON = """
    {"id":"\(id)","started":"2025-01-01T00:00:00Z","goal":"old","model":"demo","status":"已停止",
     "steps":[{"elapsed":0,"title":"点击","tool":"click","point":[100,200],"result":"ok"}]}
    """
    try Data(oldJSON.utf8).write(to: folder.appending(path: "run.json"))
    let cutoff = try #require(ISO8601DateFormatter().date(from: "2025-01-08T00:00:00Z"))
    try await store.prune(now: cutoff)
    let old = try #require(await store.load(now: cutoff).first)
    #expect(old.steps.first?.point == [100, 200])
    try await store.prune(now: cutoff.addingTimeInterval(1))
    #expect(!files.fileExists(atPath: folder.path))
}

@Test func jpegBudgetAndFingerprintUseSameCapture() async throws {
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(data: nil, width: 128, height: 80, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 80))
    let image = try #require(ctx.makeImage())
    let frame = try #require(await Screen.encode(image, maxBytes: 180_000))
    #expect(frame.jpeg.starts(with: [0xff, 0xd8]))
    #expect(frame.jpeg.count <= 180_000)
    #expect(frame.fingerprint == Screen.fingerprint(of: image))
    let tooLarge = try await Screen.encode(image, maxBytes: 10)
    #expect(tooLarge == nil)
}
