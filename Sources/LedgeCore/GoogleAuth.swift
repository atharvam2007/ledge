import AppKit
import CryptoKit
import Foundation
import Network
import Security

public enum GoogleError: LocalizedError {
    case notConfigured
    case cancelled
    case timedOut
    case signInFailed(String)
    case needsSignIn(String)
    case keychainBlocked
    case http(Int, String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "Add a Google OAuth client ID first."
        case .cancelled: return "Sign-in was cancelled."
        case .timedOut: return "Sign-in timed out."
        case .signInFailed(let why): return "Sign-in failed: \(why)"
        case .needsSignIn(let email): return "\(email) needs to sign in again."
        case .keychainBlocked: return "Waiting for Keychain access (one-time move of the old sign-in)."
        case .http(let code, let body): return "Google returned \(code): \(body.prefix(160))"
        case .badResponse: return "Unexpected response from Google."
        }
    }
}

/// Google OAuth for an installed app: the system browser opens Google's own
/// sign-in page and Google redirects to a one-shot loopback listener on
/// 127.0.0.1 (RFC 8252, PKCE). Ledge never sees the password.
/// Refresh tokens live in the Keychain; access tokens only in memory.
public final class GoogleAuth {
    public static let scopes = "openid email https://www.googleapis.com/auth/calendar.readonly"
    private static let keychainService = "local.ledge.google"

    /// Client built into this copy of Ledge (Resources/GoogleClient.plist, added by
    /// scripts/build.sh from the untracked Config/GoogleClient.plist).
    private static let bundled: [String: String] = {
        guard let url = Bundle.main.url(forResource: "GoogleClient", withExtension: "plist"),
              let dict = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        return dict
    }()
    /// True when this build carries its own client, so users only need to sign in.
    public var hasBuiltInClient: Bool { !(Self.bundled["ClientID"] ?? "").isEmpty }

