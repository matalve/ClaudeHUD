import CryptoKit
import Foundation

// Everything both usage callers need: `claudehud-emitter usage` and the app's
// UsageFetcher hit the same undocumented OAuth endpoint and write the same
// limits.json.
//
// The token is ClaudeHUD's own. It used to borrow Claude Code's from the login
// keychain, which stopped working once the desktop app took over sign-in:
// sessions there get their credentials from the host, so the CLI's keychain
// item is never refreshed again and goes stale within hours. It also cost a
// keychain prompt after every rebuild. Now the app signs in once through the
// same OAuth flow Claude Code uses (paste-the-code variant), asks only for the
// `user:profile` scope — enough to read usage, not enough to run inference —
// and keeps the token pair in a 0600 file it refreshes on its own.
//
// The endpoints are the ones Claude Code itself calls; they are undocumented
// and may change or break on Anthropic's side. Tokens are never logged or sent
// anywhere but Anthropic.

private let usageEndpoint = "https://api.anthropic.com/api/oauth/usage"
private let usageMaxAgeMs = 60_000

private enum OAuth {
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let authorizeURL = "https://claude.com/cai/oauth/authorize"
    static let tokenURL = "https://platform.claude.com/v1/oauth/token"
    static let redirectURI = "https://platform.claude.com/oauth/code/callback"
    static let scope = "user:profile"
    static let beta = "oauth-2025-04-20"
}

/// True while the last OAuth fetch is recent enough to reuse. Keyed on our own
/// stamp rather than `updated_at`, which the statusline writes too — going by
/// that would let a statusline run pass for a fetch that never happened.
func usageIsFresh() -> Bool {
    guard let limits = readJSONObject(Monitor.limitsFile) else { return false }
    return nowMs() - (limits["oauth_updated_at"] as? Int ?? 0) < usageMaxAgeMs
}

// MARK: - Token store

enum TokenStore {
    static let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ClaudeHUD")
    static let file = dir.appendingPathComponent("oauth.json")
    private static let lockFile = dir.appendingPathComponent(".oauth.lock")

    static var isSignedIn: Bool { read()?["refresh_token"] is String }

    static func read() -> [String: Any]? { readJSONObject(file) }

    /// Written owner-only: the refresh token outlives any single access token.
    static func write(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let tmp = dir.appendingPathComponent(".oauth.json.tmp")
        FileManager.default.createFile(
            atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]
        )
        _ = try? FileManager.default.replaceItemAt(file, withItemAt: tmp)
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.moveItem(at: tmp, to: file)
        }
    }

    static func clear() { try? FileManager.default.removeItem(at: file) }

    /// Refresh tokens rotate, so the app and a hand-run emitter refreshing at
    /// the same moment would leave one of them holding a dead token. Serialise.
    static func locked<T>(_ body: () -> T) -> T {
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let fd = open(lockFile.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0, errno == EINTR {}
        return body()
    }
}

enum TokenResult {
    case token(String)
    case signedOut     // nothing stored, or the refresh token was rejected
    case unavailable   // network or server trouble — try again later
}

/// A usable access token, refreshing it first when it is within a minute of
/// expiring (or `forceRefresh`, after the API turned the current one down).
func accessToken(forceRefresh: Bool = false) -> TokenResult {
    TokenStore.locked {
        guard let stored = TokenStore.read(),
              let refresh = stored["refresh_token"] as? String
        else { return .signedOut }
        if !forceRefresh,
           let token = stored["access_token"] as? String,
           (stored["expires_at"] as? Int ?? 0) - 60_000 > nowMs()
        {
            return .token(token)
        }
        switch postToken([
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": OAuth.clientID,
            "scope": OAuth.scope,
        ]) {
        case .success(let obj):
            guard let saved = saveTokens(obj, previousRefresh: refresh) else { return .unavailable }
            return .token(saved)
        case .rejected:
            TokenStore.clear()
            return .signedOut
        case .failed:
            return .unavailable
        }
    }
}

// MARK: - Sign-in

struct PendingSignIn {
    let url: URL
    fileprivate let verifier: String
    fileprivate let state: String
}

/// The browser URL for a fresh PKCE sign-in. The page ends on a code to paste
/// back into `completeSignIn`.
func beginSignIn() -> PendingSignIn {
    let verifier = randomURLSafe(32)
    let state = randomURLSafe(32)
    let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    var c = URLComponents(string: OAuth.authorizeURL)!
    c.queryItems = [
        URLQueryItem(name: "code", value: "true"),
        URLQueryItem(name: "client_id", value: OAuth.clientID),
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "redirect_uri", value: OAuth.redirectURI),
        URLQueryItem(name: "scope", value: OAuth.scope),
        URLQueryItem(name: "code_challenge", value: challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "state", value: state),
    ]
    return PendingSignIn(url: c.url!, verifier: verifier, state: state)
}

