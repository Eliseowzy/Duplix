import Foundation

// One request at a time in this disposable executable. Record only counters.
// No pointers or media bytes cross the log boundary.
public enum MediaTrace {
    // The fixture waits for the outcome of each run before creating the next.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var source = [String: Data]()
    public static func hold(_ value: Data, _ medium: String) {
        lock.withLock {
            precondition(source.updateValue(value, forKey: medium) == nil)
        }
    }
    public static func end() {
        lock.withLock { precondition(source.isEmpty) }
    }
    public static func emit(_ line: String) {
        FileHandle.standardError.write(Data(("TRACE " + line + "\n").utf8))
    }
    public static func compare(_ lhs: Data, _ rhs: Data, _ medium: String, _ stage: String) {
        precondition(lhs == rhs)
        lhs.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            rhs.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                emit(medium + (a.baseAddress == b.baseAddress ? " share " : " copy ") + stage)
            }
        }
    }
    public static func encoded(_ input: Data, _ field: Any?, _ medium: String) {
        let held = lock.withLock { source.removeValue(forKey: medium)! }
        compare(held, input, medium, "hostTransfer")
        let encoded = field as! String
        precondition(Data(base64Encoded: encoded) == input)
        emit(medium + " convert swiftBase64")
    }
    static func both(_ stage: String, audio: Bool) {
        emit("image " + stage)
        if audio { emit("audio " + stage) }
    }
    static func liveImage(_ event: Object) -> String? {
        if let image = event["image"] as? String { return image }
        if let item = event["item"] as? Object, let parts = item["content"] as? [Object] {
            return parts.compactMap { $0["image_url"] as? String }.first
        }
        if let body = event["clientContent"] as? Object, let turns = body["turns"] as? [Object],
           let parts = turns.first?["parts"] as? [Object] {
            return parts.compactMap { ($0["inlineData"] as? Object)?["data"] as? String }.first
        }
        return nil
    }
    static func liveAudio(_ event: Object) -> String? {
        if let sound = event["audio"] as? String { return sound }
        let content = event["realtimeInput"] as? Object
        return (content?["audio"] as? Object)?["data"] as? String
    }
    static func decoded(_ value: Any, original: Object) {
        let rows = value as! [Object]
        let encoded = original["frame"] as! String
        let images = rows.compactMap { row -> String? in
            if let image = liveImage(row) { return image }
            guard let parts = row["content"] as? [Object] else { return nil }
            return parts.compactMap { part -> String? in
                (part["image_url"] as? String) ?? (part["image_url"] as? Object)?["url"] as? String
            }.first
        }
        precondition(images == [encoded] || images == ["data:image/jpeg;base64," + encoded])
        emit("image copy swiftParse")
        if let sound = original["audio"] as? String {
            let parts = rows.compactMap(liveAudio)
            var rebuilt = Data()
            for part in parts {
                rebuilt.append(Data(base64Encoded: part)!)
                emit("audio copyChunk swiftParse")
            }
            precondition(rebuilt == Data(base64Encoded: sound))
        }
    }
    public static func websocket(_ event: Object, _ json: Data, _ text: String) {
        let prefix: String
        if liveImage(event) != nil { prefix = "image copy " }
        else if liveAudio(event) != nil { prefix = "audio copyChunk " }
        else { return }
        precondition(text.utf8.elementsEqual(json))
        emit(prefix + "socketJSON")
        json.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            let independent = text.utf8.withContiguousStorageIfAvailable {
                UnsafeRawPointer($0.baseAddress) != buffer.baseAddress
            }
            precondition(independent == true)
        }
        emit(prefix + "socketString")
    }
}