    /// The OAuth "Desktop app" client: a user override (Settings > Advanced), else the built-in one.
    public var clientID: String {
        get {
            let override = UserDefaults.standard.string(forKey: "GoogleClientID") ?? ""
            return override.isEmpty ? (Self.bundled["ClientID"] ?? "") : override
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "GoogleClientID") }
    }
    /// Google issues desktop clients a "secret" that is not confidential (it ships
    /// inside every installed app), so UserDefaults is fine.
    public var clientSecret: String {
        get {
            if !(UserDefaults.standard.string(forKey: "GoogleClientID") ?? "").isEmpty {
                return UserDefaults.standard.string(forKey: "GoogleClientSecret") ?? ""
            }
            return Self.bundled["ClientSecret"] ?? ""
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "GoogleClientSecret") }
    }
    public var isConfigured: Bool { !clientID.isEmpty }

    private var accessTokens: [String: (token: String, expires: Date)] = [:]
    private var receiver: LoopbackReceiver?

    public init() {}

    // MARK: Sign-in

    public func cancelSignIn() {
        receiver?.finish(.failure(GoogleError.cancelled))
    }

    /// Opens the browser; completes on main with the account email.
    public func signIn(completion: @escaping (Result<String, Error>) -> Void) {
        guard isConfigured else { return completion(.failure(GoogleError.notConfigured)) }
        receiver?.finish(.failure(GoogleError.cancelled))

        let verifier = Self.randomURLSafe(48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)

        let receiver = LoopbackReceiver(expectedState: state)
        self.receiver = receiver
        receiver.start { [weak self] result in
            guard let self else { return }
            self.receiver = nil
            switch result {
            case .failure(let e): completion(.failure(e))
            case .success(let (code, redirect)):
                self.exchange(code: code, verifier: verifier, redirect: redirect, completion: completion)
            }
        } ready: { [weak self] redirect in
            guard let self else { return }
            var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            c.queryItems = [
                .init(name: "client_id", value: self.clientID),
                .init(name: "redirect_uri", value: redirect),
                .init(name: "response_type", value: "code"),
                .init(name: "scope", value: Self.scopes),
                .init(name: "code_challenge", value: challenge),
                .init(name: "code_challenge_method", value: "S256"),
                .init(name: "state", value: state),
                .init(name: "access_type", value: "offline"),
                .init(name: "prompt", value: "consent select_account"),
            ]
            NSWorkspace.shared.open(c.url!)
        }
    }

    private func exchange(code: String, verifier: String, redirect: String,
                          completion: @escaping (Result<String, Error>) -> Void) {
        var form = [
            "code": code, "client_id": clientID, "redirect_uri": redirect,
            "grant_type": "authorization_code", "code_verifier": verifier,
        ]
        if !clientSecret.isEmpty { form["client_secret"] = clientSecret }
        postToken(form) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e): completion(.failure(e))
            case .success(let json):
                guard let access = json["access_token"] as? String,
                      let idToken = json["id_token"] as? String,
                      let email = Self.email(fromIDToken: idToken) else {
                    return completion(.failure(GoogleError.badResponse))
                }
                guard let refresh = json["refresh_token"] as? String else {
                    return completion(.failure(GoogleError.signInFailed("Google sent no refresh token")))
                }
                let expires = Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60)
                self.accessTokens[email] = (access, expires)
                TokenFile.set(refresh, account: email)
                completion(.success(email))
            }
        }
    }

    // MARK: Tokens

    /// A valid access token for the account (refreshing it if needed); main queue.
    public func accessToken(for email: String, completion: @escaping (Result<String, Error>) -> Void) {
        if let t = accessTokens[email], t.expires > Date() { return completion(.success(t.token)) }
        guard isConfigured else { return completion(.failure(GoogleError.notConfigured)) }
        // The first read may move an old token out of the Keychain, which can block
        // on a macOS prompt, so never on the main thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let lookup = TokenFile.lookup(account: email, keychainService: Self.keychainService)
            DispatchQueue.main.async {
                guard let self else { return }
                switch lookup {
                case .found(let refresh):
                    self.refreshAccessToken(email: email, refresh: refresh, completion: completion)
                case .missing: completion(.failure(GoogleError.needsSignIn(email)))
                // Prompt denied or dismissed: not signed out, just try again later.
                case .blocked: completion(.failure(GoogleError.keychainBlocked))
                }
            }
        }
    }

    private func refreshAccessToken(email: String, refresh: String,
                                    completion: @escaping (Result<String, Error>) -> Void) {
        var form = ["refresh_token": refresh, "client_id": clientID, "grant_type": "refresh_token"]
        if !clientSecret.isEmpty { form["client_secret"] = clientSecret }
        postToken(form) { [weak self] result in
            switch result {
            case .failure(GoogleError.http(400, let body)) where body.contains("invalid_grant"):
                completion(.failure(GoogleError.needsSignIn(email)))
            case .failure(let e):
                completion(.failure(e))
            case .success(let json):
                guard let access = json["access_token"] as? String else { return completion(.failure(GoogleError.badResponse)) }
                let expires = Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60)
                self?.accessTokens[email] = (access, expires)
                completion(.success(access))
            }
        }
    }

    public func forget(_ email: String) {
        accessTokens[email] = nil
        if let refresh = TokenFile.get(account: email) {
            // Best effort: revoke at Google too.
            var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = Self.formBody(["token": refresh])
            URLSession.shared.dataTask(with: req).resume()
        }
        TokenFile.delete(account: email)
    }

    /// Drops the cached access token (e.g. after a 401).
    public func invalidate(_ email: String) { accessTokens[email] = nil }

    // MARK: Helpers

    private func postToken(_ form: [String: String], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formBody(form)
        URLSession.shared.dataTask(with: req) { data, response, error in
            let result: Result<[String: Any], Error>
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(GoogleError.http(http.statusCode, String(data: data ?? Data(), encoding: .utf8) ?? ""))
            } else if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = .success(json)
            } else {
                result = .failure(GoogleError.badResponse)
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    static func formBody(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)!
    }

    /// The id_token comes straight from Google's token endpoint over TLS, so
    /// reading its payload without verifying the signature is fine here.
    static func email(fromIDToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["email"] as? String
    }

    static func randomURLSafe(_ bytes: Int) -> String {
        var b = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
        return Data(b).base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Loopback receiver

/// One-shot HTTP listener on 127.0.0.1 (random port) that catches Google's redirect.
final class LoopbackReceiver {
    private let expectedState: String
    private var listener: NWListener?
    private var completion: ((Result<(String, String), Error>) -> Void)?
    private var redirect = ""
    private var timeout: DispatchWorkItem?

    init(expectedState: String) { self.expectedState = expectedState }

    func start(completion: @escaping (Result<(String, String), Error>) -> Void, ready: @escaping (String) -> Void) {
        self.completion = completion
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: params)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard let port = listener.port?.rawValue else { return }
                        self.redirect = "http://127.0.0.1:\(port)"
                        ready(self.redirect)
                    case .failed(let e):
                        self.finish(.failure(e))
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            listener.start(queue: .main)
        } catch {
            finish(.failure(error))
            return
        }
        let t = DispatchWorkItem { [weak self] in self?.finish(.failure(GoogleError.timedOut)) }
        timeout = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: t)
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // "GET /?state=...&code=... HTTP/1.1"
            let target = text.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let items = URLComponents(string: "http://x" + target)?.queryItems ?? []
            func q(_ name: String) -> String? { items.first { $0.name == name }?.value }

            let result: Result<(String, String), Error>?
            if let err = q("error") {
                result = .failure(err == "access_denied" ? GoogleError.cancelled : GoogleError.signInFailed(err))
            } else if let code = q("code") {
                result = q("state") == self.expectedState ? .success((code, self.redirect))
                                                          : .failure(GoogleError.signInFailed("state mismatch"))
            } else {
                result = nil   // favicon or other noise
            }
            let ok = (try? result?.get()) != nil
            let body = result == nil ? "" : (ok
                ? "<h2>Signed in to Ledge.</h2><p>You can close this tab.</p>"
                : "<h2>Ledge sign-in did not finish.</h2><p>You can close this tab and try again.</p>")
            let html = "<html><body style=\"font:15px -apple-system;padding:40px\">\(body)</body></html>"
            let response = "HTTP/1.1 \(result == nil ? 404 : 200) OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
            if let result { self.finish(result) }
        }
    }

    func finish(_ result: Result<(String, String), Error>) {
        timeout?.cancel()
        listener?.cancel()
        listener = nil
        let c = completion
        completion = nil
        c?(result)
    }
}

// MARK: - Keychain

enum Keychain {
    static func set(_ value: String, service: String, account: String) {
        delete(service: service, account: account)
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(q as CFDictionary, nil)
    }

    enum Lookup { case found(String), missing, blocked }

    static func lookup(service: String, account: String) -> Lookup {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let d = out as? Data, let s = String(data: d, encoding: .utf8) else { return .blocked }
        return .found(s)
    }

    static func get(service: String, account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(service: String, account: String) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}
