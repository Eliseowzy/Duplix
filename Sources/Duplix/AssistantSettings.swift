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
    struct Source {
        let profile: Profile
        let legacyMinutes: Int?
        var generation = 0
        var importedMinutes: Int?

        static func read(_ defaults: UserDefaults, store: ConfigurationStore) throws -> Source {
            let view = try store.view()
            if let active = view.current {
                let profile = try active.profile
                guard try Vault.account(profile) == active.credential_ref else { throw Failure.key }
                return Source(profile: profile, legacyMinutes: nil, generation: view.generation, importedMinutes: view.imported_minutes)
            }
            guard view.generation == 0 else { throw Failure.protocolError }
            guard defaults.object(forKey: "duplix.profile") != nil else {
                return Source(profile: Profile(), legacyMinutes: nil)
            }
            guard let data = defaults.data(forKey: "duplix.profile") else { throw Failure.protocolError }
            let profile = try JSONDecoder().decode(Profile.self, from: data)
            let minutes = defaults.object(forKey: "duplix.minutes") as? Int ?? 10
            guard profile.credentialID == nil, profile.validModelID, profile.endpoint != nil,
                  [5, 10, 20].contains(minutes) else { throw Failure.protocolError }
            return Source(profile: profile, legacyMinutes: minutes)
        }
    }

    static func savedProfile() -> Profile {
        (try? Source.read(.standard, store: .local).profile) ?? Profile()
    }

    var draftKey: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    // Only a manual service switch should substitute the preset model ID.
    // Loading or rolling back a profile must keep its verified ID intact.
    func selectService(_ service: Service) {
        guard service != profile.service else { return }
        var selected = profile
        selected.service = service
        selected.model = service.model
        profile = selected
    }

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

    func checkedSettings(_ store: ConfigurationStore) throws -> ConfigurationStore.View {
        let current = try store.view()
        guard current.generation == editingGeneration else {
            throw Failure.stalled("配置版本不一致，请重新打开模型设置后再试")
        }
        return current
    }

    // Lease conflicts have safe, actionable messages. Keep storage and Keychain
    // errors behind an operation-specific fallback.
    func performSettingsChange(_ fallback: String, _ change: () throws -> Void) {
        do { try change() }
        catch Failure.stalled(let reason) { status = reason }
        catch { status = fallback }
    }

    func save() {
        if let issue = configurationIssue { status = issue; return }
        performSettingsChange("未能核实密钥或激活配置，请检查钥匙串和配置版本") {
            let store = ConfigurationStore.local
            let lease = try DesktopLease()
            defer { withExtendedLifetime(lease) {} }
            let prior = try checkedSettings(store)
            try store.collect(Vault.forget)
            var candidate = profile
            // A key referenced by a legacy account could have been overwritten
            // by an older binary. Never copy or silently reuse that item.
            let key: String
            if !secret.isEmpty { key = draftKey }
            else if candidate.credentialID != nil { key = try Vault.secret(for: profile) }
            else if candidate.permitsEmptyKey { key = "" }
            else { throw Failure.key }
            let fresh = !secret.isEmpty || candidate.credentialID == nil
            if fresh { candidate.credentialID = UUID() }
            let account = try Vault.account(candidate)
            if fresh {
                try store.stage(account)
                if !key.isEmpty { try Vault.save(key, for: account) }
            }
            guard try Vault.secret(for: candidate) == key else { throw Failure.key }
            try lease.validate()
            let source = try? Source.read(.standard, store: store)
            let minutes = source?.profile == profile ? source?.legacyMinutes : nil
            let active = try store.activate(candidate, credential: account, base: prior.generation,
                                            importedMinutes: minutes,
                                            legacyReference: minutes == nil ? nil : try Vault.account(profile))
            guard let selected = try active.current?.profile else { throw Failure.protocolError }
            profile = selected
            if !hasConsent { revokeConsent() }
            secret = ""
            status = "已保存模型设置"
            config = false
        }
    }

    func rollback() {
        performSettingsChange("无法核实上一版配置或凭据，已保留当前配置") {
            let store = ConfigurationStore.local
            let lease = try DesktopLease()
            defer { withExtendedLifetime(lease) {} }
            let view = try checkedSettings(store)
            guard let previous = view.previous else { status = "没有可用的上一版配置"; return }
            let candidate = try previous.profile
            _ = try Vault.secret(for: candidate)
            try lease.validate()
            editingGeneration = try store.rollback(previous, base: view.generation).generation
            profile = candidate
            secret = ""
            if !hasConsent { revokeConsent() }
            status = "已回退，下次任务将采用上一版配置"
        }
    }

    func forget() {
        performSettingsChange("无法清除，请检查钥匙串") {
            guard profile.credentialID != nil else { throw Failure.key }
            let lease = try DesktopLease()
            defer { withExtendedLifetime(lease) {} }
            let current = try checkedSettings(.local)
            let account = try Vault.account(profile)
            guard current.current?.credential_ref == account else { throw Failure.key }
            try lease.validate()
            try ConfigurationStore.local.disable(credential: account)
            try Vault.forget(account)
            secret = ""
            status = "已清除当前模型的密钥"
        }
    }

    static func explain(_ error: Error) -> String { Failure.userMessage(error) }
}
