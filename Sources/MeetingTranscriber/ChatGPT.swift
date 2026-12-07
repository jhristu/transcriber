import AppKit
import Foundation

struct ChatGPTAccount: Codable, Identifiable {
    var id: String { clientID }
    let clientID: String
    let subject: String
    let email: String?
    let name: String?
    var tokens: ChatGPTTokens?
    var model: String?

    var label: String {
        email ?? name ?? "ChatGPT account"
    }

    var canUsePlan: Bool { tokens?.canUsePlan == true }
}

struct ChatGPTAccounts: Codable {
    private static let key = "chatgpt-accounts"
    var accounts: [ChatGPTAccount] = []
    var activeID: String?

    var active: ChatGPTAccount? { accounts.first { $0.id == activeID } }

    static func load() throws -> Self {
        guard let json = try Credentials.get(key) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }

    func save() throws {
        try Credentials.set(String(decoding: JSONEncoder().encode(self), as: UTF8.self), for: Self.key)
    }

    mutating func update(_ account: ChatGPTAccount) {
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[index] = account
        } else {
            accounts.append(account)
        }
    }
}

struct ChatGPTTokens: Codable {
    let access: String
    let refresh: String?
    let identity: String
    let scopes: Set<String>
    let expires: Date

    var canUsePlan: Bool {
        scopes.isSuperset(of: ["resource.invoke", "chatgpt.tokens.use.direct"])
    }
}

struct ChatGPTModel: Decodable, Identifiable {
    var id: String { slug }
    let slug: String
    let displayName: String
    let visibility: String
}

enum ChatGPTError: LocalizedError {
    case authorizationDeclined
    case signInAgain
    case limit
    case unavailable
    case ineligible
    case permission
    case service(Int)

    var errorDescription: String? {
        switch self {
        case .authorizationDeclined: return "ChatGPT sign-in was declined. You can try again from Setup."
        case .signInAgain: return "Your ChatGPT connection expired or was disconnected. Sign in again from Setup."
        case .limit: return "ChatGPT plan usage limit reached. Check Manage Usage for your plan or this app’s limit."
        case .unavailable: return "ChatGPT plan usage is temporarily unavailable. Try again later."
        case .ineligible: return "This ChatGPT account or workspace is not eligible to use its plan in this app."
        case .permission: return "ChatGPT did not authorize plan usage. Check account or workspace permissions in Setup."
        case .service(let status): return "ChatGPT returned HTTP \(status). Check the connection in Setup and try again."
        }
    }
}

struct ChatGPTClient {
    private static let resource = "https://api.openai.com/v1"
    static let usageURL = URL(string: "https://chatgpt.com/settings/usage")!
    private let session: URLSession

    init(session: URLSession? = nil) { self.session = session ?? MeetingHTTP.session() }

    static func hostID(in defaults: UserDefaults = .standard) -> String {
        let key = "chatgpt-host-id"
        let prefix = "urn:uuid:"
        let saved = defaults.string(forKey: key) ?? ""
        let hasPrefix = saved.hasPrefix(prefix)
        let suffix = hasPrefix ? String(saved.dropFirst(prefix.count)) : saved
        let uuid = UUID(uuidString: suffix)
        if let uuid, (uuid.uuid.6 & 0xf0) == 0x40, (uuid.uuid.8 & 0xc0) == 0x80 {
            if hasPrefix { return saved }
            let migrated = prefix + uuid.uuidString.lowercased()
            defaults.set(migrated, forKey: key)
            return migrated
        }
        let generated = prefix + UUID().uuidString.lowercased()
        defaults.set(generated, forKey: key)
        return generated
    }

