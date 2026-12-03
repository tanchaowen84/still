import CryptoKit
import Foundation

enum AuthState: String, Encodable { case unavailable, signedOut, signingIn, signingOut, needsConsent, ready }

struct ChatGPTAccount: Encodable {
    let id: String
    let label: String
}

@MainActor
final class ChatGPTSession {
    private struct Credentials: Codable {
        let access: String
        let refresh: String?
        let idToken: String
        let expiresAt: Date
        var scopes: Set<String>

        var permitsPlan: Bool {
            refresh?.isEmpty == false && scopes.isSuperset(of: [ChatGPTAPI.planPermission, "resource.invoke", "offline_access"])
        }
    }

    private struct Registration: Codable {
        let clientID: String
        let subject: String
        let email: String?
        var tokens: Credentials?
    }

    private struct Vault: Codable {
        var hostID = "urn:uuid:" + UUID().uuidString.lowercased()
        var activeID: String?
        var pendingRegistrationID: String?
        var revokingID: String?
        var registrations: [Registration] = []
    }

    private var vault: Vault
    private let path: URL
    private let key: SymmetricKey
    private let api: ChatGPTAPI
    private var cachedModel: (clientID: String, value: String)?
    private var authorizationSequence = 0
    private var renewal: (clientID: String, task: Task<ChatGPTTokens, Error>)?

