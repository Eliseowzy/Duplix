import Foundation
import DuplixCore

extension Profile {
    var recipient: String? {
        guard let host = endpoint?.host else { return nil }
        return "\(service.rawValue) · \(host)"
    }
}

extension Assistant {
    static func savedProfile() -> Profile {
        UserDefaults.standard.data(forKey: "duplix.profile").flatMap { try? JSONDecoder().decode(Profile.self, from: $0) } ?? Profile()
    }

    var draftKey: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }

    var configurationIssue: String? {
        if !profile.validModelID { return "请填写有效的模型 ID" }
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
            if !secret.isEmpty { try Vault.save(draftKey, for: account) } else { _ = try Vault.secret(account) }
            if !hasConsent { revokeConsent() }
            UserDefaults.standard.set(try JSONEncoder().encode(profile), forKey: "duplix.profile")
            secret = ""
            status = "已保存设置，密钥已存入本机钥匙串"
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