    @MainActor
    func signIn(hostID: String, existing: ChatGPTAccount?) async throws -> ChatGPTAccount {
        let state = try Data.secureRandom().base64URL
        let nonce = try Data.secureRandom().base64URL
        let verifier = try Data.secureRandom().base64URL
        let (listener, events) = try ChatGPTCallback.listen(state: state)
        defer { listener.cancel() }
        var redirect: URL?
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready(let url):
                redirect = url
                let authorize = Self.authorizationURL(hostID: hostID, existing: existing, redirect: url,
                                                       state: state, nonce: nonce, verifier: verifier)
                guard NSWorkspace.shared.open(authorize) else {
                    throw MeetingError.message("Couldn’t open the browser for ChatGPT sign-in.")
                }
            case .reply(let query):
                guard let redirect else { break }
                return try await completeSignIn(query, existing: existing, redirect: redirect, nonce: nonce, verifier: verifier)
            }
        }
        try Task.checkCancellation()
        throw MeetingError.message("The ChatGPT sign-in window closed before completing.")
    }

    static func authorizationURL(hostID: String, existing: ChatGPTAccount?, redirect: URL,
                                 state: String, nonce: String, verifier: String) -> URL {
        var parameters = [
            "client_id": existing?.clientID ?? "dynamic_agent_client",
            "ext_agent_host_id": hostID,
            "response_type": "code",
            "redirect_uri": redirect.absoluteString,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "resource": resource,
            "state": state,
            "nonce": nonce,
            "code_challenge_method": "S256",
            "code_challenge": ChatGPTIdentity.challenge(for: verifier)
        ]
        if let existing {
            parameters["id_token_hint"] = existing.tokens?.identity
            if existing.tokens == nil { parameters["login_hint"] = existing.email }
            if existing.tokens != nil && !existing.canUsePlan { parameters["prompt"] = "consent" }
        } else {
            parameters["agent_name_hint"] = "Meeting Transcriber"
        }
        // Encode RFC 3986 values, including literal plus signs.
        return URL(string: "\(ChatGPTIdentity.issuer)/api/accounts/authorize?\(form(parameters))")!
    }

    private func completeSignIn(_ query: [String: String], existing: ChatGPTAccount?, redirect: URL,
                                nonce: String, verifier: String) async throws -> ChatGPTAccount {
        if query["error"] == "access_denied" { throw ChatGPTError.authorizationDeclined }
        guard query["error"] == nil, let code = query["code"],
              let clientID = existing?.clientID ?? query["client_id"], clientID.hasPrefix("oaiapp_"),
              query["client_id"] == nil || query["client_id"] == clientID else {
            throw MeetingError.message("ChatGPT did not return a valid app registration.")
        }
        let response = try await requestTokens([
            "grant_type": "authorization_code", "client_id": clientID, "code": code,
            "code_verifier": verifier, "redirect_uri": redirect.absoluteString, "resource": Self.resource
        ], refreshing: false)
        guard let idToken = response.idToken else { throw ChatGPTError.permission }
        let keyURL = URL(string: "\(ChatGPTIdentity.issuer)/.well-known/jwks.json")!
        let (keys, keyResponse) = try await session.data(for: URLRequest(url: keyURL, timeoutInterval: 30))
        try Self.check(keyResponse, data: keys)
        let identity = try ChatGPTIdentity.verify(idToken, jwks: keys, clientID: clientID, nonce: nonce)
        if let existing, existing.subject != identity.sub {
            throw MeetingError.message("This sign-in returned a different account. Add it as a new account instead.")
        }
        let tokens = try response.tokens(identity: idToken, previous: nil)
        return ChatGPTAccount(clientID: clientID, subject: identity.sub, email: identity.email, name: identity.name,
                              tokens: tokens, model: existing?.model)
    }

    func refresh(_ account: ChatGPTAccount) async throws -> ChatGPTTokens {
        guard let previous = account.tokens, let refresh = previous.refresh else { throw ChatGPTError.signInAgain }
        let response = try await requestTokens([
            "grant_type": "refresh_token", "client_id": account.clientID, "refresh_token": refresh,
            "resource": Self.resource
        ], refreshing: true)
        return try response.tokens(identity: previous.identity, previous: previous)
    }

    func revoke(_ account: ChatGPTAccount) async -> Bool {
        guard let refresh = account.tokens?.refresh else { return true }
        let request = Self.authRequest("revoke", payload: [
            "token": refresh, "token_type_hint": "refresh_token", "client_id": account.clientID
        ], timeout: 10)
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            do {
                let (_, response) = try await session.data(for: request)
                guard let status = (response as? HTTPURLResponse)?.statusCode else { return false }
                if status == 200 { return true }
                if status < 500 { return false }
            } catch {
                if Task.isCancelled { return false }
            }
        }
        return false
    }

    func models(token: String) async throws -> [ChatGPTModel] {
        struct Catalog: Decodable { let models: [ChatGPTModel] }
        let (data, response) = try await session.data(for: Self.apiRequest("models", token: token))
        try Self.check(response, data: data)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Catalog.self, from: data).models.filter { $0.visibility == "list" }
    }

    func notes(transcript: String, token: String, model: String) async throws -> MeetingNotes {
        var request = Self.apiRequest("responses", token: token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "store": false, "stream": true, "instructions": MeetingNotes.instructions,
            "input": [["role": "user", "content": transcript]]
        ])
        let (bytes, response) = try await session.bytes(for: request)
        if (response as? HTTPURLResponse)?.statusCode != 200 {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 16_384 { break }
            }
            try Self.check(response, data: body)
        }
        var stream = ChatGPTNoteStream()
        var line = Data()
        for try await byte in bytes {
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                try stream.accept(String(decoding: line, as: UTF8.self))
                line.removeAll(keepingCapacity: true)
                if stream.completed { break }
            } else {
                line.append(byte)
            }
        }
        if !line.isEmpty { try stream.accept(String(decoding: line, as: UTF8.self)) }
        return try stream.notes()
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let tokenType: String
        let expiresIn: Double
        let scope: String?

        func tokens(identity: String, previous: ChatGPTTokens?) throws -> ChatGPTTokens {
            guard tokenType.lowercased() == "bearer", !accessToken.isEmpty, expiresIn > 0,
                  previous == nil || refreshToken?.isEmpty == false else { throw ChatGPTError.permission }
            let scopes = scope.map { Set($0.split(whereSeparator: \.isWhitespace).map(String.init)) }
            return ChatGPTTokens(access: accessToken, refresh: refreshToken, identity: identity,
                                 scopes: scopes ?? previous?.scopes ?? [], expires: Date().addingTimeInterval(expiresIn))
        }
    }

    private func requestTokens(_ form: [String: String], refreshing: Bool) async throws -> TokenResponse {
        let (data, response) = try await session.data(for: Self.authRequest("token", payload: form, timeout: 30))
        if refreshing, let status = (response as? HTTPURLResponse)?.statusCode, (400..<500).contains(status) {
            struct GrantError: Decodable { let error: String }
            let code = (try? JSONDecoder().decode(GrantError.self, from: data))?.error
            if ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                "refresh_token_invalidated", "refresh_token_reused"].contains(code ?? "") {
                throw ChatGPTError.signInAgain
            }
        }
        try Self.check(response, data: data)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(TokenResponse.self, from: data)
    }

    private static func authRequest(_ route: String, payload: [String: String], timeout: TimeInterval) -> URLRequest {
        let url = URL(string: "\(ChatGPTIdentity.issuer)/api/accounts/oauth/\(route)")!
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(payload).utf8)
        return request
    }

    private static func apiRequest(_ route: String, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(resource)/\(route)")!, timeoutInterval: 120)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func form(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted(by: { $0.key < $1.key }).map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        struct Failure: Decodable { let error: ChatGPTNoteStream.Failure? }
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw MeetingError.message("ChatGPT returned an unexpected response.")
        }
        guard status != 200 else { return }
        let code = (try? JSONDecoder().decode(Failure.self, from: data))?.error?.code
        throw serviceError(code: code, status: status)
    }

    static func serviceError(code: String?, status: Int) -> ChatGPTError {
        switch code {
        case "subscription_sharing_user_not_eligible": return .ineligible
        case "subscription_sharing_usage_limit_exceeded": return .limit
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable": return .unavailable
        case "subscription_sharing_invalid_user": return .signInAgain
        case "chatpass_v2_scope_not_authorized": return .permission
        default: break
        }
        switch status {
        case 401: return .signInAgain
        case 403: return .permission
        case 429: return .limit
        case 500...599: return .unavailable
        default: return .service(status)
        }
    }
}

