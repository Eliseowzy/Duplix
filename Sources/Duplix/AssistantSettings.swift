import Foundation
import DuplixCore

extension Profile {
    var recipient: String? {
        guard let endpoint, let host = endpoint.host else { return nil }
        let destination = service == .openAICompatible ? endpoint.absoluteString : host
        return "\(service.rawValue) · \(destination)"
    }
}

extension Assistant {
    static func savedProfile() -> Profile {
        UserDefaults.standard.data(forKey: "duplix.profile").flatMap { try? JSONDecoder().decode(Profile.self, from: $0) } ?? Profile()
    }

    var draftKey: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    func selectDiscoveredModel(_ item: CompatibleModel, from source: URL) {
        guard profile.modelsEndpoint == source else { return }
        // A key typed for this catalog can be used for the explicit selection.
        // Never copy a saved Keychain item to a different model or protocol.
        let draft = secret
        var selected = profile
        selected.select(item)
        profile = selected
        secret = draft
    }

    var configurationIssue: String? {
        if profile.service == .openAICompatible && profile.compatibleEndpoint == nil {
            return "请填写 HTTPS 接口地址，本机可用 HTTP。地址中请勿包含密钥或查询参数。"
        }
        if profile.service == .openAICompatible && profile.model.isEmpty {
            return "点击「发现模型」或手动填写模型 ID。"
        }
        if !profile.validModelID { return "请填写有效的模型 ID" }
        if profile.service == .openAICompatible && !profile.compatibleEffort.isEmpty &&
            !profile.availableEfforts.contains(profile.compatibleEffort) { return "请选择模型支持的思考强度" }
        if profile.service == .deepSeek && !profile.validEffort { return "请选择有效的思考强度" }
        if profile.endpoint == nil { return "请检查业务空间 ID 和地域" }
        if !secret.isEmpty && (draftKey.isEmpty || draftKey.contains(where: { $0.isWhitespace })) {
            return "请检查 API Key，密钥中不能有空格"
        }
        return nil
    }

    func leaveSettings() {
        clear()
        profile = Self.savedProfile()
        config = false
    }

    func save() {
        if let issue = configurationIssue { status = issue; return }
        do {
            let account = try Vault.account(profile)
            if !secret.isEmpty { try Vault.save(draftKey, for: account) } else { _ = try Vault.secret(for: profile) }
            if !hasConsent { revokeConsent() }
            UserDefaults.standard.set(try JSONEncoder().encode(profile), forKey: "duplix.profile")
            secret = ""
            status = "已保存模型设置"
            config = false
        } catch {
            status = secret.isEmpty ? "未能读取已保存的密钥，请填写 API Key" : "未能保存密钥，请检查本机钥匙串权限"
        }
    }

    func forget() {
        do { try Vault.forget(Vault.account(profile)); secret = ""; status = "已清除当前模型的密钥" }
        catch { status = "无法清除，请检查钥匙串" }
    }

    static func explain(_ error: Error) -> String { Failure.userMessage(error) }
}
