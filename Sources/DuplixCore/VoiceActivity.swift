import CDuplix

public struct VoiceActivity: Sendable {
    public enum State: UInt8, Sendable, Equatable { case waiting, speaking, ended }
    private var voice = DuplixVoice()
    public var state: State { State(rawValue: voice.state) ?? .ended }
    public init() {}
    public mutating func feed(level: Double, seconds: Double) {
        voice = duplix_feed(voice, level, seconds)
    }
}
