import CDuplix

public struct TaskBudget {
    public static let maxSteps = Int(duplix_max_steps())
    public static let maxDefers = Int(duplix_max_defers())
    private var budget = DuplixBudget()
    public var steps: Int { Int(budget.steps) }
    public init() {}
    public mutating func charge(deferred: Bool = false, invalid: Bool = false) -> Bool {
        duplix_charge(&budget, deferred, invalid)
    }
}

public struct Narration {
    public enum Next { case answer(String), nudge, resume, stop }
    private struct Request: Encodable {
        let op = "end"
        let state: String?
        let output: String
        let speech: Bool
        let steps: Int
    }

    private var state: String?
    public var output = ""
    public init() {}

    public mutating func end(speech: Bool, steps: Int) -> Next {
        let input = Request(state: state, output: output, speech: speech, steps: steps)
        guard let reply: Rust.Transition = Rust.call(input) else { return .stop }
        state = reply.state
        switch reply.decision.kind {
        case "answer": return .answer(reply.decision.message ?? "")
        case "nudge": return .nudge
        case "continue": return .resume
        default: return .stop
        }
    }
}

public struct BatchPolicy: Codable {
    public enum Receipt: String, Codable {
        case performed, reviewed, reviewedRefusal, deferred, refused, invalid, invalidQuestion
    }
    private struct Request: Encodable {
        let op = "batch"
        let batch: BatchPolicy
        let action: ComputerAction?
        let receipt: Receipt
    }
    public private(set) var skip: String?
    public private(set) var deferred = false
    public private(set) var settle = false
    public private(set) var inspectionOnly = false
    private var performed = false

    public init() {}
    public mutating func record(_ action: ComputerAction?, _ receipt: Receipt) throws {
        let request = Request(batch: self, action: action, receipt: receipt)
        guard let updated: BatchPolicy = Rust.call(request) else {
            throw ComputerAction.Invalid(reason: "invalid batch transition")
        }
        self = updated
    }
}