/// Exchange the pasted code (shown as `code#state`) for tokens. Returns nil on
/// success, otherwise a message fit for an alert.
func completeSignIn(_ pending: PendingSignIn, pasted: String) -> String? {
    let parts = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "#", maxSplits: 1).map(String.init)
    guard let code = parts.first, !code.isEmpty else { return "No code was pasted." }
    if parts.count == 2, parts[1] != pending.state {
        return "That code belongs to a different sign-in attempt. Start again."
    }
    let result = postToken([
        "grant_type": "authorization_code",
        "code": code,
        "redirect_uri": OAuth.redirectURI,
        "client_id": OAuth.clientID,
        "code_verifier": pending.verifier,
        "state": pending.state,
    ])
    switch result {
    case .success(let obj):
        return TokenStore.locked { saveTokens(obj, previousRefresh: nil) } == nil
            ? "The sign-in response had no token in it." : nil
    case .rejected(let message):
        return "Anthropic rejected the code: \(message)"
    case .failed(let message):
        return "Couldn't reach Anthropic: \(message)"
    }
}

func signOut() { TokenStore.locked { TokenStore.clear() } }

// MARK: - Usage

enum UsageResult {
    case usage([String: Any])
    case unauthorized
    case failed
}

func fetchUsage(token: String) -> UsageResult {
    var request = URLRequest(url: URL(string: usageEndpoint)!, timeoutInterval: 10)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue(OAuth.beta, forHTTPHeaderField: "anthropic-beta")
    let (status, data) = send(request)
    if status == 401 || status == 403 { return .unauthorized }
    guard let status, (200..<300).contains(status), let data,
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return .failed }
    return .usage(obj)
}

/// One complete refresh of limits.json: token, fetch, one retry with a fresh
/// token if the API turned the current one down, write. Returns whether the
/// user still has a usable sign-in.
@discardableResult
func refreshLimits() -> Bool {
    for forceRefresh in [false, true] {
        switch accessToken(forceRefresh: forceRefresh) {
        case .signedOut: return false
        case .unavailable: return true
        case .token(let token):
            switch fetchUsage(token: token) {
            case .usage(let data):
                if let payload = limitsPayload(from: data) { writeLimits(payload) }
                return true
            case .failed: return true
            case .unauthorized: continue
            }
        }
    }
    // a freshly refreshed token was refused too — the grant is no good
    signOut()
    return false
}

/// The limits.json contents for a usage response, or nil when it carries
/// neither window — there'd be nothing worth overwriting the file with.
func limitsPayload(from data: [String: Any]) -> [String: Any]? {
    let fiveHour = convertWindow(data["five_hour"])
    let sevenDay = convertWindow(data["seven_day"])
    if fiveHour is NSNull, sevenDay is NSNull { return nil }

    return [
        "five_hour": fiveHour,
        "seven_day": sevenDay,
        "source": "oauth",
        "updated_at": nowMs(),
        // the statusline writes updated_at too, so the freshness check needs a
        // stamp only this fetch sets to know when the next one is due
        "oauth_updated_at": nowMs(),
    ]
}

/// Persist a payload from `limitsPayload(from:)`, serialised against the hook
/// processes that write the same directory.
func writeLimits(_ payload: [String: Any]) {
    withMonitorLock { atomicWriteJSON(payload, to: Monitor.limitsFile) }
}

// MARK: - Plumbing

private enum TokenResponse {
    case success([String: Any])
    case rejected(String)  // 4xx: the grant itself is bad
    case failed(String)    // network/5xx: worth retrying later
}

private func postToken(_ body: [String: String]) -> TokenResponse {
    var request = URLRequest(url: URL(string: OAuth.tokenURL)!, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    let (status, data) = send(request)
    let obj = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    guard let status else { return .failed("no response") }
    if status == 200, let obj { return .success(obj) }
    let message = (obj?["error_description"] as? String)
        ?? ((obj?["error"] as? [String: Any])?["message"] as? String)
        ?? (obj?["error"] as? String)
        ?? "HTTP \(status)"
    return (400..<500).contains(status) ? .rejected(message) : .failed(message)
}

/// Store a token response; returns the new access token.
private func saveTokens(_ obj: [String: Any], previousRefresh: String?) -> String? {
    guard let access = obj["access_token"] as? String,
          let refresh = (obj["refresh_token"] as? String) ?? previousRefresh
    else { return nil }
    let expiresIn = (obj["expires_in"] as? Int) ?? (obj["expires_in"] as? Double).map(Int.init) ?? 3600
    TokenStore.write([
        "access_token": access,
        "refresh_token": refresh,
        "expires_at": nowMs() + expiresIn * 1000,
    ])
    return access
}

private func send(_ request: URLRequest) -> (Int?, Data?) {
    var result: (Int?, Data?) = (nil, nil)
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: request) { data, response, _ in
        result = ((response as? HTTPURLResponse)?.statusCode, data)
        done.signal()
    }.resume()
    done.wait()
    return result
}

private func randomURLSafe(_ bytes: Int) -> String {
    var data = Data(count: bytes)
    _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
    return base64URL(data)
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func convertWindow(_ value: Any?) -> Any {
    guard let w = value as? [String: Any], let used = w["utilization"] as? Double else {
        return NSNull()
    }
    return ["used_percentage": used, "resets_at": epochSeconds(w["resets_at"])]
}

private func epochSeconds(_ value: Any?) -> Any {
    guard let s = value as? String else { return NSNull() }
    let iso = ISO8601DateFormatter()
    if let d = iso.date(from: s) { return Int(d.timeIntervalSince1970.rounded()) }
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = iso.date(from: s) { return Int(d.timeIntervalSince1970.rounded()) }
    return NSNull()
}
