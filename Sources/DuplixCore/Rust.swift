import Foundation
import CDuplix

enum Rust {
    static func request(_ data: Data) -> Data? {
        let reply = data.withUnsafeBytes {
            duplix_request($0.bindMemory(to: UInt8.self).baseAddress, $0.count)
        }
        guard let bytes = reply.data else { return nil }
        defer { duplix_free(reply) }
        return Data(bytes: bytes, count: reply.len)
    }

    static func request(_ object: Object) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return nil }
        return request(data)
    }

    static func parse<T: Decodable>(_ object: Object) throws -> T {
        guard let response = request(object),
              let value = try? JSONDecoder().decode(Parsed<T>.self, from: response) else {
            throw ComputerAction.Invalid(reason: "invalid tool data")
        }
        if let result = value.Ok { return result }
        throw ComputerAction.Invalid(reason: value.Err ?? "invalid tool data")
    }

    static func json<T>(_ object: Object) -> T? {
        guard let response = request(object) else { return nil }
        return (try? JSONSerialization.jsonObject(with: response)) as? T
    }

    private struct Parsed<T: Decodable>: Decodable {
        let Ok: T?
        let Err: String?
    }
}

extension Rust {
    struct Transition: Decodable {
        struct Decision: Decodable {
            let kind: String
            let message: String?
        }
        let state: String
        let decision: Decision
    }

    static func call<Input: Encodable, Output: Decodable>(_ input: Input) -> Output? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let bytes = try? encoder.encode(input), let result = request(bytes) else { return nil }
        return try? JSONDecoder().decode(Output.self, from: result)
    }
}
