// Single-threaded link probe. Forward each call from the unmodified Swift
// bridge to the real C ABI. Do not log or persist addresses or media bytes.
import CDuplix
import Foundation

private struct Counts {
    var calls = 0, frees = 0, live = 0, high = 0
    var expectedInput: UInt?
    var owned: UInt?
    var inputBytes = 0, outputBytes = 0
}

nonisolated(unsafe) private var observations = Counts()

func duplix_request(_ bytes: UnsafePointer<UInt8>?, _ len: Int) -> DuplixBuffer {
    precondition(len > 480_000 && observations.live == 0)
    if let expected = observations.expectedInput {
        precondition(UInt(bitPattern: bytes) == expected)
    }
    observations.calls += 1
    observations.inputBytes += len
    let reply = CDuplix.duplix_request(bytes, len)
    precondition(reply.data != nil && reply.len > 480_000)
    observations.outputBytes += reply.len
    observations.live += 1
    observations.high = max(observations.high, observations.live)
    observations.owned = UInt(bitPattern: reply.data)
    return reply
}

func duplix_free(_ reply: DuplixBuffer) {
    precondition(observations.live == 1 && UInt(bitPattern: reply.data) == observations.owned)
    CDuplix.duplix_free(reply)
    observations.frees += 1
    observations.live -= 1
}

@main struct Bridge {
    static func main() throws {
        let wire = Wire(Profile(service: .qwen))
        let sound = Data(repeating: 1, count: 6401)
        let frame = Data(repeating: 137, count: 360_000)
        let encoded = frame.base64EncodedString()
        let input = try JSONSerialization.data(withJSONObject: [
            "op": "turn", "service": "Qwen Omni Realtime",
            "frame": encoded, "audio": sound.base64EncodedString()
        ], options: [.withoutEscapingSlashes])
        for direct in [true, false] {
            observations = Counts()
            for i in 1...120 {
                try autoreleasepool {
                    let packets: [Object]
                    if direct {
                        let response: Data = input.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                            observations.expectedInput = UInt(bitPattern: bytes.baseAddress)
                            return Rust.request(input)!
                        }
                        precondition(observations.live == 0)
                        response.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                            precondition(UInt(bitPattern: bytes.baseAddress) != observations.owned)
                        }
                        packets = try JSONSerialization.jsonObject(with: response) as! [Object]
                    } else {
                        packets = wire.turn(audio: sound, frame: frame)
                    }
                    precondition(packets.compactMap { $0["image"] as? String } == [encoded])
                    let parts = packets.compactMap { $0["audio"] as? String }
                    precondition(parts.count == 3 && parts.reduce(into: Data()) { $0.append(Data(base64Encoded: $1)!) } == sound)
                    precondition(observations.calls == i && observations.frees == i && observations.live == 0)
                }
            }
            print(direct ? "Rust.request" : "Wire.turn", "calls", observations.calls,
                  "frees", observations.frees, "high", observations.high, "live", observations.live,
                  "inputBytes", observations.inputBytes, "outputBytes", observations.outputBytes)
        }
    }
}
