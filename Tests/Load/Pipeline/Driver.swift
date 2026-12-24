import AVFoundation
import AppKit
import CryptoKit
import DuplixCore

// Synthesize the two capture callbacks. Never start a screen or microphone tap.
enum SyntheticPixels {
    static let width = 640, height = 360
    static var original: NSData?

    static func image(_ index: Int) -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var state = UInt32(index + 1)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 1664525 &+ 1013904223
            pixels[i] = UInt8(truncatingIfNeeded: state >> 24)
            pixels[i+1] = UInt8(truncatingIfNeeded: state >> 16)
            pixels[i+2] = UInt8(truncatingIfNeeded: state >> 8)
        }
        let data = NSData(bytes: pixels, length: pixels.count)
        original = data
        let provider = CGDataProvider(data: data as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8,
                       bitsPerPixel: 32, bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func inspect(_ bitmap: NSBitmapImageRep) {
        let input = original!
        defer { original = nil }
        let ptr = UnsafeRawPointer(bitmap.bitmapData!)
        precondition(bitmap.pixelsWide == width && bitmap.pixelsHigh == height)
        if ptr == input.bytes {
            MediaTrace.emit("image share raster")
        } else if bitmap.bytesPerRow == width * 4 && memcmp(ptr, input.bytes, input.length) == 0 {
            MediaTrace.emit("image copy raster")
        } else {
            MediaTrace.emit("image convert raster")
        }
    }
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func sound(_ index: Int, rate: Double) -> Data {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3840)!
    chunk.frameLength = chunk.frameCapacity
    let samples = chunk.floatChannelData![0]
    for i in 0..<Int(chunk.frameLength) {
        samples[i] = Float((i * 17 + index) % 257 - 128) / 256
    }
    let capture = Samples(from: format, rate: rate, automatic: false)!
    capture.append(chunk)
    let data = capture.take()!
    precondition(data.count == 7680 && capture.take() == nil)
    MediaTrace.hold(data, "audio")
    return data
}

@MainActor final class Fixture: Hands, Eyes {
    var frame = Data()
    let index: Int
    init(_ index: Int) { self.index = index }

    func capture() async throws -> Shot {
        precondition(frame.isEmpty)
        let image = SyntheticPixels.image(index)
        guard let pair = try await Screen.encode(image, maxBytes: 180_000) else { throw Failure.connection }
        precondition(pair.jpeg.count > 50_000 && pair.fingerprint.count == 48 * 30)
        frame = pair.jpeg
        MediaTrace.emit("image convert jpeg")
        MediaTrace.hold(frame, "image")
        // Positive control: deliberately force one more independent JPEG.
        let payload = CommandLine.arguments.last == "force-copy"
            ? frame.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) } : frame
        return Shot(jpeg: payload, frame: CGRect(x: 0, y: 0, width: 640, height: 360),
                    fingerprint: pair.fingerprint)
    }
    func context() -> String { "synthetic" }
    func settle() async throws {}
    func review(_ action: ComputerAction, on shot: Shot) async throws -> ActionReview? { fatalError() }
    func perform(_ action: ComputerAction, on shot: Shot, approval: ActionReview?) async throws -> ActionReceipt {
        fatalError()
    }
    func releaseAll() {}
}

@main @MainActor enum Probe {
    static func main() async throws {
        let args = CommandLine.arguments
        let port = UInt16(args[1])!, mode = args[2], count = Int(args[3])!
        precondition(port != 0 && ["chat", "responses", "qwen", "openai", "gemini"].contains(mode))
        let live: [String: Service] = ["qwen": .qwen, "openai": .openAI, "gemini": .gemini]
        let profile = live[mode].map { Profile(service: $0) } ??
            Profile(service: .openAICompatible, model: "fixture", baseURL: "http://127.0.0.1:\(port)/v1",
                    compatibleAPI: mode == "chat" ? .chat : .responses)
        for i in 0..<count {
            MediaTrace.emit("begin \(i)")
            let fixture = Fixture(i)
            let session = try Transport.connect(profile: profile, key: "local-only")
            defer { session.close() }
            let op = Operator(conversation: session, hands: fixture, eyes: fixture, seconds: 10)
            let audio = profile.service.isRealtime ? sound(i, rate: session.wire.rate) : nil
            let outcome = try await op.run(audio.map(Input.audio) ?? .text("fixture"))
            guard case .finished = outcome else { throw Failure.protocolError }
            MediaTrace.end()
            let result = "end \(i) \(digest(fixture.frame)) \(audio.map(digest) ?? "-") \(fixture.frame.count)"
            MediaTrace.emit(result)
        }
    }
}
