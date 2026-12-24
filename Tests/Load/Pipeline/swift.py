"""Test-only Swift hooks. Keep the original calls in their original order."""
from pathlib import Path
import sys

tree = Path(sys.argv[1]).resolve()
assert not (tree / ".git").exists() and (tree.parent / "probe-tree").is_file()


def edit(file, old, new):
    path = tree / "Sources" / (file + ".swift")
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"Unexpected measurement point {file}: {old}")
    path.write_text(text.replace(old, new))


mic = "Duplix/Microphone"
edit(mic, "private final class Samples:", "final class Samples:")
edit(mic, "bytes.append(Data(bytes:samples[0],count:count*2))", """
            precondition(bytes.isEmpty)
            let chunk = Data(bytes:samples[0],count:count*2)
            chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                precondition(raw.baseAddress != UnsafeRawPointer(samples[0]))
                precondition(memcmp(raw.baseAddress!, samples[0], raw.count) == 0)
            }
            MediaTrace.emit("audio convert pcm16")
            MediaTrace.emit("audio copy sampleData")
            bytes.append(chunk)
            MediaTrace.compare(bytes, chunk, "audio", "sampleAppend")""")
edit("Duplix/Screen", "let bitmap = NSBitmapImageRep(cgImage: image)", """let bitmap = NSBitmapImageRep(cgImage: image)
        SyntheticPixels.inspect(bitmap)""")
wire = "DuplixCore/Realtime"
edit(wire, 'request["frame"] = frame?.base64EncodedString()', '''request["frame"] = frame?.base64EncodedString()
        if let frame {
            MediaTrace.encoded(frame, request["frame"], "image")
            if let audio { MediaTrace.encoded(audio, request["audio"], "audio") }
        }''')
rust = "DuplixCore/Rust"
edit(rust, '''let reply = data.withUnsafeBytes {
            duplix_request($0.bindMemory(to: UInt8.self).baseAddress, $0.count)''', '''let media = data.count > 50_000
        let audio = media && data.range(of: Data(#""audio":"#.utf8)) != nil
        let reply = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            if media {
                MediaTrace.both("share ffiInput", audio: audio)
            }
            return duplix_request(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)''')
edit(rust, '''defer { duplix_free(reply) }
        return Data(bytes: bytes, count: reply.len)''', '''defer {
            duplix_free(reply)
            if media { MediaTrace.emit("bridge free reply") }
        }
        let dataCopy = Data(bytes: bytes, count: reply.len)
        if media {
            dataCopy.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                precondition(UnsafeRawPointer(bytes) != raw.baseAddress)
                precondition(memcmp(raw.baseAddress!, bytes, raw.count) == 0)
            }
            MediaTrace.both("copy swiftReply", audio: audio)
        }
        return dataCopy''')
edit(rust, "return request(data)", '''if let image = object["frame"] as? String {
            precondition(data.range(of: Data(image.utf8)) != nil)
            MediaTrace.both("copy swiftJSON", audio: object["audio"] != nil)
        }
        return request(data)''')
edit(rust, "return (try? JSONSerialization.jsonObject(with: response)) as? T",
     '''let result = (try? JSONSerialization.jsonObject(with: response)) as? T
        if object["frame"] != nil { MediaTrace.decoded(result!, original: object) }
        return result''')
transport = "Duplix/Transport"
# There is no configurable public WebSocket endpoint. The local fixture is the
# sole address permitted in this copy of the test executable.
edit(transport, "guard let url = profile.endpoint, !key.isEmpty,",
     '''guard profile.service.isRealtime, let port = UInt16(CommandLine.arguments[1]),
              let url = URL(string: "ws://127.0.0.1:" + String(port) + "/realtime"), !key.isEmpty,''')
edit(transport, "self.url = url", '''precondition(url.host == "127.0.0.1" && url.scheme == "http")
        self.url = url''')
edit(transport, "try await socket.send(.string(String(decoding:data, as:UTF8.self)))",
     '''let text = String(decoding:data, as:UTF8.self)
            MediaTrace.websocket(event, data, text)
            try await socket.send(.string(text))''')
edit(transport, "request.httpBody = payload", '''request.httpBody = payload
        precondition(payload.count > 50_000)
        MediaTrace.emit("image copy httpJSON")
        MediaTrace.compare(payload, request.httpBody!, "image", "httpBody")''')
