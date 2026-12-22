import Foundation

/// Extra fields on /models vary by gateway. A plain OpenAI model ID is sufficient.
public struct CompatibleModel: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let preferredAPI: CompatibleAPI?
    public let levels: [String]?
    public let supportsImages: Bool?
    public let supportsTools: Bool?

    public static func parse(_ data: Data) throws -> [CompatibleModel] {
        let json = try JSONSerialization.jsonObject(with: data)
        let items: [Any]
        if let list = json as? [Any] {
            items = list
        } else if let root = json as? Object, let list = root["data"] as? [Any] {
            items = list
        } else if let model = json as? Object, model["id"] is String {
            items = [model]
        } else {
            throw CocoaError(.coderReadCorrupt)
        }
        var seen = Set<String>()
        var models = [CompatibleModel]()
        for case let item as Object in items {
            guard let id = item["id"] as? String, !seen.contains(id),
                  Profile(service: .openAICompatible, model: id).validModelID else { continue }
            seen.insert(id)
            models.append(CompatibleModel(id: id, item: item))
        }
        return models
    }

    private init(id: String, item: Object) {
        self.id = id
        let label = ["display_name", "magpie_label", "name"].compactMap { item[$0] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        name = String((label ?? id).prefix(140))

        let paths = item["native_endpoints"] as? [String] ?? []
        let apis = CompatibleAPI.allCases.filter { api in
            paths.contains { $0.hasSuffix(api.suffix) }
        }
        preferredAPI = apis.count == 1 ? apis.first : nil
        let inputs = (item["modalities"] as? Object)?["input"] as? [String]
        supportsImages = inputs?.contains("image")
        supportsTools = item["tool_call"] as? Bool

        var values = [String]()
        for field in ["reasoning_levels", "supported_reasoning_levels"] {
            for entry in item[field] as? [Any] ?? [] {
                guard let level = entry as? String ?? (entry as? Object)?["effort"] as? String,
                      (1...48).contains(level.utf8.count),
                      level.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                      !values.contains(level) else { continue }
                values.append(level)
            }
        }
        if item["reasoning"] as? Bool == false {
            levels = []
        } else {
            levels = values.isEmpty ? nil : values
        }
    }
}
