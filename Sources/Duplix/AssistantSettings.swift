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
        if let active = try? ConfigurationStore.local.view().current?.profile { return active }
        return UserDefaults.standard.data(forKey: "duplix.profile").flatMap { try? JSONDecoder().decode(Profile.self, from: $0) } ?? Profile()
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
            let store = ConfigurationStore.local
            let prior = try store.view()
            var candidate = profile
            if !secret.isEmpty { candidate.credentialID = UUID() }
            let account = try Vault.account(candidate)
            if !secret.isEmpty { try Vault.save(draftKey, for: account) }
            _ = try Vault.secret(for: candidate)
            let active = try store.activate(candidate, credential: account, base: prior.generation)
            guard let selected = try active.current?.profile else { throw Failure.protocolError }
            profile = selected
            if !hasConsent { revokeConsent() }
            secret = ""
            status = "已保存模型设置"
            config = false
        } catch {
            status = "未能核实密钥或激活配置，请检查钥匙串和配置版本"
        }
    }

    func rollback() {
        do {
            let store = ConfigurationStore.local
            let view = try store.view()
            guard let previous = view.previous else { status = "没有可用的上一版配置"; return }
            let candidate = try previous.profile
            _ = try Vault.secret(for: candidate)
            _ = try store.rollback(previous, base: view.generation)
            profile = candidate
            secret = ""
            if !hasConsent { revokeConsent() }
            status = "已回退，下次任务将采用上一版配置"
        } catch { status = "无法核实上一版配置或凭据，已保留当前配置" }
    }

    func forget() {
        do {
            let account = try Vault.account(profile)
            try ConfigurationStore.local.disable(credential: account)
            try Vault.forget(account)
            secret = ""
            status = "已清除当前模型的密钥"
        }
        catch { status = "无法清除，请检查钥匙串" }
    }

    static func explain(_ error: Error) -> String { Failure.userMessage(error) }
}