struct ChatGPTNoteStream {
    struct Failure: Decodable { let code: String? }

    private struct Event: Decodable {
        struct Response: Decodable { let error: Failure? }
        let type: String
        let delta: String?
        let response: Response?
        let code: String?
    }

    private var dataLines: [String] = []
    private var output = ""
    private(set) var completed = false

    mutating func accept(_ line: String) throws {
        if line.hasPrefix("data:") {
            dataLines.append(String(line.dropFirst(line.hasPrefix("data: ") ? 6 : 5)))
        } else if line.isEmpty {
            try dispatch()
        } else if line.hasPrefix("event:") {
            try dispatch()
        }
    }

    private mutating func dispatch() throws {
        guard !dataLines.isEmpty else { return }
        let json = dataLines.joined(separator: "\n")
        dataLines.removeAll()
        guard json != "[DONE]" else { return }
        let event = try JSONDecoder().decode(Event.self, from: Data(json.utf8))
        switch event.type {
        case "response.output_text.delta": output += event.delta ?? ""
        case "response.completed": completed = true
        case "response.failed", "error":
            throw ChatGPTClient.serviceError(code: event.response?.error?.code ?? event.code, status: 500)
        case "response.incomplete":
            throw MeetingError.message("ChatGPT didn’t finish generating notes. Try again or enter them manually.")
        default: break
        }
    }

    mutating func notes() throws -> MeetingNotes {
        try dispatch()
        guard completed else {
            throw MeetingError.message("The ChatGPT response ended before it finished. Try again.")
        }
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"), let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...].dropLast(3))
        }
        guard let result = try? JSONDecoder().decode(MeetingNotes.self, from: Data(text.utf8)) else {
            throw MeetingError.message("ChatGPT didn’t return a summary and action items in the expected format. Try again.")
        }
        return result
    }
}