    init(path: URL, key: SymmetricKey, api: ChatGPTAPI = ChatGPTAPI()) throws {
        self.path = path
        self.key = key
        self.api = api
        if FileManager.default.fileExists(atPath: path.path) {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: path))
            vault = try JSONDecoder().decode(Vault.self, from: AES.GCM.open(box, using: key))
        } else {
            vault = Vault()
        }
    }

    private var active: Registration? { vault.registrations.first { $0.clientID == vault.activeID } }
    var activeID: String? { active?.clientID }
    var pendingAuthorization: Bool { vault.pendingRegistrationID != nil }
    var auth: AuthState {
        if vault.revokingID != nil { return .signingOut }
        guard let tokens = active?.tokens else { return .signedOut }
        return tokens.permitsPlan ? .ready : .needsConsent
    }

    var accounts: [ChatGPTAccount] {
        vault.registrations.map { account in
            let label = account.email ?? "ChatGPT 账号"
            let duplicates = vault.registrations.filter { $0.email == account.email }.count > 1
            return ChatGPTAccount(id: account.clientID, label: duplicates ? label + " · " + account.clientID.suffix(6) : label)
        }
    }

    func authorize(clientID: String?, newAccount: Bool = false, open: @escaping (URL) -> Bool) async throws {
        guard vault.revokingID == nil else { throw StillError("请等待当前 ChatGPT 账号退出。") }
        let selected = vault.registrations.first { $0.clientID == clientID }
        if clientID != nil, selected == nil { throw StillError("找不到选中的 ChatGPT 账号。") }
        let existingID = selected?.clientID ?? (newAccount ? nil : vault.pendingRegistrationID)
        authorizationSequence += 1
        let sequence = authorizationSequence
        if !FileManager.default.fileExists(atPath: path.path) { try save(vault) }
        let proof = try OAuthProof()
        let callback = try OAuthCallback(state: proof.state)
        let pending = try await callback.receive { redirect in
            var url = URLComponents(string: ChatGPTAPI.authorize)!
            var query = [
                "client_id":existingID ?? "dynamic_agent_client",
                "ext_agent_host_id":self.vault.hostID, "response_type":"code", "redirect_uri":redirect,
                "scope":ChatGPTAPI.scopes, "resource":ChatGPTAPI.resource, "state":proof.state,
                "nonce":proof.nonce, "code_challenge_method":"S256", "code_challenge":proof.challenge
            ]
            if let selected {
                query["login_hint"] = selected.email
                query["id_token_hint"] = selected.tokens?.idToken
                if let tokens = selected.tokens, !tokens.permitsPlan {
                    query["prompt"] = "consent"
                }
            } else if existingID == nil {
                query["agent_name_hint"] = "Still"
            }
            url.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            return url.url.map(open) == true
        }
        guard sequence == authorizationSequence else { throw CancellationError() }
        let issued: String
        if let existingID {
            guard pending.clientID == nil || pending.clientID == existingID else {
                throw StillError("ChatGPT 返回了不同的账号注册，请重试。")
            }
            issued = existingID
        } else {
            guard let received = pending.clientID, received != "dynamic_agent_client", !received.isEmpty, received.count <= 256 else {
                throw StillError("ChatGPT 未返回 Still 的注册信息，请重试。")
            }
            issued = received
            var next = vault
            next.pendingRegistrationID = issued
            try save(next)
        }
        try Task.checkCancellation()
        let response: ChatGPTTokens
        do { response = try await api.exchange(pending, clientID: issued, verifier: proof.verifier) }
        catch let error as ChatGPTRequestError where error.code == "invalid_grant" {
            throw StillError("ChatGPT 的授权链接已失效，请重新登录。")
        }
        guard let idToken = response.idToken, response.tokenType.lowercased() == "bearer", !response.accessToken.isEmpty, response.expiresIn > 0 else {
            throw StillError("ChatGPT 返回的登录凭据不完整。")
        }
        let identity = try ChatGPTIDToken.verify(idToken, keys: await api.keys(), clientID: issued, nonce: proof.nonce)
        let known = vault.registrations.first { $0.clientID == issued }
        guard known == nil || known?.subject == identity.sub else { throw StillError("请使用之前为 Still 授权的 ChatGPT 账号。") }
        let scopes = Self.scopes(response.scope)
        let tokens = Credentials(access: response.accessToken, refresh: response.refreshToken, idToken: idToken,
                                 expiresAt: Date().addingTimeInterval(response.expiresIn), scopes: scopes)
        var next = vault
        next.registrations.removeAll { $0.clientID == issued }
        next.registrations.append(Registration(clientID: issued, subject: identity.sub, email: identity.email, tokens: tokens))
        next.activeID = issued
        if next.pendingRegistrationID == issued { next.pendingRegistrationID = nil }
        try Task.checkCancellation()
        try save(next)
        cachedModel = nil
    }

    func markSignOut() throws {
        guard vault.revokingID == nil, let current = active, current.tokens != nil else { return }
        var next = vault
        next.revokingID = current.clientID
        try save(next)
        cachedModel = nil
    }

    func finishSignOut() async throws -> Bool {
        guard let clientID = vault.revokingID,
              let current = vault.registrations.first(where: { $0.clientID == clientID }),
              let tokens = current.tokens else { return true }
        let inFlight = renewal?.clientID == clientID ? renewal?.task : nil
        guard let refresh = (try? await inFlight?.value)?.refreshToken ?? tokens.refresh, !refresh.isEmpty else {
            try clearTokens(for: clientID)
            return true
        }
        let revoked: Bool
        do {
            try await api.revoke(refreshToken: refresh, clientID: clientID)
            revoked = true
        } catch let error as ChatGPTRequestError where error.status < 500 {
            revoked = false
        } catch {
            do {
                try await Task.sleep(for: .seconds(1))
                try await api.revoke(refreshToken: refresh, clientID: clientID)
                revoked = true
            } catch { revoked = false }
        }
        try clearTokens(for: clientID)
        return revoked
    }

    func organize(batch: [Source], entries: [Entry], referenceConversations: Set<String>, replay: Bool, schema: URL) async throws -> Organized {
        try await connected { access, model in
            try await self.api.organize(access: access, model: model, batch: batch, entries: entries,
                                        referenceConversations: referenceConversations, replay: replay, schema: schema)
        }
    }

    func summarizePerson(work: PersonWork, past: PersonStory, reviewed: [String], schema: URL) async throws -> PersonStory {
        try await connected { access, model in
            try await self.api.summarizePerson(access: access, model: model, work: work, past: past, reviewed: reviewed, schema: schema)
        }
    }

    func relationships(batch:[Source],direct:[String:String],schema:URL, rolesOnly:Bool = false) async throws -> RelationOutput {
        try await connected { access,model in
            try await self.api.relations(access:access,model:model,batch:batch,direct:direct,schema:schema,rolesOnly:rolesOnly)
        }
    }

    private func connected<T>(_ operation: (String,String) async throws -> T) async throws -> T {
        guard let client = activeID, auth == .ready else { throw StillError("请先连接 ChatGPT 套餐。") }
        let access = try await accessToken(clientID: client, refresh: false)
        do {
            return try await submit(clientID: client, access: access, operation: operation)
        } catch let error as ChatGPTRequestError where error.status == 401 && !error.requiresConsent {
            let replacement = try await accessToken(clientID: client, refresh: true)
            return try await submit(clientID: client, access: replacement, operation: operation)
        }
    }

    func handle(_ error: Error) {
        guard let error = error as? ChatGPTRequestError, let client = activeID else { return }
        if error.requiresConsent {
            var next = vault
            if let index = next.registrations.firstIndex(where: { $0.clientID == client }) {
                next.registrations[index].tokens?.scopes.remove(ChatGPTAPI.planPermission)
                try? save(next)
            }
        } else if error.requiresLogin {
            try? clearTokens(for: client)
        }
    }

    private func submit<T>(clientID: String, access: String, operation: (String,String) async throws -> T) async throws -> T {
        let model: String
        if let cache = cachedModel, cache.clientID == clientID { model = cache.value }
        else {
            model = try await api.model(access: access)
            try Task.checkCancellation()
            cachedModel = (clientID, model)
        }
        try Task.checkCancellation()
        return try await operation(access,model)
    }

    private func accessToken(clientID: String, refresh force: Bool) async throws -> String {
        try Task.checkCancellation()
        guard let current = active, current.clientID == clientID, let tokens = current.tokens else {
            throw StillError("请重新连接 ChatGPT。")
        }
        if !force, tokens.expiresAt.timeIntervalSinceNow > 90 { return tokens.access }
        guard let refresh = tokens.refresh, !refresh.isEmpty else { throw StillError("请重新允许使用 ChatGPT 套餐。") }
        let task = Task { try await api.refresh(refreshToken: refresh, clientID: clientID) }
        renewal = (clientID, task)
        defer { renewal = nil }
        let response = try await task.value
        guard let active, active.clientID == clientID, active.tokens?.refresh == tokens.refresh,
              response.tokenType.lowercased() == "bearer", response.expiresIn > 0, !response.accessToken.isEmpty else {
            throw StillError("ChatGPT 登录状态已变更，请重试。")
        }
        // Refresh is tied to the original client and grant. Keep the last verified ID token.
        let renewed = Credentials(access: response.accessToken, refresh: response.refreshToken ?? tokens.refresh, idToken: tokens.idToken,
                                  expiresAt: Date().addingTimeInterval(response.expiresIn),
                                  scopes: response.scope.map(Self.scopes) ?? tokens.scopes)
        var next = vault
        guard let index = next.registrations.firstIndex(where: { $0.clientID == clientID }) else { throw StillError("ChatGPT 账号已变更。") }
        next.registrations[index].tokens = renewed
        try save(next)
        try Task.checkCancellation()
        guard auth == .ready else { throw StillError("请在设置中重新允许使用 ChatGPT 套餐。") }
        return renewed.access
    }

    private func clearTokens(for clientID: String) throws {
        var next = vault
        if let index = next.registrations.firstIndex(where: { $0.clientID == clientID }) { next.registrations[index].tokens = nil }
        if next.activeID == clientID { next.activeID = nil }
        if next.revokingID == clientID { next.revokingID = nil }
        try save(next)
        cachedModel = nil
    }

    private func save(_ value: Vault) throws {
        let clear = try JSONEncoder().encode(value)
        guard let encrypted = try AES.GCM.seal(clear, using: key).combined else { throw StillError("无法加密 ChatGPT 凭据。") }
        try encrypted.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        vault = value
    }

    private static func scopes(_ value: String?) -> Set<String> {
        Set((value ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
    }
}
